const std = @import("std");
const ast = @import("../parse/ast.zig");
const unparse_mod = @import("../parse/unparse.zig");
const appendFormat = @import("../util/fmt.zig").appendFormat;
const cel_time = @import("../library/cel_time.zig");
const compiler_program = @import("../compiler/program.zig");
const checker = @import("../checker/check.zig");
const env = @import("../env/env.zig");
const eval = @import("eval.zig");
const protobuf = @import("../library/protobuf.zig");
const resolve = @import("../checker/resolve.zig");
const schema = @import("../env/schema.zig");
const static_bool = @import("../compiler/static_bool.zig");
const stdlib = @import("../library/stdlib.zig");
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

/// The program as text, with what the state holds of it written as values.
///
/// `cel.compileExpanded` reads the text in the environment of the program. A
/// value stands in it only as text that means it there: a name is written from
/// the root, and only when the root gives that name the meaning, and no value
/// nests deeper than the parse limit. Else the expression that gave the value
/// stays.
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
    defer allocator.free(ctx.nestings);
    var writer = unparse_mod.Writer{
        .allocator = allocator,
        .tree = &program.ast,
        // Where a rewrite could drop what gives a binding its type, the text
        // is the program as it stands.
        .override = if (program.fixes_binding_type) null else overrideNode,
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
    return partialEvaluateWithOptions(allocator, program, activation, .{});
}

/// `partialEvaluate` within the limits of `options`, which apply to the
/// evaluation: the residual is linear in the program and the captured values.
pub fn partialEvaluateWithOptions(
    allocator: std.mem.Allocator,
    program: *const compiler_program.Program,
    activation: *const eval.Activation,
    options: eval.EvalOptions,
) env.EvalError!PartialEvaluation {
    var tracked = try eval.evalTrackedWithOptions(allocator, program, activation, options);
    errdefer tracked.deinit();

    return .{
        .value = tracked.value,
        .residual = try residualize(allocator, program, &tracked.state),
        .state = tracked.state,
    };
}

const ResidualCtx = struct {
    program: *const compiler_program.Program,
    bindings: *const static_bool.Bindings,
    state: *const eval.EvalState,
    /// `unparse.nestings` of the program, made when first read.
    nestings: []u32 = &.{},
};

/// Writes `known` as text whose static type is exactly `ty`, the type of the
/// node that it replaces, so that the text compiles and the checker resolves
/// every function around it as it did. False, and nothing written, when there
/// is no such text: an empty list or map, a wrapper, or a value that the type
/// of its node does not describe.
fn writeTyped(
    ctx: *const ResidualCtx,
    writer: *unparse_mod.Writer,
    ty: types.TypeRef,
    known: value.Value,
    parent_prec: u8,
    pos: unparse_mod.Position,
) std.mem.Allocator.Error!bool {
    const checkpoint = writer.buffer.items.len;
    const depth = writer.depth;
    const spec = ctx.program.typeSpec(ty);
    const written = switch (spec) {
        .dyn => blk: {
            if (!try openCall(ctx, writer, "dyn", &stdlib.evalDyn, .any)) break :blk false;
            if (!try appendValue(ctx, writer, known)) break :blk false;
            try writer.buffer.append(writer.allocator, ')');
            break :blk true;
        },
        .list => |element| blk: {
            if (known != .list or known.list.items.len == 0 or !enter(ctx, writer)) break :blk false;
            try writer.buffer.append(writer.allocator, '[');
            for (known.list.items, 0..) |item, i| {
                if (i != 0) try writer.buffer.appendSlice(writer.allocator, ", ");
                if (!try writeTyped(ctx, writer, element, item, 0, .none)) break :blk false;
            }
            try writer.buffer.append(writer.allocator, ']');
            break :blk true;
        },
        .map => |map| blk: {
            if (known != .map or known.map.items.len == 0 or !enter(ctx, writer)) break :blk false;
            try writer.buffer.append(writer.allocator, '{');
            for (known.map.items, 0..) |entry, i| {
                if (i != 0) try writer.buffer.appendSlice(writer.allocator, ", ");
                if (!try writeTyped(ctx, writer, map.key, entry.key, 0, .none)) break :blk false;
                try writer.buffer.appendSlice(writer.allocator, ": ");
                if (!try writeTyped(ctx, writer, map.value, entry.value, 0, .none)) break :blk false;
            }
            try writer.buffer.append(writer.allocator, '}');
            break :blk true;
        },
        .abstract => |abstract| blk: {
            if (abstract.params.len != 1 or !std.mem.eql(u8, abstract.name, "optional_type")) break :blk false;
            if (known != .optional) break :blk false;
            const inner = known.optional.value orelse break :blk false;
            if (!try openCall(ctx, writer, "optional.of", &stdlib.evalOptionalOf, .any)) break :blk false;
            if (!try writeTyped(ctx, writer, abstract.params[0], inner.*, 0, .none)) break :blk false;
            try writer.buffer.append(writer.allocator, ')');
            break :blk true;
        },
        // A type is written as a name, which cannot be a target.
        else => !(pos == .target and known == .type_name) and static_bool.literalHasType(spec, known) and
            try appendOperand(ctx, writer, known, parent_prec, pos),
    };
    writer.depth = depth;
    if (!written) writer.buffer.items.len = checkpoint;
    return written;
}

/// Goes one level deeper in the text, as the parser does for a list item, an
/// argument or a part in parentheses. False when the parser would refuse it.
/// `writeTyped` and `appendValue` restore the depth.
fn enter(ctx: *const ResidualCtx, writer: *unparse_mod.Writer) bool {
    if (writer.depth >= ctx.program.env.parse_limits.nesting_depth) return false;
    writer.depth += 1;
    return true;
}

/// The argument that a written call of a function gets.
const Argument = enum { none, string, any };

/// Writes `.name(`, one level deeper, when the text of a call of `name` from
/// the root runs `standard` for such an argument. False, and nothing written,
/// when the host has another function there.
fn openCall(
    ctx: *const ResidualCtx,
    writer: *unparse_mod.Writer,
    comptime name: []const u8,
    standard: env.FunctionImpl,
    argument: Argument,
) std.mem.Allocator.Error!bool {
    if (!isStandardFunction(ctx.program.env, name, argument, standard)) return false;
    if (argument != .none and !enter(ctx, writer)) return false;
    try writer.buffer.appendSlice(writer.allocator, "." ++ name ++ "(");
    return true;
}

