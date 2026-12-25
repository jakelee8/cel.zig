const std = @import("std");
const appendFormat = @import("../util/fmt.zig").appendFormat;
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const token = @import("token.zig");

/// The tree as text. Its macros are expanded, so in an environment with host
/// macros `cel.compileExpanded` reads the text of a checked program, and
/// `cel.compileExpandedUnchecked` that of an unchecked one.
pub fn unparse(allocator: std.mem.Allocator, tree: *const ast.Ast) std.mem.Allocator.Error![]u8 {
    var writer = Writer{
        .allocator = allocator,
        .tree = tree,
    };
    errdefer writer.buffer.deinit(allocator);
    try writer.writeNode(tree.root.?, 0, .none);
    return writer.buffer.toOwnedSlice(allocator);
}

pub const Position = enum {
    none,
    left,
    right,
    /// What a select or a receiver call reads from.
    target,
};

pub const Writer = struct {
    allocator: std.mem.Allocator,
    tree: *const ast.Ast,
    buffer: std.ArrayListUnmanaged(u8) = .empty,
    /// The nesting of what is written next, as the parser counts it: one for
    /// the expression, and one for each item, argument, index, unary operator,
    /// pair of parentheses and `else` around it. The parentheses of a number are
    /// none.
    depth: u32 = 1,
    /// The stack weight of the nodes around what is written next, as the
    /// parser counts it.
    weight: u32 = 0,

    /// Optional callback invoked before writing each node. If it returns true
    /// the node was handled externally (e.g. substituted with a known value)
    /// and the writer skips its default output. What it writes stands where
    /// the node would, so it takes `parent_prec` and `pos` into account.
    override: ?*const fn (
        ctx: *anyopaque,
        writer: *Writer,
        index: ast.Index,
        parent_prec: u8,
        pos: Position,
    ) std.mem.Allocator.Error!bool = null,
    override_ctx: ?*anyopaque = null,

    pub fn writeNode(self: *Writer, index: ast.Index, parent_prec: u8, pos: Position) std.mem.Allocator.Error!void {
        if (self.override) |cb| {
            if (try cb(self.override_ctx.?, self, index, parent_prec, pos)) return;
        }

        const node = self.tree.node(index);
        const prec = precedence(node.data);
        const needs_parens = needsParens(node.data, parent_prec, pos);
        const depth = self.depth;
        const weight = self.weight;
        defer {
            self.depth = depth;
            self.weight = weight;
        }
        self.weight +|= parser.stackWeight(parser.stackKind(self.tree, node.data));
        if (needs_parens) {
            try self.buffer.append(self.allocator, '(');
            self.depth += 1;
        }
        switch (node.data) {
            .literal_int => |v| try appendFormat(&self.buffer, self.allocator, "{d}", .{v}),
            .literal_uint => |v| try appendFormat(&self.buffer, self.allocator, "{d}u", .{v}),
            .literal_double => |v| try self.appendDouble(v.value()),
            .literal_bool => |v| try self.buffer.appendSlice(self.allocator, if (v) "true" else "false"),
            .literal_null => try self.buffer.appendSlice(self.allocator, "null"),
            .literal_string => |id| try self.appendQuoted(self.tree.strings.getText(id), false),
            .literal_bytes => |id| try self.appendQuoted(self.tree.strings.get(id), true),
            .ident => |name| try self.writeName(name),
            .unary => |unary| {
                try self.buffer.appendSlice(self.allocator, switch (unary.op) {
                    .logical_not => "!",
                    .negate => "-",
                });
                try self.writeNested(unary.expr, prec, .right);
            },
            .binary => |binary| {
                try self.writeNode(binary.left, prec, .left);
                try self.buffer.append(self.allocator, ' ');
                try self.buffer.appendSlice(self.allocator, binaryToken(binary.op));
                try self.buffer.append(self.allocator, ' ');
                try self.writeNode(binary.right, prec, .right);
            },
            .conditional => |conditional| {
                try self.writeNode(conditional.condition, prec, .left);
                try self.buffer.appendSlice(self.allocator, " ? ");
                try self.writeNode(conditional.then_expr, prec, .left);
                try self.buffer.appendSlice(self.allocator, " : ");
                try self.writeNested(conditional.else_expr, prec, .right);
            },
            .list => |range| {
                try self.buffer.append(self.allocator, '[');
                for (0..range.len) |i| {
                    if (i != 0) try self.buffer.appendSlice(self.allocator, ", ");
                    const item = self.tree.list_items.items[range.start + i];
                    if (item.optional) try self.buffer.append(self.allocator, '?');
                    try self.writeNested(item.value, 0, .none);
                }
                try self.buffer.append(self.allocator, ']');
            },
            .map => |range| {
                try self.buffer.append(self.allocator, '{');
                for (0..range.len) |i| {
                    if (i != 0) try self.buffer.appendSlice(self.allocator, ", ");
                    const entry = self.tree.map_entries.items[range.start + i];
                    if (entry.optional) try self.buffer.append(self.allocator, '?');
                    try self.writeNested(entry.key, 0, .none);
                    try self.buffer.appendSlice(self.allocator, ": ");
                    try self.writeNested(entry.value, 0, .none);
                }
                try self.buffer.append(self.allocator, '}');
            },
            .message => |msg| {
                try self.writeMessageName(msg.name);
                try self.buffer.append(self.allocator, '{');
                for (0..msg.fields.len) |i| {
                    if (i != 0) try self.buffer.appendSlice(self.allocator, ", ");
                    const field = self.tree.field_inits.items[msg.fields.start + i];
                    if (field.optional) try self.buffer.append(self.allocator, '?');
                    try self.writeIdentifier(self.tree.strings.getName(field.name));
                    try self.buffer.appendSlice(self.allocator, ": ");
                    try self.writeNested(field.value, 0, .none);
                }
                try self.buffer.append(self.allocator, '}');
            },
            .call => |call| {
                try self.writeName(call.name);
                try self.buffer.append(self.allocator, '(');
                for (0..call.args.len) |i| {
                    if (i != 0) try self.buffer.appendSlice(self.allocator, ", ");
                    try self.writeNested(self.tree.expr_ranges.items[call.args.start + i], 0, .none);
                }
                try self.buffer.append(self.allocator, ')');
            },
            .receiver_call => |call| {
                try self.writeNode(call.target, prec, .target);
                try self.buffer.append(self.allocator, '.');
                try self.writeIdentifier(self.tree.strings.getName(call.name));
                try self.buffer.append(self.allocator, '(');
                for (0..call.args.len) |i| {
                    if (i != 0) try self.buffer.appendSlice(self.allocator, ", ");
                    try self.writeNested(self.tree.expr_ranges.items[call.args.start + i], 0, .none);
                }
                try self.buffer.append(self.allocator, ')');
            },
            .select => |select| {
                try self.writeNode(select.target, prec, .target);
                try self.buffer.append(self.allocator, '.');
                if (select.optional) try self.buffer.append(self.allocator, '?');
                try self.writeIdentifier(self.tree.strings.getName(select.field));
            },
            .index => |access| {
                try self.writeNode(access.target, prec, .left);
                try self.buffer.append(self.allocator, '[');
                if (access.optional) try self.buffer.append(self.allocator, '?');
                try self.writeNested(access.index, 0, .none);
                try self.buffer.append(self.allocator, ']');
            },
        }
        if (needs_parens) try self.buffer.append(self.allocator, ')');
    }

    /// `writeNode` one level deeper.
    fn writeNested(self: *Writer, index: ast.Index, parent_prec: u8, pos: Position) std.mem.Allocator.Error!void {
        self.depth += 1;
        defer self.depth -= 1;
        try self.writeNode(index, parent_prec, pos);
    }

    pub fn appendDouble(self: *Writer, v: f64) std.mem.Allocator.Error!void {
        if (std.math.isInf(v)) return self.buffer.appendSlice(self.allocator, if (v < 0) "-1e999" else "1e999");
        const start = self.buffer.items.len;
        try appendFormat(&self.buffer, self.allocator, "{d}", .{v});
        if (std.mem.indexOfAny(u8, self.buffer.items[start..], ".eE") == null) {
            try self.buffer.appendSlice(self.allocator, ".0");
        }
    }

    pub fn appendQuoted(self: *Writer, text: []const u8, bytes_mode: bool) std.mem.Allocator.Error!void {
        if (bytes_mode) try self.buffer.append(self.allocator, 'b');
        try self.buffer.append(self.allocator, '"');
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            const ch = text[i];
            switch (ch) {
                '\\' => try self.buffer.appendSlice(self.allocator, "\\\\"),
                '"' => try self.buffer.appendSlice(self.allocator, "\\\""),
                '\n' => try self.buffer.appendSlice(self.allocator, "\\n"),
                '\r' => try self.buffer.appendSlice(self.allocator, "\\r"),
                '\t' => try self.buffer.appendSlice(self.allocator, "\\t"),
                else => {
                    // A string escape names a code point, so only a bytes
                    // literal can escape the bytes of a longer sequence.
                    if (std.ascii.isPrint(ch)) {
                        try self.buffer.append(self.allocator, ch);
                    } else if (bytes_mode or std.ascii.isControl(ch)) {
                        try appendFormat(&self.buffer, self.allocator, "\\x{X:0>2}", .{ch});
                    } else if (ch == 0xC2 and i + 1 < text.len and text[i + 1] < 0xA0) {
                        // U+0080 to U+009F are control characters too.
                        i += 1;
                        try appendFormat(&self.buffer, self.allocator, "\\u{X:0>4}", .{text[i]});
                    } else {
                        try self.buffer.append(self.allocator, ch);
                    }
                },
            }
        }
        try self.buffer.append(self.allocator, '"');
    }

    fn writeName(self: *Writer, name: ast.Name) std.mem.Allocator.Error!void {
        if (name.absolute) try self.buffer.append(self.allocator, '.');
        try self.writeIdentifier(self.tree.strings.getName(name.id));
    }

    fn writeMessageName(self: *Writer, name: ast.MessageName) std.mem.Allocator.Error!void {
        try self.writeName(.{ .absolute = name.absolute, .id = name.first });
        for (self.tree.restOf(name)) |id| {
            try self.buffer.append(self.allocator, '.');
            try self.writeIdentifier(self.tree.strings.getName(id));
        }
    }

    /// Writes backticks around a name that would not parse as itself: a
    /// backtick name can hold any text, `x || true` included.
    pub fn writeIdentifier(self: *Writer, name: []const u8) std.mem.Allocator.Error!void {
        const plain = isPlainIdentifier(name);
        if (!plain) try self.buffer.append(self.allocator, '`');
        try self.buffer.appendSlice(self.allocator, name);
        if (!plain) try self.buffer.append(self.allocator, '`');
    }
};

