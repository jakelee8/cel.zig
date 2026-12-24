//! A regular expression engine with RE2 syntax: a parser, a compiler to a
//! program and a Pike simulation of its NFA.
//!
//! A search takes time O(text x program) and memory O(program), and neither
//! the text nor the pattern drives recursion beyond `max_group_depth`.
//! A search returns the longest match at the leftmost start, so greedy and
//! lazy quantifiers do not differ; `Program.has_lazy` lets a caller reject
//! the lazy ones.
//!
//! Every construct that the parser does not implement is `InvalidPattern`, so
//! that no pattern silently means literal text. Differences from RE2:
//!   - `a{` and `a{}` are invalid; RE2 reads them as literal text.
//!   - A count may have leading zeros: RE2 reads `a{01}` as literal text.
//!   - `\pL`-style classes and octal escapes are invalid.
//!   - Under flag `i`, a non-ASCII character that may have a case fold is
//!     invalid, except U+017F and U+212A.
//!   - Counted repeats may nest up to the program size limit.

const std = @import("std");
const limits = @import("../eval/limits.zig");

pub const Error = std.mem.Allocator.Error || error{
    InvalidPattern,
};

/// Deepest nesting of groups. It bounds the recursion of the parser and of the
/// code generator.
const max_group_depth = 250;
/// Largest count of one `{n,m}` repeat, as in RE2.
const max_repeat = 1000;
/// Largest program, also of the `cel.re2` engine. It bounds the memory of a
/// search and what nested counted repeats expand to.
pub const max_instructions = 10_000;

/// An inclusive range of code points.
const Range = struct { lo: u21, hi: u21 };

/// A class is a slice of `Program.ranges`, sorted and without overlaps.
const Class = struct { start: u32, len: u32 };

const Assertion = enum { text_start, text_end, line_start, line_end, word_boundary, not_word_boundary };

const Inst = union(enum) {
    char: u21,
    class: Class,
    any,
    any_but_newline,
    assert: Assertion,
    split: [2]u32,
    jmp: u32,
    match,
};

pub const Program = struct {
    insts: []const Inst,
    ranges: []const Range,
    /// The pattern has a quantifier that prefers the shorter match.
    has_lazy: bool,

    pub fn compile(allocator: std.mem.Allocator, pattern: []const u8) Error!Program {
        if (!std.unicode.utf8ValidateSlice(pattern)) return error.InvalidPattern;

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var ranges: std.ArrayList(Range) = .empty;
        defer ranges.deinit(allocator);

        var parser = Parser{
            .gpa = allocator,
            .arena = arena.allocator(),
            .pattern = pattern,
            .ranges = &ranges,
            .last_posix_end = std.mem.lastIndexOf(u8, pattern, ":]") orelse 0,
        };
        const root = try parser.parseAlternation();
        // Only an unmatched `)` stops the parser before the end.
        if (parser.pos != pattern.len) return error.InvalidPattern;

        var insts: std.ArrayList(Inst) = try .initCapacity(allocator, root.size + 1);
        errdefer insts.deinit(allocator);
        emit(&insts, root);
        insts.appendAssumeCapacity(.match);
        std.debug.assert(insts.items.len == root.size + 1);

        const owned_ranges = try ranges.toOwnedSlice(allocator);
        errdefer allocator.free(owned_ranges);
        return .{
            .insts = try insts.toOwnedSlice(allocator),
            .ranges = owned_ranges,
            .has_lazy = parser.has_lazy,
        };
    }

    pub fn deinit(self: *Program, allocator: std.mem.Allocator) void {
        allocator.free(self.insts);
        allocator.free(self.ranges);
    }

    fn classContains(self: *const Program, class: Class, rune: u21) bool {
        const ranges = self.ranges[class.start..][0..class.len];
        var low: usize = 0;
        var high: usize = ranges.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (rune < ranges[mid].lo) {
                high = mid;
            } else if (rune > ranges[mid].hi) {
                low = mid + 1;
            } else return true;
        }
        return false;
    }
};

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

/// A node of the syntax tree. `size` is the number of instructions that `emit`
/// writes for it.
const Node = struct {
    size: u32,
    kind: union(enum) {
        inst: Inst,
        concat: []const *const Node,
        alt: []const *const Node,
        repeat: struct { child: *const Node, min: u32, max: ?u32 },
    },
};