/// Whether the root of `environment` has `standard` under this name, and no
/// other function that could take such an argument.
fn isStandardFunction(environment: *const env.Env, name: []const u8, argument: Argument, standard: env.FunctionImpl) bool {
    var found = false;
    var scope: ?*const env.Env = environment;
    while (scope) |current| : (scope = current.parent) {
        for (current.overloads.items) |*overload| {
            if (overload.receiver_style or overload.params.len != @intFromBool(argument != .none)) continue;
            if (!std.mem.eql(u8, overload.name, name)) continue;
            if (overload.implementation == standard) {
                found = true;
                continue;
            }
            if (!environment.admitsOverload(current.types, overload)) continue;
            if (argument != .string) return false;
            switch (current.types.spec(overload.params[0])) {
                .dyn, .type_param, .string => return false,
                .wrapper => |inner| if (inner == current.types.builtins.string_type) return false,
                else => {},
            }
        }
        // A dynamic function says by its matcher what it takes, so any other
        // one of the name counts.
        for (current.dynamic_functions.items) |*function| {
            if (function.receiver_style or !std.mem.eql(u8, function.name, name)) continue;
            if (function.implementation != standard) return false;
            found = true;
        }
    }
    return found;
}

/// Whether the name from the root of `environment` is the type value `name`.
fn namesType(environment: *const env.Env, name: []const u8) bool {
    return switch (resolve.findDeclaration(environment, name, true) orelse return false) {
        .variable => false,
        .constant => |ref| blk: {
            const known = environment.constantAt(ref).value;
            break :blk known == .type_name and std.mem.eql(u8, known.type_name, name);
        },
        .builtin => |builtin_type| std.mem.eql(u8, @tagName(builtin_type), name),
        .message => |decl| std.mem.eql(u8, decl.name, name),
    };
}

/// Whether a literal of `declared` with the fields of `message` builds a
/// message equal to it. A literal marks each field as the declaration says, and
/// a message that a host built by hand can hold a default without the mark, or
/// the other way, which equality tells apart.
fn literalBuilds(declared: *const schema.MessageDecl, message: value.DynamicMessage) bool {
    for (message.fields.items) |field| {
        const decl = declared.lookupField(field.name) orelse return false;
        if (field.implicit != protobuf.isImplicit(decl) and field.value.isProto3Default()) return false;
    }
    return true;
}

/// `appendValue` for an operand: a negative number binds like a unary minus,
/// so the target of a select, index or call needs parentheses.
fn appendOperand(
    ctx: *const ResidualCtx,
    writer: *unparse_mod.Writer,
    known: value.Value,
    parent_prec: u8,
    pos: unparse_mod.Position,
) std.mem.Allocator.Error!bool {
    const data: ast.Data = switch (known) {
        .int => |v| .{ .literal_int = v },
        .double => |v| .{ .literal_double = v },
        else => .literal_null,
    };
    if (!unparse_mod.needsParens(data, parent_prec, pos)) return appendValue(ctx, writer, known);
    const depth = writer.depth;
    defer writer.depth = depth;
    if (!enter(ctx, writer)) return false;
    const checkpoint = writer.buffer.items.len;
    try writer.buffer.append(writer.allocator, '(');
    if (!try appendValue(ctx, writer, known)) {
        writer.buffer.items.len = checkpoint;
        return false;
    }
    try writer.buffer.append(writer.allocator, ')');
    return true;
}

/// Writes text that evaluates to `known`. False, and nothing written, when the
/// value has none here.
fn appendValue(ctx: *const ResidualCtx, writer: *unparse_mod.Writer, known: value.Value) std.mem.Allocator.Error!bool {
    const checkpoint = writer.buffer.items.len;
    const depth = writer.depth;
    var committed = false;
    defer {
        writer.depth = depth;
        if (!committed) writer.buffer.items.len = checkpoint;
    }
    const allocator = writer.allocator;
    const environment = ctx.program.env;

    switch (known) {
        .int => |v| {
            // A minus is one level of the parser.
            if (v < 0 and !enter(ctx, writer)) return false;
            try appendFormat(&writer.buffer, allocator, "{d}", .{v});
        },
        .uint => |v| try appendFormat(&writer.buffer, allocator, "{d}u", .{v}),
        .double => |v| {
            if (!std.math.isFinite(v)) return false;
            if (std.math.signbit(v) and !enter(ctx, writer)) return false;
            try writer.appendDouble(v);
        },
        .bool => |v| try writer.buffer.appendSlice(allocator, if (v) "true" else "false"),
        // A string literal holds text: other bytes have no literal form.
        .string => |text| {
            if (!std.unicode.utf8ValidateSlice(text)) return false;
            try writer.appendQuoted(text, false);
        },
        .bytes => |bytes| try writer.appendQuoted(bytes, true),
        .timestamp => |ts| {
            if (!try openCall(ctx, writer, "timestamp", &stdlib.evalTimestamp, .string)) return false;
            const text = try cel_time.formatTimestamp(allocator, ts);
            defer allocator.free(text);
            try writer.appendQuoted(text, false);
            try writer.buffer.append(allocator, ')');
        },
        .duration => |duration| {
            if (!try openCall(ctx, writer, "duration", &stdlib.evalDuration, .string)) return false;
            const text = try cel_time.formatDuration(allocator, duration);
            defer allocator.free(text);
            try writer.appendQuoted(text, false);
            try writer.buffer.append(allocator, ')');
        },
        .enum_value => |enum_value| {
            if (environment.enum_mode != .strong or environment.findEnum(enum_value.type_name) == null) return false;
            if (!unparse_mod.isTypeLiteralName(enum_value.type_name) or !enter(ctx, writer)) return false;
            try writer.buffer.append(allocator, '.');
            try writer.buffer.appendSlice(allocator, enum_value.type_name);
            try writer.buffer.append(allocator, '(');
            if (enum_value.value < 0 and !enter(ctx, writer)) return false;
            try appendFormat(&writer.buffer, allocator, "{d}", .{enum_value.value});
            try writer.buffer.append(allocator, ')');
        },
        .host, .unknown => return false,
        .null => try writer.buffer.appendSlice(allocator, "null"),
        .optional => |optional| {
            const inner = optional.value orelse {
                if (!try openCall(ctx, writer, "optional.none", &stdlib.evalOptionalNone, .none)) return false;
                try writer.buffer.append(allocator, ')');
                committed = true;
                return true;
            };
            if (!try openCall(ctx, writer, "optional.of", &stdlib.evalOptionalOf, .any)) return false;
            if (!try appendValue(ctx, writer, inner.*)) return false;
            try writer.buffer.append(allocator, ')');
        },
        .type_name => |name| {
            // Always from the root: a macro can bind the name.
            if (!unparse_mod.isTypeLiteralName(name) or !namesType(environment, name)) return false;
            try writer.buffer.append(allocator, '.');
            try writer.buffer.appendSlice(allocator, name);
        },
        .list => |items| {
            if (items.items.len != 0 and !enter(ctx, writer)) return false;
            try writer.buffer.append(allocator, '[');
            for (items.items, 0..) |item, i| {
                if (i != 0) try writer.buffer.appendSlice(allocator, ", ");
                if (!try appendValue(ctx, writer, item)) return false;
            }
            try writer.buffer.append(allocator, ']');
        },
        .map => |entries| {
            if (entries.items.len != 0 and !enter(ctx, writer)) return false;
            try writer.buffer.append(allocator, '{');
            for (entries.items, 0..) |entry, i| {
                if (i != 0) try writer.buffer.appendSlice(allocator, ", ");
                if (!try appendValue(ctx, writer, entry.key)) return false;
                try writer.buffer.appendSlice(allocator, ": ");
                if (!try appendValue(ctx, writer, entry.value)) return false;
            }
            try writer.buffer.append(allocator, '}');
        },
        .message => |msg| {
            const declared = resolve.findDeclaration(environment, msg.name, true) orelse return false;
            if (declared != .message or !std.mem.eql(u8, declared.message.name, msg.name)) return false;
            if (!unparse_mod.isTypeLiteralName(msg.name) or !literalBuilds(declared.message, msg)) return false;
            if (msg.fields.items.len != 0 and !enter(ctx, writer)) return false;
            try writer.buffer.append(allocator, '.');
            try writer.buffer.appendSlice(allocator, msg.name);
            try writer.buffer.append(allocator, '{');
            for (msg.fields.items, 0..) |field, i| {
                if (i != 0) try writer.buffer.appendSlice(allocator, ", ");
                // Backticks cannot quote a name that holds one.
                if (std.mem.indexOfScalar(u8, field.name, '`') != null) return false;
                try writer.writeIdentifier(field.name);
                try writer.buffer.appendSlice(allocator, ": ");
                if (!try appendValue(ctx, writer, field.value)) return false;
            }
            try writer.buffer.append(allocator, '}');
        },
    }
    committed = true;
    return true;
}