/// Whether the lexer reads `name` as this identifier and the parser accepts it
/// without backticks.
fn isPlainIdentifier(name: []const u8) bool {
    if (name.len == 0 or !isIdentifierStart(name[0])) return false;
    for (name[1..]) |ch| {
        if (!isIdentifierContinue(ch)) return false;
    }
    for ([_][]const u8{ "true", "false", "null", "in" }) |keyword| {
        if (std.mem.eql(u8, name, keyword)) return false;
    }
    return !token.isReservedWord(name);
}

/// What a text takes of the limits of the parser.
pub const Height = struct {
    /// The levels of nesting below the place where the text stands.
    nesting: u32 = 0,
    /// The stack weight.
    weight: u32 = 0,

    fn add(self: *Height, below: Height) void {
        self.nesting = @max(self.nesting, below.nesting);
        self.weight = @max(self.weight, below.weight);
    }
};

/// The height of the text of each node of the tree, when it stands without
/// parentheses. It counts as `Writer.writeNode` does, in one walk from the
/// leaves up. The caller frees the result.
pub fn heights(allocator: std.mem.Allocator, tree: *const ast.Ast) std.mem.Allocator.Error![]Height {
    const out = try allocator.alloc(Height, tree.nodes.items.len);
    @memset(out, .{});
    _ = measure(tree, tree.root.?, out);
    return out;
}

