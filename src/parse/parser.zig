const std = @import("std");
const ast = @import("ast.zig");
const lexer = @import("lexer.zig");
const macro_mod = @import("macro.zig");
const span = @import("span.zig");
const token = @import("token.zig");
const strings = @import("string_table.zig");
const InlineList = @import("../util/inline_list.zig").InlineList;
const repeated = @import("test_source.zig").repeated;
const unparse = @import("unparse.zig").unparse;

pub const Error = std.mem.Allocator.Error ||
    std.fmt.ParseIntError ||
    std.fmt.ParseFloatError ||
    lexer.Error ||
    error{
        UnexpectedToken,
        UnexpectedEof,
        ExpectedExpression,
        ExpectedIdentifier,
        ReservedIdentifier,
        ExpressionNestingExceeded,
        ExpressionTooLarge,
        /// A template of a host macro names an argument or a receiver that
        /// the call does not have, or holds what no text has: a double that
        /// is not finite, a string that is not UTF-8, or a name that holds a
        /// backtick.
        InvalidMacro,
    };

/// What one expression may cost to parse and to use.
pub const Limits = struct {
    source_bytes: usize = std.math.maxInt(usize),
    nodes: u32 = std.math.maxInt(u32),
    nesting_depth: u32 = max_nesting_depth,
    /// The largest stack weight, see `stackWeight`.
    stack_bytes: u32 = max_stack_weight,
    /// The nodes that all host macros of one expression may make.
    macro_nodes: u32 = 100_000,
};

pub const Options = struct {
    limits: Limits = .{},
    /// Whether `.?`, `[?`, `{?` and `?` before a list item, map entry or
    /// message field are syntax.
    optional_types: bool = true,
    /// The first that takes a call expands it.
    macros: []const macro_mod.Macro = &.{},
};

pub fn parse(allocator: std.mem.Allocator, source: []const u8) Error!ast.Ast {
    return parseWithOptions(allocator, source, .{});
}

pub fn parseWithOptions(allocator: std.mem.Allocator, source: []const u8, options: Options) Error!ast.Ast {
    if (source.len > options.limits.source_bytes) return Error.ExpressionTooLarge;
    var p = try Parser.init(allocator, source, options);
    defer p.deinit();

    // A node of the source takes at least one token of its own, so only a
    // macro makes this grow. A short expression needs no allocation.
    try p.weights.ensureTotalCapacity(p.tokens.items.len);

    const root = try p.parseExpr();
    _ = try p.expectTag(.eof);
    p.ast.root = root;

    return p.releaseAst();
}

pub const max_nesting_depth: u32 = 250;

/// The kinds of node that `stackWeight` tells apart.
pub const StackKind = enum {
    leaf,
    unary,
    arithmetic,
    comparison,
    logical,
    conditional,
    list,
    map,
    message,
    call,
    receiver_call,
    select,
    index,
    // Macros.
    has,
    bind,
    block,
    all,
    exists,
    exists_one,
    filter,
    map_macro,
    map_filter,
    sort_by,
    opt_map,
    opt_flat_map,
    transform_list,
    transform_list_filter,
    transform_map,
    transform_map_filter,
    transform_map_entry,
    transform_map_entry_filter,
};

/// The largest stack weight of an expression. The weight is the Debug stack,
/// in bytes, that checking, optimizing, evaluating, estimating, validating,
/// unparsing, freeing and the copy of a macro's argument recurse through. A
/// value of up to 256 levels recurses below the deepest node, so a thread of a
/// Debug build needs `Limits.stack_bytes` and 1 MiB: 7 MiB with the default. In
/// ReleaseSafe 6 MiB are enough with it. A host whose threads are smaller
/// lowers `stack_bytes`.
pub const max_stack_weight: u32 = 6 * 1024 * 1024;

/// The Debug stack, in bytes, that one node of `kind` adds to the recursion
/// over an expression. `zig build stack-probe` (test/stack_probe.zig) measures
/// each kind and fails when a number here is too low. Run it again when a
/// function that recurses over the tree changes.
pub fn stackWeight(kind: StackKind) u32 {
    return switch (kind) {
        // A leaf does not recurse.
        .leaf => 0,
        .unary => 5120,
        .arithmetic => 9216,
        .comparison => 9216,
        .logical => 11008,
        .conditional => 5632,
        .list => 6400,
        .map => 8704,
        .message => 8704,
        .call => 7936,
        .receiver_call => 7936,
        .select => 7424,
        .index => 7424,
        .has => 6400,
        .bind => 9472,
        .block => 9984,
        .all => 24320,
        .exists => 24320,
        .exists_one => 24320,
        .filter => 24320,
        .map_macro => 24832,
        .map_filter => 25088,
        .sort_by => 24832,
        .opt_map => 20992,
        .opt_flat_map => 20992,
        .transform_list => 25856,
        .transform_list_filter => 25856,
        .transform_map => 27904,
        .transform_map_filter => 27904,
        .transform_map_entry => 27392,
        .transform_map_entry_filter => 27392,
    };
}

/// What each weight is a multiple of.
const weight_unit: u32 = blk: {
    var unit = stackWeight(.logical);
    for (std.enums.values(StackKind)) |kind| unit = std.math.gcd(unit, stackWeight(kind));
    break :blk unit;
};

/// The kind of a node with `data`. A call with the name and argument count of a
/// macro counts as the macro, also when the environment holds a function of that
/// name instead.
pub fn stackKind(tree: *const ast.Ast, data: ast.Data) StackKind {
    return switch (data) {
        .ident, .literal_int, .literal_uint, .literal_double, .literal_string, .literal_bytes, .literal_bool, .literal_null => .leaf,
        .unary => .unary,
        .binary => |binary| switch (binary.op) {
            .logical_or, .logical_and => .logical,
            .less, .less_equal, .greater, .greater_equal, .equal, .not_equal, .in_set => .comparison,
            .add, .subtract, .multiply, .divide, .remainder => .arithmetic,
        },
        .conditional => .conditional,
        .list => .list,
        .map => .map,
        .message => .message,
        .select => .select,
        .index => .index,
        .call => |call| if (call.args.len == 1 and std.mem.eql(u8, tree.strings.getName(tree.name_segments.items[call.name.segments.start]), "has"))
            .has
        else
            .call,
        .receiver_call => |call| receiverKind(tree, call),
    };
}