const Flags = struct {
    fold: bool = false,
    multiline: bool = false,
    dot_all: bool = false,
    ungreedy: bool = false,
};

const Counts = struct { min: u32, max: ?u32 };

const digit_ranges = [_]Range{.{ .lo = '0', .hi = '9' }};
const space_ranges = [_]Range{ .{ .lo = '\t', .hi = '\n' }, .{ .lo = 0x0c, .hi = '\r' }, .{ .lo = ' ', .hi = ' ' } };
const word_ranges = [_]Range{ .{ .lo = '0', .hi = '9' }, .{ .lo = 'A', .hi = 'Z' }, .{ .lo = '_', .hi = '_' }, .{ .lo = 'a', .hi = 'z' } };

const posix_classes = std.StaticStringMap([]const Range).initComptime(.{
    .{ "alnum", &[_]Range{ .{ .lo = '0', .hi = '9' }, .{ .lo = 'A', .hi = 'Z' }, .{ .lo = 'a', .hi = 'z' } } },
    .{ "alpha", &[_]Range{ .{ .lo = 'A', .hi = 'Z' }, .{ .lo = 'a', .hi = 'z' } } },
    .{ "ascii", &[_]Range{.{ .lo = 0, .hi = 0x7f }} },
    .{ "blank", &[_]Range{ .{ .lo = '\t', .hi = '\t' }, .{ .lo = ' ', .hi = ' ' } } },
    .{ "cntrl", &[_]Range{ .{ .lo = 0, .hi = 0x1f }, .{ .lo = 0x7f, .hi = 0x7f } } },
    .{ "digit", &digit_ranges },
    .{ "graph", &[_]Range{.{ .lo = '!', .hi = '~' }} },
    .{ "lower", &[_]Range{.{ .lo = 'a', .hi = 'z' }} },
    .{ "print", &[_]Range{.{ .lo = ' ', .hi = '~' }} },
    .{ "punct", &[_]Range{ .{ .lo = '!', .hi = '/' }, .{ .lo = ':', .hi = '@' }, .{ .lo = '[', .hi = '`' }, .{ .lo = '{', .hi = '~' } } },
    .{ "space", &[_]Range{ .{ .lo = '\t', .hi = '\r' }, .{ .lo = ' ', .hi = ' ' } } },
    .{ "upper", &[_]Range{.{ .lo = 'A', .hi = 'Z' }} },
    .{ "word", &word_ranges },
    .{ "xdigit", &[_]Range{ .{ .lo = '0', .hi = '9' }, .{ .lo = 'A', .hi = 'F' }, .{ .lo = 'a', .hi = 'f' } } },
});

/// Code points that flag `i` handles: ASCII, the two characters that fold to
/// ASCII letters, and blocks in which no character has a case fold.
const foldable = [_]Range{
    .{ .lo = 0, .hi = 0xb4 }, // U+00B5 folds to Greek mu.
    .{ .lo = 0x17f, .hi = 0x17f },
    .{ .lo = 0x590, .hi = 0x109f }, // Hebrew to Myanmar
    .{ .lo = 0x212a, .hi = 0x212a },
    .{ .lo = 0x3000, .hi = 0xa63f }, // Kana and CJK
    .{ .lo = 0xac00, .hi = 0xd7ff }, // Hangul
    .{ .lo = 0x1f300, .hi = 0x1faff }, // Emoji
};

/// Whether `lo..hi` holds a character with a case fold that flag `i` does not
/// handle without the Unicode tables.
pub fn reachesUnknownFold(lo: u21, hi: u21) bool {
    for (foldable) |safe| {
        if (lo >= safe.lo and hi <= safe.hi) return false;
    }
    return true;
}

