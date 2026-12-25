const std = @import("std");
const ast = @import("../parse/ast.zig");
const parser = @import("../parse/parser.zig");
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
/// `cel.compileExpanded` reads the text of a checked program in the
/// environment of the program, and `cel.compileExpandedUnchecked` that of an
/// unchecked one. A value stands in it only as text that means it there: a
/// name is written from the root, and only when the root gives that name the
/// meaning, and no value is taller than the nesting and the stack weight that
/// the parser accepts. Else the expression that gave the value stays.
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
    defer allocator.free(ctx.heights);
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
    /// `unparse.heights` of the program, made when first read.
    heights: []unparse_mod.Height = &.{},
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
    const weight = writer.weight;
    const spec = ctx.program.typeSpec(ty);
    const written = switch (spec) {
        .dyn => blk: {
            if (!try openCall(ctx, writer, "dyn", &stdlib.evalDyn, .any)) break :blk false;
            if (!try appendValue(ctx, writer, known)) break :blk false;
            try writer.buffer.append(writer.allocator, ')');
            break :blk true;
        },
        .list => |element| blk: {
            if (known != .list or known.list.items.len == 0 or !enter(ctx, writer, .list)) break :blk false;
            try writer.buffer.append(writer.allocator, '[');
            for (known.list.items, 0..) |item, i| {
                if (i != 0) try writer.buffer.appendSlice(writer.allocator, ", ");
                if (!try writeTyped(ctx, writer, element, item, 0, .none)) break :blk false;
            }
            try writer.buffer.append(writer.allocator, ']');
            break :blk true;
        },
        .map => |map| blk: {
            if (known != .map or known.map.items.len == 0 or !enter(ctx, writer, .map)) break :blk false;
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
    writer.weight = weight;
    if (!written) writer.buffer.items.len = checkpoint;
    return written;
}

/// Goes into a node of `kind`, as the parser does for a list item or an
/// argument: one level deeper, and below its stack weight. False when the
/// parser would refuse it. `writeTyped` and `appendValue` restore both.
fn enter(ctx: *const ResidualCtx, writer: *unparse_mod.Writer, kind: parser.StackKind) bool {
    if (writer.depth >= ctx.program.env.parse_limits.nesting_depth or !bear(ctx, writer, kind)) return false;
    writer.depth += 1;
    return true;
}

/// Goes below the stack weight of a node of `kind`. False when the parser would
/// refuse it.
fn bear(ctx: *const ResidualCtx, writer: *unparse_mod.Writer, kind: parser.StackKind) bool {
    const weight = writer.weight +| parser.stackWeight(kind);
    if (weight > ctx.program.env.parse_limits.stack_bytes) return false;
    writer.weight = weight;
    return true;
}

/// Goes into a call of `name` from the root. What stands before the last dot is
/// the target of the call.
fn enterCall(ctx: *const ResidualCtx, writer: *unparse_mod.Writer, name: []const u8) bool {
    const last = std.mem.lastIndexOfScalar(u8, name, '.') orelse return enter(ctx, writer, .call);
    return enter(ctx, writer, .receiver_call) and nameFits(ctx, writer, name[0..last]);
}

/// Whether the parser takes `name` from the root here, a select for each dot.
fn nameFits(ctx: *const ResidualCtx, writer: *const unparse_mod.Writer, name: []const u8) bool {
    const selects: u32 = @intCast(std.mem.countScalar(u8, name, '.'));
    return writer.weight +| selects *| parser.stackWeight(.select) <= ctx.program.env.parse_limits.stack_bytes;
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
    if (!(if (argument == .none) bear(ctx, writer, .receiver_call) else enterCall(ctx, writer, name))) return false;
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
                .message => |message| if (types.wellKnownValues(message)) |values| {
                    if (values == .dyn or values == .string) return false;
                },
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

/// `appendValue` for an operand: a number binds like a unary minus, so the
/// target of a select, index or call needs parentheses.
fn appendOperand(
    ctx: *const ResidualCtx,
    writer: *unparse_mod.Writer,
    known: value.Value,
    parent_prec: u8,
    pos: unparse_mod.Position,
) std.mem.Allocator.Error!bool {
    // The parentheses depend on the kind alone, and a double takes those of
    // an int.
    const data: ast.Data = switch (known) {
        .int, .double => .{ .literal_int = 0 },
        else => .literal_null,
    };
    if (!unparse_mod.needsParens(data, parent_prec, pos)) return appendValue(ctx, writer, known);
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
    const weight = writer.weight;
    var committed = false;
    defer {
        writer.depth = depth;
        writer.weight = weight;
        if (!committed) writer.buffer.items.len = checkpoint;
    }
    const allocator = writer.allocator;
    const environment = ctx.program.env;

    switch (known) {
        .int => |v| try appendFormat(&writer.buffer, allocator, "{d}", .{v}),
        .uint => |v| try appendFormat(&writer.buffer, allocator, "{d}u", .{v}),
        .double => |v| {
            if (!std.math.isFinite(v)) return false;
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
            if (!unparse_mod.isTypeLiteralName(enum_value.type_name) or !enterCall(ctx, writer, enum_value.type_name)) return false;
            try writer.buffer.append(allocator, '.');
            try writer.buffer.appendSlice(allocator, enum_value.type_name);
            try writer.buffer.append(allocator, '(');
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
            if (!unparse_mod.isTypeLiteralName(name) or !namesType(environment, name) or !nameFits(ctx, writer, name)) return false;
            try writer.buffer.append(allocator, '.');
            try writer.buffer.appendSlice(allocator, name);
        },
        .list => |items| {
            if (!(if (items.items.len == 0) bear(ctx, writer, .list) else enter(ctx, writer, .list))) return false;
            try writer.buffer.append(allocator, '[');
            for (items.items, 0..) |item, i| {
                if (i != 0) try writer.buffer.appendSlice(allocator, ", ");
                if (!try appendValue(ctx, writer, item)) return false;
            }
            try writer.buffer.append(allocator, ']');
        },
        .map => |entries| {
            if (!(if (entries.items.len == 0) bear(ctx, writer, .map) else enter(ctx, writer, .map))) return false;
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
            if (!(if (msg.fields.items.len == 0) bear(ctx, writer, .message) else enter(ctx, writer, .message))) return false;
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
                    // `dyn(` can put the branch deeper than it stands in the
                    // conditional.
                    if (ctx.heights.len == 0) ctx.heights = try unparse_mod.heights(writer.allocator, writer.tree);
                    const need = ctx.heights[@backingInt(branch)];
                    const depth = writer.depth;
                    const weight = writer.weight;
                    const limits = ctx.program.env.parse_limits;
                    if (depth + 1 + need.nesting > limits.nesting_depth) return false;
                    if (weight +| parser.stackWeight(.call) +| need.weight > limits.stack_bytes) return false;
                    if (!try openCall(ctx, writer, "dyn", &stdlib.evalDyn, .any)) return false;
                    defer {
                        writer.depth = depth;
                        writer.weight = weight;
                    }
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

test "partialEvaluate writes what it knows as literals and prunes what that decides" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    const variables = [_]struct { []const u8, types.TypeRef }{
        .{ "x", b.int_type },
        .{ "y", b.int_type },
        .{ "b", b.bool_type },
        .{ "c", b.bool_type },
        .{ "d", b.bool_type },
        .{ "s", b.string_type },
        .{ "f", b.double_type },
        .{ "u", b.uint_type },
        .{ "v", b.dyn_type },
        .{ "lst", try environment.types.listOf(b.int_type) },
        .{ "m", try environment.types.mapOf(b.string_type, b.int_type) },
    };
    for (variables) |variable| try environment.addVarTyped(variable[0], variable[1]);

    const x5 = .{ "x", value.Value{ .int = 5 } };
    const y7 = .{ "y", value.Value{ .int = 7 } };
    // Each variable that a case gives no value is unknown.
    const cases = [_]struct {
        expr: []const u8,
        residual: []const u8,
        known: []const struct { []const u8, value.Value } = &.{},
        result: ?std.meta.Tag(value.Value) = null,
    }{
        .{ .expr = "x", .residual = "x", .result = .unknown },
        // A known operand of `&&` and `||`, on either side.
        .{ .expr = "true && b", .residual = "b" },
        .{ .expr = "b && true", .residual = "b" },
        .{ .expr = "false && b", .residual = "false" },
        .{ .expr = "b && false", .residual = "false" },
        .{ .expr = "true || b", .residual = "true", .result = .bool },
        .{ .expr = "b || true", .residual = "true" },
        .{ .expr = "false || b", .residual = "b" },
        .{ .expr = "b || false", .residual = "b" },
        .{ .expr = "true && x > 0 && true", .residual = "x > 0" },
        .{ .expr = "false || b || false", .residual = "b" },
        .{ .expr = "true && x > 0 && y < 10", .residual = "x > 0 && y < 10" },
        // A known condition of a conditional, and an unknown one.
        .{ .expr = "true ? x : y", .residual = "x" },
        .{ .expr = "false ? x : y", .residual = "y" },
        .{ .expr = "(1 < 2) ? x : 9", .residual = "x", .result = .unknown },
        .{ .expr = "b ? x + 1 : y * 2", .residual = "b ? x + 1 : y * 2" },
        .{ .expr = "b ? 1 : 2", .residual = "b ? 1 : 2" },
        // Parentheses stay only where the grammar needs them.
        .{ .expr = "x + y * 2", .residual = "x + y * 2" },
        .{ .expr = "(x + y) * 2", .residual = "(x + y) * 2" },
        .{ .expr = "(b || c) && d", .residual = "(b || c) && d" },
        .{ .expr = "(b && c) || d", .residual = "b && c || d" },
        .{ .expr = "b || (c && d)", .residual = "b || c && d" },
        // What reads an unknown stays.
        .{ .expr = "x + 1 > y - 2", .residual = "x + 1 > y - 2" },
        .{ .expr = "!b", .residual = "!b" },
        .{ .expr = "-x", .residual = "-x" },
        .{ .expr = "v.a.b", .residual = "v.a.b" },
        .{ .expr = "v == null", .residual = "v == null" },
        .{ .expr = "lst[0]", .residual = "lst[0]" },
        .{ .expr = "m['key']", .residual = "m[\"key\"]" },
        .{ .expr = "lst.size()", .residual = "lst.size()" },
        .{ .expr = "s.startsWith('pre')", .residual = "s.startsWith(\"pre\")" },
        .{ .expr = "s.size() > 0", .residual = "s.size() > 0" },
        .{ .expr = "s + 'world'", .residual = "s + \"world\"" },
        .{ .expr = "f + 1.0", .residual = "f + 1.0" },
        .{ .expr = "u + 1u", .residual = "u + 1u" },
        .{ .expr = "x in [1, 2, 3]", .residual = "x in [1, 2, 3]" },
        .{ .expr = "x in lst", .residual = "x in lst" },
        .{ .expr = "[1 + 1, x]", .residual = "[2, x]" },
        // What reads none is a literal.
        .{ .expr = "1 + 2", .residual = "3" },
        .{ .expr = "-5", .residual = "-5" },
        .{ .expr = "!true", .residual = "false" },
        .{ .expr = "1 + 2 == 3", .residual = "true", .result = .bool },
        .{ .expr = "1.5 + 2.5", .residual = "4.0" },
        .{ .expr = "1u + 2u", .residual = "3u" },
        .{ .expr = "null", .residual = "null" },
        .{ .expr = "size('hello')", .residual = "5" },
        .{ .expr = "'hello' + ' ' + 'world'", .residual = "\"hello world\"" },
        .{ .expr = "[1, 2, 3]", .residual = "[1, 2, 3]" },
        .{ .expr = "{'a': 1}", .residual = "{\"a\": 1}" },
        .{ .expr = "1 in []", .residual = "false" },
        // A value that the activation holds.
        .{ .expr = "x + y", .residual = "5 + y", .known = &.{x5} },
        .{ .expr = "x + y", .residual = "12", .known = &.{ x5, y7 }, .result = .int },
    };
    for (cases) |case| {
        errdefer std.debug.print("expression: {s}\n", .{case.expr});
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var activation = eval.Activation.init(std.testing.allocator);
        defer activation.deinit();
        for (case.known) |entry| try activation.put(entry[0], entry[1]);
        for (variables) |variable| {
            if (activation.get(variable[0]) == null) try activation.addUnknownVariable(variable[0]);
        }

        var result = try partialEvaluate(std.testing.allocator, &program, &activation);
        defer result.deinit();
        try std.testing.expectEqualStrings(case.residual, result.residual);
        if (case.result) |tag| try std.testing.expectEqual(tag, std.meta.activeTag(result.value));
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

/// The bits of the `names` that `source` can read: those whose first part is a
/// word of it. A variable without its bit cannot change what `source` gives,
/// and a word that is no reference only adds a bit.
fn readVariables(source: []const u8, names: []const []const u8) usize {
    var out: usize = 0;
    var start: usize = 0;
    for (0..source.len + 1) |i| {
        if (i < source.len and (std.ascii.isAlphanumeric(source[i]) or source[i] == '_')) continue;
        for (names, 0..) |name, bit| {
            const first = name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
            if (std.mem.eql(u8, first, source[start..i])) out |= @as(usize, 1) << @intCast(bit);
        }
        start = i + 1;
    }
    return out;
}

/// Evaluates `program` as `expected` under every assignment of `read`.
fn expectEquivalent(expected: *const compiler_program.Program, program: *const compiler_program.Program, read: usize) !void {
    for (Assignment.all(), 0..) |assignment, i| {
        if (i & ~read != 0) continue;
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

    const assignments = Assignment.all();
    for (equivalence_cases) |expr| {
        errdefer std.debug.print("expression: {s}\n", .{expr});
        var program = try checker.compile(allocator, &environment, expr);
        defer program.deinit();
        // The bits of an index into `assignments` are those of the variables.
        const read = readVariables(expr, &Assignment.variables);
        for (0..assignments.len) |unknown| {
            if (unknown & ~read != 0) continue;
            for (0..assignments.len) |known| {
                if (known & ~(read & ~unknown) != 0) continue;
                errdefer std.debug.print("unknown mask: {d}, {any}\n", .{ unknown, assignments[known] });
                // One residual serves each value of the unknowns.
                var partly = eval.Activation.init(allocator);
                defer partly.deinit();
                try assignments[known].bind(&partly, unknown);
                var residual = try Residual.of(&environment, &program, &partly);
                defer residual.deinit();
                for (assignments, 0..) |assignment, completion| {
                    if (completion & ~unknown != 0) continue;
                    var full = eval.Activation.init(allocator);
                    defer full.deinit();
                    try assignments[known | completion].bind(&full, 0);
                    var want = Outcome.of(&program, &full);
                    defer want.deinit();
                    errdefer std.debug.print("completed by: {any}\n", .{assignment});
                    try residual.expectDecides(&full, want);
                }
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
    const names = [_][]const u8{ "a", "a.b", "m", "l", "i", "n" };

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
    const values = [_]value.Value{
        nested,
        nested,
        nested,
        .{ .list = .fromOwnedSlice(&items) },
        .{ .string = @constCast("a") },
        .{ .int = 0 },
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
        for (names, values) |name, val| try full.put(name, val);
        var want = Outcome.of(&program, &full);
        defer want.deinit();

        // Each variable that the chain reads is unknown in turn, and at
        // `names.len` none is.
        const read = readVariables(source.items, &names);
        for (0..names.len + 1) |unknown| {
            if (unknown < names.len and read & (@as(usize, 1) << @intCast(unknown)) == 0) continue;
            errdefer std.debug.print("unknown: {d}\n", .{unknown});
            var partly = eval.Activation.init(allocator);
            defer partly.deinit();
            for (names, values, 0..) |name, val, i| {
                if (i == unknown) {
                    try partly.addUnknownVariable(name);
                } else try partly.put(name, val);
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

/// The compiled residual of a program, or the error that the partial evaluation
/// gave, which is one that no unknown can change.
const Residual = union(enum) {
    compiled: struct { partial: PartialEvaluation, program: compiler_program.Program },
    err: env.EvalError,

    fn of(environment: *env.Env, program: *const compiler_program.Program, partly: *const eval.Activation) !Residual {
        const allocator = std.testing.allocator;
        var partial = partialEvaluate(allocator, program, partly) catch |err| return .{ .err = err };
        errdefer partial.deinit();
        errdefer std.debug.print("residual: {s}\n", .{partial.residual});
        return .{ .compiled = .{ .partial = partial, .program = try checker.compile(allocator, environment, partial.residual) } };
    }

    fn deinit(self: *Residual) void {
        if (self.* != .compiled) return;
        self.compiled.program.deinit();
        self.compiled.partial.deinit();
    }

    fn expectDecides(self: *const Residual, full: *const eval.Activation, want: Outcome) !void {
        switch (self.*) {
            .err => |err| try want.expectEqual(.{ .err = err }),
            .compiled => |*compiled| {
                errdefer std.debug.print("residual: {s}\n", .{compiled.partial.residual});
                var got = Outcome.of(&compiled.program, full);
                defer got.deinit();
                try want.expectEqual(got);
            },
        }
    }
};

/// The residual of `program` under `partly` decides as `want` under `full`.
fn expectResidualDecides(
    environment: *env.Env,
    program: *const compiler_program.Program,
    partly: *const eval.Activation,
    full: *const eval.Activation,
    want: Outcome,
) !void {
    var residual = try Residual.of(environment, program, partly);
    defer residual.deinit();
    try residual.expectDecides(full, want);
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

    // A host's `timestamp` of a well-known type that takes a string keeps the
    // writer off it too.
    for ([_][]const u8{ "google.protobuf.Any", "google.protobuf.Value", "google.protobuf.StringValue" }) |param| {
        var taking = try env.Env.initDefault(std.testing.allocator);
        defer taking.deinit();
        try taking.addVarTyped("q", b.dyn_type);
        try taking.addVarTyped("t", taking.types.builtins.timestamp_type);
        _ = try taking.addFunction("timestamp", false, &.{try taking.types.messageOf(param)}, taking.types.builtins.timestamp_type, Pick.ofString);
        try expectWritten(&taking, &.{.{ "t", epoch }}, "[t, q]", "[t, q]");
    }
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
    // No literal holds unknown fields.
    var unknown_name = "".*;
    var bytes = "\x78\x01".*;
    fields[0] = .{ .name = &unknown_name, .value = .{ .bytes = &bytes } };
    try expectWritten(&environment, &.{.{ "m", .{ .message = message } }}, "[m, q]", "[m, q]");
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
    // A negative number is no level, also in parentheses.
    _ = try environment.addFunction("plus", true, &.{ b.int_type, b.int_type }, b.int_type, Pick.ofInt);
    try expectWritten(&environment, &.{.{ "n", .{ .int = -5 } }}, "[[[[n, q]]]]", "[[[[-5, q]]]]");
    try expectWritten(&environment, &.{.{ "n", .{ .int = -5 } }}, "[[[n.plus(q)]]]", "[[[(-5).plus(q)]]]");
}

test "no written value or wrapper is taller than the stack limit" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    environment.setEnumMode(.strong);
    try environment.addEnumValue("p.q.Color", "RED", 1);
    _ = try environment.addMessage("t.M");
    try environment.addVarTyped("q", b.dyn_type);
    try environment.addVarTyped("v", b.dyn_type);
    try environment.addVarTyped("l", try environment.types.listOf(b.int_type));
    try environment.addVarTyped("c", environment.types.lookupEnum("p.q.Color").?.ty);

    var one = [_]value.Value{.{ .int = -1 }};
    const list: value.Value = .{ .list = .fromOwnedSlice(&one) };
    var entry = [_]value.MapEntry{.{ .key = .{ .int = 1 }, .value = list }};
    var some = list;
    for ([_]struct { []const u8, value.Value, []const u8 }{
        .{ "l", list, "[-1]" },
        .{ "v", list, ".dyn([-1])" },
        .{ "v", .{ .list = .empty }, ".dyn([])" },
        .{ "v", .{ .map = .fromOwnedSlice(&entry) }, ".dyn({1: [-1]})" },
        .{ "v", .{ .optional = .{ .value = &some } }, ".dyn(.optional.of([-1]))" },
        .{ "v", .{ .optional = .{ .value = null } }, ".dyn(.optional.none())" },
        .{ "v", .{ .timestamp = .{ .seconds = 5, .nanos = 0 } }, ".dyn(.timestamp(\"1970-01-01T00:00:05Z\"))" },
        .{ "v", .{ .type_name = @constCast("google.protobuf.Timestamp") }, ".dyn(.google.protobuf.Timestamp)" },
        .{ "v", .{ .message = .{ .name = @constCast("t.M") } }, ".dyn(.t.M{})" },
        .{ "c", .{ .enum_value = .{ .type_name = @constCast("p.q.Color"), .value = 1 } }, ".p.q.Color(1)" },
        // A wrapper around a branch, which holds no value.
        .{ "v", .null, ".dyn(size(q))" },
    }) |case| {
        const source = try std.fmt.allocPrint(allocator, "[{s}, q]", .{if (case[1] == .null) "true ? size(q) : \"s\"" else case[0]});
        defer allocator.free(source);
        const written = try std.fmt.allocPrint(allocator, "[{s}, q]", .{case[2]});
        defer allocator.free(written);

        // The parser refuses the text from one byte below its weight, and there
        // the writer keeps the source.
        var tree = try parser.parse(allocator, written);
        defer tree.deinit();
        const heights = try unparse_mod.heights(allocator, &tree);
        defer allocator.free(heights);
        const weight = heights[@backingInt(tree.root.?)].weight;
        try expectParses(written, weight);
        try std.testing.expectError(error.ExpressionNestingExceeded, expectParses(written, weight - 1));
        for ([_]struct { u32, []const u8 }{ .{ weight, written }, .{ weight - 1, source } }) |limit| {
            environment.setParseLimits(.{ .stack_bytes = limit[0] });
            try expectWritten(&environment, &.{.{ case[0], case[1] }}, source, limit[1]);
        }
        environment.setParseLimits(.{});
    }
}

fn expectParses(source: []const u8, stack_bytes: u32) !void {
    var tree = try parser.parseWithOptions(std.testing.allocator, source, .{ .limits = .{ .stack_bytes = stack_bytes } });
    tree.deinit();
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

fn partialEvaluateAndDrop(
    allocator: std.mem.Allocator,
    program: *const compiler_program.Program,
    activation: *const eval.Activation,
) !void {
    var result = try partialEvaluate(allocator, program, activation);
    result.deinit();
}

fn unparseAndDrop(allocator: std.mem.Allocator, program: *const compiler_program.Program) !void {
    allocator.free(try unparse_mod.unparse(allocator, &program.ast));
}

test "every allocation failure in partial evaluation is returned and leaves nothing behind" {
    const corpus = try eval.Corpus.init();
    defer corpus.deinit();
    for (eval.Corpus.expressions) |expr| {
        errdefer std.debug.print("expression: {s}\n", .{expr});
        var program = try checker.compile(std.testing.allocator, &corpus.environment, expr);
        defer program.deinit();
        for ([_]*const eval.Activation{ &corpus.activation, &corpus.unknown }) |activation| {
            try std.testing.checkAllAllocationFailures(std.testing.allocator, partialEvaluateAndDrop, .{ &program, activation });
        }
        try std.testing.checkAllAllocationFailures(std.testing.allocator, unparseAndDrop, .{&program});
    }
}

test "the optimized program and the unparsed texts decide as the original" {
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
        const read = readVariables(expr, &Assignment.variables);
        var program = try checker.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        var optimized = try compileOptimized(std.testing.allocator, &environment, expr);
        defer optimized.deinit();
        try expectEquivalent(&program, &optimized, read);

        for ([_]*const compiler_program.Program{ &program, &optimized }) |source| {
            const text = try unparse_mod.unparse(std.testing.allocator, &source.ast);
            defer std.testing.allocator.free(text);
            errdefer std.debug.print("unparsed: {s}\n", .{text});
            var again = try checker.compile(std.testing.allocator, &environment, text);
            defer again.deinit();
            try expectEquivalent(&program, &again, read);
        }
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