fn receiverKind(tree: *const ast.Ast, call: ast.ReceiverCall) StackKind {
    const name = tree.strings.getName(call.name);
    const args = call.args.len;
    const Macro = struct { name: []const u8, args: u32, kind: StackKind };
    const macros = [_]Macro{
        .{ .name = "all", .args = 2, .kind = .all },
        .{ .name = "all", .args = 3, .kind = .all },
        .{ .name = "exists", .args = 2, .kind = .exists },
        .{ .name = "exists", .args = 3, .kind = .exists },
        .{ .name = "exists_one", .args = 2, .kind = .exists_one },
        .{ .name = "exists_one", .args = 3, .kind = .exists_one },
        .{ .name = "existsOne", .args = 2, .kind = .exists_one },
        .{ .name = "existsOne", .args = 3, .kind = .exists_one },
        .{ .name = "filter", .args = 2, .kind = .filter },
        .{ .name = "map", .args = 2, .kind = .map_macro },
        .{ .name = "map", .args = 3, .kind = .map_filter },
        .{ .name = "sortBy", .args = 2, .kind = .sort_by },
        .{ .name = "optMap", .args = 2, .kind = .opt_map },
        .{ .name = "optFlatMap", .args = 2, .kind = .opt_flat_map },
        .{ .name = "transformList", .args = 3, .kind = .transform_list },
        .{ .name = "transformList", .args = 4, .kind = .transform_list_filter },
        .{ .name = "transformMap", .args = 3, .kind = .transform_map },
        .{ .name = "transformMap", .args = 4, .kind = .transform_map_filter },
        .{ .name = "transformMapEntry", .args = 3, .kind = .transform_map_entry },
        .{ .name = "transformMapEntry", .args = 4, .kind = .transform_map_entry_filter },
    };
    for (macros) |macro| {
        if (macro.args == args and std.mem.eql(u8, macro.name, name)) return macro.kind;
    }
    // `cel.bind`, `cel.block`, `cel.index` and `cel.iterVar` are written
    // as receiver calls.
    if (isCelNamespace(tree, call.target)) {
        if (args == 3 and std.mem.eql(u8, name, "bind")) return .bind;
        if (args == 2 and std.mem.eql(u8, name, "block")) return .block;
    }
    return .receiver_call;
}

fn isCelNamespace(tree: *const ast.Ast, index: ast.Index) bool {
    const data = tree.node(index).data;
    return data == .ident and data.ident.segments.len == 1 and
        std.mem.eql(u8, tree.strings.getName(tree.name_segments.items[data.ident.segments.start]), "cel");
}

/// One expansion of a host macro.
const Expansion = struct {
    target: ?ast.Index,
    args: []const ast.Index,
    /// Which of the arguments, and then the receiver, the tree holds already.
    used: []bool,
    where: span.Span,
};