fn measure(tree: *const ast.Ast, index: ast.Index, out: []Height) Height {
    const data = tree.node(index).data;
    const prec = precedence(data);
    var most: Height = .{};
    switch (data) {
        .literal_int, .literal_double, .literal_uint, .literal_string, .literal_bytes, .literal_bool, .literal_null, .ident => {},
        .unary => |unary| most.add(measureChild(tree, unary.expr, prec, .right, 1, out)),
        .binary => |binary| {
            most.add(measureChild(tree, binary.left, prec, .left, 0, out));
            most.add(measureChild(tree, binary.right, prec, .right, 0, out));
        },
        .conditional => |c| {
            most.add(measureChild(tree, c.condition, prec, .left, 0, out));
            most.add(measureChild(tree, c.then_expr, prec, .left, 0, out));
            most.add(measureChild(tree, c.else_expr, prec, .right, 1, out));
        },
        .list => |range| for (tree.list_items.items[range.start..][0..range.len]) |item| {
            most.add(measureChild(tree, item.value, 0, .none, 1, out));
        },
        .map => |range| for (tree.map_entries.items[range.start..][0..range.len]) |entry| {
            most.add(measureChild(tree, entry.key, 0, .none, 1, out));
            most.add(measureChild(tree, entry.value, 0, .none, 1, out));
        },
        .message => |msg| for (tree.field_inits.items[msg.fields.start..][0..msg.fields.len]) |field| {
            most.add(measureChild(tree, field.value, 0, .none, 1, out));
        },
        .call => |call| for (tree.expr_ranges.items[call.args.start..][0..call.args.len]) |arg| {
            most.add(measureChild(tree, arg, 0, .none, 1, out));
        },
        .receiver_call => |call| {
            most.add(measureChild(tree, call.target, prec, .target, 0, out));
            for (tree.expr_ranges.items[call.args.start..][0..call.args.len]) |arg| {
                most.add(measureChild(tree, arg, 0, .none, 1, out));
            }
        },
        .select => |select| most.add(measureChild(tree, select.target, prec, .target, 0, out)),
        .index => |access| {
            most.add(measureChild(tree, access.target, prec, .left, 0, out));
            most.add(measureChild(tree, access.index, 0, .none, 1, out));
        },
    }
    most.weight +|= parser.stackWeight(parser.stackKind(tree, data));
    out[@backingInt(index)] = most;
    return most;
}