fn overrideNode(
    ctx_ptr: *anyopaque,
    writer: *unparse_mod.Writer,
    index: ast.Index,
    parent_prec: u8,
    pos: unparse_mod.Position,
) std.mem.Allocator.Error!bool {
    const ctx: *ResidualCtx = @ptrCast(@alignCast(ctx_ptr));

    // Written as it stands, and what is inside it as ever.
    if (ctx.program.type_arguments.contains(index)) return false;

    const node = writer.tree.node(index);

    // If we have a known value for this node, emit it as a literal. A list or
    // map that the source constructs stays, with its elements substituted.
    if (ctx.state.get(index)) |known| {
        if (node.data != .list and node.data != .map and
            try writeTyped(ctx, writer, ctx.program.nodeType(index), known.*, parent_prec, pos)) return true;
    }

    // Try simplification rewrites.
    switch (node.data) {
        .binary => |binary| switch (binary.op) {
            .logical_or, .logical_and => {
                // The bool that gives the result on its own.
                const deciding = binary.op == .logical_or;
                for ([_][2]ast.Index{ .{ binary.left, binary.right }, .{ binary.right, binary.left } }) |side| {
                    const known = knownBool(ctx.state, side[0]) orelse continue;
                    if (known != deciding) return writeAlone(ctx, writer, side[1], parent_prec, pos);
                    try writer.buffer.appendSlice(writer.allocator, if (deciding) "true" else "false");
                    return true;
                }
            },
            .in_set => if (ctx.program.operator_resolution.items[@backingInt(index)] == null and knownEmptyList(ctx.state, binary.right) and
                static_bool.cannotFail(ctx.program, ctx.bindings, binary.left))
            {
                try writer.buffer.appendSlice(writer.allocator, "false");
                return true;
            },
            else => {},
        },
        .conditional => |conditional| {
            if (knownBool(ctx.state, conditional.condition)) |known| {
                const branch = if (known) conditional.then_expr else conditional.else_expr;
                if (pos == .target and static_bool.isName(writer.tree, branch)) return false;
                if (ctx.program.free_branches.contains(branch)) return false;
                // The branch stands for the conditional only with its type.
                const ty = ctx.program.nodeType(index);
                if (ctx.program.nodeType(branch) == ty) {
                    try writer.writeNode(branch, parent_prec, pos);
                } else if (ctx.program.typeSpec(ty) == .dyn) {
                    // `dyn(` puts the branch one level deeper than it can
                    // stand in the conditional.
                    const depth = writer.depth;
                    if (ctx.nestings.len == 0) ctx.nestings = try unparse_mod.nestings(writer.allocator, writer.tree);
                    const need = ctx.nestings[@backingInt(branch)];
                    if (depth + 1 + need > ctx.program.env.parse_limits.nesting_depth) return false;
                    if (!try openCall(ctx, writer, "dyn", &stdlib.evalDyn, .any)) return false;
                    defer writer.depth = depth;
                    try writer.writeNode(branch, 0, .none);
                    try writer.buffer.append(writer.allocator, ')');
                } else return false;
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
    if (pos == .target and static_bool.isName(writer.tree, operand)) return false;
    if (!static_bool.isStaticBool(ctx.program, operand)) return false;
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
                try expectResidualDecides(&environment, &program, &partly, &full, want);
            }
        }
    }
}

