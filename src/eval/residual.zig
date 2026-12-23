const std = @import("std");
const ast = @import("../parse/ast.zig");
const unparse_mod = @import("../parse/unparse.zig");
const compiler_program = @import("../compiler/program.zig");
const checker = @import("../checker/check.zig");
const env = @import("../env/env.zig");
const eval = @import("eval.zig");
const static_bool = @import("../compiler/static_bool.zig");
const types = @import("../env/types.zig");
const value = @import("../env/value.zig");

pub const PartialEvaluation = struct {
    value: value.Value,
    residual: []u8,
    state: eval.EvalState,

    pub fn deinit(self: *PartialEvaluation) void {
        const allocator = self.state.allocator;
        self.value.deinit(allocator);
        allocator.free(self.residual);
        self.state.deinit();
    }
};

pub fn residualize(
    allocator: std.mem.Allocator,
    program: *const compiler_program.Program,
    state: *const eval.EvalState,
) ![]u8 {
    var bindings = try static_bool.Bindings.init(allocator, program, false);
    defer bindings.deinit(allocator);
    var ctx = ResidualCtx{
        .program = program,
        .bindings = &bindings,
        .state = state,
    };
    var writer = unparse_mod.Writer{
        .allocator = allocator,
        .tree = &program.ast,
        .override = overrideNode,
        .override_ctx = @ptrCast(&ctx),
    };
    errdefer writer.buffer.deinit(allocator);
    try writer.writeNode(program.ast.root.?, 0, .none);
    return writer.buffer.toOwnedSlice(allocator);
}

/// Evaluates what the activation knows and writes the rest as an expression.
pub fn partialEvaluate(
    allocator: std.mem.Allocator,
    program: *const compiler_program.Program,
    activation: *const eval.Activation,
) env.EvalError!PartialEvaluation {
    var tracked = try eval.evalTracked(allocator, program, activation);
    errdefer tracked.deinit();

    return .{
        .value = tracked.value,
        .residual = try residualize(allocator, program, &tracked.state),
        .state = tracked.state,
    };
}

/// Writes `dyn(literal)`, which the checker accepts wherever the expression
/// that the literal replaces compiled. False, and nothing written, for a value
/// without a literal form.
fn appendDynLiteral(ctx: *const ResidualCtx, writer: *unparse_mod.Writer, known: value.Value) std.mem.Allocator.Error!bool {
    const checkpoint = writer.buffer.items.len;
    // Absolute, so that no function of the container takes its place.
    const container = ctx.program.env.container;
    try writer.buffer.appendSlice(writer.allocator, if (container != null and container.?.len != 0) ".dyn(" else "dyn(");
    if (!try writer.appendValueLiteral(known)) {
        writer.buffer.items.len = checkpoint;
        return false;
    }
    try writer.buffer.append(writer.allocator, ')');
    return true;
}

const ResidualCtx = struct {
    program: *const compiler_program.Program,
    bindings: *const static_bool.Bindings,
    state: *const eval.EvalState,

    /// Whether the tree shows that the checker gives the node at `index` the
    /// type that it gives a literal of `known`. A plain literal then compiles
    /// there and resolves every function as the node did.
    fn showsType(
        self: *const ResidualCtx,
        allocator: std.mem.Allocator,
        index: ast.Index,
        known: value.Value,
    ) std.mem.Allocator.Error!bool {
        if (try self.declaredType(allocator, index)) |ty| return hasType(self.program.env, ty, known);
        const tree = &self.program.ast;
        return switch (tree.node(index).data) {
            // Written as the source has it, when every element is shown.
            .list => |range| {
                if (known != .list or known.list.items.len != range.len) return false;
                for (tree.list_items.items[range.start..][0..range.len], known.list.items) |item, element| {
                    if (item.optional or !try self.showsType(allocator, item.value, element)) return false;
                }
                return true;
            },
            .map => |range| {
                if (known != .map or known.map.items.len != range.len) return false;
                for (tree.map_entries.items[range.start..][0..range.len], known.map.items) |entry, element| {
                    if (entry.optional or !try self.showsType(allocator, entry.key, element.key) or
                        !try self.showsType(allocator, entry.value, element.value)) return false;
                }
                return true;
            },
            // Operands of a shown type give a result of a shown type.
            .binary => |binary| try self.operandShowsType(allocator, binary.left) and
                try self.operandShowsType(allocator, binary.right),
            .unary => |unary| self.operandShowsType(allocator, unary.expr),
            .conditional => |conditional| try self.showsType(allocator, conditional.then_expr, known) and
                try self.showsType(allocator, conditional.else_expr, known),
            // A type such as `int` names itself.
            .ident, .select => known == .type_name,
            else => false,
        };
    }

    fn operandShowsType(self: *const ResidualCtx, allocator: std.mem.Allocator, index: ast.Index) std.mem.Allocator.Error!bool {
        const known = self.state.get(index) orelse return false;
        return self.showsType(allocator, index, known.*);
    }

    /// The type that the checker gave the node, when a declaration or a
    /// literal states it. Null when only the checker's inference knows it.
    fn declaredType(self: *const ResidualCtx, allocator: std.mem.Allocator, index: ast.Index) std.mem.Allocator.Error!?types.TypeRef {
        const environment = self.program.env;
        const builtins = environment.types.builtins;
        const tree = &self.program.ast;
        if (self.bindings.sources.get(index)) |source| return self.declaredType(allocator, source);
        switch (tree.node(index).data) {
            .literal_int => return builtins.int_type,
            .literal_uint => return builtins.uint_type,
            .literal_double => return builtins.double_type,
            .literal_string => return builtins.string_type,
            .literal_bytes => return builtins.bytes_type,
            .literal_bool => return builtins.bool_type,
            .literal_null => return builtins.null_type,
            .ident => |name_ref| {
                if (self.bindings.binds(index)) return null;
                if (name_ref.segments.len != 1) return null;
                const name = tree.strings.get(tree.name_segments.items[name_ref.segments.start]);
                return self.nameType(allocator, name, name_ref.absolute);
            },
            .select => |select| {
                var qualified: std.ArrayListUnmanaged(u8) = .empty;
                defer qualified.deinit(allocator);
                var absolute = false;
                if (!select.optional and try eval.appendQualifiedName(allocator, tree, index, &qualified, &absolute)) {
                    if (try self.nameType(allocator, qualified.items, absolute)) |ty| return ty;
                }
                if (select.optional) return null;
                const target = try self.declaredType(allocator, select.target) orelse return null;
                return switch (environment.types.spec(target)) {
                    .map => |map| map.value,
                    .message => |name| {
                        const desc = environment.lookupMessage(name) orelse return null;
                        const field = desc.lookupField(tree.strings.get(select.field)) orelse return null;
                        return field.ty;
                    },
                    .dyn => builtins.dyn_type,
                    else => null,
                };
            },
            .index => |access| {
                if (access.optional) return null;
                const target = try self.declaredType(allocator, access.target) orelse return null;
                return switch (environment.types.spec(target)) {
                    .list => |element| element,
                    .map => |map| map.value,
                    .dyn => builtins.dyn_type,
                    else => null,
                };
            },
            .unary => |unary| {
                if (self.program.operator_resolution.items[@intFromEnum(index)]) |ref| return environment.overloadAt(ref).result;
                return if (unary.op == .logical_not) builtins.bool_type else self.declaredType(allocator, unary.expr);
            },
            .binary => |binary| {
                if (self.program.operator_resolution.items[@intFromEnum(index)]) |ref| return environment.overloadAt(ref).result;
                switch (binary.op) {
                    .logical_or, .logical_and, .less, .less_equal, .greater, .greater_equal, .equal, .not_equal, .in_set => return builtins.bool_type,
                    .add, .subtract, .multiply, .divide, .remainder => return null,
                }
            },
            .conditional => |conditional| {
                const then_type = try self.declaredType(allocator, conditional.then_expr) orelse return null;
                const else_type = try self.declaredType(allocator, conditional.else_expr) orelse return null;
                return if (then_type == else_type) then_type else builtins.dyn_type;
            },
            .call => |call| return self.callType(allocator, index, null, call.args),
            .receiver_call => |call| return self.callType(allocator, index, call.target, call.args),
            .list, .map, .message => return null,
        }
    }

    fn nameType(
        self: *const ResidualCtx,
        allocator: std.mem.Allocator,
        name: []const u8,
        absolute: bool,
    ) std.mem.Allocator.Error!?types.TypeRef {
        const environment = self.program.env;
        if (try environment.lookupVarScoped(allocator, name, absolute)) |ty| return ty;
        const constant = try environment.lookupConstScoped(allocator, name, absolute) orelse return null;
        return constant.ty;
    }

    fn callType(
        self: *const ResidualCtx,
        allocator: std.mem.Allocator,
        index: ast.Index,
        target: ?ast.Index,
        range: ast.Range,
    ) std.mem.Allocator.Error!?types.TypeRef {
        const environment = self.program.env;
        switch (self.program.call_resolution.items[@intFromEnum(index)]) {
            .custom => |resolved| return environment.overloadAt(resolved.ref).result,
            .enum_ctor => |ty| return ty,
            .macro => |macro| {
                const args = self.program.ast.expr_ranges.items[range.start..][0..range.len];
                return switch (macro) {
                    .has, .all, .exists, .exists_one => environment.types.builtins.bool_type,
                    // The body gives the type.
                    .bind, .block => self.declaredType(allocator, args[args.len - 1]),
                    else => null,
                };
            },
            // The matcher gets the argument types that the tree states and
            // `dyn` for the others, which fixes the result of a conversion.
            .dynamic => |resolved| {
                var params: std.ArrayListUnmanaged(types.TypeRef) = .empty;
                defer params.deinit(allocator);
                if (resolved.receiver_style) {
                    const receiver = target orelse return null;
                    try params.append(allocator, try self.declaredType(allocator, receiver) orelse environment.types.builtins.dyn_type);
                }
                for (self.program.ast.expr_ranges.items[range.start..][0..range.len]) |arg| {
                    try params.append(allocator, try self.declaredType(allocator, arg) orelse environment.types.builtins.dyn_type);
                }
                return environment.dynamicFunctionAt(resolved.ref).match(environment, params.items);
            },
            .none, .iter_var, .block_index => return null,
        }
    }
};