const Parser = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    options: Options,
    tokens: std.ArrayListUnmanaged(token.Token),
    index: usize = 0,
    depth: u32 = 0,
    ast: ast.Ast,
    /// The stack weight of each node: the weight of its kind plus the largest
    /// weight of a child.
    weights: InlineList(u32, 128),
    macro_nodes: u32 = 0,
    /// The name of each `fresh` number that an expansion used.
    fresh_names: std.AutoHashMapUnmanaged(u32, strings.StringTable.NameId) = .empty,

    fn init(allocator: std.mem.Allocator, source: []const u8, options: Options) !Parser {
        var result = Parser{
            .allocator = allocator,
            .source = source,
            .options = options,
            .tokens = .empty,
            .ast = ast.Ast.init(allocator),
            .weights = .init(allocator),
        };
        errdefer result.ast.deinit();

        result.tokens = try lexer.tokenize(allocator, source, &result.ast.strings);
        return result;
    }

    fn deinit(self: *Parser) void {
        self.tokens.deinit(self.allocator);
        self.weights.deinit();
        self.fresh_names.deinit(self.allocator);
        self.ast.deinit();
    }

    /// Adds a node, or rejects an expression too tall for the stack of the
    /// functions that recurse over it.
    fn addNode(self: *Parser, node: ast.Node) Error!ast.Index {
        const weight = stackWeight(stackKind(&self.ast, node.data)) +| self.childWeight(node.data);
        if (weight > self.options.limits.stack_bytes) return Error.ExpressionNestingExceeded;
        if (self.ast.nodes.items.len >= self.options.limits.nodes) return Error.ExpressionTooLarge;
        try self.weights.append(weight);
        return self.ast.addNode(node);
    }

    fn childWeight(self: *const Parser, data: ast.Data) u32 {
        var max: u32 = 0;
        switch (data) {
            .ident, .literal_int, .literal_uint, .literal_double, .literal_string, .literal_bytes, .literal_bool, .literal_null => {},
            .unary => |unary| max = self.weightOf(unary.expr),
            .binary => |binary| max = @max(self.weightOf(binary.left), self.weightOf(binary.right)),
            .conditional => |c| max = @max(self.weightOf(c.condition), self.weightOf(c.then_expr), self.weightOf(c.else_expr)),
            .list => |range| for (self.ast.list_items.items[range.start..][0..range.len]) |item| {
                max = @max(max, self.weightOf(item.value));
            },
            .map => |range| for (self.ast.map_entries.items[range.start..][0..range.len]) |entry| {
                max = @max(max, self.weightOf(entry.key), self.weightOf(entry.value));
            },
            .message => |msg| for (self.ast.field_inits.items[msg.fields.start..][0..msg.fields.len]) |field| {
                max = @max(max, self.weightOf(field.value));
            },
            .call => |call| max = self.maxWeight(call.args),
            .receiver_call => |call| max = @max(self.weightOf(call.target), self.maxWeight(call.args)),
            .select => |select| max = self.weightOf(select.target),
            .index => |access| max = @max(self.weightOf(access.target), self.weightOf(access.index)),
        }
        return max;
    }

    fn weightOf(self: *const Parser, index: ast.Index) u32 {
        return self.weights.items()[@backingInt(index)];
    }

    fn maxWeight(self: *const Parser, range: ast.Range) u32 {
        return self.maxWeightOf(self.ast.expr_ranges.items[range.start..][0..range.len]);
    }

    fn maxWeightOf(self: *const Parser, nodes: []const ast.Index) u32 {
        var max: u32 = 0;
        for (nodes) |index| max = @max(max, self.weightOf(index));
        return max;
    }

    fn releaseAst(self: *Parser) ast.Ast {
        const out = self.ast;
        self.ast = ast.Ast.init(self.allocator);
        return out;
    }

    fn current(self: *const Parser) token.Token {
        return self.tokens.items[self.index];
    }

    fn previous(self: *const Parser) token.Token {
        return self.tokens.items[self.index - 1];
    }

    fn advance(self: *Parser) token.Token {
        const tok = self.current();
        if (tok.tag != .eof) {
            self.index += 1;
        }
        return tok;
    }

    fn matchTag(self: *Parser, tag_: token.Tag) bool {
        if (self.current().tag != tag_) return false;
        _ = self.advance();
        return true;
    }

    fn expectTag(self: *Parser, tag_: token.Tag) Error!token.Token {
        const tok = self.current();
        if (tok.tag != tag_) {
            return if (tok.tag == .eof) Error.UnexpectedEof else Error.UnexpectedToken;
        }
        return self.advance();
    }

    /// Goes one level deeper, which the caller leaves with `depth -= 1`.
    fn descend(self: *Parser) Error!void {
        if (self.depth >= self.options.limits.nesting_depth) return Error.ExpressionNestingExceeded;
        self.depth += 1;
    }

    /// Takes the `?` of an optional selection, element or field.
    fn matchOptionalMarker(self: *Parser) Error!bool {
        if (!self.matchTag(.question)) return false;
        if (!self.options.optional_types) return Error.UnexpectedToken;
        return true;
    }

    fn parseExpr(self: *Parser) Error!ast.Index {
        try self.descend();
        defer self.depth -= 1;
        return self.parseConditional();
    }

    fn parseConditional(self: *Parser) Error!ast.Index {
        var cond = try self.parseLogicalOr();
        if (!self.matchTag(.question)) {
            return cond;
        }

        const then_expr = try self.parseLogicalOr();
        _ = try self.expectTag(.colon);
        const else_expr = try self.parseExpr();

        const where = mergeSpans(self.ast.node(cond).where, self.ast.node(else_expr).where);
        cond = try self.addNode(.{
            .where = where,
            .data = .{ .conditional = .{
                .condition = cond,
                .then_expr = then_expr,
                .else_expr = else_expr,
            } },
        });
        return cond;
    }

    fn parseLogicalOr(self: *Parser) Error!ast.Index {
        return self.parseLogicalChain(parseLogicalAnd, .logical_or, .logical_or);
    }

    fn parseLogicalAnd(self: *Parser) Error!ast.Index {
        return self.parseLogicalChain(parseRelation, .logical_and, .logical_and);
    }

    fn parseLogicalChain(
        self: *Parser,
        comptime subexpr_fn: fn (*Parser) Error!ast.Index,
        tag_: token.Tag,
        op: ast.BinaryOp,
    ) Error!ast.Index {
        const first = try subexpr_fn(self);
        if (self.current().tag != tag_) return first;

        var operands = InlineList(ast.Index, 8).init(self.allocator);
        defer operands.deinit();
        try operands.append(first);
        while (self.matchTag(tag_)) try operands.append(try subexpr_fn(self));

        const all = operands.items();
        // The smallest weight of a tree over the operands. Each one has an
        // operator above it, and the halves of a chain, and their halves, take
        // the heaviest one to `high`.
        const heaviest: u64 = self.maxWeightOf(all);
        var low = heaviest + stackWeight(.logical);
        var high = heaviest + @as(u64, std.math.log2_int_ceil(usize, all.len)) * stackWeight(.logical);
        while (low < high) {
            const middle = low + (high - low) / weight_unit / 2 * weight_unit;
            var used: usize = 0;
            _ = try self.group(false, op, all, &used, middle);
            if (used == all.len) high = middle else low = middle + weight_unit;
        }
        var used: usize = 0;
        return (try self.group(true, op, all, &used, high)).?;
    }

    /// Joins as many of `operands` from `used` on as a tree of the weight `most`
    /// holds, in source order. Null when the first one is heavier. `&&` and `||`
    /// are associative and their errors are commutative, so each grouping gives
    /// the same result. The lightest one is never taller than the one of the
    /// source, so a text needs no parentheses to keep a grouping.
    fn group(
        self: *Parser,
        comptime make: bool,
        op: ast.BinaryOp,
        operands: []const ast.Index,
        used: *usize,
        most: u64,
    ) Error!?ast.Index {
        const link: u64 = stackWeight(.logical);
        if (self.weightOf(operands[used.*]) > most) return null;
        var node = operands[used.*];
        // The operators that still fit above `node`.
        var above = (most - self.weightOf(node)) / link;
        used.* += 1;
        while (above > 0 and used.* < operands.len) : (above -= 1) {
            const next = self.weightOf(operands[used.*]);
            if (next > most - link) break;
            above = @min(above, (most - next) / link);
            const right = (try self.group(make, op, operands, used, most - above * link)).?;
            if (make) node = try self.addBinary(op, node, right);
        }
        return node;
    }

    fn addBinary(self: *Parser, op: ast.BinaryOp, left: ast.Index, right: ast.Index) Error!ast.Index {
        return self.addNode(.{
            .where = mergeSpans(self.ast.node(left).where, self.ast.node(right).where),
            .data = .{ .binary = .{
                .op = op,
                .left = left,
                .right = right,
            } },
        });
    }

    fn parseRelation(self: *Parser) Error!ast.Index {
        return self.parseBinaryChain(parseAddition, &.{
            .{ .tag = .less, .op = .less },
            .{ .tag = .less_equal, .op = .less_equal },
            .{ .tag = .greater, .op = .greater },
            .{ .tag = .greater_equal, .op = .greater_equal },
            .{ .tag = .equal_equal, .op = .equal },
            .{ .tag = .bang_equal, .op = .not_equal },
            .{ .tag = .in_kw, .op = .in_set },
        });
    }

    fn parseAddition(self: *Parser) Error!ast.Index {
        return self.parseBinaryChain(parseMultiplication, &.{
            .{ .tag = .plus, .op = .add },
            .{ .tag = .minus, .op = .subtract },
        });
    }

    fn parseMultiplication(self: *Parser) Error!ast.Index {
        return self.parseBinaryChain(parseUnary, &.{
            .{ .tag = .star, .op = .multiply },
            .{ .tag = .slash, .op = .divide },
            .{ .tag = .percent, .op = .remainder },
        });
    }

    const BinarySpec = struct {
        tag: token.Tag,
        op: ast.BinaryOp,
    };

    fn parseBinaryChain(
        self: *Parser,
        comptime subexpr_fn: fn (*Parser) Error!ast.Index,
        comptime ops: []const BinarySpec,
    ) Error!ast.Index {
        var left = try subexpr_fn(self);
        while (true) {
            var matched: ?ast.BinaryOp = null;
            inline for (ops) |spec| {
                if (self.current().tag == spec.tag) {
                    _ = self.advance();
                    matched = spec.op;
                    break;
                }
            }
            const op = matched orelse break;

            left = try self.addBinary(op, left, try subexpr_fn(self));
        }
        return left;
    }

    fn parseUnary(self: *Parser) Error!ast.Index {
        if (self.matchTag(.bang)) {
            try self.descend();
            defer self.depth -= 1;
            const expr = try self.parseUnary();
            const op_tok = self.previous();
            return self.addNode(.{
                .where = mergeSpans(op_tok.where, self.ast.node(expr).where),
                .data = .{ .unary = .{
                    .op = .logical_not,
                    .expr = expr,
                } },
            });
        }
        if (self.current().tag == .minus and !self.beginsNegativeNumber()) return self.parseNegation();
        return self.parseMember();
    }

    /// A minus that is an operator. The one after it is an operator too, also
    /// before a number: `--5.f()` negates `5.f()` twice.
    fn parseNegation(self: *Parser) Error!ast.Index {
        const op_tok = try self.expectTag(.minus);
        try self.descend();
        defer self.depth -= 1;
        const expr = if (self.current().tag == .minus) try self.parseNegation() else try self.parseUnary();
        return self.addNode(.{
            .where = mergeSpans(op_tok.where, self.ast.node(expr).where),
            .data = .{ .unary = .{
                .op = .negate,
                .expr = expr,
            } },
        });
    }

    /// Whether a minus and a number follow, which are one literal.
    fn beginsNegativeNumber(self: *const Parser) bool {
        if (self.current().tag != .minus) return false;
        // The last token is `eof`, so a minus has one after it.
        return switch (self.tokens.items[self.index + 1].tag) {
            .int_lit, .float_lit => true,
            else => false,
        };
    }

    /// The number of `(5)` or `(-5)`, which open no level of nesting: a text can
    /// need these parentheses where the program had another expression.
    fn parseNumberInParens(self: *Parser) Error!?ast.Index {
        const rest = self.tokens.items[self.index..];
        if (self.beginsNegativeNumber()) return if (rest[2].tag == .r_paren) try self.parseNegativeNumber() else null;
        return switch (rest[0].tag) {
            .int_lit, .float_lit => if (rest[1].tag == .r_paren) try self.parsePrimary() else null,
            else => null,
        };
    }

    fn parseNegativeNumber(self: *Parser) Error!ast.Index {
        const minus = try self.expectTag(.minus);
        const tok = self.advance();
        return self.addNode(.{
            .where = mergeSpans(minus.where, tok.where),
            .data = switch (tok.data) {
                .int_value => |v| .{ .literal_int = -v },
                // More than the largest int: only the smallest one is that far
                // below zero.
                .uint_value => |v| .{ .literal_int = std.math.negateCast(v) catch return Error.IntegerOverflow },
                .float_value => |v| .{ .literal_double = ast.Double.of(-v).? },
                else => unreachable,
            },
        });
    }

    fn parseMember(self: *Parser) Error!ast.Index {
        var expr = if (self.beginsNegativeNumber()) try self.parseNegativeNumber() else try self.parsePrimary();

        while (true) {
            switch (self.current().tag) {
                .dot => {
                    _ = self.advance();
                    const optional = try self.matchOptionalMarker();
                    const field = try self.expectIdentifier(true);
                    if (self.matchTag(.l_paren)) {
                        if (optional) return Error.UnexpectedToken;
                        const args = try self.parseArgumentList();
                        const end_tok = self.previous();
                        const where = mergeSpans(self.ast.node(expr).where, end_tok.where);
                        expr = try self.expandMacro(field, expr, args, where) orelse try self.addNode(.{
                            .where = where,
                            .data = .{ .receiver_call = .{
                                .target = expr,
                                .name = field,
                                .args = args,
                            } },
                        });
                    } else {
                        const field_tok = self.previous();
                        expr = try self.addNode(.{
                            .where = mergeSpans(self.ast.node(expr).where, field_tok.where),
                            .data = .{ .select = .{
                                .target = expr,
                                .field = field,
                                .optional = optional,
                            } },
                        });
                    }
                },
                .l_bracket => {
                    _ = self.advance();
                    const optional = try self.matchOptionalMarker();
                    const index_expr = try self.parseExpr();
                    const end_tok = try self.expectTag(.r_bracket);
                    expr = try self.addNode(.{
                        .where = mergeSpans(self.ast.node(expr).where, end_tok.where),
                        .data = .{ .index = .{
                            .target = expr,
                            .index = index_expr,
                            .optional = optional,
                        } },
                    });
                },
                else => return expr,
            }
        }
    }

    fn parsePrimary(self: *Parser) Error!ast.Index {
        if (self.beginsMessageLiteral()) {
            return self.parseMessageLiteral();
        }

        const tok = self.current();
        switch (tok.tag) {
            .identifier, .dot => return self.parseNameOrCall(),
            .int_lit => {
                if (tok.data == .uint_value) {
                    return Error.IntegerOverflow;
                }
                _ = self.advance();
                return self.addNode(.{
                    .where = tok.where,
                    .data = .{ .literal_int = tok.data.int_value },
                });
            },
            .uint_lit => {
                _ = self.advance();
                return self.addNode(.{
                    .where = tok.where,
                    .data = .{ .literal_uint = tok.data.uint_value },
                });
            },
            .float_lit => {
                _ = self.advance();
                return self.addNode(.{
                    .where = tok.where,
                    .data = .{ .literal_double = ast.Double.of(tok.data.float_value).? },
                });
            },
            .string_lit => {
                _ = self.advance();
                return self.addNode(.{
                    .where = tok.where,
                    .data = .{ .literal_string = tok.data.text },
                });
            },
            .bytes_lit => {
                _ = self.advance();
                return self.addNode(.{
                    .where = tok.where,
                    .data = .{ .literal_bytes = tok.data.bytes },
                });
            },
            .bool_true => {
                _ = self.advance();
                return self.addNode(.{
                    .where = tok.where,
                    .data = .{ .literal_bool = true },
                });
            },
            .bool_false => {
                _ = self.advance();
                return self.addNode(.{
                    .where = tok.where,
                    .data = .{ .literal_bool = false },
                });
            },
            .null_lit => {
                _ = self.advance();
                return self.addNode(.{
                    .where = tok.where,
                    .data = .literal_null,
                });
            },
            .l_paren => {
                _ = self.advance();
                const expr = try self.parseNumberInParens() orelse try self.parseExpr();
                _ = try self.expectTag(.r_paren);
                return expr;
            },
            .l_bracket => return self.parseListLiteral(),
            .l_brace => return self.parseMapLiteral(),
            else => return Error.ExpectedExpression,
        }
    }

    fn parseNameOrCall(self: *Parser) Error!ast.Index {
        const start_tok = self.current();
        var absolute = false;
        if (self.matchTag(.dot)) {
            absolute = true;
        }

        const name_id = try self.expectIdentifier(false);
        const name_ref = try self.ast.appendName(absolute, &.{name_id});

        if (self.matchTag(.l_paren)) {
            const args = try self.parseArgumentList();
            const end_tok = self.previous();
            const where = mergeSpans(start_tok.where, end_tok.where);
            // A name with a leading dot names a function of the environment.
            if (!absolute) {
                if (try self.expandMacro(name_id, null, args, where)) |expanded| return expanded;
            }
            return self.addNode(.{
                .where = where,
                .data = .{ .call = .{
                    .name = name_ref,
                    .args = args,
                } },
            });
        }

        const end_span = self.previous().where;
        return self.addNode(.{
            .where = mergeSpans(start_tok.where, end_span),
            .data = .{ .ident = name_ref },
        });
    }

    fn parseArgumentList(self: *Parser) Error!ast.Range {
        var args: std.ArrayListUnmanaged(ast.Index) = .empty;
        defer args.deinit(self.allocator);

        if (!self.matchTag(.r_paren)) {
            while (true) {
                try args.append(self.allocator, try self.parseExpr());
                if (!self.matchTag(.comma)) break;
            }
            _ = try self.expectTag(.r_paren);
        }

        return self.ast.appendExprRange(args.items);
    }

    fn parseListLiteral(self: *Parser) Error!ast.Index {
        const start_tok = try self.expectTag(.l_bracket);
        var items: std.ArrayListUnmanaged(ast.ListItem) = .empty;
        defer items.deinit(self.allocator);

        if (!self.matchTag(.r_bracket)) {
            while (true) {
                const optional = try self.matchOptionalMarker();
                try items.append(self.allocator, .{
                    .optional = optional,
                    .value = try self.parseExpr(),
                });
                if (!self.matchTag(.comma)) break;
                if (self.current().tag == .r_bracket) break;
            }
            _ = try self.expectTag(.r_bracket);
        }

        const end_tok = self.previous();
        const range = try self.ast.appendListItems(items.items);
        return self.addNode(.{
            .where = mergeSpans(start_tok.where, end_tok.where),
            .data = .{ .list = range },
        });
    }

    fn parseMapLiteral(self: *Parser) Error!ast.Index {
        const start_tok = try self.expectTag(.l_brace);
        var entries: std.ArrayListUnmanaged(ast.MapEntry) = .empty;
        defer entries.deinit(self.allocator);

        if (!self.matchTag(.r_brace)) {
            while (true) {
                const optional = try self.matchOptionalMarker();
                const key = try self.parseExpr();
                _ = try self.expectTag(.colon);
                const value = try self.parseExpr();
                try entries.append(self.allocator, .{
                    .optional = optional,
                    .key = key,
                    .value = value,
                });
                if (!self.matchTag(.comma)) break;
                if (self.current().tag == .r_brace) break;
            }
            _ = try self.expectTag(.r_brace);
        }

        const end_tok = self.previous();
        const range = try self.ast.appendMapEntries(entries.items);
        return self.addNode(.{
            .where = mergeSpans(start_tok.where, end_tok.where),
            .data = .{ .map = range },
        });
    }

    fn parseMessageLiteral(self: *Parser) Error!ast.Index {
        const start_tok = self.current();
        var absolute = false;
        if (self.matchTag(.dot)) {
            absolute = true;
        }

        var segments: std.ArrayListUnmanaged(strings.StringTable.NameId) = .empty;
        defer segments.deinit(self.allocator);

        try segments.append(self.allocator, try self.expectIdentifier(true));
        while (self.matchTag(.dot)) {
            try segments.append(self.allocator, try self.expectIdentifier(true));
        }

        const name = try self.ast.appendName(absolute, segments.items);
        _ = try self.expectTag(.l_brace);

        var fields: std.ArrayListUnmanaged(ast.FieldInit) = .empty;
        defer fields.deinit(self.allocator);

        if (!self.matchTag(.r_brace)) {
            while (true) {
                const optional = try self.matchOptionalMarker();
                const field_name = try self.expectIdentifier(true);
                _ = try self.expectTag(.colon);
                const field_value = try self.parseExpr();
                try fields.append(self.allocator, .{
                    .optional = optional,
                    .name = field_name,
                    .value = field_value,
                });
                if (!self.matchTag(.comma)) break;
                if (self.current().tag == .r_brace) break;
            }
            _ = try self.expectTag(.r_brace);
        }

        const end_tok = self.previous();
        const range = try self.ast.appendFieldInits(fields.items);
        return self.addNode(.{
            .where = mergeSpans(start_tok.where, end_tok.where),
            .data = .{ .message = .{
                .name = name,
                .fields = range,
            } },
        });
    }

    /// What the call of `name` becomes when a host macro takes it.
    fn expandMacro(
        self: *Parser,
        name: strings.StringTable.NameId,
        target: ?ast.Index,
        args: ast.Range,
        where: span.Span,
    ) Error!?ast.Index {
        if (self.options.macros.len == 0) return null;
        // `cel.bind` and its relatives are the language's.
        if (target) |receiver| {
            if (isCelNamespace(&self.ast, receiver)) return null;
        }
        const text = self.ast.strings.getName(name);
        const macro = for (self.options.macros) |macro| {
            if (macro.takes(text, target != null, args.len)) break macro;
        } else return null;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        // Making a node moves `expr_ranges`, so the arguments are copied.
        const parsed = try scratch.dupe(ast.Index, self.ast.expr_ranges.items[args.start..][0..args.len]);
        const template = try macro.expand(macro.context, scratch, .{
            .tree = &self.ast,
            .target = target,
            .args = parsed,
        }) orelse return null;

        var expansion: Expansion = .{
            .target = target,
            .args = parsed,
            .used = try scratch.alloc(bool, parsed.len + 1),
            .where = where,
        };
        @memset(expansion.used, false);
        return try self.build(scratch, &expansion, template);
    }

    /// Makes the nodes of `template`, whose nesting counts as nesting at the
    /// place of the call.
    fn build(
        self: *Parser,
        scratch: std.mem.Allocator,
        expansion: *Expansion,
        template: *const macro_mod.Template,
    ) Error!ast.Index {
        switch (template.*) {
            .arg => |i| {
                if (i >= expansion.args.len) return Error.InvalidMacro;
                return self.takeParsed(scratch, expansion, i, expansion.args[i]);
            },
            .target => return self.takeParsed(scratch, expansion, expansion.args.len, expansion.target orelse return Error.InvalidMacro),
            else => {},
        }
        try self.descend();
        defer self.depth -= 1;

        const data: ast.Data = switch (template.*) {
            .arg, .target => unreachable,
            .int => |v| .{ .literal_int = v },
            .uint => |v| .{ .literal_uint = v },
            .double => |v| if (std.math.isFinite(v)) .{ .literal_double = ast.Double.of(v).? } else return Error.InvalidMacro,
            .string => |text| .{ .literal_string = try self.ast.strings.internText(self.allocator, text) orelse return Error.InvalidMacro },
            .bytes => |text| .{ .literal_bytes = try self.ast.strings.intern(self.allocator, text) },
            .boolean => |v| .{ .literal_bool = v },
            .null_value => .literal_null,
            .ident => |name| .{ .ident = try self.templateName(name) },
            .fresh => |number| .{ .ident = try self.ast.appendName(false, &.{try self.freshName(number)}) },
            .unary => |unary| .{ .unary = .{ .op = unary.op, .expr = try self.build(scratch, expansion, unary.expr) } },
            .binary => |binary| .{ .binary = .{
                .op = binary.op,
                .left = try self.build(scratch, expansion, binary.left),
                .right = try self.build(scratch, expansion, binary.right),
            } },
            .conditional => |c| .{ .conditional = .{
                .condition = try self.build(scratch, expansion, c.condition),
                .then_expr = try self.build(scratch, expansion, c.then),
                .else_expr = try self.build(scratch, expansion, c.otherwise),
            } },
            .list => |templates| blk: {
                const items = try scratch.alloc(ast.ListItem, templates.len);
                for (items, templates) |*item, t| item.* = .{ .optional = false, .value = try self.build(scratch, expansion, t) };
                break :blk .{ .list = try self.ast.appendListItems(items) };
            },
            .map => |templates| blk: {
                const entries = try scratch.alloc(ast.MapEntry, templates.len);
                for (entries, templates) |*entry, t| entry.* = .{
                    .optional = false,
                    .key = try self.build(scratch, expansion, t.key),
                    .value = try self.build(scratch, expansion, t.value),
                };
                break :blk .{ .map = try self.ast.appendMapEntries(entries) };
            },
            .select => |select| .{ .select = .{
                .target = try self.build(scratch, expansion, select.target),
                .field = try self.templateNameId(select.field),
                .optional = false,
            } },
            .index => |access| .{ .index = .{
                .target = try self.build(scratch, expansion, access.target),
                .index = try self.build(scratch, expansion, access.index),
                .optional = false,
            } },
            .call => |call| .{ .call = .{
                .name = try self.templateName(call.name),
                .args = try self.buildArgs(scratch, expansion, call.args),
            } },
            .receiver_call => |call| .{ .receiver_call = .{
                .target = try self.build(scratch, expansion, call.target),
                .name = try self.templateNameId(call.name),
                .args = try self.buildArgs(scratch, expansion, call.args),
            } },
        };
        return self.addMacroNode(.{ .where = expansion.where, .data = data });
    }

    fn buildArgs(
        self: *Parser,
        scratch: std.mem.Allocator,
        expansion: *Expansion,
        templates: []const *const macro_mod.Template,
    ) Error!ast.Range {
        const args = try scratch.alloc(ast.Index, templates.len);
        for (args, templates) |*arg, template| arg.* = try self.build(scratch, expansion, template);
        return self.ast.appendExprRange(args);
    }

    /// The parsed node on its first use, a copy of it on each later one.
    fn takeParsed(
        self: *Parser,
        scratch: std.mem.Allocator,
        expansion: *Expansion,
        slot: usize,
        parsed: ast.Index,
    ) Error!ast.Index {
        if (expansion.used[slot]) return self.copy(scratch, parsed);
        expansion.used[slot] = true;
        return parsed;
    }

    /// A copy of the tree at `index`, so that no node has two parents. Names
    /// and strings, which no one changes, are shared.
    fn copy(self: *Parser, scratch: std.mem.Allocator, index: ast.Index) Error!ast.Index {
        const node = self.ast.node(index);
        var data = node.data;
        switch (data) {
            .ident, .literal_int, .literal_uint, .literal_double, .literal_string, .literal_bytes, .literal_bool, .literal_null => {},
            .unary => |*unary| unary.expr = try self.copy(scratch, unary.expr),
            .binary => |*binary| {
                binary.left = try self.copy(scratch, binary.left);
                binary.right = try self.copy(scratch, binary.right);
            },
            .conditional => |*c| {
                c.condition = try self.copy(scratch, c.condition);
                c.then_expr = try self.copy(scratch, c.then_expr);
                c.else_expr = try self.copy(scratch, c.else_expr);
            },
            .list => |*range| {
                const items = try scratch.dupe(ast.ListItem, self.ast.list_items.items[range.start..][0..range.len]);
                for (items) |*item| item.value = try self.copy(scratch, item.value);
                range.* = try self.ast.appendListItems(items);
            },
            .map => |*range| {
                const entries = try scratch.dupe(ast.MapEntry, self.ast.map_entries.items[range.start..][0..range.len]);
                for (entries) |*entry| {
                    entry.key = try self.copy(scratch, entry.key);
                    entry.value = try self.copy(scratch, entry.value);
                }
                range.* = try self.ast.appendMapEntries(entries);
            },
            .message => |*msg| {
                const fields = try scratch.dupe(ast.FieldInit, self.ast.field_inits.items[msg.fields.start..][0..msg.fields.len]);
                for (fields) |*field| field.value = try self.copy(scratch, field.value);
                msg.fields = try self.ast.appendFieldInits(fields);
            },
            .call => |*call| call.args = try self.copyArgs(scratch, call.args),
            .receiver_call => |*call| {
                call.target = try self.copy(scratch, call.target);
                call.args = try self.copyArgs(scratch, call.args);
            },
            .select => |*select| select.target = try self.copy(scratch, select.target),
            .index => |*access| {
                access.target = try self.copy(scratch, access.target);
                access.index = try self.copy(scratch, access.index);
            },
        }
        return self.addMacroNode(.{ .where = node.where, .data = data });
    }

    fn copyArgs(self: *Parser, scratch: std.mem.Allocator, range: ast.Range) Error!ast.Range {
        const args = try scratch.dupe(ast.Index, self.ast.expr_ranges.items[range.start..][0..range.len]);
        for (args) |*arg| arg.* = try self.copy(scratch, arg.*);
        return self.ast.appendExprRange(args);
    }

    fn addMacroNode(self: *Parser, node: ast.Node) Error!ast.Index {
        if (self.macro_nodes >= self.options.limits.macro_nodes) return Error.ExpressionTooLarge;
        self.macro_nodes += 1;
        return self.addNode(node);
    }

    fn templateName(self: *Parser, name: []const u8) Error!ast.NameRef {
        const absolute = std.mem.startsWith(u8, name, ".");
        return self.ast.appendName(absolute, &.{try self.templateNameId(name[@intFromBool(absolute)..])});
    }

    fn templateNameId(self: *Parser, name: []const u8) Error!strings.StringTable.NameId {
        return try self.ast.strings.internName(self.allocator, name) orelse Error.InvalidMacro;
    }

    /// Underscores, `m` and the number. It has one underscore more than the
    /// longest run of them before an `m` in the source, so no name of the
    /// source can be it.
    fn freshName(self: *Parser, number: u32) Error!strings.StringTable.NameId {
        const entry = try self.fresh_names.getOrPut(self.allocator, number);
        if (entry.found_existing) return entry.value_ptr.*;
        errdefer _ = self.fresh_names.remove(number);

        var longest: usize = 0;
        var run: usize = 0;
        for (self.source) |byte| {
            if (byte == '_') {
                run += 1;
                continue;
            }
            if (byte == 'm') longest = @max(longest, run);
            run = 0;
        }
        var digits: [11]u8 = undefined;
        const suffix = std.fmt.bufPrint(&digits, "m{d}", .{number}) catch unreachable;
        const name = try self.allocator.alloc(u8, longest + 1 + suffix.len);
        defer self.allocator.free(name);
        @memset(name[0 .. longest + 1], '_');
        @memcpy(name[longest + 1 ..], suffix);
        entry.value_ptr.* = (try self.ast.strings.internName(self.allocator, name)).?;
        return entry.value_ptr.*;
    }

    fn beginsMessageLiteral(self: *const Parser) bool {
        var i = self.index;
        if (self.tokens.items[i].tag == .dot) {
            i += 1;
        }
        if (i >= self.tokens.items.len or self.tokens.items[i].tag != .identifier) {
            return false;
        }
        i += 1;
        while (i + 1 < self.tokens.items.len and
            self.tokens.items[i].tag == .dot and
            self.tokens.items[i + 1].tag == .identifier)
        {
            i += 2;
        }
        return i < self.tokens.items.len and self.tokens.items[i].tag == .l_brace;
    }

    /// A name in backticks can be a reserved word everywhere.
    fn expectIdentifier(self: *Parser, allow_reserved: bool) Error!strings.StringTable.NameId {
        const tok = self.current();
        if (tok.tag != .identifier) {
            return if (tok.tag == .eof) Error.UnexpectedEof else Error.ExpectedIdentifier;
        }
        const id = tok.data.name;
        const quoted = self.source[tok.where.start] == '`';
        if (!allow_reserved and !quoted and token.isReservedWord(self.ast.strings.getName(id))) {
            return Error.ReservedIdentifier;
        }
        _ = self.advance();
        return id;
    }
};