test "residuals of select and index chains decide as the original" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    const map = try environment.types.mapOf(b.string_type, b.dyn_type);
    try environment.addVarTyped("a", map);
    try environment.addVarTyped("a.b", map);
    try environment.addVarTyped("m", map);
    try environment.addVarTyped("l", try environment.types.listOf(b.dyn_type));
    try environment.addVarTyped("i", b.string_type);
    try environment.addVarTyped("n", b.int_type);

    // `{'a': {'a': 1}, 'b': [1], 'c': 'a'}` and values that hold it.
    var one = [_]value.Value{.{ .int = 1 }};
    var inner = [_]value.MapEntry{.{ .key = .{ .string = @constCast("a") }, .value = .{ .int = 1 } }};
    var entries = [_]value.MapEntry{
        .{ .key = .{ .string = @constCast("a") }, .value = .{ .map = .fromOwnedSlice(&inner) } },
        .{ .key = .{ .string = @constCast("b") }, .value = .{ .list = .fromOwnedSlice(&one) } },
        .{ .key = .{ .string = @constCast("c") }, .value = .{ .string = @constCast("a") } },
    };
    const nested: value.Value = .{ .map = .fromOwnedSlice(&entries) };
    var items = [_]value.Value{ nested, .{ .string = @constCast("a") } };
    const variables = [_]struct { []const u8, value.Value }{
        .{ "a", nested },
        .{ "a.b", nested },
        .{ "m", nested },
        .{ "l", .{ .list = .fromOwnedSlice(&items) } },
        .{ "i", .{ .string = @constCast("a") } },
        .{ "n", .{ .int = 0 } },
    };

    const roots = [_][]const u8{ "a", "m", "l", "a.b", "{'a': m}", "[m, a]", "optional.of(m)", "optional.none()", "dyn(m)", "(n == 0 ? a : m)" };
    const links = [_][]const u8{
        ".a",      ".b",    ".c",   ".?a",   ".?z", "['a']", "['b']",    "[?'a']", "[?'z']", "[0]",
        "[n]",     "[i]",   "[?i]", "[1/0]", "[m]", "[l]",   "[m['c']]", "[a[i]]", "[l[0]]", "[string(1/0)]",
        "[a.b.c]", "[m.c]",
    };
    var prng = std.Random.DefaultPrng.init(0);
    const random = prng.random();
    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(allocator);
    var checked: usize = 0;
    for (0..600) |_| {
        source.clearRetainingCapacity();
        const has = random.uintLessThan(u8, 4) == 0;
        if (has) try source.appendSlice(allocator, "has(");
        try source.appendSlice(allocator, roots[random.uintLessThan(usize, roots.len)]);
        for (0..random.intRangeAtMost(usize, 1, 3)) |_| {
            try source.appendSlice(allocator, links[random.uintLessThan(usize, links.len)]);
        }
        if (has) try source.appendSlice(allocator, ")");
        errdefer std.debug.print("expression: {s}\n", .{source.items});
        // The checker rejects a part of the generated chains.
        var program = checker.compile(allocator, &environment, source.items) catch continue;
        defer program.deinit();
        checked += 1;

        var full = eval.Activation.init(allocator);
        defer full.deinit();
        for (variables) |variable| try full.put(variable[0], variable[1]);
        var want = Outcome.of(&program, &full);
        defer want.deinit();

        for (0..variables.len) |unknown| {
            errdefer std.debug.print("unknown: {s}\n", .{variables[unknown][0]});
            var partly = eval.Activation.init(allocator);
            defer partly.deinit();
            for (variables, 0..) |variable, i| {
                if (i == unknown) {
                    try partly.addUnknownVariable(variable[0]);
                } else try partly.put(variable[0], variable[1]);
            }
            try expectResidualDecides(&environment, &program, &partly, &full, want);
        }
    }
    try std.testing.expect(checked > 200);
}