/// Whether the checker gives a literal of `known` a type that fits `ty`. An
/// empty list or map has no element type, and `dyn` is no literal's type.
fn hasType(environment: *const env.Env, ty: types.TypeRef, known: value.Value) bool {
    return switch (environment.types.spec(ty)) {
        .null_type => known == .null,
        .bool => known == .bool,
        .int => known == .int,
        .uint => known == .uint,
        .double => known == .double,
        .string => known == .string,
        .bytes => known == .bytes,
        .type_type => known == .type_name,
        .list => |element| {
            if (known != .list or known.list.items.len == 0) return false;
            for (known.list.items) |item| if (!hasType(environment, element, item)) return false;
            return true;
        },
        .map => |map| {
            if (known != .map or known.map.items.len == 0) return false;
            for (known.map.items) |entry| {
                if (!hasType(environment, map.key, entry.key) or !hasType(environment, map.value, entry.value)) return false;
            }
            return true;
        },
        .wrapper => |inner| hasType(environment, inner, known),
        .message => |name| switch (known) {
            .message => |message| std.mem.eql(u8, name, message.name),
            .timestamp => ty == environment.types.builtins.timestamp_type,
            .duration => ty == environment.types.builtins.duration_type,
            else => false,
        },
        .enum_type => |name| known == .enum_value and std.mem.eql(u8, name, known.enum_value.type_name),
        .abstract => |abstract| {
            if (abstract.params.len != 1 or known != .optional) return false;
            const inner = known.optional.value orelse return false;
            return hasType(environment, abstract.params[0], inner.*);
        },
        .dyn, .type_param, .host_scalar => false,
    };
}

fn overrideNode(
    ctx_ptr: *anyopaque,
    writer: *unparse_mod.Writer,
    index: ast.Index,
    parent_prec: u8,
    pos: unparse_mod.Position,
) std.mem.Allocator.Error!bool {
    const ctx: *ResidualCtx = @ptrCast(@alignCast(ctx_ptr));

    // If we have a known value for this node, emit it as a literal.
    if (ctx.state.get(index)) |known| {
        if (try ctx.showsType(writer.allocator, index, known.*)) {
            if (try writer.appendValueOperand(known.*, parent_prec, pos)) return true;
        } else if (try appendDynLiteral(ctx, writer, known.*)) return true;
    }

    // Try simplification rewrites.
    const node = writer.tree.node(index);
    switch (node.data) {
        .binary => |binary| switch (binary.op) {
            .logical_or => {
                if (knownBool(ctx.state, binary.left)) |known| {
                    if (known) {
                        try writer.buffer.appendSlice(writer.allocator, "true");
                        return true;
                    }
                    return writeAlone(ctx, writer, binary.right, parent_prec, pos);
                }
                if (knownBool(ctx.state, binary.right)) |known| {
                    if (known) {
                        try writer.buffer.appendSlice(writer.allocator, "true");
                        return true;
                    }
                    return writeAlone(ctx, writer, binary.left, parent_prec, pos);
                }
            },
            .logical_and => {
                if (knownBool(ctx.state, binary.left)) |known| {
                    if (!known) {
                        try writer.buffer.appendSlice(writer.allocator, "false");
                        return true;
                    }
                    return writeAlone(ctx, writer, binary.right, parent_prec, pos);
                }
                if (knownBool(ctx.state, binary.right)) |known| {
                    if (!known) {
                        try writer.buffer.appendSlice(writer.allocator, "false");
                        return true;
                    }
                    return writeAlone(ctx, writer, binary.left, parent_prec, pos);
                }
            },
            .in_set => if (ctx.program.operator_resolution.items[@intFromEnum(index)] == null and knownEmptyList(ctx.state, binary.right) and
                try static_bool.cannotFail(writer.allocator, ctx.program, ctx.bindings, binary.left))
            {
                try writer.buffer.appendSlice(writer.allocator, "false");
                return true;
            },
            else => {},
        },
        .conditional => |conditional| {
            if (knownBool(ctx.state, conditional.condition)) |known| {
                try writer.writeNode(if (known) conditional.then_expr else conditional.else_expr, parent_prec, pos);
                return true;
            }
        },
        else => {},
    }
    return false;
}