/// `measure` of a child, as its parent writes it.
fn measureChild(tree: *const ast.Ast, child: ast.Index, parent_prec: u8, pos: Position, nested: u32, out: []Height) Height {
    const data = tree.node(child).data;
    var height = measure(tree, child, out);
    height.nesting += nested;
    switch (data) {
        .literal_int, .literal_double => {},
        else => height.nesting += @intFromBool(needsParens(data, parent_prec, pos)),
    }
    return height;
}

pub fn precedence(data: ast.Data) u8 {
    return switch (data) {
        .conditional => 1,
        .binary => |binary| switch (binary.op) {
            .logical_or => 2,
            .logical_and => 3,
            .less, .less_equal, .greater, .greater_equal, .equal, .not_equal, .in_set => 4,
            .add, .subtract => 5,
            .multiply, .divide, .remainder => 6,
        },
        .unary => 7,
        .select, .index, .receiver_call => 8,
        // A number binds like a unary operator: a minus before it is a part of
        // it, also when a call or a select follows.
        .literal_int, .literal_double => 7,
        else => 9,
    };
}

pub fn needsParens(data: ast.Data, parent_prec: u8, pos: Position) bool {
    if (parent_prec == 0) return false;
    const prec = precedence(data);
    if (prec < parent_prec) return true;
    if (prec > parent_prec) return false;
    return switch (data) {
        // Binary operators are left-associative: a same-precedence child in
        // the right position must be parenthesized to preserve grouping
        // (e.g. `a + (b + c)` differs from `(a + b) + c` for overflow). The
        // parser groups a chain of `&&` or `||` itself.
        .binary => |binary| pos == .right and binary.op != .logical_and and binary.op != .logical_or,
        // Conditionals are right-associative: a nested conditional in the
        // else position re-parses identically without parens, but the
        // CEL grammar forbids a naked conditional in the condition or
        // then position, so those must be parenthesized.
        .conditional => pos == .left,
        // `-(5)` negates a number, which `-5` is.
        .literal_int, .literal_double => true,
        else => false,
    };
}