fn mergeSpans(a: span.Span, b: span.Span) span.Span {
    return .{
        .start = a.start,
        .end = b.end,
    };
}

test "parse builds the tree of the grammar" {
    // The root of each tree, and the tree as text, which has parentheses only
    // where the tree needs them.
    const cases = [_]struct { []const u8, ast.Tag, []const u8 }{
        .{ "42", .literal_int, "42" },
        .{ "-9223372036854775808", .literal_int, "-9223372036854775808" },
        .{ "42u", .literal_uint, "42u" },
        .{ "3.14", .literal_double, "3.14" },
        .{ ".5", .literal_double, "0.5" },
        .{ "true", .literal_bool, "true" },
        .{ "false", .literal_bool, "false" },
        .{ "null", .literal_null, "null" },
        .{ "'hello'", .literal_string, "\"hello\"" },
        .{ "b'data'", .literal_bytes, "b\"data\"" },
        .{ "foo", .ident, "foo" },
        .{ "((1))", .literal_int, "1" },
        .{ "!!x", .unary, "!!x" },
        // A minus and a number are one literal. After a minus they are not.
        .{ "- 5", .literal_int, "-5" },
        .{ "(-1.5)", .literal_double, "-1.5" },
        .{ "-5.f()", .receiver_call, "(-5).f()" },
        .{ "-9223372036854775808.f()", .receiver_call, "(-9223372036854775808).f()" },
        .{ "--5.f()", .unary, "--(5).f()" },
        .{ "-(-5)", .unary, "-(-5)" },
        .{ "-(5.f())", .unary, "-(5).f()" },
        .{ "-(5[0].a)", .unary, "-(5)[0].a" },
        .{ "1 -5", .binary, "1 - 5" },
        .{ "-x", .unary, "-x" },
        .{ "a - b", .binary, "a - b" },
        .{ "a < b", .binary, "a < b" },
        .{ "a <= b", .binary, "a <= b" },
        .{ "a > b", .binary, "a > b" },
        .{ "a >= b", .binary, "a >= b" },
        .{ "a == b", .binary, "a == b" },
        .{ "a != b", .binary, "a != b" },
        .{ "a in b", .binary, "a in b" },
        .{ "1 + 2 * 3", .binary, "1 + 2 * 3" },
        .{ "(1 + 2) * 3", .binary, "(1 + 2) * 3" },
        .{ "10 / 3 % 2", .binary, "10 / 3 % 2" },
        .{ "a < b && c > d", .binary, "a < b && c > d" },
        .{ "a || b && c", .binary, "a || b && c" },
        .{ "x.size() > 0 && x[0] == 'a'", .binary, "x.size() > 0 && x[0] == \"a\"" },
        .{ "a || b && c ? d : e", .conditional, "a || b && c ? d : e" },
        .{ "a ? b : c ? d : e", .conditional, "a ? b : c ? d : e" },
        .{ "f()", .call, "f()" },
        .{ "f(1, 2, 3)", .call, "f(1, 2, 3)" },
        .{ "x.f()", .receiver_call, "x.f()" },
        .{ "account.emails[1].size()", .receiver_call, "account.emails[1].size()" },
        .{ "x.a.b.c", .select, "x.a.b.c" },
        .{ "a.b[0].c", .select, "a.b[0].c" },
        .{ "x.?field", .select, "x.?field" },
        .{ "x[y]", .index, "x[y]" },
        .{ "x[?0]", .index, "x[?0]" },
        .{ "[]", .list, "[]" },
        .{ "[1, 2,]", .list, "[1, 2]" },
        .{ "{}", .map, "{}" },
        .{ "{'a': 1, 'b': 2,}", .map, "{\"a\": 1, \"b\": 2}" },
        .{ "Msg{}", .message, "Msg{}" },
        .{ "pkg.Msg{a: 1, b: 2}", .message, "pkg.Msg{a: 1, b: 2}" },
        .{ "Account{user_id: 'x'}.user_id == 'x'", .binary, "Account{user_id: \"x\"}.user_id == \"x\"" },
        .{ "M{?f: {'k': 1}[?'k']}.?f[?0]", .index, "M{?f: {\"k\": 1}[?\"k\"]}.?f[?0]" },
    };
    for (cases) |case| {
        errdefer std.debug.print("expression: {s}\n", .{case[0]});
        var tree = try parse(std.testing.allocator, case[0]);
        defer tree.deinit();
        try std.testing.expectEqual(case[1], tree.node(tree.root.?).tag());
        const text = try unparse(std.testing.allocator, &tree);
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings(case[2], text);
    }
}