/// Writes the other operand of `&&` or `||` in place of the operator, which
/// drops the operator's bool check. False, and nothing written, when the
/// operand could then give a value that is not a bool.
fn writeAlone(
    ctx: *const ResidualCtx,
    writer: *unparse_mod.Writer,
    operand: ast.Index,
    parent_prec: u8,
    pos: unparse_mod.Position,
) std.mem.Allocator.Error!bool {
    if (!try static_bool.isStaticBool(writer.allocator, ctx.program, ctx.bindings, operand)) return false;
    try writer.writeNode(operand, parent_prec, pos);
    return true;
}

fn knownBool(state: *const eval.EvalState, index: ast.Index) ?bool {
    const known = state.get(index) orelse return null;
    return switch (known.*) {
        .bool => |v| v,
        else => null,
    };
}

fn knownEmptyList(state: *const eval.EvalState, index: ast.Index) bool {
    const known = state.get(index) orelse return false;
    return switch (known.*) {
        .list => |items| items.items.len == 0,
        else => false,
    };
}

test "residualize produces correct residual expressions" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.int_type);
    try environment.addVarTyped("y", environment.types.builtins.bool_type);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        .{ .expr = "x", .unknowns = &.{"x"}, .expected_residual = "x" },
        .{ .expr = "true && x == 1", .unknowns = &.{"x"}, .expected_residual = "x == 1" },
        .{ .expr = "[1 + 1, x]", .unknowns = &.{"x"}, .expected_residual = "[2, x]" },
        .{ .expr = "false || x == 0", .unknowns = &.{"x"}, .expected_residual = "x == 0" },
        .{ .expr = "true || x == 0", .unknowns = &.{"x"}, .expected_residual = "true" },
        .{ .expr = "false && x == 0", .unknowns = &.{"x"}, .expected_residual = "false" },
        .{ .expr = "x > 0 && y", .unknowns = &.{ "x", "y" }, .expected_residual = "x > 0 && y" },
        .{ .expr = "true && x > 0 && true", .unknowns = &.{"x"}, .expected_residual = "x > 0" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| {
            try activation.addUnknownVariable(u);
        }

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "partialEvaluate returns result state and residual" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.int_type);

    var program = try checker.compile(std.testing.allocator, &environment, "(1 < 2) ? x : 9");
    defer program.deinit();

    var activation = eval.Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.addUnknownVariable("x");

    var partial_eval = try partialEvaluate(std.testing.allocator, &program, &activation);
    defer partial_eval.deinit();

    try std.testing.expect(partial_eval.value == .unknown);
    try std.testing.expectEqualStrings("x", partial_eval.residual);
}
test "partialEvaluate with fully known expression returns value" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var program = try checker.compile(std.testing.allocator, &environment, "1 + 2 == 3");
    defer program.deinit();

    var activation = eval.Activation.init(std.testing.allocator);
    defer activation.deinit();

    var partial_eval = try partialEvaluate(std.testing.allocator, &program, &activation);
    defer partial_eval.deinit();

    try std.testing.expect(partial_eval.value == .bool);
    try std.testing.expectEqual(true, partial_eval.value.bool);
    try std.testing.expectEqualStrings("true", partial_eval.residual);
}