const Parser = struct {
    gpa: std.mem.Allocator,
    /// Holds the syntax tree and the items of the class being parsed.
    arena: std.mem.Allocator,
    pattern: []const u8,
    ranges: *std.ArrayList(Range),
    /// Where the last `:]` of the pattern starts, or 0.
    last_posix_end: usize,
    pos: usize = 0,
    flags: Flags = .{},
    depth: u32 = 0,
    has_lazy: bool = false,

    fn peek(self: *const Parser) ?u8 {
        return if (self.pos < self.pattern.len) self.pattern[self.pos] else null;
    }

    fn eat(self: *Parser, prefix: []const u8) bool {
        if (!std.mem.startsWith(u8, self.pattern[self.pos..], prefix)) return false;
        self.pos += prefix.len;
        return true;
    }

    fn nextRune(self: *Parser) Error!u21 {
        if (self.pos >= self.pattern.len) return error.InvalidPattern;
        const rune, const len = decode(self.pattern, self.pos);
        self.pos += len;
        return rune;
    }

    fn node(self: *Parser, size: u64, kind: @FieldType(Node, "kind")) Error!*const Node {
        // One instruction stays free for the final `match`.
        if (size >= max_instructions) return error.InvalidPattern;
        const result = try self.arena.create(Node);
        result.* = .{ .size = @intCast(size), .kind = kind };
        return result;
    }

    fn leaf(self: *Parser, inst: Inst) Error!*const Node {
        return self.node(1, .{ .inst = inst });
    }

    fn parseAlternation(self: *Parser) Error!*const Node {
        var parts: std.ArrayList(*const Node) = .empty;
        var size: u64 = 0;
        while (true) {
            const part = try self.parseConcat();
            try parts.append(self.arena, part);
            size += part.size;
            if (!self.eat("|")) break;
        }
        if (parts.items.len == 1) return parts.items[0];
        // Each alternative but the last needs a `split` and a `jmp`.
        return self.node(size + 2 * (parts.items.len - 1), .{ .alt = parts.items });
    }

    fn parseConcat(self: *Parser) Error!*const Node {
        var items: std.ArrayList(*const Node) = .empty;
        // A repeat directly after a repeat is invalid, as in RE2.
        var after_repeat = false;
        while (self.peek()) |c| {
            const counts: ?Counts = switch (c) {
                ')', '|' => break,
                '*', '+', '?' => blk: {
                    self.pos += 1;
                    break :blk switch (c) {
                        '*' => .{ .min = 0, .max = null },
                        '+' => .{ .min = 1, .max = null },
                        else => .{ .min = 0, .max = 1 },
                    };
                },
                '{' => try self.parseBraces() orelse blk: {
                    // Where nothing can repeat, a brace that starts no count
                    // is a literal. After an item it must start a count.
                    if (items.items.len != 0) return error.InvalidPattern;
                    break :blk null;
                },
                else => null,
            };

            if (counts) |repeat| {
                if (items.items.len == 0 or after_repeat) return error.InvalidPattern;
                if (self.eat("?") != self.flags.ungreedy) self.has_lazy = true;
                const last = &items.items[items.items.len - 1];
                last.* = try self.repeatNode(last.*, repeat);
                after_repeat = true;
                continue;
            }
            after_repeat = false;
            try self.parseAtom(&items);
        }
        dropEmptyLast(&items);

        if (items.items.len == 1) return items.items[0];
        var size: u64 = 0;
        for (items.items) |item| size += item.size;
        return self.node(size, .{ .concat = items.items });
    }

    fn repeatNode(self: *Parser, child: *const Node, counts: Counts) Error!*const Node {
        const c: u64 = child.size;
        const size: u64 = if (c == 0)
            0
        else if (counts.max) |max|
            counts.min * c + (max - counts.min) * (c + 1)
        else if (counts.min == 0)
            c + 2
        else
            counts.min * c + 1;
        return self.node(size, .{ .repeat = .{ .child = child, .min = counts.min, .max = counts.max } });
    }

    /// Reads `{n}`, `{n,}` or `{n,m}`. Returns null and reads nothing when the
    /// brace does not start one of them.
    fn parseBraces(self: *Parser) Error!?Counts {
        const start = self.pos;
        self.pos += 1;
        if (self.parseCount()) |min| {
            var max: ?u32 = min;
            if (self.eat(",")) max = self.parseCount();
            if (self.eat("}")) {
                if (min > max_repeat) return error.InvalidPattern;
                if (max) |upper| if (upper > max_repeat or upper < min) return error.InvalidPattern;
                return .{ .min = min, .max = max };
            }
        }
        self.pos = start;
        return null;
    }

    /// Reads digits, saturating above `max_repeat`.
    fn parseCount(self: *Parser) ?u32 {
        const start = self.pos;
        var count: u32 = 0;
        while (self.peek()) |c| : (self.pos += 1) {
            if (!std.ascii.isDigit(c)) break;
            count = @min(count * 10 + (c - '0'), max_repeat + 1);
        }
        return if (self.pos == start) null else count;
    }

    /// Appends an item to a sequence. An item that writes no instruction is
    /// kept only while it is last, where a repeat can still apply to it. So
    /// `emit` never walks the same empty items again for each copy of a
    /// counted repeat.
    fn appendItem(self: *Parser, items: *std.ArrayList(*const Node), item: *const Node) Error!void {
        dropEmptyLast(items);
        try items.append(self.arena, item);
    }

    /// Appends the items of one atom: none for a flag group, and one for each
    /// character of `\Q..\E`.
    fn parseAtom(self: *Parser, items: *std.ArrayList(*const Node)) Error!void {
        const item = switch (try self.nextRune()) {
            '(' => try self.parseGroup() orelse return,
            '[' => try self.parseClass(),
            '.' => try self.leaf(if (self.flags.dot_all) .any else .any_but_newline),
            '^' => try self.leaf(.{ .assert = if (self.flags.multiline) .line_start else .text_start }),
            '$' => try self.leaf(.{ .assert = if (self.flags.multiline) .line_end else .text_end }),
            '\\' => switch (self.peek() orelse return error.InvalidPattern) {
                'A' => try self.escapedLeaf(.{ .assert = .text_start }),
                'z' => try self.escapedLeaf(.{ .assert = .text_end }),
                'b' => try self.escapedLeaf(.{ .assert = .word_boundary }),
                'B' => try self.escapedLeaf(.{ .assert = .not_word_boundary }),
                'd', 'D', 's', 'S', 'w', 'W' => blk: {
                    var set: std.ArrayList(Range) = .empty;
                    try self.appendPerlClass(&set);
                    break :blk try self.classNode(&set, false);
                },
                'Q' => {
                    self.pos += 1;
                    while (self.pos < self.pattern.len and !self.eat("\\E")) {
                        try self.appendItem(items, try self.literal(try self.nextRune()));
                    }
                    return;
                },
                else => try self.literal(try self.parseCharEscape()),
            },
            else => |rune| try self.literal(rune),
        };
        try self.appendItem(items, item);
    }

    fn escapedLeaf(self: *Parser, inst: Inst) Error!*const Node {
        self.pos += 1;
        return self.leaf(inst);
    }

    /// Parses the rest of a group. Returns null for `(?flags)`, which changes
    /// the flags up to the end of the enclosing group.
    fn parseGroup(self: *Parser) Error!?*const Node {
        const outer = self.flags;
        if (self.eat("?")) {
            if (self.eat("P<") or self.eat("<")) {
                try self.parseGroupName();
            } else if (!try self.parseFlags()) {
                return null;
            }
        }
        if (self.depth == max_group_depth) return error.InvalidPattern;
        self.depth += 1;
        const body = try self.parseAlternation();
        self.depth -= 1;
        if (!self.eat(")")) return error.InvalidPattern;
        self.flags = outer;
        return body;
    }

    fn parseGroupName(self: *Parser) Error!void {
        const start = self.pos;
        while (self.peek()) |c| : (self.pos += 1) {
            if (!std.ascii.isAlphanumeric(c) and c != '_') break;
        }
        if (self.pos == start or !self.eat(">")) return error.InvalidPattern;
    }

    /// Reads the flags after `(?`. Returns true before a group body (`:`) and
    /// false when `)` ends the construct.
    fn parseFlags(self: *Parser) Error!bool {
        var on = true;
        var flag_after_minus = true;
        while (true) {
            const c = self.peek() orelse return error.InvalidPattern;
            self.pos += 1;
            switch (c) {
                'i' => self.flags.fold = on,
                'm' => self.flags.multiline = on,
                's' => self.flags.dot_all = on,
                'U' => self.flags.ungreedy = on,
                '-' => {
                    if (!on) return error.InvalidPattern;
                    on = false;
                    flag_after_minus = false;
                    continue;
                },
                ':', ')' => {
                    if (!flag_after_minus) return error.InvalidPattern;
                    return c == ':';
                },
                else => return error.InvalidPattern,
            }
            flag_after_minus = true;
        }
    }

    /// Reads the character that an escape stands for, after the backslash.
    fn parseCharEscape(self: *Parser) Error!u21 {
        const c = try self.nextRune();
        return switch (c) {
            'a' => 0x07,
            'f' => 0x0c,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'v' => 0x0b,
            'x' => self.parseHex(),
            // ASCII punctuation stands for itself.
            else => if (c < 0x80 and !std.ascii.isAlphanumeric(@intCast(c))) c else error.InvalidPattern,
        };
    }

    /// Reads `HH` or `{H...}` after `\x`.
    fn parseHex(self: *Parser) Error!u21 {
        const braced = self.eat("{");
        var value: u32 = 0;
        var digits: usize = 0;
        while (braced or digits < 2) : (digits += 1) {
            if (braced and self.eat("}")) break;
            const c = self.peek() orelse return error.InvalidPattern;
            const digit = std.fmt.charToDigit(c, 16) catch return error.InvalidPattern;
            self.pos += 1;
            value = value * 16 + digit;
            if (value > 0x10ffff) return error.InvalidPattern;
        }
        if (digits == 0) return error.InvalidPattern;
        return @intCast(value);
    }

    fn literal(self: *Parser, rune: u21) Error!*const Node {
        if (self.flags.fold) {
            const range = Range{ .lo = rune, .hi = rune };
            if (reachesUnknownFold(rune, rune)) return error.InvalidPattern;
            if (rune == 0x17f or rune == 0x212a or (rune < 0x80 and std.ascii.isAlphabetic(@intCast(rune)))) {
                var set: std.ArrayList(Range) = .empty;
                try set.append(self.arena, range);
                return self.classNode(&set, false);
            }
        }
        return self.leaf(.{ .char = rune });
    }

    /// Parses the rest of a `[...]` class.
    fn parseClass(self: *Parser) Error!*const Node {
        const negated = self.eat("^");
        var set: std.ArrayList(Range) = .empty;
        // A `]` that comes first is a member.
        var first = true;
        while (first or !self.eat("]")) : (first = false) {
            if (try self.parsePosixClass(&set)) continue;
            if (self.peek() == '\\' and self.pos + 1 < self.pattern.len and
                std.mem.indexOfScalar(u8, "dDsSwW", self.pattern[self.pos + 1]) != null)
            {
                self.pos += 1;
                try self.appendPerlClass(&set);
                continue;
            }
            const lo = try self.parseClassChar();
            var hi = lo;
            // A `-` before the closing `]` is a member.
            if (self.pos + 1 < self.pattern.len and self.pattern[self.pos] == '-' and self.pattern[self.pos + 1] != ']') {
                self.pos += 1;
                hi = try self.parseClassChar();
                if (hi < lo) return error.InvalidPattern;
            }
            const range = Range{ .lo = lo, .hi = hi };
            if (self.flags.fold and reachesUnknownFold(lo, hi)) return error.InvalidPattern;
            try set.append(self.arena, range);
        }
        return self.classNode(&set, negated);
    }

    fn parseClassChar(self: *Parser) Error!u21 {
        if (self.eat("\\")) return self.parseCharEscape();
        return self.nextRune();
    }

    /// Reads `[:name:]` or `[:^name:]` inside a class.
    fn parsePosixClass(self: *Parser, set: *std.ArrayList(Range)) Error!bool {
        const rest = self.pattern[self.pos..];
        if (!std.mem.startsWith(u8, rest, "[:")) return false;
        // Without this test, each `[:` of a pattern with no `:]` after it
        // would scan to the end.
        if (self.pos + 2 > self.last_posix_end) return false;
        const end = std.mem.indexOfPos(u8, rest, 2, ":]").?;
        var name = rest[2..end];
        const negated = std.mem.startsWith(u8, name, "^");
        if (negated) name = name[1..];
        const ranges = posix_classes.get(name) orelse return error.InvalidPattern;
        self.pos += end + 2;
        try self.appendNamedClass(set, ranges, negated);
        return true;
    }

    /// Reads the letter of `\d`, `\s`, `\w` or a negation of one.
    fn appendPerlClass(self: *Parser, set: *std.ArrayList(Range)) Error!void {
        const letter = self.pattern[self.pos];
        self.pos += 1;
        const ranges: []const Range = switch (std.ascii.toLower(letter)) {
            'd' => &digit_ranges,
            's' => &space_ranges,
            'w' => &word_ranges,
            else => unreachable,
        };
        try self.appendNamedClass(set, ranges, std.ascii.isUpper(letter));
    }

    fn appendNamedClass(self: *Parser, set: *std.ArrayList(Range), ranges: []const Range, negated: bool) Error!void {
        var named: std.ArrayList(Range) = .empty;
        try named.appendSlice(self.arena, ranges);
        // Folding comes before negation: `(?i)\W` excludes what folds to a
        // word character.
        try self.normalize(&named);
        if (negated) try negate(self.arena, &named);
        try set.appendSlice(self.arena, named.items);
    }

    fn classNode(self: *Parser, set: *std.ArrayList(Range), negated: bool) Error!*const Node {
        try self.normalize(set);
        if (negated) try negate(self.arena, set);
        const class = Class{ .start = @intCast(self.ranges.items.len), .len = @intCast(set.items.len) };
        try self.ranges.appendSlice(self.gpa, set.items);
        return self.leaf(.{ .class = class });
    }

    /// Adds the case folds under flag `i`, then sorts and merges the ranges.
    fn normalize(self: *Parser, set: *std.ArrayList(Range)) Error!void {
        if (self.flags.fold) try addFolds(self.arena, set);
        std.mem.sort(Range, set.items, {}, rangeLessThan);
        var len: usize = 0;
        for (set.items) |range| {
            if (len != 0 and range.lo <= @as(u32, set.items[len - 1].hi) + 1) {
                set.items[len - 1].hi = @max(set.items[len - 1].hi, range.hi);
            } else {
                set.items[len] = range;
                len += 1;
            }
        }
        set.shrinkRetainingCapacity(len);
    }
};

