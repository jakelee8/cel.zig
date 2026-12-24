// Changed for cel.zig, see CHANGES.md: `size` counts the instructions of a
// pattern before its repeats are written out, and the compiler holds its open
// nodes on the heap.
//! The compiler: turns a simplified AST into a `Prog` of NFA instructions,
//! faithfully porting Go's `regexp/syntax.Compile` (compile.go).
//!
//! Uses the same "patch list" trick: the not-yet-filled `out`/`arg` fields of
//! instructions are threaded into a linked list (encoded as `pc<<1 | which`)
//! so dangling exits of a fragment can be patched later in O(1).

const std = @import("std");
const ast = @import("ast.zig");
const prog = @import("prog.zig");
const unicode = @import("unicode.zig");

const Regexp = ast.Regexp;
const Inst = prog.Inst;
const Prog = prog.Prog;

pub const Error = error{ OutOfMemory, TooLarge };

// Go's compiler has no size limit: the parser's size estimate (checkSize)
// is the only bound, and it is ported in parse.zig. The one limit here is
// representational: a patch list stores `pc << 1` in a u32, so every pc must
// fit in 31 bits.
const max_insts: usize = 1 << 31;

/// A list of instruction exits awaiting patching. `head`/`tail` encode a
/// program counter and which field (`pc<<1` for `.out`, `pc<<1 | 1` for
/// `.arg`); `head == 0` is the empty list (pc 0 is always the fail inst).
const PatchList = struct {
    head: u32 = 0,
    tail: u32 = 0,

    fn make(n: u32) PatchList {
        return .{ .head = n, .tail = n };
    }

    fn patch(l: PatchList, insts: []Inst, val: u32) void {
        var head = l.head;
        while (head != 0) {
            const i = &insts[head >> 1];
            if (head & 1 == 0) {
                head = i.out;
                i.out = val;
            } else {
                head = i.arg;
                i.arg = val;
            }
        }
    }

    fn append(l1: PatchList, insts: []Inst, l2: PatchList) PatchList {
        if (l1.head == 0) return l2;
        if (l2.head == 0) return l1;
        const i = &insts[l1.tail >> 1];
        if (l1.tail & 1 == 0) {
            i.out = l2.head;
        } else {
            i.arg = l2.head;
        }
        return .{ .head = l1.head, .tail = l2.tail };
    }
};

/// A compiled program fragment: entry instruction `i`, the dangling exits
/// `out`, and whether it can match the empty string.
const Frag = struct {
    i: u32 = 0,
    out: PatchList = .{},
    nullable: bool = false,
};

const any_rune = [_]u21{ 0, unicode.max_rune };
const any_rune_not_nl = [_]u21{ 0, '\n' - 1, '\n' + 1, unicode.max_rune };