test "parse error cases" {
    const cases = [_]struct { expr: []const u8, expected_error: Error }{
        .{ .expr = "", .expected_error = Error.ExpectedExpression },
        .{ .expr = "(1", .expected_error = Error.UnexpectedEof },
        .{ .expr = "x[0", .expected_error = Error.UnexpectedEof },
        .{ .expr = "1)", .expected_error = Error.UnexpectedToken },
        .{ .expr = "1 +", .expected_error = Error.ExpectedExpression },
        .{ .expr = "{'a' 1}", .expected_error = Error.UnexpectedToken },
        .{ .expr = "package", .expected_error = Error.ReservedIdentifier },
    };
    for (cases) |case| {
        try std.testing.expectError(case.expected_error, parse(std.testing.allocator, case.expr));
    }
}

test "parse bounds the nesting of an expression" {
    const chain = "a && b && c && d && e && f && g && h";
    // The expression itself is one level, and each `(` or `!` one more. The
    // parentheses of a number are none, and the text of each tree fits too.
    for ([_][3][]const u8{ .{ "(", "x", ")" }, .{ "!", "x", "" }, .{ "[", "(-1)", "]" }, .{ "[", "(1)", "]" }, .{ "[", chain ++ " || " ++ chain, "]" } }) |level| {
        const fits = try repeated(level[0], level[1], level[2], max_nesting_depth - 1);
        defer std.testing.allocator.free(fits);
        var tree = try parse(std.testing.allocator, fits);
        defer tree.deinit();
        const text = try unparse(std.testing.allocator, &tree);
        defer std.testing.allocator.free(text);
        var again = try parse(std.testing.allocator, text);
        again.deinit();

        const source = try repeated(level[0], level[1], level[2], max_nesting_depth);
        defer std.testing.allocator.free(source);
        try std.testing.expectError(Error.ExpressionNestingExceeded, parse(std.testing.allocator, source));
    }
}