fn dropEmptyLast(items: *std.ArrayList(*const Node)) void {
    if (items.items.len != 0 and items.items[items.items.len - 1].size == 0) items.items.len -= 1;
}

/// Adds the ASCII case folds, and U+017F and U+212A to `s` and `k` as RE2
/// does. `reachesUnknownFold` keeps every other fold out of a set.
fn addFolds(arena: std.mem.Allocator, set: *std.ArrayList(Range)) Error!void {
    const count = set.items.len;
    var has_k = false;
    var has_s = false;
    for (0..count) |i| {
        const range = set.items[i];
        for ([_]Range{ .{ .lo = 'A', .hi = 'Z' }, .{ .lo = 'a', .hi = 'z' } }) |letters| {
            const lo = @max(range.lo, letters.lo);
            const hi = @min(range.hi, letters.hi);
            // Bit 5 is the case of an ASCII letter.
            if (lo <= hi) try set.append(arena, .{ .lo = lo ^ 0x20, .hi = hi ^ 0x20 });
        }
        for ([_]u21{ 'K', 'k', 0x212a }) |c| has_k = has_k or (range.lo <= c and c <= range.hi);
        for ([_]u21{ 'S', 's', 0x17f }) |c| has_s = has_s or (range.lo <= c and c <= range.hi);
    }
    if (has_k) for ([_]u21{ 'K', 'k', 0x212a }) |c| try set.append(arena, .{ .lo = c, .hi = c });
    if (has_s) for ([_]u21{ 'S', 's', 0x17f }) |c| try set.append(arena, .{ .lo = c, .hi = c });
}