const Compiler = struct {
    al: std.mem.Allocator,
    insts: std.ArrayList(Inst) = .empty,
    ascii: std.ArrayList(u128) = .empty,

    fn inst(c: *Compiler, op: prog.InstOp) Error!Frag {
        if (c.insts.items.len >= max_insts) return error.TooLarge;
        const i: u32 = @intCast(c.insts.items.len);
        try c.insts.append(c.al, .{ .op = op });
        try c.ascii.append(c.al, 0);
        return .{ .i = i, .nullable = true };
    }

    fn nop(c: *Compiler) Error!Frag {
        var f = try c.inst(.nop);
        f.out = PatchList.make(f.i << 1);
        return f;
    }

    fn fail(c: *Compiler) Frag {
        _ = c;
        return .{};
    }

    fn cap(c: *Compiler, arg: u32) Error!Frag {
        var f = try c.inst(.capture);
        f.out = PatchList.make(f.i << 1);
        c.insts.items[f.i].arg = arg;
        return f;
    }

    fn cat(c: *Compiler, f1: Frag, f2: Frag) Frag {
        // Concat with a failure fragment is failure.
        if (f1.i == 0 or f2.i == 0) return .{};
        f1.out.patch(c.insts.items, f2.i);
        return .{ .i = f1.i, .out = f2.out, .nullable = f1.nullable and f2.nullable };
    }

    fn alt(c: *Compiler, f1: Frag, f2: Frag) Error!Frag {
        if (f1.i == 0) return f2;
        if (f2.i == 0) return f1;
        var f = try c.inst(.alt);
        c.insts.items[f.i].out = f1.i;
        c.insts.items[f.i].arg = f2.i;
        f.out = f1.out.append(c.insts.items, f2.out);
        f.nullable = f1.nullable or f2.nullable;
        return f;
    }

    fn quest(c: *Compiler, f1: Frag, nongreedy: bool) Error!Frag {
        var f = try c.inst(.alt);
        if (nongreedy) {
            c.insts.items[f.i].arg = f1.i;
            f.out = PatchList.make(f.i << 1);
        } else {
            c.insts.items[f.i].out = f1.i;
            f.out = PatchList.make((f.i << 1) | 1);
        }
        f.out = f.out.append(c.insts.items, f1.out);
        return f;
    }

    /// The main loop instruction shared by plus and (non-nullable) star.
    fn loop(c: *Compiler, f1: Frag, nongreedy: bool) Error!Frag {
        var f = try c.inst(.alt);
        if (nongreedy) {
            c.insts.items[f.i].arg = f1.i;
            f.out = PatchList.make(f.i << 1);
        } else {
            c.insts.items[f.i].out = f1.i;
            f.out = PatchList.make((f.i << 1) | 1);
        }
        f1.out.patch(c.insts.items, f.i);
        return f;
    }

    fn star(c: *Compiler, f1: Frag, nongreedy: bool) Error!Frag {
        if (f1.nullable) {
            // (f1+)? keeps the priority match order correct (golang #46123).
            return c.quest(try c.plus(f1, nongreedy), nongreedy);
        }
        return c.loop(f1, nongreedy);
    }

    fn plus(c: *Compiler, f1: Frag, nongreedy: bool) Error!Frag {
        const l = try c.loop(f1, nongreedy);
        return .{ .i = f1.i, .out = l.out, .nullable = f1.nullable };
    }

    fn empty(c: *Compiler, op: prog.EmptyOp) Error!Frag {
        var f = try c.inst(.empty_width);
        c.insts.items[f.i].arg = op;
        f.out = PatchList.make(f.i << 1);
        return f;
    }

    fn rune(c: *Compiler, runes: []const u21, flags0: ast.Flags) Error!Frag {
        var f = try c.inst(.rune);
        f.nullable = false;
        var flags = flags0 & ast.FoldCase; // only FoldCase is relevant
        if (runes.len != 1 or unicode.simpleFold(runes[0]) == runes[0]) {
            flags &= ~ast.FoldCase;
        }
        c.insts.items[f.i].runes = runes;
        c.insts.items[f.i].arg = flags;
        c.ascii.items[f.i] = asciiBitmap(runes, flags);
        f.out = PatchList.make(f.i << 1);

        // Specialize for the exec machine.
        if (flags & ast.FoldCase == 0 and (runes.len == 1 or (runes.len == 2 and runes[0] == runes[1]))) {
            c.insts.items[f.i].op = .rune1;
        } else if (runes.len == 2 and runes[0] == 0 and runes[1] == unicode.max_rune) {
            c.insts.items[f.i].op = .rune_any;
        } else if (runes.len == 4 and runes[0] == 0 and runes[1] == '\n' - 1 and runes[2] == '\n' + 1 and runes[3] == unicode.max_rune) {
            c.insts.items[f.i].op = .rune_any_not_nl;
        }
        return f;
    }

    /// A node whose children are being compiled.
    const Open = struct {
        re: *Regexp,
        /// How many children are compiled.
        done: usize = 0,
        /// The opening instruction of a capture, or what the children of a
        /// concatenation or alternation give so far.
        frag: Frag = .{},
    };

    /// Compiles the tree of `root`, the children of a node in order before the
    /// node. The open nodes are on the heap: a counted repeat makes a tree as
    /// deep as its count, and a recursion would need that much stack.
    fn compileRe(c: *Compiler, root: *Regexp) Error!Frag {
        var open: std.ArrayList(Open) = .empty;
        var re = root;
        while (true) {
            // Down to a node that has no child to compile.
            var frag: Frag = while (true) : (re = re.sub[0]) {
                switch (re.op) {
                    .capture => try open.append(c.al, .{ .re = re, .frag = try c.cap(@intCast(re.cap << 1)) }),
                    .star, .plus, .quest => try open.append(c.al, .{ .re = re }),
                    .concat, .alternate => {
                        if (re.sub.len == 0) break try c.leaf(re);
                        try open.append(c.al, .{ .re = re });
                    },
                    else => break try c.leaf(re),
                }
            };
            // Up through each node whose last child `frag` is.
            while (true) {
                if (open.items.len == 0) return frag;
                const parent = &open.items[open.items.len - 1];
                const node = parent.re;
                const first = parent.done == 0;
                parent.done += 1;
                const nongreedy = node.flags & ast.NonGreedy != 0;
                switch (node.op) {
                    .capture => {
                        const inner = c.cat(parent.frag, frag);
                        frag = c.cat(inner, try c.cap(@intCast((node.cap << 1) | 1)));
                    },
                    .star => frag = try c.star(frag, nongreedy),
                    .plus => frag = try c.plus(frag, nongreedy),
                    .quest => frag = try c.quest(frag, nongreedy),
                    .concat, .alternate => {
                        parent.frag = if (node.op == .alternate)
                            try c.alt(parent.frag, frag)
                        else if (first) frag else c.cat(parent.frag, frag);
                        if (parent.done < node.sub.len) {
                            re = node.sub[parent.done];
                            break;
                        }
                        frag = parent.frag;
                    },
                    else => unreachable,
                }
                open.items.len -= 1;
            }
        }
    }

    /// Compiles a node that has no child.
    fn leaf(c: *Compiler, re: *Regexp) Error!Frag {
        switch (re.op) {
            .no_match => return c.fail(),
            .empty_match => return c.nop(),
            .literal => {
                if (re.runes.len == 0) return c.nop();
                var f: Frag = .{};
                for (re.runes, 0..) |_, j| {
                    const f1 = try c.rune(re.runes[j .. j + 1], re.flags);
                    f = if (j == 0) f1 else c.cat(f, f1);
                }
                return f;
            },
            .char_class => return c.rune(re.runes, re.flags),
            .any_char_not_nl => return c.rune(&any_rune_not_nl, 0),
            .any_char => return c.rune(&any_rune, 0),
            .begin_line => return c.empty(prog.empty_begin_line),
            .end_line => return c.empty(prog.empty_end_line),
            .begin_text => return c.empty(prog.empty_begin_text),
            .end_text => return c.empty(prog.empty_end_text),
            .word_boundary => return c.empty(prog.empty_word_boundary),
            .no_word_boundary => return c.empty(prog.empty_no_word_boundary),
            // Without children.
            .concat => return c.nop(),
            .alternate => return c.fail(),
            .repeat => unreachable, // removed by simplify
            else => unreachable, // pseudo-ops are never compiled
        }
    }
};