test "pruning a conditional does not form a declared name" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    const map = try environment.types.mapOf(b.string_type, b.int_type);
    try environment.addVarTyped("a", map);
    try environment.addVarTyped("m", map);
    try environment.addVarTyped("a.b", b.int_type);

    var entries = [_]value.MapEntry{.{ .key = .{ .string = @constCast("b") }, .value = .{ .int = 1 } }};
    var full = eval.Activation.init(allocator);
    defer full.deinit();
    try full.put("a", .{ .map = .fromOwnedSlice(&entries) });
    try full.put("m", .{ .map = .fromOwnedSlice(&entries) });
    try full.put("a.b", .{ .int = 2 });
    var partly = eval.Activation.init(allocator);
    defer partly.deinit();
    try partly.addUnknownVariable("a");

    for ([_][]const u8{ "(true ? a : m).b", "(false ? m : a).b" }) |source| {
        var program = try checker.compile(allocator, &environment, source);
        defer program.deinit();
        var want = Outcome.of(&program, &full);
        defer want.deinit();
        try std.testing.expectEqual(1, want.value.int);
        try expectDecides(&environment, source, &program, &full, &partly);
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

/// Host overloads whose decision shows which one a text resolved.
const Pick = struct {
    fn ofString(_: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
        return .{ .bool = false };
    }
    fn ofInt(_: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
        return .{ .bool = true };
    }

    fn environment() !env.Env {
        var out = try equivalenceEnvironment();
        errdefer out.deinit();
        const b = out.types.builtins;
        _ = try out.addFunction("denied", false, &.{ b.string_type, b.bool_type }, b.bool_type, ofString);
        _ = try out.addFunction("denied", false, &.{ b.int_type, b.bool_type }, b.bool_type, ofInt);
        _ = try out.addFunction("@op_add", false, &.{ b.string_type, b.int_type }, b.bool_type, ofString);
        _ = try out.addFunction("@op_add", false, &.{ b.int_type, b.string_type }, b.bool_type, ofInt);
        try out.addVarTyped("ids", try out.types.listOf(b.int_type));
        try out.addVarTyped("mixed", try out.types.listOf(b.dyn_type));
        return out;
    }

    /// Everything but `q`, which the residual leaves open.
    fn activation() !eval.Activation {
        var out = eval.Activation.init(std.testing.allocator);
        errdefer out.deinit();
        var ids = [_]value.Value{.{ .int = 7 }};
        var mixed = [_]value.Value{ .{ .int = 1 }, .{ .int = 2 } };
        try out.put("ids", .{ .list = .fromOwnedSlice(&ids) });
        try out.put("mixed", .{ .list = .fromOwnedSlice(&mixed) });
        try out.put("p", .{ .bool = false });
        try out.put("n", .{ .int = 3 });
        try out.putString("r", "a");
        try out.putString("y", "no");
        return out;
    }
};

test "a known value is written only as text of the type of its node" {
    const allocator = std.testing.allocator;
    var environment = try Pick.environment();
    defer environment.deinit();
    var partly = try Pick.activation();
    defer partly.deinit();
    try partly.addUnknownVariable("q");

    for ([_][2][]const u8{
        .{ "[y == 'x', y, q]", "[false, .dyn(\"no\"), q]" },
        .{ "[mixed, q]", "[[.dyn(1), .dyn(2)], q]" },
        .{ "[ids, size(ids), q]", "[[7], 1, q]" },
        // No literal is an empty `list(int)`, so the expression stays.
        .{ "[[n].filter(e, p), q]", "[[3].filter(e, p), q]" },
        .{ "cel.bind(dyn, 1, [y, q])", "cel.bind(dyn, 1, [.dyn(\"no\"), q])" },
        // A branch of another type than its conditional keeps that type.
        .{ "[p ? 'a' : n, q]", "[.dyn(3), q]" },
        .{ "denied(p ? y : n, q)", "denied(.dyn(3), q)" },
        // Static type bool, value "no".
        .{ "[optional.ofNonZeroValue(false).orValue(y), q]", "[optional.ofNonZeroValue(false).orValue(.dyn(\"no\")), q]" },
    }) |case| {
        errdefer std.debug.print("expression: {s}\n", .{case[0]});
        try expectResidual(&environment, &partly, case[0], case[1]);
        var program = try checker.compile(allocator, &environment, case[1]);
        program.deinit();
    }
}

test "residual, optimized and unparsed text resolve the functions of the original" {
    const allocator = std.testing.allocator;
    const compileOptimized = @import("../cel.zig").compileOptimized;
    var environment = try Pick.environment();
    defer environment.deinit();
    var full = try Pick.activation();
    defer full.deinit();
    try full.put("q", .{ .bool = true });
    var partly = try Pick.activation();
    defer partly.deinit();
    try partly.addUnknownVariable("q");

    for ([_][]const u8{
        "!denied(ids.map(x, x + 1)[0], q)",
        "!denied(ids.filter(x, x > 1)[0], q)",
        "!denied(ids.map(x, x)[0] + (q ? 0 : 1), q)",
        "!denied(mixed[0], q)",
        "!denied(dyn(8), q)",
        "!denied(dyn(8), true)",
        "!denied(true ? dyn(8) : 'a', q)",
        "!denied(false ? 'a' : 8, true)",
        "(ids.map(x, x)[0] + y) && q",
        "(dyn(8) + 'a') || q",
        "[1, 2] == mixed && denied(mixed[1], q)",
        "true && optional.ofNonZeroValue(false).orValue(y)",
        "q && optional.ofNonZeroValue(false).orValue(y)",
    }) |expr| {
        errdefer std.debug.print("expression: {s}\n", .{expr});
        var program = try checker.compile(allocator, &environment, expr);
        defer program.deinit();
        var want = Outcome.of(&program, &full);
        defer want.deinit();
        try expectResidualDecides(&environment, &program, &partly, &full, want);

        var optimized = try compileOptimized(allocator, &environment, expr);
        defer optimized.deinit();
        var got = Outcome.of(&optimized, &full);
        defer got.deinit();
        try want.expectEqual(got);
        const text = try unparse_mod.unparse(allocator, &optimized.ast);
        defer allocator.free(text);
        errdefer std.debug.print("unparsed: {s}\n", .{text});
        var again = try checker.compile(allocator, &environment, text);
        defer again.deinit();
        var got_again = Outcome.of(&again, &full);
        defer got_again.deinit();
        try want.expectEqual(got_again);
    }
}

test "a container function named dyn does not take the place of dyn" {
    var environment = try Pick.environment();
    defer environment.deinit();
    try environment.setContainer("acme");
    _ = try environment.addFunction("acme.dyn", false, &.{environment.types.builtins.string_type}, environment.types.builtins.bool_type, Pick.ofInt);
    var activation = try Pick.activation();
    defer activation.deinit();
    try activation.addUnknownVariable("q");
    try expectResidual(&environment, &activation, "[y, q]", "[.dyn(\"no\"), q]");
}

test "a rewrite joins no two parts into a declared message or function" {
    const Functions = struct {
        fn yes(_: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
            return .{ .bool = true };
        }
        fn no(_: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
            return .{ .bool = false };
        }
    };
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    const map = try environment.types.mapOf(b.string_type, b.int_type);
    try environment.addVarTyped("a", map);
    try environment.addVarTyped("m", map);
    try environment.addVarTyped("p", b.bool_type);
    _ = try environment.addMessage("a.b");
    _ = try environment.addFunction("a.f", false, &.{b.int_type}, b.bool_type, Functions.yes);
    _ = try environment.addFunction("f", true, &.{ map, b.int_type }, b.bool_type, Functions.no);

    var entries = [_]value.MapEntry{.{ .key = .{ .string = @constCast("b") }, .value = .{ .int = 1 } }};
    var full = eval.Activation.init(allocator);
    defer full.deinit();
    try full.put("a", .{ .map = .fromOwnedSlice(&entries) });
    try full.put("m", .{ .map = .fromOwnedSlice(&entries) });
    try full.put("p", .{ .bool = true });
    var partly = eval.Activation.init(allocator);
    defer partly.deinit();
    try partly.addUnknownVariable("a");

    for ([_][]const u8{
        "(true ? a : m).b == 1",
        "(true ? (false ? m : a) : m).b == 1",
        "(true ? a : m).f(1)",
    }) |source| {
        errdefer std.debug.print("expression: {s}\n", .{source});
        var program = try checker.compile(allocator, &environment, source);
        defer program.deinit();
        try expectDecides(&environment, source, &program, &full, &partly);
    }
}

test "a written literal keeps its meaning in a container and under a binding" {
    const Functions = struct {
        fn early(_: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
            return .{ .timestamp = .{ .seconds = 0, .nanos = 0 } };
        }
        fn none(_: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
            return .{ .duration = .{ .seconds = 0, .nanos = 0 } };
        }
        fn absent(_: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
            return .{ .optional = .{ .value = null } };
        }
    };
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();
    environment.setEnumMode(.strong);
    try environment.setContainer("acme");
    const b = environment.types.builtins;
    _ = try environment.addMessage("Msg");
    try environment.addMessageField("Msg", "x", b.int_type);
    _ = try environment.addMessage("acme.Msg");
    try environment.addEnumValue("Color", "RED", 1);
    try environment.addEnumValue("acme.Color", "RED", 1);
    _ = try environment.addFunction("acme.timestamp", false, &.{b.string_type}, b.timestamp_type, Functions.early);
    _ = try environment.addFunction("acme.duration", false, &.{b.string_type}, b.duration_type, Functions.none);
    _ = try environment.addFunction("acme.optional.of", false, &.{b.string_type}, try environment.types.optionalOf(b.string_type), Functions.absent);
    try environment.addVarTyped("t", b.timestamp_type);
    try environment.addVarTyped("d", b.duration_type);
    try environment.addVarTyped("w", b.string_type);
    try environment.addVarTyped("n", b.int_type);

    var full = eval.Activation.init(allocator);
    defer full.deinit();
    try full.put("t", .{ .timestamp = .{ .seconds = 1_000_000_000, .nanos = 0 } });
    try full.put("d", .{ .duration = .{ .seconds = 100, .nanos = 0 } });
    try full.put("w", .{ .string = @constCast("2001-09-09T01:46:40Z") });
    try full.put("n", .{ .int = 0 });

    // Each expression, and the variable that is unknown: every other one is
    // written as a literal where its name would have another meaning.
    for ([_][2][]const u8{
        .{ "t > timestamp(w)", "w" },
        .{ "d > duration(w)", "w" },
        .{ "type([.Msg{x: 1}][n]) == .Msg", "n" },
        .{ "cel.bind(int, 5, dyn(type(n)) == dyn(type(size(w))))", "w" },
        .{ "dyn(.Color(1)) == dyn(.Color(size(w) - size(w) + 1))", "w" },
        .{ "[.optional.of(w)][n].hasValue()", "n" },
    }) |case| {
        errdefer std.debug.print("expression: {s}\n", .{case[0]});
        var program = try checker.compile(allocator, &environment, case[0]);
        defer program.deinit();
        var partly = eval.Activation.init(allocator);
        defer partly.deinit();
        for ([_][]const u8{ "t", "d", "n", "w" }) |name| {
            if (std.mem.eql(u8, name, case[1])) {
                try partly.addUnknownVariable(name);
            } else try partly.put(name, full.get(name).?);
        }
        try expectDecides(&environment, case[0], &program, &full, &partly);
    }
}

test "a type name stands for the full name of the message it finds" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |root_message| {
        var environment = try env.Env.initDefault(allocator);
        defer environment.deinit();
        try environment.setContainer("acme.v1");
        const b = environment.types.builtins;
        for ([_][]const u8{ "acme.v1.Msg", "acme.v1.sub.Msg" }) |name| {
            _ = try environment.addMessage(name);
            try environment.addMessageField(name, "x", b.int_type);
        }
        if (root_message) _ = try environment.addMessage("Msg");
        try environment.addVarTyped("w", b.int_type);
        try environment.addVarTyped("u", b.bool_type);

        var full = eval.Activation.init(allocator);
        defer full.deinit();
        try full.put("w", .{ .int = 0 });
        try full.put("u", .{ .bool = false });
        var partly = eval.Activation.init(allocator);
        defer partly.deinit();
        try partly.addUnknownVariable("w");
        try partly.addUnknownVariable("u");

        for ([_][]const u8{
            "type(Msg{}) == Msg || u",
            "type(Msg{x: w}) == Msg || u",
            "type(sub.Msg{x: w}) == sub.Msg || u",
            "[Msg, int][w] == Msg",
        }) |source| {
            errdefer std.debug.print("expression: {s}\n", .{source});
            var program = try checker.compile(allocator, &environment, source);
            defer program.deinit();
            var want = Outcome.of(&program, &full);
            defer want.deinit();
            try std.testing.expect(want.value.bool);
            try expectDecides(&environment, source, &program, &full, &partly);
        }
    }
}