fn rangeLessThan(_: void, a: Range, b: Range) bool {
    return a.lo < b.lo;
}

/// Replaces sorted, merged ranges by their complement.
fn negate(arena: std.mem.Allocator, set: *std.ArrayList(Range)) Error!void {
    var result: std.ArrayList(Range) = .empty;
    var next: u32 = 0;
    for (set.items) |range| {
        if (range.lo > next) try result.append(arena, .{ .lo = @intCast(next), .hi = range.lo - 1 });
        next = @as(u32, range.hi) + 1;
    }
    if (next <= 0x10ffff) try result.append(arena, .{ .lo = @intCast(next), .hi = 0x10ffff });
    set.* = result;
}

// ---------------------------------------------------------------------------
// Code generation
// ---------------------------------------------------------------------------

/// Writes the `node.size` instructions of `node`.
fn emit(insts: *std.ArrayList(Inst), node: *const Node) void {
    const end: u32 = @intCast(insts.items.len + node.size);
    switch (node.kind) {
        .inst => |inst| insts.appendAssumeCapacity(inst),
        .concat => |items| for (items) |item| emit(insts, item),
        .alt => |parts| {
            for (parts[0 .. parts.len - 1]) |part| {
                const pc: u32 = @intCast(insts.items.len);
                insts.appendAssumeCapacity(.{ .split = .{ pc + 1, pc + part.size + 2 } });
                emit(insts, part);
                insts.appendAssumeCapacity(.{ .jmp = end });
            }
            emit(insts, parts[parts.len - 1]);
        },
        .repeat => |repeat| {
            const child = repeat.child;
            // Repeats of nothing are nothing, however large the counts.
            if (child.size == 0) return;
            for (0..repeat.min) |_| emit(insts, child);
            if (repeat.max) |max| {
                for (repeat.min..max) |_| {
                    const pc: u32 = @intCast(insts.items.len);
                    insts.appendAssumeCapacity(.{ .split = .{ pc + 1, end } });
                    emit(insts, child);
                }
                return;
            }
            const pc: u32 = @intCast(insts.items.len);
            if (repeat.min == 0) {
                insts.appendAssumeCapacity(.{ .split = .{ pc + 1, end } });
                emit(insts, child);
                insts.appendAssumeCapacity(.{ .jmp = pc });
            } else {
                // Back to the last copy.
                insts.appendAssumeCapacity(.{ .split = .{ pc - child.size, end } });
            }
        },
    }
}