test "parse rejects chains that are too tall for the stack" {
    const chains = [_]struct { []const u8, []const u8, StackKind }{
        .{ "1", "+1", .arithmetic },
        .{ "1", "-1", .arithmetic },
        .{ "1", "*1", .arithmetic },
        .{ "true", "==true", .comparison },
        .{ "x", ".a", .select },
        .{ "x", "[0]", .index },
        .{ "x", ".f()", .receiver_call },
        .{ "x", ".map(a, a)", .map_macro },
    };
    for (chains) |chain| {
        errdefer std.debug.print("link: {s}\n", .{chain[1]});
        const fitting = max_stack_weight / stackWeight(chain[2]);
        const tallest = try repeated("", chain[0], chain[1], fitting);
        defer std.testing.allocator.free(tallest);
        var tree = try parse(std.testing.allocator, tallest);
        tree.deinit();

        // A fixed length, so that a weight that is too low fails: each link
        // weighs more than a thousandth of the limit.
        const source = try repeated("", chain[0], chain[1], 1_000);
        defer std.testing.allocator.free(source);
        try std.testing.expectError(Error.ExpressionNestingExceeded, parse(std.testing.allocator, source));
    }
}

test "parse adds the weights of the nodes on the deepest path" {
    // 200 levels of the lightest nest fit. 200 of the same nest under a chain
    // that fills most of the limit do not.
    const nest = try repeated("[", "1", "]", 200);
    defer std.testing.allocator.free(nest);
    var accepted = try parse(std.testing.allocator, nest);
    accepted.deinit();

    const chain = try repeated("", nest, ".f()", (max_stack_weight - 100 * stackWeight(.list)) / stackWeight(.receiver_call));
    defer std.testing.allocator.free(chain);
    try std.testing.expectError(Error.ExpressionNestingExceeded, parse(std.testing.allocator, chain));
}