/// The residual of `program` under `partly` decides as `want` under `full`. An
/// error that the partial evaluation gives is one that no unknown can change.
fn expectResidualDecides(
    environment: *env.Env,
    program: *const compiler_program.Program,
    partly: *const eval.Activation,
    full: *const eval.Activation,
    want: Outcome,
) !void {
    const allocator = std.testing.allocator;
    var partial_result = partialEvaluate(allocator, program, partly) catch |err|
        return want.expectEqual(.{ .err = err });
    defer partial_result.deinit();
    errdefer std.debug.print("residual: {s}\n", .{partial_result.residual});
    var residual = try checker.compile(allocator, environment, partial_result.residual);
    defer residual.deinit();
    var got = Outcome.of(&residual, full);
    defer got.deinit();
    try want.expectEqual(got);
}

/// The optimized program, its text and the residual of `partly` all compile
/// and decide as `program` does under `full`.
fn expectDecides(
    environment: *env.Env,
    source: []const u8,
    program: *const compiler_program.Program,
    full: *const eval.Activation,
    partly: *const eval.Activation,
) !void {
    const allocator = std.testing.allocator;
    var want = Outcome.of(program, full);
    defer want.deinit();

    var optimized = try @import("../cel.zig").compileOptimized(allocator, environment, source);
    defer optimized.deinit();
    var folded = Outcome.of(&optimized, full);
    defer folded.deinit();
    try want.expectEqual(folded);
    const text = try unparse_mod.unparse(allocator, &optimized.ast);
    defer allocator.free(text);
    errdefer std.debug.print("optimized text: {s}\n", .{text});
    var again = try checker.compile(allocator, environment, text);
    defer again.deinit();
    var refolded = Outcome.of(&again, full);
    defer refolded.deinit();
    try want.expectEqual(refolded);
    try expectResidualDecides(environment, program, partly, full, want);
}

test "a branch whose type the other one binds does not stand for its conditional" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    const ints = try environment.types.listOf(b.int_type);
    const strings = try environment.types.listOf(b.string_type);
    // The host's `int` overload is first: a text that loses the type takes it.
    _ = try environment.addFunction("allowed", false, &.{ints}, b.bool_type, Pick.ofString);
    _ = try environment.addFunction("allowed", false, &.{strings}, b.bool_type, Pick.ofInt);
    try environment.addVarTyped("roles", strings);
    try environment.addVarTyped("s", b.string_type);

    var none = [_]value.Value{};
    var full = eval.Activation.init(allocator);
    defer full.deinit();
    try full.put("roles", .{ .list = .fromOwnedSlice(&none) });
    try full.putString("s", "x");
    var partly = eval.Activation.init(allocator);
    defer partly.deinit();
    try partly.put("roles", .{ .list = .fromOwnedSlice(&none) });
    try partly.addUnknownVariable("s");

    for ([_][]const u8{
        "allowed(true ? (s == 'x' ? [] : []) : roles)",
        "roles in [true ? (s == 'x' ? [] : []) : roles]",
        "(true ? (s == 'x' ? {} : {}) : {'a': 1})[?s].hasValue()",
        "(false ? optional.of(true) : optional.none()).orValue(s == 'x')",
        "(true ? [] : [b'ab']) in (s == 'x' ? [[b'ab']] : [[b'a']])",
        "allowed(cel.bind(e, [], true ? e : roles))",
    }) |source| {
        errdefer std.debug.print("expression: {s}\n", .{source});
        var program = try checker.compile(allocator, &environment, source);
        defer program.deinit();
        try expectDecides(&environment, source, &program, &full, &partly);
    }
}