// ---------------------------------------------------------------------------
// Simulation
// ---------------------------------------------------------------------------

/// A match span in byte offsets.
pub const Match = struct {
    start: usize,
    end: usize,
};

const Thread = struct {
    /// An instruction that consumes a character.
    pc: u32,
    /// Where the match of this thread starts.
    start: usize,
};

fn decode(text: []const u8, pos: usize) struct { u21, usize } {
    const len = std.unicode.utf8ByteSequenceLength(text[pos]) catch unreachable;
    return .{ std.unicode.utf8Decode(text[pos..][0..len]) catch unreachable, len };
}

/// The state of the searches of one program in one text.
pub const Searcher = struct {
    program: *const Program,
    text: []const u8,
    /// `seen[pc] == generation` when a thread reached `pc` at this position.
    seen: []usize,
    generation: usize = 0,
    /// Instructions still to visit in `addThread`.
    stack: []u32,
    /// Two lists of one thread per instruction: the threads at this position
    /// and at the next one, each with the earliest start first.
    threads: []Thread,
    best: ?Match = null,
    /// Carries the meter that the steps of a search are charged to.
    allocator: std.mem.Allocator,
    /// Steps that are not charged yet.
    steps: u32 = 0,

    /// `text` must be valid UTF-8, or the result is `InvalidPattern`.
    pub fn init(allocator: std.mem.Allocator, program: *const Program, text: []const u8) Error!Searcher {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidPattern;
        const n = program.insts.len;
        const seen = try allocator.alloc(usize, n);
        errdefer allocator.free(seen);
        @memset(seen, 0);
        // Each visited instruction pushes at most two.
        const stack = try allocator.alloc(u32, 2 * n + 1);
        errdefer allocator.free(stack);
        const threads = try allocator.alloc(Thread, 2 * n);
        return .{
            .program = program,
            .text = text,
            .seen = seen,
            .stack = stack,
            .threads = threads,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Searcher, allocator: std.mem.Allocator) void {
        allocator.free(self.seen);
        allocator.free(self.stack);
        allocator.free(self.threads);
    }

    /// Whether there is a match anywhere in the text.
    pub fn exists(self: *Searcher) Error!bool {
        return try self.search(0, .first) != null;
    }

    /// The longest match at the leftmost start at or after `from`.
    pub fn find(self: *Searcher, from: usize) Error!?Match {
        return self.search(from, .longest);
    }

    /// A refused charge reads as a refused allocation: the meter keeps the
    /// error that says which limit it was.
    fn search(self: *Searcher, from: usize, mode: enum { first, longest }) Error!?Match {
        self.best = null;
        self.generation += 1;
        const n = self.program.insts.len;
        var current = self.threads[0..n];
        var next = self.threads[n..];
        var count: usize = 0;
        var pos = from;
        while (true) {
            // A match may start here until one is found. It comes last, so
            // that an earlier start keeps each instruction it reached.
            if (self.best == null) self.addThread(current, &count, 0, pos, pos);
            // One position takes at most one step per instruction.
            limits.charge(self.allocator, self.steps) catch return error.OutOfMemory;
            self.steps = 0;
            if (mode == .first and self.best != null) break;
            if (pos == self.text.len or (count == 0 and self.best != null)) break;

            const rune, const len = decode(self.text, pos);
            self.generation += 1;
            var next_count: usize = 0;
            for (current[0..count]) |thread| {
                // Threads after this one start later than the best match.
                if (self.best) |best| if (thread.start > best.start) break;
                const consumes = switch (self.program.insts[thread.pc]) {
                    .char => |c| c == rune,
                    .class => |class| self.program.classContains(class, rune),
                    .any => true,
                    .any_but_newline => rune != '\n',
                    .assert, .split, .jmp, .match => unreachable,
                };
                if (consumes) self.addThread(next, &next_count, thread.pc + 1, thread.start, pos + len);
            }
            std.mem.swap([]Thread, &current, &next);
            count = next_count;
            pos += len;
        }
        return self.best;
    }

    /// Follows the instructions from `first_pc` that consume nothing, adds the
    /// consuming ones to `list` and records a match.
    fn addThread(self: *Searcher, list: []Thread, count: *usize, first_pc: u32, start: usize, pos: usize) void {
        self.stack[0] = first_pc;
        var depth: usize = 1;
        while (depth != 0) {
            depth -= 1;
            const pc = self.stack[depth];
            if (self.seen[pc] == self.generation) continue;
            self.seen[pc] = self.generation;
            // One step: each instruction passes here once per text position.
            // All work of a search is proportional to the number of steps.
            self.steps += 1;
            switch (self.program.insts[pc]) {
                .jmp => |target| {
                    self.stack[depth] = target;
                    depth += 1;
                },
                .split => |targets| {
                    self.stack[depth..][0..2].* = targets;
                    depth += 2;
                },
                .assert => |assertion| if (self.holds(assertion, pos)) {
                    self.stack[depth] = pc + 1;
                    depth += 1;
                },
                .match => {
                    const better = if (self.best) |best|
                        start < best.start or (start == best.start and pos > best.end)
                    else
                        true;
                    if (better) self.best = .{ .start = start, .end = pos };
                },
                .char, .class, .any, .any_but_newline => {
                    list[count.*] = .{ .pc = pc, .start = start };
                    count.* += 1;
                },
            }
        }
    }

    fn holds(self: *const Searcher, assertion: Assertion, pos: usize) bool {
        const text = self.text;
        return switch (assertion) {
            .text_start => pos == 0,
            .text_end => pos == text.len,
            .line_start => pos == 0 or text[pos - 1] == '\n',
            .line_end => pos == text.len or text[pos] == '\n',
            .word_boundary => self.isWordBoundary(pos),
            .not_word_boundary => !self.isWordBoundary(pos),
        };
    }

    fn isWordBoundary(self: *const Searcher, pos: usize) bool {
        return self.isWordAt(pos) != (pos != 0 and self.isWordAt(pos - 1));
    }

    /// Word characters are ASCII, so one byte decides.
    fn isWordAt(self: *const Searcher, pos: usize) bool {
        if (pos >= self.text.len) return false;
        return std.ascii.isAlphanumeric(self.text[pos]) or self.text[pos] == '_';
    }
};
