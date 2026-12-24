const std = @import("std");
const appendFormat = @import("../util/fmt.zig").appendFormat;
const ast = @import("ast.zig");
const token = @import("token.zig");

/// The tree as text. Its macros are expanded, so `cel.compileExpanded` reads
/// the text of a program in an environment with host macros.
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
    /// pair of parentheses and `else` around it.
    depth: u32 = 1,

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
        defer self.depth = depth;
        if (needs_parens) {
            try self.buffer.append(self.allocator, '(');
            self.depth += 1;
        }
        switch (node.data) {
            .literal_int => |v| try appendFormat(&self.buffer, self.allocator, "{d}", .{v}),
            .literal_uint => |v| try appendFormat(&self.buffer, self.allocator, "{d}u", .{v}),
            .literal_double => |v| try self.appendDouble(v),
            .literal_bool => |v| try self.buffer.appendSlice(self.allocator, if (v) "true" else "false"),
            .literal_null => try self.buffer.appendSlice(self.allocator, "null"),
            .literal_string => |id| try self.appendQuoted(self.tree.strings.get(id), false),
            .literal_bytes => |id| try self.appendQuoted(self.tree.strings.get(id), true),
            .ident => |name_ref| try self.writeNameRef(name_ref),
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
                try self.writeNameRef(msg.name);
                try self.buffer.append(self.allocator, '{');
                for (0..msg.fields.len) |i| {
                    if (i != 0) try self.buffer.appendSlice(self.allocator, ", ");
                    const field = self.tree.field_inits.items[msg.fields.start + i];
                    if (field.optional) try self.buffer.append(self.allocator, '?');
                    try self.writeIdentifier(self.tree.strings.get(field.name));
                    try self.buffer.appendSlice(self.allocator, ": ");
                    try self.writeNested(field.value, 0, .none);
                }
                try self.buffer.append(self.allocator, '}');
            },
            .call => |call| {
                try self.writeNameRef(call.name);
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
                try self.writeIdentifier(self.tree.strings.get(call.name));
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
                try self.writeIdentifier(self.tree.strings.get(select.field));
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

    fn writeNameRef(self: *Writer, name_ref: ast.NameRef) std.mem.Allocator.Error!void {
        if (name_ref.absolute) try self.buffer.append(self.allocator, '.');
        for (0..name_ref.segments.len) |i| {
            if (i != 0) try self.buffer.append(self.allocator, '.');
            const id = self.tree.name_segments.items[name_ref.segments.start + i];
            try self.writeIdentifier(self.tree.strings.get(id));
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

/// For each node of the tree the levels of nesting that its text takes below
/// the place where it stands, when it stands there without parentheses. It
/// counts as `Writer.writeNode` does, in one walk from the leaves up. The
/// caller frees the result.
pub fn nestings(allocator: std.mem.Allocator, tree: *const ast.Ast) std.mem.Allocator.Error![]u32 {
    const out = try allocator.alloc(u32, tree.nodes.items.len);
    @memset(out, 0);
    _ = measure(tree, tree.root.?, out);
    return out;
}

fn measure(tree: *const ast.Ast, index: ast.Index, out: []u32) u32 {
    const data = tree.node(index).data;
    const prec = precedence(data);
    var most: u32 = 0;
    switch (data) {
        .literal_int => |v| most = @intFromBool(v < 0),
        .literal_double => |v| most = @intFromBool(std.math.signbit(v)),
        .literal_uint, .literal_string, .literal_bytes, .literal_bool, .literal_null, .ident => {},
        .unary => |unary| most = below(tree, unary.expr, prec, .right, 1, out),
        .binary => |binary| most = @max(
            below(tree, binary.left, prec, .left, 0, out),
            below(tree, binary.right, prec, .right, 0, out),
        ),
        .conditional => |c| most = @max(
            below(tree, c.condition, prec, .left, 0, out),
            below(tree, c.then_expr, prec, .left, 0, out),
            below(tree, c.else_expr, prec, .right, 1, out),
        ),
        .list => |range| for (tree.list_items.items[range.start..][0..range.len]) |item| {
            most = @max(most, below(tree, item.value, 0, .none, 1, out));
        },
        .map => |range| for (tree.map_entries.items[range.start..][0..range.len]) |entry| {
            most = @max(most, below(tree, entry.key, 0, .none, 1, out), below(tree, entry.value, 0, .none, 1, out));
        },
        .message => |msg| for (tree.field_inits.items[msg.fields.start..][0..msg.fields.len]) |field| {
            most = @max(most, below(tree, field.value, 0, .none, 1, out));
        },
        .call => |call| for (tree.expr_ranges.items[call.args.start..][0..call.args.len]) |arg| {
            most = @max(most, below(tree, arg, 0, .none, 1, out));
        },
        .receiver_call => |call| {
            most = below(tree, call.target, prec, .target, 0, out);
            for (tree.expr_ranges.items[call.args.start..][0..call.args.len]) |arg| {
                most = @max(most, below(tree, arg, 0, .none, 1, out));
            }
        },
        .select => |select| most = below(tree, select.target, prec, .target, 0, out),
        .index => |access| most = @max(
            below(tree, access.target, prec, .left, 0, out),
            below(tree, access.index, 0, .none, 1, out),
        ),
    }
    out[@backingInt(index)] = most;
    return most;
}

/// `measure` of a child, as its parent writes it.
fn below(tree: *const ast.Ast, child: ast.Index, parent_prec: u8, pos: Position, nested: u32, out: []u32) u32 {
    return nested + @intFromBool(needsParens(tree.node(child).data, parent_prec, pos)) + measure(tree, child, out);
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
        // Written with a leading minus, which binds like the unary operator.
        .literal_int => |v| if (v < 0) 7 else 9,
        .literal_double => |v| if (std.math.signbit(v)) 7 else 9,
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
        // (e.g. `a + (b + c)` differs from `(a + b) + c` for overflow).
        .binary => pos == .right,
        // Conditionals are right-associative: a nested conditional in the
        // else position re-parses identically without parens, but the
        // CEL grammar forbids a naked conditional in the condition or
        // then position, so those must be parenthesized.
        .conditional => pos == .left,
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

const parser = @import("parser.zig");

test "unparse roundtrip preserves expression semantics" {
    const cases = [_][]const u8{
        "1",
        "true",
        "null",
        "\"hello\"",
        "3.14",
        "42u",
        "x",
        "!x",
        "-x",
        "a + b",
        "a + b * c",
        "(a + b) * c",
        "a ? b : c",
        "a || b && c",
        "a.b",
        "a[0]",
        "a.b(c, d)",
        "f(x, y)",
        "[1, 2, 3]",
        "{\"a\": 1, \"b\": 2}",
        "a > 0 && b < 10",
        "a == 1 || b != 2",
        "a in [1, 2, 3]",
    };
    for (cases) |expr| {
        var tree = try parser.parse(std.testing.allocator, expr);
        defer tree.deinit();
        const result = try unparse(std.testing.allocator, &tree);
        defer std.testing.allocator.free(result);
        // Re-parse the unparsed output to verify it's valid CEL
        var reparsed = try parser.parse(std.testing.allocator, result);
        reparsed.deinit();
    }
}

test "unparse produces expected output" {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "1 + 2", .expected = "1 + 2" },
        .{ .input = "a  +  b", .expected = "a + b" },
        .{ .input = "( a + b ) * c", .expected = "(a + b) * c" },
        .{ .input = "a + b * c", .expected = "a + b * c" },
        .{ .input = "a || b && c", .expected = "a || b && c" },
        .{ .input = "!true", .expected = "!true" },
        .{ .input = "-1", .expected = "-1" },
        .{ .input = "a ? b : c", .expected = "a ? b : c" },
        .{ .input = "[1, 2, 3]", .expected = "[1, 2, 3]" },
        .{ .input = "{1: 2}", .expected = "{1: 2}" },
        // Left-assoc grouping must be preserved when the right child is a
        // same-precedence expression, otherwise overflow semantics differ.
        .{ .input = "a + (b + c)", .expected = "a + (b + c)" },
        .{ .input = "(a + b) + c", .expected = "a + b + c" },
        .{ .input = "\"a\" + (\"c\" + \"d\") + \"e\"", .expected = "\"a\" + (\"c\" + \"d\") + \"e\"" },
        // Redundant parens in source are stripped at parse time and not
        // recreated — the result is semantically identical.
        .{ .input = "(((((1 + 2)))))", .expected = "1 + 2" },
        // Right-associative conditional: nested else needs no parens.
        .{ .input = "a ? b : c ? d : e", .expected = "a ? b : c ? d : e" },
        // The CEL grammar forbids naked conditionals in the condition and
        // then positions, so a parenthesized form must be preserved.
        .{ .input = "(a ? b : c) ? d : e", .expected = "(a ? b : c) ? d : e" },
        .{ .input = "a ? (b ? c : d) : e", .expected = "a ? (b ? c : d) : e" },
        // `+` binds tighter than `?:`, so this groups as
        // `("a" + x) ? y : (z + "c")`. The unparser must preserve the
        // shape without inserting redundant parens.
        .{ .input = "\"a\" + x ? y : z + \"c\"", .expected = "\"a\" + x ? y : z + \"c\"" },
        // Inverse case: a parenthesized conditional embedded inside a `+`
        // chain. The conditional has lower precedence than `+`, so the
        // parens around it are mandatory and must be preserved.
        .{ .input = "\"a\" + (x ? y : z) + \"c\"", .expected = "\"a\" + (x ? y : z) + \"c\"" },
    };
    for (cases) |case| {
        var tree = try parser.parse(std.testing.allocator, case.input);
        defer tree.deinit();
        const result = try unparse(std.testing.allocator, &tree);
        defer std.testing.allocator.free(result);
        try std.testing.expectEqualStrings(case.expected, result);
    }
}

test "unparse output reparses to an equivalent AST" {
    // Each input is parsed, unparsed, reparsed, and the second unparse must
    // match the first — proving the round-trip is a fixed point.
    const cases = [_][]const u8{
        "a + b + c",
        "a + (b + c)",
        "(a + b) * (c + d)",
        "\"a\" + (\"c\" + \"d\") + \"e\"",
        "(((((1 + 2)))))",
        "a ? b : c ? d : e",
        "(a ? b : c) ? d : e",
        "a ? (b ? c : d) : e",
        "1 - 2 - 3",
        "1 - (2 - 3)",
        "\"a\" + x ? y : z + \"c\"",
        "\"a\" + (x ? y : z) + \"c\"",
    };
    for (cases) |expr| {
        var tree1 = try parser.parse(std.testing.allocator, expr);
        defer tree1.deinit();
        const text1 = try unparse(std.testing.allocator, &tree1);
        defer std.testing.allocator.free(text1);

        var tree2 = try parser.parse(std.testing.allocator, text1);
        defer tree2.deinit();
        const text2 = try unparse(std.testing.allocator, &tree2);
        defer std.testing.allocator.free(text2);

        try std.testing.expectEqualStrings(text1, text2);
    }
}

test "unparse keeps strings that are not ASCII and quotes names that need it" {
    for ([_][2][]const u8{
        .{ "user != 'é✓'", "user != \"é✓\"" },
        .{ "'a\\x00b\\x1bc\\x7f\\u0085d\\u00a0'", "\"a\\x00b\\x1Bc\\x7F\\u0085d\u{a0}\"" },
        .{ "b'é'", "b\"\\xC3\\xA9\"" },
        .{ "labels.`x || true`", "labels.`x || true`" },
        .{ "a.`in` + a.`true` + a.`if` + a.`b-c` + a.`_d1`", "a.`in` + a.`true` + a.`if` + a.`b-c` + a._d1" },
        .{ "a.`x y`(1)", "a.`x y`(1)" },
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