/// The residual of `source` when `q` is unknown and `known` is put, which must
/// read as `expected` and compile.
fn expectWritten(
    environment: *env.Env,
    known: []const struct { []const u8, value.Value },
    source: []const u8,
    expected: []const u8,
) !void {
    const allocator = std.testing.allocator;
    errdefer std.debug.print("expression: {s}\n", .{source});
    var activation = eval.Activation.init(allocator);
    defer activation.deinit();
    for (known) |entry| try activation.put(entry[0], entry[1]);
    try activation.addUnknownVariable("q");
    try expectResidual(environment, &activation, source, expected);
    var again = try @import("../cel.zig").compileExpanded(allocator, environment, expected);
    again.deinit();
}

test "a value is written by a name only when the root gives the name that meaning" {
    const cel = @import("../cel.zig");
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(cel.semver);
    const b = environment.types.builtins;
    try environment.addVarTyped("q", b.dyn_type);
    // Variables of these names hide the type `list` and the type `string`.
    try environment.addVarTyped("list", try environment.types.listOf(b.string_type));
    try environment.addVarTyped("o", try environment.types.optionalOf(b.int_type));
    try environment.addVarTyped("t", b.timestamp_type);
    try environment.addVarTyped("d", b.dyn_type);
    try environment.addVarTyped("s", b.string_type);

    var items = [_]value.Value{.{ .int = 1 }};
    try environment.addVarTyped("ids", try environment.types.listOf(b.int_type));
    try expectWritten(&environment, &.{.{ "ids", .{ .list = .fromOwnedSlice(&items) } }}, "[type(ids), q]", "[type([1]), q]");
    // `type` of a host value is a name that nothing declares.
    try expectWritten(&environment, &.{}, "type(semver('1.2.3')) == type(dyn(q))", "type(semver(\"1.2.3\")) == type(dyn(q))");

    // A macro variable named `optional` or `dyn` does not take a written name.
    var five = try value.optionalSomeOwned(std.testing.allocator, .{ .int = 5 });
    defer five.deinit(std.testing.allocator);
    try expectWritten(&environment, &.{.{ "o", five }}, "cel.bind(optional, q, [o, optional])", "cel.bind(optional, q, [.optional.of(5), optional])");

    // The host's own `timestamp(string)` and `dyn(int)` keep the writer off them.
    _ = try environment.addFunction("timestamp", false, &.{b.string_type}, b.timestamp_type, Pick.ofString);
    _ = try environment.addFunction("dyn", false, &.{b.int_type}, b.dyn_type, Pick.ofString);
    const epoch: value.Value = .{ .timestamp = .{ .seconds = 5, .nanos = 0 } };
    try expectWritten(&environment, &.{.{ "t", epoch }}, "[t, q]", "[t, q]");
    try expectWritten(&environment, &.{.{ "d", .{ .int = 7 } }}, "[d, q]", "[d, q]");
    // A host's `duration` of another type takes no string.
    _ = try environment.addFunction("duration", false, &.{b.int_type}, b.duration_type, Pick.ofString);
    try environment.addVarTyped("span", b.duration_type);
    try expectWritten(&environment, &.{.{ "span", .{ .duration = .{ .seconds = 1, .nanos = 0 } } }}, "[span, q]", "[.duration(\"1s\"), q]");
}

test "a message is written only when its literal builds the same message" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    _ = try environment.addMessage("t.M");
    try environment.addProtobufFieldWithPresence("t.M", "n", 1, b.int_type, .{ .singular = .{ .scalar = .int64 } }, .implicit);
    try environment.addVarTyped("q", b.dyn_type);
    try environment.addVarTyped("m", try environment.types.messageOf("t.M"));
    try environment.addVarTyped("l", try environment.types.listOf(try environment.types.messageOf("t.M")));

    var name = "t.M".*;
    var field_name = "n".*;
    // Built by hand: a 0 without the mark is not the 0 that `t.M{n: 0}` builds.
    var fields = [_]value.MessageField{.{ .name = &field_name, .value = .{ .int = 0 } }};
    var message: value.DynamicMessage = .{ .name = &name, .fields = .fromOwnedSlice(&fields) };
    var items = [_]value.Value{.{ .message = message }};
    try expectWritten(&environment, &.{.{ "m", .{ .message = message } }}, "[m, q]", "[m, q]");
    try expectWritten(&environment, &.{.{ "l", .{ .list = .fromOwnedSlice(&items) } }}, "[l, q]", "[l, q]");
    fields[0].implicit = true;
    message.fields = .fromOwnedSlice(&fields);
    try expectWritten(&environment, &.{.{ "m", .{ .message = message } }}, "[m, q]", "[.t.M{n: 0}, q]");
}

test "a written enum is written from the root" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    environment.setEnumMode(.strong);
    try environment.addEnumValue("p.q.Color", "RED", 1);
    try environment.addVarTyped("q", environment.types.builtins.dyn_type);
    try environment.addVarTyped("c", environment.types.lookupEnum("p.q.Color").?.ty);
    var red = try value.enumValue(std.testing.allocator, "p.q.Color", 1);
    defer red.deinit(std.testing.allocator);
    // A macro variable `p` does not take the written name.
    try expectWritten(&environment, &.{.{ "c", red }}, "cel.bind(p, q, [c, p])", "cel.bind(p, q, [.p.q.Color(1), p])");
}

test "no written value or wrapper nests deeper than the parse limit" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    try environment.addVarTyped("q", b.dyn_type);
    try environment.addVarTyped("v", b.dyn_type);
    try environment.addVarTyped("n", b.int_type);
    environment.setParseLimits(.{ .nesting_depth = 5 });

    // In a list, `.dyn(` and a list of a list open three levels, one more
    // does not fit.
    var inner = [_]value.Value{.{ .int = 1 }};
    var middle = [_]value.Value{.{ .list = .fromOwnedSlice(&inner) }};
    var outer = [_]value.Value{.{ .list = .fromOwnedSlice(&middle) }};
    try expectWritten(&environment, &.{.{ "v", .{ .list = .fromOwnedSlice(&middle) } }}, "[v, q]", "[.dyn([[1]]), q]");
    try expectWritten(&environment, &.{.{ "v", .{ .list = .fromOwnedSlice(&outer) } }}, "[v, q]", "[v, q]");
    // `dyn(` around the branch would be one level too many.
    try expectWritten(&environment, &.{.{ "n", .{ .int = 1 } }}, "[[[true ? size(q) : 's']]]", "[[[true ? size(q) : \"s\"]]]");
    try expectWritten(&environment, &.{.{ "n", .{ .int = 1 } }}, "[[true ? size(q) : 's']]", "[[.dyn(size(q))]]");
}