/// The ASCII membership bitmap of a rune instruction (bit b set iff rune
/// b < 0x80 matches), derived straight from the range list — or, for a
/// single case-folded rune, from one walk of its fold orbit — so building it
/// costs O(ranges), not 128 probes. Mirrors `prog.matchRunePos` exactly.
fn asciiBitmap(runes: []const u21, flags: ast.Flags) u128 {
    var bits: u128 = 0;
    if (runes.len == 1) {
        const r0 = runes[0];
        if (r0 < 0x80) bits |= @as(u128, 1) << @intCast(r0);
        if (flags & ast.FoldCase != 0) {
            var r1 = unicode.simpleFold(r0);
            while (r1 != r0) : (r1 = unicode.simpleFold(r1)) {
                if (r1 < 0x80) bits |= @as(u128, 1) << @intCast(r1);
            }
        }
        return bits;
    }
    var j: usize = 0;
    while (j < runes.len) : (j += 2) {
        const lo = runes[j];
        if (lo >= 0x80) break; // sorted pairs: nothing ASCII beyond this
        const hi = @min(runes[j + 1], 0x7F);
        const width: u8 = @intCast(hi - lo + 1);
        const run: u128 = if (width == 128) std.math.maxInt(u128) else (@as(u128, 1) << @intCast(width)) - 1;
        bits |= run << @intCast(lo);
    }
    return bits;
}

/// The instructions of a parsed pattern, and whether it can match the empty
/// text.
pub const Size = struct { insts: u64, nullable: bool };