test "residualize logical AND pruning" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.bool_type);
    try environment.addVarTyped("y", environment.types.builtins.bool_type);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        // true && x => x
        .{ .expr = "true && x", .unknowns = &.{"x"}, .expected_residual = "x" },
        // false && x => false
        .{ .expr = "false && x", .unknowns = &.{"x"}, .expected_residual = "false" },
        // x && true => x
        .{ .expr = "x && true", .unknowns = &.{"x"}, .expected_residual = "x" },
        // x && false => false
        .{ .expr = "x && false", .unknowns = &.{"x"}, .expected_residual = "false" },
        // both unknown => preserved
        .{ .expr = "x && y", .unknowns = &.{ "x", "y" }, .expected_residual = "x && y" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize logical OR pruning" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.bool_type);
    try environment.addVarTyped("y", environment.types.builtins.bool_type);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        // true || x => true
        .{ .expr = "true || x", .unknowns = &.{"x"}, .expected_residual = "true" },
        // false || x => x
        .{ .expr = "false || x", .unknowns = &.{"x"}, .expected_residual = "x" },
        // x || true => true
        .{ .expr = "x || true", .unknowns = &.{"x"}, .expected_residual = "true" },
        // x || false => x
        .{ .expr = "x || false", .unknowns = &.{"x"}, .expected_residual = "x" },
        // both unknown => preserved
        .{ .expr = "x || y", .unknowns = &.{ "x", "y" }, .expected_residual = "x || y" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize chained logical with mixed known/unknown" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.int_type);
    try environment.addVarTyped("y", environment.types.builtins.bool_type);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        // true && x > 0 && true => x > 0
        .{ .expr = "true && x > 0 && true", .unknowns = &.{"x"}, .expected_residual = "x > 0" },
        // false && x > 0 && true => false
        .{ .expr = "false && x > 0 && true", .unknowns = &.{"x"}, .expected_residual = "false" },
        // true || x > 0 || false => true
        .{ .expr = "true || y || false", .unknowns = &.{"y"}, .expected_residual = "true" },
        // false || y || false => y
        .{ .expr = "false || y || false", .unknowns = &.{"y"}, .expected_residual = "y" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize fully known expressions fold to literals" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const cases = [_]struct {
        expr: []const u8,
        expected_residual: []const u8,
    }{
        .{ .expr = "1 + 2", .expected_residual = "3" },
        .{ .expr = "10 - 3", .expected_residual = "7" },
        .{ .expr = "2 * 3", .expected_residual = "6" },
        .{ .expr = "true && false", .expected_residual = "false" },
        .{ .expr = "true || false", .expected_residual = "true" },
        .{ .expr = "!true", .expected_residual = "false" },
        .{ .expr = "1 == 1", .expected_residual = "true" },
        .{ .expr = "1 != 2", .expected_residual = "true" },
        .{ .expr = "3 > 2", .expected_residual = "true" },
        .{ .expr = "2 < 3", .expected_residual = "true" },
        .{ .expr = "'hello' + ' ' + 'world'", .expected_residual = "\"hello world\"" },
        .{ .expr = "[1, 2, 3]", .expected_residual = "[1, 2, 3]" },
        .{ .expr = "{'a': 1}", .expected_residual = "{\"a\": 1}" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize arithmetic with unknowns preserved" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.int_type);
    try environment.addVarTyped("y", environment.types.builtins.int_type);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        .{ .expr = "x + 1", .unknowns = &.{"x"}, .expected_residual = "x + 1" },
        .{ .expr = "x - 1", .unknowns = &.{"x"}, .expected_residual = "x - 1" },
        .{ .expr = "x * 2", .unknowns = &.{"x"}, .expected_residual = "x * 2" },
        .{ .expr = "x / 2", .unknowns = &.{"x"}, .expected_residual = "x / 2" },
        .{ .expr = "x % 3", .unknowns = &.{"x"}, .expected_residual = "x % 3" },
        .{ .expr = "x + y", .unknowns = &.{ "x", "y" }, .expected_residual = "x + y" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize comparisons with unknowns" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.int_type);
    try environment.addVarTyped("y", environment.types.builtins.int_type);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        .{ .expr = "x > 5", .unknowns = &.{"x"}, .expected_residual = "x > 5" },
        .{ .expr = "x < 5", .unknowns = &.{"x"}, .expected_residual = "x < 5" },
        .{ .expr = "x >= 5", .unknowns = &.{"x"}, .expected_residual = "x >= 5" },
        .{ .expr = "x <= 5", .unknowns = &.{"x"}, .expected_residual = "x <= 5" },
        .{ .expr = "x == 5", .unknowns = &.{"x"}, .expected_residual = "x == 5" },
        .{ .expr = "x != 5", .unknowns = &.{"x"}, .expected_residual = "x != 5" },
        .{ .expr = "x == y", .unknowns = &.{ "x", "y" }, .expected_residual = "x == y" },
        .{ .expr = "x > y", .unknowns = &.{ "x", "y" }, .expected_residual = "x > y" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize ternary/conditional with unknowns" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.bool_type);
    try environment.addVarTyped("a", environment.types.builtins.int_type);
    try environment.addVarTyped("b", environment.types.builtins.int_type);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        // known true condition => then branch
        .{ .expr = "true ? a : b", .unknowns = &.{ "a", "b" }, .expected_residual = "a" },
        // known false condition => else branch
        .{ .expr = "false ? a : b", .unknowns = &.{ "a", "b" }, .expected_residual = "b" },
        // unknown condition, both branches unknown => full ternary
        .{ .expr = "x ? a : b", .unknowns = &.{ "x", "a", "b" }, .expected_residual = "x ? a : b" },
        // unknown condition, known branches => ternary with literals
        .{ .expr = "x ? 1 : 2", .unknowns = &.{"x"}, .expected_residual = "x ? 1 : 2" },
        // computed known condition => folds
        .{ .expr = "(1 < 2) ? a : b", .unknowns = &.{ "a", "b" }, .expected_residual = "a" },
        .{ .expr = "(1 > 2) ? a : b", .unknowns = &.{ "a", "b" }, .expected_residual = "b" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize select on unknown (dyn type)" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.dyn_type);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        .{ .expr = "x.field", .unknowns = &.{"x"}, .expected_residual = "x.field" },
        .{ .expr = "x.a.b", .unknowns = &.{"x"}, .expected_residual = "x.a.b" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize function calls with unknown args" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("s", environment.types.builtins.string_type);
    const list_int = try environment.types.listOf(environment.types.builtins.int_type);
    try environment.addVarTyped("lst", list_int);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        // size() as receiver call on unknown string
        .{ .expr = "s.size()", .unknowns = &.{"s"}, .expected_residual = "s.size()" },
        // size() on unknown list
        .{ .expr = "lst.size()", .unknowns = &.{"lst"}, .expected_residual = "lst.size()" },
        // contains() with unknown receiver
        .{ .expr = "s.contains('x')", .unknowns = &.{"s"}, .expected_residual = "s.contains(\"x\")" },
        // startsWith() with unknown receiver
        .{ .expr = "s.startsWith('pre')", .unknowns = &.{"s"}, .expected_residual = "s.startsWith(\"pre\")" },
        // size() on known string => folds to literal
        .{ .expr = "size('hello')", .unknowns = &.{}, .expected_residual = "5" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize nested logical with multiple unknowns" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.bool_type);
    try environment.addVarTyped("y", environment.types.builtins.bool_type);
    try environment.addVarTyped("z", environment.types.builtins.bool_type);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        // (x || y) && z, all unknown
        .{ .expr = "(x || y) && z", .unknowns = &.{ "x", "y", "z" }, .expected_residual = "(x || y) && z" },
        // (x && y) || z, all unknown
        .{ .expr = "(x && y) || z", .unknowns = &.{ "x", "y", "z" }, .expected_residual = "x && y || z" },
        // x || (y && z), all unknown
        .{ .expr = "x || (y && z)", .unknowns = &.{ "x", "y", "z" }, .expected_residual = "x || y && z" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize unary operators with unknowns" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.bool_type);
    try environment.addVarTyped("n", environment.types.builtins.int_type);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        .{ .expr = "!x", .unknowns = &.{"x"}, .expected_residual = "!x" },
        .{ .expr = "-n", .unknowns = &.{"n"}, .expected_residual = "-n" },
        // known values fold
        .{ .expr = "!true", .unknowns = &.{}, .expected_residual = "false" },
        .{ .expr = "-5", .unknowns = &.{}, .expected_residual = "-5" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize list and map with unknown elements" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.int_type);
    try environment.addVarTyped("y", environment.types.builtins.int_type);
    try environment.addVarTyped("s", environment.types.builtins.string_type);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        // list with mixed known/unknown
        .{ .expr = "[1, x, 3]", .unknowns = &.{"x"}, .expected_residual = "[1, x, 3]" },
        // list all unknown
        .{ .expr = "[x, y]", .unknowns = &.{ "x", "y" }, .expected_residual = "[x, y]" },
        // known subexpression in list folds
        .{ .expr = "[1 + 1, x]", .unknowns = &.{"x"}, .expected_residual = "[2, x]" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize index access on unknown" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const list_int = try environment.types.listOf(environment.types.builtins.int_type);
    try environment.addVarTyped("lst", list_int);
    const map_type = try environment.types.mapOf(
        environment.types.builtins.string_type,
        environment.types.builtins.int_type,
    );
    try environment.addVarTyped("m", map_type);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        .{ .expr = "lst[0]", .unknowns = &.{"lst"}, .expected_residual = "lst[0]" },
        .{ .expr = "m['key']", .unknowns = &.{"m"}, .expected_residual = "m[\"key\"]" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize string literals and escaping" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("s", environment.types.builtins.string_type);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        // known string literal
        .{ .expr = "'hello'", .unknowns = &.{}, .expected_residual = "\"hello\"" },
        // string concat with unknown
        .{ .expr = "s + 'world'", .unknowns = &.{"s"}, .expected_residual = "s + \"world\"" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize precedence and parentheses" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("a", environment.types.builtins.int_type);
    try environment.addVarTyped("b", environment.types.builtins.int_type);
    try environment.addVarTyped("c", environment.types.builtins.int_type);
    try environment.addVarTyped("x", environment.types.builtins.bool_type);
    try environment.addVarTyped("y", environment.types.builtins.bool_type);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        // multiplication has higher precedence than addition => no parens needed
        .{ .expr = "a + b * c", .unknowns = &.{ "a", "b", "c" }, .expected_residual = "a + b * c" },
        // explicit grouping preserved when needed
        .{ .expr = "(a + b) * c", .unknowns = &.{ "a", "b", "c" }, .expected_residual = "(a + b) * c" },
        // OR has lower precedence than AND => parens on OR when inside AND
        .{ .expr = "(x || y) && x", .unknowns = &.{ "x", "y" }, .expected_residual = "(x || y) && x" },
        // AND inside OR doesn't need parens
        .{ .expr = "x && y || x", .unknowns = &.{ "x", "y" }, .expected_residual = "x && y || x" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize with known variable values" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.int_type);
    try environment.addVarTyped("y", environment.types.builtins.int_type);
    try environment.addVarTyped("z", environment.types.builtins.int_type);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        known_vars: []const struct { name: []const u8, val: value.Value },
        expected_residual: []const u8,
    }{
        // x known=5, y unknown => 5 + y
        .{
            .expr = "x + y",
            .unknowns = &.{"y"},
            .known_vars = &.{.{ .name = "x", .val = .{ .int = 5 } }},
            .expected_residual = "5 + y",
        },
        // all known => literal
        .{
            .expr = "x + y",
            .unknowns = &.{},
            .known_vars = &.{
                .{ .name = "x", .val = .{ .int = 3 } },
                .{ .name = "y", .val = .{ .int = 7 } },
            },
            .expected_residual = "10",
        },
        // known variable in comparison
        .{
            .expr = "x > y",
            .unknowns = &.{"y"},
            .known_vars = &.{.{ .name = "x", .val = .{ .int = 10 } }},
            .expected_residual = "10 > y",
        },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);
        for (case.known_vars) |kv| try activation.put(kv.name, kv.val);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize double and uint literals" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.double_type);
    try environment.addVarTyped("u", environment.types.builtins.uint_type);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        // known double
        .{ .expr = "1.5 + 2.5", .unknowns = &.{}, .expected_residual = "4.0" },
        // unknown double in arithmetic
        .{ .expr = "x + 1.0", .unknowns = &.{"x"}, .expected_residual = "x + 1.0" },
        // known uint
        .{ .expr = "1u + 2u", .unknowns = &.{}, .expected_residual = "3u" },
        // unknown uint
        .{ .expr = "u + 1u", .unknowns = &.{"u"}, .expected_residual = "u + 1u" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize null literal" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.dyn_type);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        .{ .expr = "null", .unknowns = &.{}, .expected_residual = "null" },
        .{ .expr = "x == null", .unknowns = &.{"x"}, .expected_residual = "x == null" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize in operator with unknowns" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.int_type);
    const list_int = try environment.types.listOf(environment.types.builtins.int_type);
    try environment.addVarTyped("lst", list_int);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        // unknown element, known list
        .{ .expr = "x in [1, 2, 3]", .unknowns = &.{"x"}, .expected_residual = "x in [1, 2, 3]" },
        // unknown list
        .{ .expr = "1 in lst", .unknowns = &.{"lst"}, .expected_residual = "1 in lst" },
        // both unknown
        .{ .expr = "x in lst", .unknowns = &.{ "x", "lst" }, .expected_residual = "x in lst" },
        // known element in empty list => false (writeSimplified handles this)
        .{ .expr = "1 in []", .unknowns = &.{}, .expected_residual = "false" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "residualize complex mixed expressions" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.int_type);
    try environment.addVarTyped("y", environment.types.builtins.int_type);
    try environment.addVarTyped("b", environment.types.builtins.bool_type);
    try environment.addVarTyped("s", environment.types.builtins.string_type);

    const cases = [_]struct {
        expr: []const u8,
        unknowns: []const []const u8,
        expected_residual: []const u8,
    }{
        // comparison in logical with partial known
        .{ .expr = "true && x > 0 && y < 10", .unknowns = &.{ "x", "y" }, .expected_residual = "x > 0 && y < 10" },
        // nested arithmetic inside comparison
        .{ .expr = "x + 1 > y - 2", .unknowns = &.{ "x", "y" }, .expected_residual = "x + 1 > y - 2" },
        // conditional with logical condition
        .{ .expr = "b ? x + 1 : y * 2", .unknowns = &.{ "b", "x", "y" }, .expected_residual = "b ? x + 1 : y * 2" },
        // string size in comparison
        .{ .expr = "s.size() > 0", .unknowns = &.{"s"}, .expected_residual = "s.size() > 0" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.unknowns) |u| try activation.addUnknownVariable(u);

        var tracked = try eval.evalTracked(std.testing.allocator, &program, &activation);
        defer tracked.deinit();

        const residual_str = try residualize(std.testing.allocator, &program, &tracked.state);
        defer std.testing.allocator.free(residual_str);

        try std.testing.expectEqualStrings(case.expected_residual, residual_str);
    }
}

test "partialEvaluate unknown vs known result state" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.int_type);
    try environment.addVarTyped("y", environment.types.builtins.int_type);

    // Case 1: partially unknown => value is unknown
    {
        var program = try checker.compile(std.testing.allocator, &environment, "x + 1");
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        try activation.addUnknownVariable("x");

        var partial_eval = try partialEvaluate(std.testing.allocator, &program, &activation);
        defer partial_eval.deinit();

        try std.testing.expect(partial_eval.value == .unknown);
        try std.testing.expectEqualStrings("x + 1", partial_eval.residual);
    }

    // Case 2: all known => concrete value
    {
        var program = try checker.compile(std.testing.allocator, &environment, "x + y");
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        try activation.put("x", .{ .int = 3 });
        try activation.put("y", .{ .int = 7 });

        var partial_eval = try partialEvaluate(std.testing.allocator, &program, &activation);
        defer partial_eval.deinit();

        try std.testing.expect(partial_eval.value == .int);
        try std.testing.expectEqual(@as(i64, 10), partial_eval.value.int);
        try std.testing.expectEqualStrings("10", partial_eval.residual);
    }

    // Case 3: logical short-circuit with known false
    {
        var program = try checker.compile(std.testing.allocator, &environment, "false && x > 0");
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        try activation.addUnknownVariable("x");

        var partial_eval = try partialEvaluate(std.testing.allocator, &program, &activation);
        defer partial_eval.deinit();

        try std.testing.expect(partial_eval.value == .bool);
        try std.testing.expectEqual(false, partial_eval.value.bool);
        try std.testing.expectEqualStrings("false", partial_eval.residual);
    }

    // Case 4: logical short-circuit with known true in OR
    {
        var program = try checker.compile(std.testing.allocator, &environment, "true || x > 0");
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        try activation.addUnknownVariable("x");

        var partial_eval = try partialEvaluate(std.testing.allocator, &program, &activation);
        defer partial_eval.deinit();

        try std.testing.expect(partial_eval.value == .bool);
        try std.testing.expectEqual(true, partial_eval.value.bool);
        try std.testing.expectEqualStrings("true", partial_eval.residual);
    }
}

/// One value of each variable of the equivalence cases.
const Assignment = struct {
    p: bool,
    q: bool,
    r: []const u8,
    n: i64,
    y: value.Value,

    const variables = [_][]const u8{ "p", "q", "r", "n", "y" };

    fn all() [32]Assignment {
        var out: [32]Assignment = undefined;
        for (&out, 0..) |*assignment, i| assignment.* = .{
            .p = i & 1 != 0,
            .q = i & 2 != 0,
            .r = if (i & 4 != 0) "a" else "b",
            .n = if (i & 8 != 0) 3 else -3,
            .y = if (i & 16 != 0) .{ .bool = true } else .{ .string = @constCast("no") },
        };
        return out;
    }

    /// Binds each variable whose bit is not in `unknown`, and marks the rest
    /// unknown.
    fn bind(self: Assignment, activation: *eval.Activation, unknown: usize) !void {
        const values = [_]value.Value{
            .{ .bool = self.p },
            .{ .bool = self.q },
            .{ .string = @constCast(self.r) },
            .{ .int = self.n },
            self.y,
        };
        for (variables, values, 0..) |name, val, i| {
            if (unknown & (@as(usize, 1) << @intCast(i)) == 0) {
                try activation.put(name, val);
            } else {
                try activation.addUnknownVariable(name);
            }
        }
    }
};

const equivalence_cases = [_][]const u8{
    "p && q || !p",
    "(p || q) && r == 'a'",
    "!(p && (q || r == 'a'))",
    "p && (q || r == 'a') && n > 0",
    "true && y",
    "y || false",
    "p && y",
    "!y || p",
    "(p ? y : q) && true",
    "p ? q : r == 'b'",
    "(p ? q : true) && (q ? false : p)",
    "p ? (q ? r : 'c') : 'd'",
    "n - (p ? n - 1 : 0)",
    "-(p ? n : 0 - 4)",
    "(p ? 0 - 5 : n).abs() + (0 - 5).plus(n)",
    "!['a', 'b'].exists(e, e == 'b' && r == 'a')",
    "['a', 'b'].all(e, e != r || p)",
    "['a', 'b'].map(e, e + r)",
    "['a', 'b'].filter(e, p && e == r || q)",
    "[1, 2].exists(i, [1, 2].all(j, i != j || p && j == 2))",
    "['x', r].exists_one(e, e == 'a')",
    "[p, q].all(e, e || r == 'a')",
    "cel.bind(v, r == 'a', v && p || !v)",
    "cel.bind(v, ['a', 'b'], v.exists(e, e == r && q))",
    "optional.of(n).optMap(v, v - (0 - n)).value() > 0 || p",
    "p || 1 / (n - n) > 0",
    "[r, 'é\\n'].exists(e, e == 'é\\n') && q",
    // `users` holds no 'b', so these fail for half of the assignments.
    "!(users[r] in [])",
    "!(users[r] in [true].filter(e, false))",
    "cel.bind(v, users[r], q)",
    "cel.bind(v, users[r], q) && p",
    "cel.block([users[r]], q)",
    "cel.block([users[r], cel.index(0)], n > 0)",
    "r.startsWith(string([0 - 2, 0].filter(e, p)[0 + n]))",
    "p || y == 'no'",
    "p || y + 'x' == r",
    "[n, n].filter(e, p)[0 - 2] in [n]",
    "[[n].filter(e, p), [n]][0].size() == 0 && q",
    "{r: n}.filter(k, p).size() == 0 || [q].filter(e, e)[n]",
    "cel.bind(dyn, 1, y == 'no' || p)",
    "cel.bind(k, n, k + 1) > 0 || p",
    "cel.block([n], cel.index(0) + 1) > 0 || p",
    "size([r, r]) + size(r) + int('1') > n && q",
};


fn equivalenceEnvironment() !env.Env {
    const Receivers = struct {
        fn abs(_: std.mem.Allocator, args: []const value.Value) env.EvalError!value.Value {
            return .{ .int = @intCast(@abs(args[0].int)) };
        }
        fn plus(_: std.mem.Allocator, args: []const value.Value) env.EvalError!value.Value {
            return .{ .int = args[0].int + args[1].int };
        }
    };
    var environment = try env.Env.initDefault(std.testing.allocator);
    errdefer environment.deinit();
    const b = environment.types.builtins;
    try environment.addVarTyped("p", b.bool_type);
    try environment.addVarTyped("q", b.bool_type);
    try environment.addVarTyped("r", b.string_type);
    try environment.addVarTyped("n", b.int_type);
    try environment.addVarTyped("y", b.dyn_type);
    var users = [_]value.MapEntry{.{ .key = .{ .string = @constCast("a") }, .value = .{ .bool = true } }};
    try environment.addConst(
        "users",
        try environment.types.mapOf(b.string_type, b.bool_type),
        try (value.Value{ .map = .fromOwnedSlice(&users) }).clone(std.testing.allocator),
    );
    _ = try environment.addFunction("abs", true, &.{b.int_type}, b.int_type, Receivers.abs);
    _ = try environment.addFunction("plus", true, &.{ b.int_type, b.int_type }, b.int_type, Receivers.plus);
    return environment;
}

/// The result of an evaluation, or the error that it gave.
const Outcome = union(enum) {
    value: value.Value,
    err: env.EvalError,

    fn of(program: *const compiler_program.Program, activation: *const eval.Activation) Outcome {
        if (eval.eval(std.testing.allocator, program, activation)) |result| {
            return .{ .value = result };
        } else |err| return .{ .err = err };
    }

    fn deinit(self: *Outcome) void {
        if (self.* == .value) self.value.deinit(std.testing.allocator);
    }

    fn expectEqual(expected: Outcome, actual: Outcome) !void {
        switch (expected) {
            .err => |err| try std.testing.expectEqual(Outcome{ .err = err }, actual),
            .value => |val| {
                try std.testing.expect(actual == .value);
                try std.testing.expect(val.eql(actual.value));
            },
        }
    }
};

/// Evaluates `program` as `expected` under every assignment.
fn expectEquivalent(expected: *const compiler_program.Program, program: *const compiler_program.Program) !void {
    for (Assignment.all()) |assignment| {
        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        try assignment.bind(&activation, 0);
        var want = Outcome.of(expected, &activation);
        defer want.deinit();
        var got = Outcome.of(program, &activation);
        defer got.deinit();
        try want.expectEqual(got);
    }
}

test "a residual decides as the original under every assignment of the unknowns" {
    const allocator = std.testing.allocator;
    var environment = try equivalenceEnvironment();
    defer environment.deinit();

    for (equivalence_cases) |expr| {
        errdefer std.debug.print("expression: {s}\n", .{expr});
        var program = try checker.compile(allocator, &environment, expr);
        defer program.deinit();
        for (Assignment.all()) |assignment| {
            for (1..1 << Assignment.variables.len) |unknown| {
                errdefer std.debug.print("expression: {s}, unknown mask: {d}, {any}\n", .{ expr, unknown, assignment });
                var full = eval.Activation.init(allocator);
                defer full.deinit();
                try assignment.bind(&full, 0);
                var want = Outcome.of(&program, &full);
                defer want.deinit();

                var partly = eval.Activation.init(allocator);
                defer partly.deinit();
                try assignment.bind(&partly, unknown);
                var partial_result = partialEvaluate(allocator, &program, &partly) catch |err| {
                    // An error that no unknown can change.
                    try want.expectEqual(.{ .err = err });
                    continue;
                };
                defer partial_result.deinit();
                errdefer std.debug.print("residual: {s}\n", .{partial_result.residual});

                var residual = try checker.compile(allocator, &environment, partial_result.residual);
                defer residual.deinit();
                var got = Outcome.of(&residual, &full);
                defer got.deinit();
                try want.expectEqual(got);
            }
        }
    }
}

test "unparsed text decides as the original" {
    var environment = try equivalenceEnvironment();
    defer environment.deinit();
    for (equivalence_cases) |expr| {
        errdefer std.debug.print("expression: {s}\n", .{expr});
        var program = try checker.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        const text = try unparse_mod.unparse(std.testing.allocator, &program.ast);
        defer std.testing.allocator.free(text);
        var again = try checker.compile(std.testing.allocator, &environment, text);
        defer again.deinit();
        try expectEquivalent(&program, &again);
    }
}

fn expectResidual(environment: *env.Env, activation: *const eval.Activation, expr: []const u8, expected: []const u8) !void {
    var program = try checker.compile(std.testing.allocator, environment, expr);
    defer program.deinit();
    var result = try partialEvaluate(std.testing.allocator, &program, activation);
    defer result.deinit();
    try std.testing.expectEqualStrings(expected, result.residual);
}

test "pruning keeps the parentheses that the grammar needs" {
    var environment = try equivalenceEnvironment();
    defer environment.deinit();
    var activation = eval.Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.put("p", .{ .bool = true });
    try activation.put("q", .{ .bool = false });
    try activation.addUnknownVariable("r");
    try activation.addUnknownVariable("n");

    for ([_][2][]const u8{
        .{ "p && (r == 'a' || r == 'b') && n > 0", "(r == \"a\" || r == \"b\") && n > 0" },
        .{ "!(p && (r == 'a' || r == 'b'))", "!(r == \"a\" || r == \"b\")" },
        .{ "n - (p ? n - 1 : 0)", "n - (n - 1)" },
        .{ "(q ? 1 : n + 1) * 2", "(n + 1) * 2" },
        .{ "(0 - 5).plus(n)", "(-5).plus(n)" },
        .{ "n - (0 - 5)", "n - -5" },
    }) |case| try expectResidual(&environment, &activation, case[0], case[1]);
}

test "a comprehension body keeps the values that differ between iterations" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    try environment.addVarTyped("restricted", b.bool_type);
    try environment.addVarTyped("roles", try environment.types.listOf(b.string_type));
    var activation = eval.Activation.init(std.testing.allocator);
    defer activation.deinit();
    var roles = [_]value.Value{ .{ .string = @constCast("eng") }, .{ .string = @constCast("contractor") } };
    try activation.put("roles", .{ .list = .fromOwnedSlice(&roles) });
    try activation.addUnknownVariable("restricted");

    // Only one iteration evaluates `restricted`, and only the other one gives
    // the `&&` a known value.
    try expectResidual(
        &environment,
        &activation,
        "!roles.exists(r, r == 'contractor' && restricted)",
        "![\"eng\", \"contractor\"].exists(r, r == \"contractor\" && restricted)",
    );
}

test "a literal whose type the tree does not show is written as dyn" {
    const Pick = struct {
        fn ofString(_: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
            return .{ .bool = false };
        }
        fn ofInt(_: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
            return .{ .bool = true };
        }
        fn join(_: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
            return .{ .bool = true };
        }
    };
    var environment = try equivalenceEnvironment();
    defer environment.deinit();
    const b = environment.types.builtins;
    _ = try environment.addFunction("pick", false, &.{b.string_type}, b.bool_type, Pick.ofString);
    _ = try environment.addFunction("pick", false, &.{b.int_type}, b.bool_type, Pick.ofInt);
    _ = try environment.addFunction("@op_add", false, &.{ b.string_type, b.int_type }, b.bool_type, Pick.join);
    _ = try environment.addFunction("@op_add", false, &.{ b.string_type, b.bool_type }, b.bool_type, Pick.join);
    _ = try environment.addFunction("pair", false, &.{ b.string_type, b.bool_type }, b.bool_type, Pick.ofString);
    _ = try environment.addFunction("pair", false, &.{ b.int_type, b.bool_type }, b.bool_type, Pick.ofInt);
    var activation = eval.Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.put("p", .{ .bool = false });
    try activation.put("n", .{ .int = 3 });
    try activation.putString("r", "a");
    try activation.putString("y", "no");
    try activation.addUnknownVariable("q");

    for ([_][2][]const u8{
        .{ "[y == 'x', y, q]", "[false, dyn(\"no\"), q]" },
        .{ "[[n].filter(e, p).size(), q]", "[0, q]" },
        .{ "[[n].filter(e, p), q]", "[dyn([]), q]" },
        // The overload that the checker resolved stays the one it resolves.
        .{ "[pick(n), r + n, q]", "[true, true, q]" },
        .{ "[n + 0, pick(q ? 1 : n)]", "[3, pick(q ? 1 : n)]" },
        .{ "[cel.bind(k, n, k), pick(q ? 1 : n)]", "[3, pick(q ? 1 : n)]" },
        .{ "cel.bind(k, n, [pick(k), k + 1, q])", "cel.bind(k, 3, [true, 4, q])" },
        .{ "cel.bind(dyn, 1, [y, q])", "cel.bind(dyn, 1, [dyn(\"no\"), q])" },
        .{ "[[n].filter(e, p), {r: n}.filter(k, p), size(r), q]", "[dyn([]), dyn([]), 1, q]" },
        // A dyn argument resolves as the original did, and a shown type keeps
        // its overload and its custom operator.
        .{ "pair(y, q)", "pair(dyn(\"no\"), q)" },
        .{ "pair(n, q)", "pair(3, q)" },
        .{ "pair(size(r), q)", "pair(1, q)" },
        .{ "r + q", "\"a\" + q" },
        .{ "y + q", "dyn(\"no\") + q" },
    }) |case| {
        errdefer std.debug.print("expression: {s}\n", .{case[0]});
        try expectResidual(&environment, &activation, case[0], case[1]);
        var program = try checker.compile(std.testing.allocator, &environment, case[1]);
        program.deinit();
    }
}

test "a value without a literal form stays an expression" {
    var environment = try equivalenceEnvironment();
    defer environment.deinit();
    var activation = eval.Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.putString("r", "a\xff");
    try activation.addUnknownVariable("p");
    try environment.addVarTyped("w", environment.types.builtins.double_type);
    try activation.put("w", .{ .double = std.math.inf(f64) });

    try expectResidual(&environment, &activation, "[r, p]", "[r, p]");
    try expectResidual(&environment, &activation, "[{'k': r}, p]", "[{\"k\": r}, p]");
    try expectResidual(&environment, &activation, "[w, [w], 1e999, p]", "[w, [w], 1e999, p]");
}

fn partialEvaluateAndUnparse(
    allocator: std.mem.Allocator,
    program: *const compiler_program.Program,
    activation: *const eval.Activation,
) !void {
    var result = try partialEvaluate(allocator, program, activation);
    result.deinit();
    const text = try unparse_mod.unparse(allocator, &program.ast);
    allocator.free(text);
}

test "every allocation failure in partial evaluation is returned and leaves nothing behind" {
    const corpus = try eval.Corpus.init();
    defer corpus.deinit();
    for (eval.Corpus.expressions) |expr| {
        errdefer std.debug.print("expression: {s}\n", .{expr});
        var program = try checker.compile(std.testing.allocator, &corpus.environment, expr);
        defer program.deinit();
        for ([_]*const eval.Activation{ &corpus.activation, &corpus.unknown }) |activation| {
            try std.testing.checkAllAllocationFailures(std.testing.allocator, partialEvaluateAndUnparse, .{ &program, activation });
        }
    }
}

test "an optimized program and its unparsed text decide as the original" {
    const compileOptimized = @import("../cel.zig").compileOptimized;
    var environment = try equivalenceEnvironment();
    defer environment.deinit();
    for (equivalence_cases ++ [_][]const u8{
        "r.matches('a') || true",
        "true && y && (false || y)",
        "(true ? y : q) || false",
        "1.0 / 0.0 > 1.0 && p",
        "(0 - 5).plus(n) < (1 - 6).abs()",
    }) |expr| {
        errdefer std.debug.print("expression: {s}\n", .{expr});
        var program = try checker.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        var optimized = try compileOptimized(std.testing.allocator, &environment, expr);
        defer optimized.deinit();
        try expectEquivalent(&program, &optimized);

        const text = try unparse_mod.unparse(std.testing.allocator, &optimized.ast);
        defer std.testing.allocator.free(text);
        errdefer std.debug.print("unparsed: {s}\n", .{text});
        var again = try checker.compile(std.testing.allocator, &environment, text);
        defer again.deinit();
        try expectEquivalent(&program, &again);
    }
}

/// Fails each allocation that `compileOptimized` makes after those of
/// `compile`, which is each allocation of the optimizer passes.
fn expectOptimizerReturnsOutOfMemory(environment: *env.Env, expr: []const u8) !void {
    const cel = @import("../cel.zig");
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var compiled = try cel.compile(counting.allocator(), environment, expr);
    compiled.deinit();

    var fail_index = counting.alloc_index;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        if (cel.compileOptimized(failing.allocator(), environment, expr)) |program| {
            var finished = program;
            finished.deinit();
            try std.testing.expect(!failing.has_induced_failure);
            return;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
}

/// A function whose argument preparation allocates and frees cleanly.
const Prepared = struct {
    fn match(environment: *const env.Env, params: []const types.TypeRef) ?types.TypeRef {
        return if (params.len == 1) environment.types.builtins.bool_type else null;
    }
    fn prepare(allocator: std.mem.Allocator, _: []const ?value.Value) anyerror!*anyopaque {
        return @ptrCast(try allocator.create(u64));
    }
    fn call(_: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
        return .{ .bool = true };
    }
    fn callPrepared(allocator: std.mem.Allocator, _: *anyopaque, args: []const value.Value) env.EvalError!value.Value {
        return call(allocator, args);
    }
    fn destroy(allocator: std.mem.Allocator, ptr: *anyopaque) void {
        allocator.destroy(@as(*u64, @ptrCast(@alignCast(ptr))));
    }
};

test "every allocation failure in the optimizer is returned and leaves nothing behind" {
    const corpus = try eval.Corpus.init();
    defer corpus.deinit();
    _ = try corpus.environment.addDynamicFunctionEx("prepared", false, Prepared.match, Prepared.call, .{
        .prepare = Prepared.prepare,
        .eval = Prepared.callPrepared,
        .destroy = Prepared.destroy,
    });
    for (eval.Corpus.expressions ++ [_][]const u8{
        "1 + 2 == 3 && prepared(s)",
        "true && prepared('a')",
        "[1, 2].map(i, i * 2)[0] + size('ab' + 'c')",
        "true ? {'a': b'x'}.a : b'y'",
        "true && b && Color.RED == Color.RED",
    }) |expr| {
        errdefer std.debug.print("expression: {s}\n", .{expr});
        try expectOptimizerReturnsOutOfMemory(&corpus.environment, expr);
    }
}