test "no rewrite is made where a later part gives a binding its type" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    _ = try environment.addFunction("kind", false, &.{try environment.types.listOf(b.string_type)}, b.bool_type, Pick.ofString);
    _ = try environment.addFunction("kind", false, &.{try environment.types.listOf(b.int_type)}, b.bool_type, Pick.ofInt);
    try environment.addVarTyped("u", b.bool_type);
    var full = eval.Activation.init(allocator);
    defer full.deinit();
    try full.put("u", .{ .bool = false });
    var partly = eval.Activation.init(allocator);
    defer partly.deinit();
    try partly.addUnknownVariable("u");

    // Without the part that adds `[1]`, `kind(x)` takes the first overload.
    for ([_][]const u8{
        "cel.bind(x, [], (false && size(x + [1]) > 0) || kind(x))",
        "cel.bind(x, [], (true ? 1 : size(x + [1])) == 1 && kind(x))",
        "cel.block([[]], (false && size(cel.index(0) + [1]) > 0) || kind(cel.index(0)))",
        "[[]].all(x, (false && size(x + [1]) > 0) || kind(x))",
    }) |source| {
        errdefer std.debug.print("expression: {s}\n", .{source});
        var program = try checker.compile(allocator, &environment, source);
        defer program.deinit();
        try std.testing.expect(program.fixes_binding_type);
        try expectDecides(&environment, source, &program, &full, &partly);
    }
    // A type that nothing fixes is `dyn` in every text, so the rewrites stay.
    for ([_][]const u8{ "cel.bind(x, [], size(x))", "[].all(x, true)", "true ? [] : []" }) |source| {
        var program = try checker.compile(allocator, &environment, source);
        defer program.deinit();
        try std.testing.expect(!program.fixes_binding_type and program.free_branches.count() == 0);
    }
    // Fixed to `dyn`: alone, a later part could still give `[]` another type.
    var program = try checker.compile(allocator, &environment, "true ? [] : [1, 'a']");
    defer program.deinit();
    try std.testing.expectEqual(1, program.free_branches.count());
}

test "bindings that read the one before twice are residualized in linear time" {
    const allocator = std.testing.allocator;
    var environment = try Pick.environment();
    defer environment.deinit();
    var activation = try Pick.activation();
    defer activation.deinit();
    try activation.addUnknownVariable("q");

    const levels = 40;
    for ([_]bool{ false, true }) |block| {
        var source: std.ArrayListUnmanaged(u8) = .empty;
        defer source.deinit(allocator);
        if (block) {
            try source.appendSlice(allocator, "cel.block([n");
            for (1..levels) |i| try source.print(allocator, ", true ? cel.index({d}) : cel.index({d})", .{ i - 1, i - 1 });
            try source.print(allocator, "], [cel.index({d}), q])", .{levels - 1});
        } else {
            try source.appendSlice(allocator, "cel.bind(v0, n, ");
            for (1..levels) |i| try source.print(allocator, "cel.bind(v{d}, true ? v{d} : v{d}, ", .{ i, i - 1, i - 1 });
            try source.print(allocator, "[v{d}, q]", .{levels - 1});
            try source.appendNTimes(allocator, ')', levels);
        }
        var program = try checker.compile(allocator, &environment, source.items);
        defer program.deinit();
        var result = try partialEvaluate(allocator, &program, &activation);
        defer result.deinit();
        try std.testing.expect(std.mem.indexOf(u8, result.residual, "[3, q]") != null);
    }
}

test "a residual with nested dyn wrappers is written in linear work" {
    const allocator = std.testing.allocator;
    var environment = try Pick.environment();
    defer environment.deinit();
    var activation = try Pick.activation();
    defer activation.deinit();
    try activation.addUnknownVariable("q");

    const levels = 40;
    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(allocator);
    for (0..levels) |_| try source.appendSlice(allocator, "false ? 1 : [");
    try source.appendSlice(allocator, "q");
    try source.appendNTimes(allocator, ']', levels);
    var program = try checker.compile(allocator, &environment, source.items);
    defer program.deinit();
    var tracked = try eval.evalTracked(allocator, &program, &activation);
    defer tracked.deinit();

    var counting = std.testing.FailingAllocator.init(allocator, .{});
    const text = try residualize(counting.allocator(), &program, &tracked.state);
    defer counting.allocator().free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, ".dyn([.dyn([.dyn(["));
    // Measuring each wrapped branch by writing it allocates with the square of
    // the levels.
    try std.testing.expect(counting.allocated_bytes < 8 * text.len);
}

test "a macro form that the evaluator rejects does not crash a rewrite" {
    const allocator = std.testing.allocator;
    var environment = try Pick.environment();
    defer environment.deinit();
    var activation = try Pick.activation();
    defer activation.deinit();
    try activation.addUnknownVariable("q");

    for ([_][]const u8{
        "cel.block(1, 2)",
        "cel.index(0)",
        "cel.block([1], cel.index(1))",
        "cel.block([1], cel.block([], cel.index(0)))",
        "cel.iterVar(0, 0)",
        "cel.bind(1, 2, 3)",
        "cel.bind(x)",
        "has(1)",
        "has()",
        "[1].all()",
        "[1].all(1, true)",
        "[1].exists(x)",
        "[1].exists_one(x, y, z, w)",
        "[1].map(1, 2)",
        "[1].map(x)",
        "[1].filter()",
        "[1].sortBy(1, 2)",
        "[1].transformList(1, 2, 3)",
        "[1].transformMap(x)",
        "[1].transformMapEntry(1, 2, 3)",
        "optional.of(1).optMap(1, 2)",
        "optional.of(1).optFlatMap()",
    }) |expr| {
        errdefer std.debug.print("expression: {s}\n", .{expr});
        const source = try std.fmt.allocPrint(allocator, "q || {s}", .{expr});
        defer allocator.free(source);
        var program = try checker.compileUnchecked(allocator, &environment, source);
        defer program.deinit();
        if (partialEvaluate(allocator, &program, &activation)) |partial_result| {
            var result = partial_result;
            result.deinit();
        } else |_| {}
        const optimize = @import("../compiler/optimize.zig");
        try optimize.optimize(allocator, &program, &environment, &.{optimize.constantFolding});
        if (eval.eval(allocator, &program, &activation)) |result| {
            var owned = result;
            owned.deinit(allocator);
        } else |_| {}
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