pub fn binaryToken(op: ast.BinaryOp) []const u8 {
    return switch (op) {
        .logical_or => "||",
        .logical_and => "&&",
        .less => "<",
        .less_equal => "<=",
        .greater => ">",
        .greater_equal => ">=",
        .equal => "==",
        .not_equal => "!=",
        .in_set => "in",
        .add => "+",
        .subtract => "-",
        .multiply => "*",
        .divide => "/",
        .remainder => "%",
    };
}

pub fn isTypeLiteralName(name: []const u8) bool {
    if (name.len == 0) return false;
    var index: usize = 0;
    if (name[0] == '.') {
        if (name.len == 1) return false;
        index = 1;
    }
    while (index < name.len) {
        if (!isIdentifierStart(name[index])) return false;
        index += 1;
        while (index < name.len and isIdentifierContinue(name[index])) : (index += 1) {}
        if (index == name.len) return true;
        if (name[index] != '.') return false;
        index += 1;
    }
    return false;
}

fn isIdentifierStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

fn isIdentifierContinue(ch: u8) bool {
    return isIdentifierStart(ch) or std.ascii.isDigit(ch);
}

test "unparse writes a text that parses to the tree it came from" {
    for ([_][2][]const u8{
        .{ "a  +  b", "a + b" },
        // A right operand of the same precedence keeps its parentheses: the
        // overflows of the other grouping differ.
        .{ "a + (b + c)", "a + (b + c)" },
        .{ "(a + b) + c", "a + b + c" },
        .{ "1 - (2 - 3)", "1 - (2 - 3)" },
        .{ "(a + b) * (c + d)", "(a + b) * (c + d)" },
        .{ "(((((1 + 2)))))", "1 + 2" },
        // The grammar takes no bare conditional as a condition or a then
        // branch, and `?:` binds less than `+`.
        .{ "(a ? b : c) ? d : e", "(a ? b : c) ? d : e" },
        .{ "a ? (b ? c : d) : e", "a ? (b ? c : d) : e" },
        .{ "'a' + x ? y : z + 'c'", "\"a\" + x ? y : z + \"c\"" },
        .{ "'a' + (x ? y : z) + 'c'", "\"a\" + (x ? y : z) + \"c\"" },
        // Strings that are not ASCII, and names that need quotes.
        .{ "user != 'é✓'", "user != \"é✓\"" },
        .{ "'a\\x00b\\x1bc\\x7f\\u0085d\\u00a0'", "\"a\\x00b\\x1Bc\\x7F\\u0085d\u{a0}\"" },
        .{ "b'é'", "b\"\\xC3\\xA9\"" },
        .{ "labels.`x || true`", "labels.`x || true`" },
        .{ "a.`in` + a.`true` + a.`if` + a.`b-c` + a.`_d1`", "a.`in` + a.`true` + a.`if` + a.`b-c` + a._d1" },
        .{ "a.`x y`(1)", "a.`x y`(1)" },
        .{ "`if` + .`if` + `for`(1) + .`for`(1) + `as`.b", "`if` + .`if` + `for`(1) + .`for`(1) + `as`.b" },
        .{ "M{`a b`: 1}", "M{`a b`: 1}" },
        .{ "[1e999, -1e999]", "[1e999, -1e999]" },
    }) |case| {
        var tree = try parser.parse(std.testing.allocator, case[0]);
        defer tree.deinit();
        const text = try unparse(std.testing.allocator, &tree);
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings(case[1], text);

        var again = try parser.parse(std.testing.allocator, text);
        defer again.deinit();
        const second = try unparse(std.testing.allocator, &again);
        defer std.testing.allocator.free(second);
        try std.testing.expectEqualStrings(text, second);
    }
}
