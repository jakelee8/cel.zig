const std = @import("std");
const ast = @import("ast.zig");
const lexer = @import("lexer.zig");
const macro_mod = @import("macro.zig");
const span = @import("span.zig");
const token = @import("token.zig");
const strings = @import("string_table.zig");
const InlineList = @import("../util/inline_list.zig").InlineList;
const repeated = @import("test_source.zig").repeated;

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
        /// the call does not have, or holds a literal that no text has: a
        /// double that is not finite, or a string that is not UTF-8.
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
/// unparsing, freeing and the copy of a macro's argument recurse through, so
/// this leaves a quarter of the 8 MiB default stack of a main thread.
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

/// A `&&` or `||` chain with more operands than this is built as a balanced
/// tree, so that its height and weight grow with the logarithm of its length.
const max_left_deep_operands = 64;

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
    fresh_names: std.AutoHashMapUnmanaged(u32, strings.StringTable.Id) = .empty,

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
        const weight = stackWeight(self.stackKind(node.data)) +| self.childWeight(node.data);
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
        var max: u32 = 0;
        for (self.ast.expr_ranges.items[range.start..][0..range.len]) |index| {
            max = @max(max, self.weightOf(index));
        }
        return max;
    }

    /// A call with the name and argument count of a macro counts as the macro,
    /// also when the environment holds a function of that name instead.
    fn stackKind(self: *const Parser, data: ast.Data) StackKind {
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
            .call => |call| if (call.args.len == 1 and std.mem.eql(u8, self.ast.strings.get(self.ast.name_segments.items[call.name.segments.start]), "has"))
                .has
            else
                .call,
            .receiver_call => |call| self.receiverKind(call),
        };
    }

    fn receiverKind(self: *const Parser, call: ast.ReceiverCall) StackKind {
        const name = self.ast.strings.get(call.name);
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
        if (self.isCelNamespace(call.target)) {
            if (args == 3 and std.mem.eql(u8, name, "bind")) return .bind;
            if (args == 2 and std.mem.eql(u8, name, "block")) return .block;
        }
        return .receiver_call;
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
        if (all.len > max_left_deep_operands) return self.balance(op, all);
        var left = all[0];
        for (all[1..]) |right| left = try self.addBinary(op, left, right);
        return left;
    }

    /// Joins `operands` in source order. `&&` and `||` are associative and
    /// their errors are commutative, so the result is that of a left-deep tree.
    fn balance(self: *Parser, op: ast.BinaryOp, operands: []const ast.Index) Error!ast.Index {
        if (operands.len == 1) return operands[0];
        const mid = (operands.len + 1) / 2;
        return self.addBinary(op, try self.balance(op, operands[0..mid]), try self.balance(op, operands[mid..]));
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
        if (self.matchTag(.minus)) {
            try self.descend();
            defer self.depth -= 1;
            const op_tok = self.previous();
            const tok = self.current();
            if (tok.tag == .int_lit and tok.data == .uint_value and tok.data.uint_value == @as(u64, std.math.maxInt(i64)) + 1) {
                _ = self.advance();
                return self.addNode(.{
                    .where = mergeSpans(op_tok.where, tok.where),
                    .data = .{ .literal_int = std.math.minInt(i64) },
                });
            }
            const expr = try self.parseUnary();
            return self.addNode(.{
                .where = mergeSpans(op_tok.where, self.ast.node(expr).where),
                .data = .{ .unary = .{
                    .op = .negate,
                    .expr = expr,
                } },
            });
        }
        return self.parseMember();
    }

    fn parseMember(self: *Parser) Error!ast.Index {
        var expr = try self.parsePrimary();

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
                    .data = .{ .literal_double = tok.data.float_value },
                });
            },
            .string_lit => {
                _ = self.advance();
                return self.addNode(.{
                    .where = tok.where,
                    .data = .{ .literal_string = tok.data.string_id },
                });
            },
            .bytes_lit => {
                _ = self.advance();
                return self.addNode(.{
                    .where = tok.where,
                    .data = .{ .literal_bytes = tok.data.string_id },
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
                const expr = try self.parseExpr();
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

        var segments: std.ArrayListUnmanaged(strings.StringTable.Id) = .empty;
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
        name: strings.StringTable.Id,
        target: ?ast.Index,
        args: ast.Range,
        where: span.Span,
    ) Error!?ast.Index {
        if (self.options.macros.len == 0) return null;
        // `cel.bind` and its relatives are the language's.
        if (target) |receiver| {
            if (self.isCelNamespace(receiver)) return null;
        }
        const text = self.ast.strings.get(name);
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
            .double => |v| if (std.math.isFinite(v)) .{ .literal_double = v } else return Error.InvalidMacro,
            .string => |text| .{ .literal_string = if (std.unicode.utf8ValidateSlice(text)) try self.intern(text) else return Error.InvalidMacro },
            .bytes => |text| .{ .literal_bytes = try self.intern(text) },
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
                .field = try self.intern(select.field),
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
                .name = try self.intern(call.name),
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

    fn intern(self: *Parser, text: []const u8) Error!strings.StringTable.Id {
        return self.ast.strings.intern(self.allocator, text);
    }

    fn templateName(self: *Parser, name: []const u8) Error!ast.NameRef {
        const absolute = std.mem.startsWith(u8, name, ".");
        return self.ast.appendName(absolute, &.{try self.intern(name[@intFromBool(absolute)..])});
    }

    /// Underscores, `m` and the number. It has one underscore more than the
    /// longest run of them before an `m` in the source, so no name of the
    /// source can be it.
    fn freshName(self: *Parser, number: u32) Error!strings.StringTable.Id {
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
        entry.value_ptr.* = try self.intern(name);
        return entry.value_ptr.*;
    }

    fn isCelNamespace(self: *const Parser, index: ast.Index) bool {
        const data = self.ast.node(index).data;
        return data == .ident and data.ident.segments.len == 1 and
            std.mem.eql(u8, self.ast.strings.get(self.ast.name_segments.items[data.ident.segments.start]), "cel");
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

    fn expectIdentifier(self: *Parser, allow_reserved: bool) Error!strings.StringTable.Id {
        const tok = self.current();
        if (tok.tag != .identifier) {
            return if (tok.tag == .eof) Error.UnexpectedEof else Error.ExpectedIdentifier;
        }
        const id = tok.data.string_id;
        if (!allow_reserved and token.isReservedWord(self.ast.strings.get(id))) {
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

test "parse precedence and conditional" {
    var tree = try parse(std.testing.allocator, "a || b && c ? d : e");
    defer tree.deinit();

    const root = tree.node(tree.root.?);
    try std.testing.expectEqual(ast.Tag.conditional, root.tag());
}

test "parse select index and receiver call" {
    var tree = try parse(std.testing.allocator, "account.emails[1].size()");
    defer tree.deinit();

    const root = tree.node(tree.root.?);
    try std.testing.expectEqual(ast.Tag.receiver_call, root.tag());
}

test "parse message literal and equality" {
    var tree = try parse(std.testing.allocator, "Account{user_id: 'Pokemon'}.user_id == 'Pokemon'");
    defer tree.deinit();

    const root = tree.node(tree.root.?);
    try std.testing.expectEqual(ast.Tag.binary, root.tag());
}

test "parse spec minimum repetition and recursion depths" {
    var expr: std.ArrayListUnmanaged(u8) = .empty;
    defer expr.deinit(std.testing.allocator);

    try expr.appendSlice(std.testing.allocator, "f(");
    for (0..32) |i| {
        if (i > 0) try expr.appendSlice(std.testing.allocator, ", ");
        try @import("../util/fmt.zig").appendFormat(&expr, std.testing.allocator, "{d}", .{i});
    }
    try expr.append(std.testing.allocator, ')');

    var call_tree = try parse(std.testing.allocator, expr.items);
    defer call_tree.deinit();
    try std.testing.expectEqual(ast.Tag.call, call_tree.node(call_tree.root.?).tag());

    expr.clearRetainingCapacity();
    try expr.appendSlice(std.testing.allocator, "root");
    for (0..12) |i| {
        _ = i;
        try expr.appendSlice(std.testing.allocator, ".child");
    }
    var select_tree = try parse(std.testing.allocator, expr.items);
    defer select_tree.deinit();
    try std.testing.expectEqual(ast.Tag.select, select_tree.node(select_tree.root.?).tag());

    expr.clearRetainingCapacity();
    try expr.appendSlice(std.testing.allocator, "root");
    for (0..12) |_| {
        try expr.appendSlice(std.testing.allocator, "[0]");
    }
    var index_tree = try parse(std.testing.allocator, expr.items);
    defer index_tree.deinit();
    try std.testing.expectEqual(ast.Tag.index, index_tree.node(index_tree.root.?).tag());
}

test "parse optionals syntax and literal elision markers" {
    var tree = try parse(
        std.testing.allocator,
        "TestAllTypes{?field: {'k': 1}[?'k']}.?field[?0]",
    );
    defer tree.deinit();

    const root = tree.node(tree.root.?);
    try std.testing.expectEqual(ast.Tag.index, root.tag());
    try std.testing.expect(root.data.index.optional);

    const select_node = tree.node(root.data.index.target);
    try std.testing.expectEqual(ast.Tag.select, select_node.tag());
    try std.testing.expect(select_node.data.select.optional);

    const message_node = tree.node(select_node.data.select.target);
    try std.testing.expectEqual(ast.Tag.message, message_node.tag());
    const field_init = tree.field_inits.items[message_node.data.message.fields.start];
    try std.testing.expect(field_init.optional);

    const field_value = tree.node(field_init.value);
    try std.testing.expectEqual(ast.Tag.index, field_value.tag());
    try std.testing.expect(field_value.data.index.optional);
}

test "parse literal expressions" {
    // Literals that parse to a specific tag (no data check needed beyond tag)
    const tag_cases = [_]struct { expr: []const u8, expected_tag: ast.Tag }{
        .{ .expr = "42", .expected_tag = .literal_int },
        .{ .expr = "0", .expected_tag = .literal_int },
        .{ .expr = "42u", .expected_tag = .literal_uint },
        .{ .expr = "0u", .expected_tag = .literal_uint },
        .{ .expr = "3.14", .expected_tag = .literal_double },
        .{ .expr = "0.0", .expected_tag = .literal_double },
        .{ .expr = ".5", .expected_tag = .literal_double },
        .{ .expr = "null", .expected_tag = .literal_null },
        .{ .expr = "foo", .expected_tag = .ident },
    };
    for (tag_cases) |case| {
        var tree = try parse(std.testing.allocator, case.expr);
        defer tree.deinit();
        const root = tree.node(tree.root.?);
        try std.testing.expectEqual(case.expected_tag, root.tag());
    }

    // Int value checks
    {
        var tree = try parse(std.testing.allocator, "42");
        defer tree.deinit();
        try std.testing.expectEqual(@as(i64, 42), tree.node(tree.root.?).data.literal_int);
    }

    // Uint value check
    {
        var tree = try parse(std.testing.allocator, "42u");
        defer tree.deinit();
        try std.testing.expectEqual(@as(u64, 42), tree.node(tree.root.?).data.literal_uint);
    }

    // Float value check
    {
        var tree = try parse(std.testing.allocator, "3.14");
        defer tree.deinit();
        try std.testing.expectEqual(@as(f64, 3.14), tree.node(tree.root.?).data.literal_double);
    }

    // String value check
    {
        var tree = try parse(std.testing.allocator, "'hello'");
        defer tree.deinit();
        const root = tree.node(tree.root.?);
        try std.testing.expectEqual(ast.Tag.literal_string, root.tag());
        try std.testing.expectEqualStrings("hello", tree.strings.get(root.data.literal_string));
    }

    // Bytes value check
    {
        var tree = try parse(std.testing.allocator, "b'data'");
        defer tree.deinit();
        const root = tree.node(tree.root.?);
        try std.testing.expectEqual(ast.Tag.literal_bytes, root.tag());
        try std.testing.expectEqualStrings("data", tree.strings.get(root.data.literal_bytes));
    }

    // Bool values
    {
        var tree = try parse(std.testing.allocator, "true");
        defer tree.deinit();
        const root = tree.node(tree.root.?);
        try std.testing.expectEqual(ast.Tag.literal_bool, root.tag());
        try std.testing.expect(root.data.literal_bool);
    }
    {
        var tree = try parse(std.testing.allocator, "false");
        defer tree.deinit();
        const root = tree.node(tree.root.?);
        try std.testing.expectEqual(ast.Tag.literal_bool, root.tag());
        try std.testing.expect(!root.data.literal_bool);
    }
}

test "parse unary operators" {
    const cases = [_]struct { expr: []const u8, expected_op: ast.UnaryOp }{
        .{ .expr = "!true", .expected_op = .logical_not },
        .{ .expr = "!false", .expected_op = .logical_not },
        .{ .expr = "-5", .expected_op = .negate },
        .{ .expr = "-x", .expected_op = .negate },
    };
    for (cases) |case| {
        var tree = try parse(std.testing.allocator, case.expr);
        defer tree.deinit();
        const root = tree.node(tree.root.?);
        try std.testing.expectEqual(ast.Tag.unary, root.tag());
        try std.testing.expectEqual(case.expected_op, root.data.unary.op);
    }

    // Double negation: !!x -> unary(not, unary(not, x))
    {
        var tree = try parse(std.testing.allocator, "!!x");
        defer tree.deinit();
        const root = tree.node(tree.root.?);
        try std.testing.expectEqual(ast.Tag.unary, root.tag());
        try std.testing.expectEqual(ast.UnaryOp.logical_not, root.data.unary.op);
        const inner = tree.node(root.data.unary.expr);
        try std.testing.expectEqual(ast.Tag.unary, inner.tag());
        try std.testing.expectEqual(ast.UnaryOp.logical_not, inner.data.unary.op);
    }
}

test "parse binary operators" {
    const cases = [_]struct { expr: []const u8, expected_op: ast.BinaryOp }{
        .{ .expr = "1 + 2", .expected_op = .add },
        .{ .expr = "a - b", .expected_op = .subtract },
        .{ .expr = "a < b", .expected_op = .less },
        .{ .expr = "a <= b", .expected_op = .less_equal },
        .{ .expr = "a > b", .expected_op = .greater },
        .{ .expr = "a >= b", .expected_op = .greater_equal },
        .{ .expr = "a == b", .expected_op = .equal },
        .{ .expr = "a != b", .expected_op = .not_equal },
        .{ .expr = "a in b", .expected_op = .in_set },
    };
    for (cases) |case| {
        var tree = try parse(std.testing.allocator, case.expr);
        defer tree.deinit();
        const root = tree.node(tree.root.?);
        try std.testing.expectEqual(ast.Tag.binary, root.tag());
        try std.testing.expectEqual(case.expected_op, root.data.binary.op);
    }
}

test "parse multiplication has higher precedence than addition" {
    var tree = try parse(std.testing.allocator, "1 + 2 * 3");
    defer tree.deinit();
    const root = tree.node(tree.root.?);
    try std.testing.expectEqual(ast.Tag.binary, root.tag());
    try std.testing.expectEqual(ast.BinaryOp.add, root.data.binary.op);
    const right = tree.node(root.data.binary.right);
    try std.testing.expectEqual(ast.Tag.binary, right.tag());
    try std.testing.expectEqual(ast.BinaryOp.multiply, right.data.binary.op);
}

test "parse division and remainder" {
    var tree = try parse(std.testing.allocator, "10 / 3 % 2");
    defer tree.deinit();
    const root = tree.node(tree.root.?);
    try std.testing.expectEqual(ast.Tag.binary, root.tag());
    try std.testing.expectEqual(ast.BinaryOp.remainder, root.data.binary.op);
    const left = tree.node(root.data.binary.left);
    try std.testing.expectEqual(ast.BinaryOp.divide, left.data.binary.op);
}

test "parse logical and has lower precedence than comparison" {
    var tree = try parse(std.testing.allocator, "a < b && c > d");
    defer tree.deinit();
    const root = tree.node(tree.root.?);
    try std.testing.expectEqual(ast.BinaryOp.logical_and, root.data.binary.op);
    const left = tree.node(root.data.binary.left);
    try std.testing.expectEqual(ast.BinaryOp.less, left.data.binary.op);
    const right = tree.node(root.data.binary.right);
    try std.testing.expectEqual(ast.BinaryOp.greater, right.data.binary.op);
}

test "parse logical or has lower precedence than logical and" {
    var tree = try parse(std.testing.allocator, "a || b && c");
    defer tree.deinit();
    const root = tree.node(tree.root.?);
    try std.testing.expectEqual(ast.BinaryOp.logical_or, root.data.binary.op);
    const right = tree.node(root.data.binary.right);
    try std.testing.expectEqual(ast.BinaryOp.logical_and, right.data.binary.op);
}

test "parse nested parentheses" {
    var tree = try parse(std.testing.allocator, "((1))");
    defer tree.deinit();
    const root = tree.node(tree.root.?);
    try std.testing.expectEqual(ast.Tag.literal_int, root.tag());
    try std.testing.expectEqual(@as(i64, 1), root.data.literal_int);
}

test "parse parentheses override precedence" {
    var tree = try parse(std.testing.allocator, "(1 + 2) * 3");
    defer tree.deinit();
    const root = tree.node(tree.root.?);
    try std.testing.expectEqual(ast.BinaryOp.multiply, root.data.binary.op);
    const left = tree.node(root.data.binary.left);
    try std.testing.expectEqual(ast.BinaryOp.add, left.data.binary.op);
}

test "parse function and receiver calls" {
    // function calls
    {
        const call_cases = [_]struct { expr: []const u8, expected_args: u32 }{
            .{ .expr = "f()", .expected_args = 0 },
            .{ .expr = "f(1)", .expected_args = 1 },
            .{ .expr = "f(1, 2, 3)", .expected_args = 3 },
            .{ .expr = "f(a, b, c, d)", .expected_args = 4 },
        };
        for (call_cases) |case| {
            var tree = try parse(std.testing.allocator, case.expr);
            defer tree.deinit();
            const root = tree.node(tree.root.?);
            try std.testing.expectEqual(ast.Tag.call, root.tag());
            try std.testing.expectEqual(case.expected_args, root.data.call.args.len);
        }
    }

    // receiver calls
    {
        const rcv_cases = [_]struct { expr: []const u8, expected_args: u32 }{
            .{ .expr = "x.f()", .expected_args = 0 },
            .{ .expr = "x.f(a, b)", .expected_args = 2 },
            .{ .expr = "x.f(1, 2, 3)", .expected_args = 3 },
        };
        for (rcv_cases) |case| {
            var tree = try parse(std.testing.allocator, case.expr);
            defer tree.deinit();
            const root = tree.node(tree.root.?);
            try std.testing.expectEqual(ast.Tag.receiver_call, root.tag());
            try std.testing.expectEqual(case.expected_args, root.data.receiver_call.args.len);
        }
    }
}

test "parse select and index expressions" {
    // select
    {
        const select_cases = [_]struct { expr: []const u8, optional: bool }{
            .{ .expr = "x.field", .optional = false },
            .{ .expr = "x.?field", .optional = true },
            .{ .expr = "x.a", .optional = false },
        };
        for (select_cases) |case| {
            var tree = try parse(std.testing.allocator, case.expr);
            defer tree.deinit();
            const root = tree.node(tree.root.?);
            try std.testing.expectEqual(ast.Tag.select, root.tag());
            try std.testing.expectEqual(case.optional, root.data.select.optional);
        }
    }

    // nested select
    {
        var tree = try parse(std.testing.allocator, "x.a.b.c");
        defer tree.deinit();
        const root = tree.node(tree.root.?);
        try std.testing.expectEqual(ast.Tag.select, root.tag());
        const mid = tree.node(root.data.select.target);
        try std.testing.expectEqual(ast.Tag.select, mid.tag());
    }

    // index
    {
        const index_cases = [_]struct { expr: []const u8, optional: bool }{
            .{ .expr = "x[0]", .optional = false },
            .{ .expr = "x[y]", .optional = false },
            .{ .expr = "x[?0]", .optional = true },
        };
        for (index_cases) |case| {
            var tree = try parse(std.testing.allocator, case.expr);
            defer tree.deinit();
            const root = tree.node(tree.root.?);
            try std.testing.expectEqual(ast.Tag.index, root.tag());
            try std.testing.expectEqual(case.optional, root.data.index.optional);
        }
    }
}

test "parse list literals" {
    const cases = [_]struct { expr: []const u8, expected_len: u32 }{
        .{ .expr = "[]", .expected_len = 0 },
        .{ .expr = "[1]", .expected_len = 1 },
        .{ .expr = "[1, 2, 3]", .expected_len = 3 },
        .{ .expr = "[1, 2,]", .expected_len = 2 },
        .{ .expr = "[1, 2, 3, 4, 5]", .expected_len = 5 },
    };
    for (cases) |case| {
        var tree = try parse(std.testing.allocator, case.expr);
        defer tree.deinit();
        const root = tree.node(tree.root.?);
        try std.testing.expectEqual(ast.Tag.list, root.tag());
        try std.testing.expectEqual(case.expected_len, root.data.list.len);
    }
}

test "parse map literals" {
    const cases = [_]struct { expr: []const u8, expected_len: u32 }{
        .{ .expr = "{}", .expected_len = 0 },
        .{ .expr = "{'a': 1}", .expected_len = 1 },
        .{ .expr = "{'a': 1, 'b': 2}", .expected_len = 2 },
        .{ .expr = "{'a': 1,}", .expected_len = 1 },
        .{ .expr = "{'a': 1, 'b': 2, 'c': 3}", .expected_len = 3 },
    };
    for (cases) |case| {
        var tree = try parse(std.testing.allocator, case.expr);
        defer tree.deinit();
        const root = tree.node(tree.root.?);
        try std.testing.expectEqual(ast.Tag.map, root.tag());
        try std.testing.expectEqual(case.expected_len, root.data.map.len);
    }
}

test "parse message construction" {
    const cases = [_]struct { expr: []const u8, expected_fields: u32 }{
        .{ .expr = "Msg{}", .expected_fields = 0 },
        .{ .expr = "Msg{field: 1}", .expected_fields = 1 },
        .{ .expr = "Msg{a: 1, b: 2, c: 3}", .expected_fields = 3 },
    };
    for (cases) |case| {
        var tree = try parse(std.testing.allocator, case.expr);
        defer tree.deinit();
        const root = tree.node(tree.root.?);
        try std.testing.expectEqual(ast.Tag.message, root.tag());
        try std.testing.expectEqual(case.expected_fields, root.data.message.fields.len);
    }
}

test "parse ternary conditional" {
    // Simple ternary
    {
        var tree = try parse(std.testing.allocator, "a ? b : c");
        defer tree.deinit();
        const root = tree.node(tree.root.?);
        try std.testing.expectEqual(ast.Tag.conditional, root.tag());
    }

    // Nested conditional in else branch
    {
        var tree = try parse(std.testing.allocator, "a ? b : c ? d : e");
        defer tree.deinit();
        const root = tree.node(tree.root.?);
        try std.testing.expectEqual(ast.Tag.conditional, root.tag());
        const else_expr = tree.node(root.data.conditional.else_expr);
        try std.testing.expectEqual(ast.Tag.conditional, else_expr.tag());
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

test "parse chained member and index" {
    var tree = try parse(std.testing.allocator, "a.b[0].c");
    defer tree.deinit();
    const root = tree.node(tree.root.?);
    try std.testing.expectEqual(ast.Tag.select, root.tag());
}

test "parse negative min int" {
    var tree = try parse(std.testing.allocator, "-9223372036854775808");
    defer tree.deinit();
    const root = tree.node(tree.root.?);
    try std.testing.expectEqual(ast.Tag.literal_int, root.tag());
    try std.testing.expectEqual(std.math.minInt(i64), root.data.literal_int);
}

test "parse complex expression" {
    var tree = try parse(std.testing.allocator, "x.size() > 0 && x[0] == 'a'");
    defer tree.deinit();
    const root = tree.node(tree.root.?);
    try std.testing.expectEqual(ast.Tag.binary, root.tag());
    try std.testing.expectEqual(ast.BinaryOp.logical_and, root.data.binary.op);
}

test "parse qualified message name" {
    var tree = try parse(std.testing.allocator, "pkg.Msg{a: 1}");
    defer tree.deinit();
    const root = tree.node(tree.root.?);
    try std.testing.expectEqual(ast.Tag.message, root.tag());
    try std.testing.expectEqual(@as(u32, 2), root.data.message.name.segments.len);
}

test "parse rejects expressions exceeding max nesting depth" {
    // Build a deeply nested expression: (((((...(1)...))))
    var expr: std.ArrayListUnmanaged(u8) = .empty;
    defer expr.deinit(std.testing.allocator);
    for (0..max_nesting_depth + 1) |_| {
        try expr.append(std.testing.allocator, '(');
    }
    try expr.append(std.testing.allocator, '1');
    for (0..max_nesting_depth + 1) |_| {
        try expr.append(std.testing.allocator, ')');
    }
    try std.testing.expectError(Error.ExpressionNestingExceeded, parse(std.testing.allocator, expr.items));

    // Build deeply nested unary: !!!...!true
    var unary_expr: std.ArrayListUnmanaged(u8) = .empty;
    defer unary_expr.deinit(std.testing.allocator);
    for (0..max_nesting_depth + 1) |_| {
        try unary_expr.append(std.testing.allocator, '!');
    }
    try unary_expr.appendSlice(std.testing.allocator, "true");
    try std.testing.expectError(Error.ExpressionNestingExceeded, parse(std.testing.allocator, unary_expr.items));
}

test "parse accepts expressions at exactly max nesting depth" {
    // Nesting depth of exactly max_nesting_depth should succeed
    var expr: std.ArrayListUnmanaged(u8) = .empty;
    defer expr.deinit(std.testing.allocator);
    for (0..max_nesting_depth - 1) |_| {
        try expr.append(std.testing.allocator, '(');
    }
    try expr.append(std.testing.allocator, '1');
    for (0..max_nesting_depth - 1) |_| {
        try expr.append(std.testing.allocator, ')');
    }
    var tree = try parse(std.testing.allocator, expr.items);
    tree.deinit();
}

test "parse rejects chains that are too tall for the stack" {
    const chains = [_][2][]const u8{
        .{ "1", "+1" },
        .{ "1", "-1" },
        .{ "1", "*1" },
        .{ "true", "==true" },
        .{ "x", ".a" },
        .{ "x", "[0]" },
        .{ "x", ".f()" },
        .{ "x", ".map(a, a)" },
    };
    for (chains) |chain| {
        for ([_]usize{ 10_000, 200_000 }) |terms| {
            const source = try repeated("", chain[0], chain[1], terms);
            defer std.testing.allocator.free(source);
            try std.testing.expectError(Error.ExpressionNestingExceeded, parse(std.testing.allocator, source));
        }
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