test "a logical chain is grouped as light as it can be" {
    // The weight of a chain in links, over operands that are as heavy as that
    // many links.
    for ([_]struct { []const u8, u32 }{
        .{ "0", 0 },
        .{ "00", 1 },
        .{ "000", 2 },
        .{ "00000000", 3 },
        .{ "000000000", 4 },
        .{ "7000", 8 },
        .{ "0007", 8 },
        .{ "0070", 9 },
        .{ "70000000", 8 },
        .{ "4321012", 6 },
    }) |case| {
        errdefer std.debug.print("chain: {s}\n", .{case[0]});
        var source: std.ArrayListUnmanaged(u8) = .empty;
        defer source.deinit(std.testing.allocator);
        for (case[0], 0..) |digit, i| {
            if (i != 0) try source.appendSlice(std.testing.allocator, " && ");
            for ('0'..digit) |_| try source.appendSlice(std.testing.allocator, "(a || ");
            try source.append(std.testing.allocator, 'b');
            for ('0'..digit) |_| try source.append(std.testing.allocator, ')');
        }
        var p = try Parser.init(std.testing.allocator, source.items, .{});
        defer p.deinit();
        const root = try p.parseExpr();
        try std.testing.expectEqual(case[1] * stackWeight(.logical), p.weightOf(root));
    }
}