/// Counts the instructions that `compile` writes for `re` after `simplify`,
/// without writing out a repeat. Where `simplify` merges two operators, the
/// count is above the real one.
pub fn size(re: *const Regexp) Size {
    switch (re.op) {
        .no_match => return .{ .insts = 0, .nullable = false },
        .empty_match, .begin_line, .end_line, .begin_text, .end_text, .word_boundary, .no_word_boundary => return .{ .insts = 1, .nullable = true },
        .literal => return .{ .insts = @max(re.runes.len, 1), .nullable = re.runes.len == 0 },
        .char_class, .any_char, .any_char_not_nl => return .{ .insts = 1, .nullable = false },
        .capture => {
            const sub = size(re.sub[0]);
            return .{ .insts = sub.insts +| 2, .nullable = sub.nullable };
        },
        .star => {
            const sub = size(re.sub[0]);
            // A star over a nullable is a plus inside a quest.
            return .{ .insts = sub.insts +| @as(u64, if (sub.nullable) 2 else 1), .nullable = true };
        },
        .plus, .quest => {
            const sub = size(re.sub[0]);
            return .{ .insts = sub.insts +| 1, .nullable = sub.nullable or re.op == .quest };
        },
        .concat => {
            if (re.sub.len == 0) return .{ .insts = 1, .nullable = true };
            var total: Size = .{ .insts = 0, .nullable = true };
            for (re.sub) |child| {
                const sub = size(child);
                total = .{ .insts = total.insts +| sub.insts, .nullable = total.nullable and sub.nullable };
            }
            return total;
        },
        .alternate => {
            var total: Size = .{ .insts = re.sub.len -| 1, .nullable = false };
            for (re.sub) |child| {
                const sub = size(child);
                total = .{ .insts = total.insts +| sub.insts, .nullable = total.nullable or sub.nullable };
            }
            return total;
        },
        .repeat => {
            const min: u64 = @intCast(re.min);
            if (re.max == 0) return .{ .insts = 1, .nullable = true };
            const sub = size(re.sub[0]);
            const insts = if (re.max < 0)
                // `x{0,}` is a star and `x{n,}` ends in a plus.
                if (min == 0) sub.insts +| @as(u64, if (sub.nullable) 2 else 1) else min *| sub.insts +| 1
            else
                min *| sub.insts +| (@as(u64, @intCast(re.max)) - min) *| (sub.insts +| 1);
            return .{ .insts = insts, .nullable = min == 0 or sub.nullable };
        },
        // Pseudo-operators stay on the stack of the parser.
        else => unreachable,
    }
}

/// Compile a simplified AST into a program. The returned `Prog.insts` is
/// allocated from `al` (caller/owning Regexp's arena).
pub fn compile(al: std.mem.Allocator, re: *Regexp) Error!Prog {
    var c = Compiler{ .al = al };
    _ = try c.inst(.fail); // inst[0] is always fail
    const f = try c.compileRe(re);
    const m = try c.inst(.match);
    f.out.patch(c.insts.items, m.i);
    const start = f.i;
    return Prog{
        .insts = try c.insts.toOwnedSlice(al),
        .ascii = try c.ascii.toOwnedSlice(al),
        .start = start,
    };
}

test "ASCII bitmap agrees with matchRunePos for every rune instruction" {
    const parse = @import("parse.zig");
    const simplify = @import("simplify.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const patterns = [_][]const u8{ "[a-z]", "(?i)k", "(?i)[k-s]", "\\pL", "[^\\x00-\\x7f]", "\\w\\d\\s", "[[:punct:]]", "(?i)straße", "." };
    for (patterns) |pat| {
        const re_ast = try parse.parse(al, pat, ast.Perl);
        const p = try compile(al, try simplify.simplify(al, re_ast));
        try std.testing.expectEqual(p.insts.len, p.ascii.len);
        for (p.insts, 0..) |inst, pc| {
            if (inst.op != .rune) continue;
            for (0..0x80) |b| {
                const want = prog.matchRunePos(inst.runes, inst.arg, @intCast(b)) >= 0;
                try std.testing.expectEqual(want, p.matchRuneAt(@intCast(pc), @intCast(b)));
            }
            // Non-ASCII still goes through the range list.
            try std.testing.expectEqual(inst.matchRune(0x212A), p.matchRuneAt(@intCast(pc), 0x212A));
        }
    }
}
