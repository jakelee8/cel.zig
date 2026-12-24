const std = @import("std");
const cpu_time = @import("../util/cpu_time.zig");
const ast = @import("../parse/ast.zig");
const check_macro = @import("check_macro.zig");
const check_overload = @import("check_overload.zig");
const compile_prepare = @import("../compiler/prepare.zig");
const compiler_program = @import("../compiler/program.zig");
const env = @import("../env/env.zig");
const InlineList = @import("../util/inline_list.zig").InlineList;
const parser = @import("../parse/parser.zig");
const repeated = @import("../parse/test_source.zig").repeated;
const resolve = @import("resolve.zig");
const schema = @import("../env/schema.zig");
const scope_mod = @import("../compiler/scope.zig");
const stdlib = @import("../library/stdlib.zig");
const strings = @import("../parse/string_table.zig");
const types = @import("../env/types.zig");
const typing = @import("typing.zig");
const validate = @import("validate.zig");

pub const Error = parser.Error || error{
    UndefinedIdentifier,
    InvalidUnaryOperand,
    InvalidBinaryOperand,
    InvalidConditionalCondition,
    InvalidConditionalArms,
    InvalidIndexOperand,
    InvalidSelectOperand,
    InvalidCall,
    InvalidMapKeyType,
    HeterogeneousList,
    HeterogeneousMap,
    UnknownMessageType,
    UnknownMessageField,
    InvalidMessageField,
    DuplicateMessageField,
    InvalidMacro,
    InvalidOptionalLiteral,
    /// A validator of the environment reported an error.
    ValidationFailed,
};

/// What a checked compile found: the program, unless an issue is an error, and
/// every issue of the validators of the environment.
pub const CompileIssues = struct {
    program: ?Program,
    issues: validate.ValidationResult,

    pub fn deinit(self: *CompileIssues) void {
        if (self.program) |*program| program.deinit();
        self.issues.deinit();
    }
};

pub const MacroCall = compiler_program.MacroCall;
pub const BindingRef = compiler_program.BindingRef;
pub const CallResolution = compiler_program.CallResolution;
pub const Program = compiler_program.Program;
const Name = compiler_program.Name;
pub const PrepareError = compile_prepare.PrepareError;

pub fn compile(
    allocator: std.mem.Allocator,
    environment: *env.Env,
    source: []const u8,
) Error!Program {
    const tree = try parser.parseWithOptions(allocator, source, environment.parserOptions());
    return compileParsed(allocator, environment, tree);
}

pub fn compileWithIssues(
    allocator: std.mem.Allocator,
    environment: *env.Env,
    source: []const u8,
) Error!CompileIssues {
    const tree = try parser.parseWithOptions(allocator, source, environment.parserOptions());
    return validated(allocator, environment, tree);
}

pub fn compileUnchecked(
    allocator: std.mem.Allocator,
    environment: *env.Env,
    source: []const u8,
) parser.Error!Program {
    const tree = try parser.parseWithOptions(allocator, source, environment.parserOptions());
    return compileParsedMode(.unchecked, allocator, environment, tree);
}

pub fn compileParsed(
    analysis_allocator: std.mem.Allocator,
    environment: *env.Env,
    tree: ast.Ast,
) Error!Program {
    var outcome = try validated(analysis_allocator, environment, tree);
    // Only the issues: the program is the caller's.
    defer outcome.issues.deinit();
    return outcome.program orelse Error.ValidationFailed;
}

/// Checks `tree` and runs the validators of the environment on the program.
fn validated(analysis_allocator: std.mem.Allocator, environment: *env.Env, tree: ast.Ast) Error!CompileIssues {
    var program = try compileParsedMode(.checked, analysis_allocator, environment, tree);
    errdefer program.deinit();
    var issues: validate.ValidationResult = .{ .issues = .empty, .allocator = analysis_allocator };
    errdefer issues.deinit();
    try validate.runEnvValidators(analysis_allocator, environment, &program, &issues);
    // The issues outlive a program that is rejected, so no message may point
    // into it.
    for (issues.issues.items) |*issue| {
        if (issue.owned) continue;
        issue.message = try analysis_allocator.dupe(u8, issue.message);
        issue.owned = true;
    }
    if (!issues.hasErrors()) return .{ .program = program, .issues = issues };
    program.deinit();
    return .{ .program = null, .issues = issues };
}

pub fn compileParsedUnchecked(
    analysis_allocator: std.mem.Allocator,
    environment: *env.Env,
    tree: ast.Ast,
) parser.Error!Program {
    return compileParsedMode(.unchecked, analysis_allocator, environment, tree);
}

const CompileMode = enum {
    checked,
    unchecked,
};

fn compileParsedMode(
    comptime mode: CompileMode,
    analysis_allocator: std.mem.Allocator,
    environment: *env.Env,
    tree: ast.Ast,
) (if (mode == .checked) Error else parser.Error)!Program {
    errdefer {
        var temp = tree;
        temp.deinit();
    }
    try prepareEnvironment(environment);

    // The types that a compile derives go to an overlay that ends with the
    // compile, so that the shared type table does not keep them. `view`
    // borrows all else from `environment`.
    var overlay = environment.types.extend(analysis_allocator);
    errdefer overlay.deinit();
    overlay.bounded = true;
    var view = environment.*;
    view.types = &overlay;

    var resolutions: std.ArrayListUnmanaged(CallResolution) = .empty;
    errdefer resolutions.deinit(analysis_allocator);
    try resolutions.resize(analysis_allocator, tree.nodes.items.len);
    @memset(resolutions.items, .none);

    var operator_resolutions: std.ArrayListUnmanaged(?env.ResolutionRef) = .empty;
    errdefer operator_resolutions.deinit(analysis_allocator);
    try operator_resolutions.resize(analysis_allocator, tree.nodes.items.len);
    @memset(operator_resolutions.items, null);

    var candidates: std.ArrayListUnmanaged(env.ResolutionRef) = .empty;
    errdefer candidates.deinit(analysis_allocator);

    var type_arguments: std.AutoHashMapUnmanaged(ast.Index, void) = .empty;
    errdefer type_arguments.deinit(analysis_allocator);

    var free_branches: std.AutoHashMapUnmanaged(ast.Index, void) = .empty;
    errdefer free_branches.deinit(analysis_allocator);
    var fixes_binding_type = false;

    // The static type of each node, `dyn` for one that is no expression of
    // its own, such as the name that a macro binds.
    const node_types = try analysis_allocator.alloc(types.TypeRef, tree.nodes.items.len);
    errdefer analysis_allocator.free(node_types);
    @memset(node_types, environment.types.builtins.dyn_type);

    var names: std.ArrayListUnmanaged(Name) = .empty;
    errdefer names.deinit(analysis_allocator);
    var name_of: []u32 = &.{};
    errdefer analysis_allocator.free(name_of);

    var result_denotes: ?types.Denoted = null;
    const derived_type = switch (mode) {
        .checked => blk: {
            var typed_checker = Checker{
                .allocator = analysis_allocator,
                .env = &view,
                .ast = &tree,
                .resolutions = resolutions.items,
                .operator_resolutions = operator_resolutions.items,
                .node_types = node_types,
                .type_arguments = &type_arguments,
                .free_branches = &free_branches,
                .names = &names,
                .name_of = &name_of,
                .candidates = &candidates,
            };
            defer {
                typed_checker.scope.deinit(analysis_allocator);
                typed_checker.type_mappings.deinit(analysis_allocator);
                typed_checker.call_denotes.deinit(analysis_allocator);
                typed_checker.open_types.deinit(analysis_allocator);
            }
            const raw_result = try typed_checker.check(tree.root.?);
            fixes_binding_type = try typed_checker.judgeOpenTypes();
            try typed_checker.substituteNodeTypes();
            if (try typed_checker.denotes(tree.root.?)) |known| {
                result_denotes = .{ .type = try typed_checker.substituteType(known.type, true), .depth = known.depth };
            }
            break :blk try typed_checker.substituteType(raw_result, true);
        },
        .unchecked => blk: {
            var untyped: UncheckedCompiler = .{ .checker = .{
                .allocator = analysis_allocator,
                .env = &view,
                .ast = &tree,
                .resolutions = resolutions.items,
                .operator_resolutions = operator_resolutions.items,
                .node_types = node_types,
                .type_arguments = &type_arguments,
                .free_branches = &free_branches,
                .names = &names,
                .name_of = &name_of,
                .candidates = &candidates,
            } };
            defer {
                untyped.checker.scope.deinit(analysis_allocator);
                untyped.checker.type_mappings.deinit(analysis_allocator);
                untyped.checker.call_denotes.deinit(analysis_allocator);
            }
            break :blk try untyped.walk(tree.root.?);
        },
    };
    const result_type = try environment.types.adopt(&overlay, derived_type);
    if (result_denotes) |*known| known.type = try environment.types.adopt(&overlay, known.type);
    // The program keeps the overlay only when a node type lives in it.
    const keeps_overlay = for (node_types) |ty| {
        if (@backingInt(ty) >= overlay.parent_len) break true;
    } else false;
    // The program outlives the container of the environment, which a host
    // can change.
    const container = try analysis_allocator.dupe(u8, environment.container orelse "");
    // Nothing fails from here on.
    if (!keeps_overlay) overlay.deinit();
    for (names.items) |*name| {
        if (mode == .checked) name.tries = 0;
        if (name.tries == 0) {
            name.open = .{ .at = null };
        } else if (name.open.at) |at| {
            if (environment.container) |held| {
                if (at.ptr == held.ptr) name.open.at = container[0..at.len];
            }
        }
    }
    return .{
        .env = environment,
        .ast = tree,
        .analysis_allocator = analysis_allocator,
        .call_resolution = resolutions,
        .operator_resolution = operator_resolutions,
        .result_type = result_type,
        .result_denotes = result_denotes,
        .type_arguments = type_arguments,
        .free_branches = free_branches,
        .fixes_binding_type = fixes_binding_type,
        .node_types = node_types,
        .type_overlay = if (keeps_overlay) overlay else null,
        .candidates = candidates,
        .names = names,
        .name_of = name_of,
        .container = container,
    };
}

pub fn prepareEnvironment(environment: *env.Env) PrepareError!void {
    return compile_prepare.prepareEnvironment(environment);
}

/// `Env.findDynamicFunctionScoped`, which fails when a matcher could not
/// allocate a type. The lookup goes on after such a matcher, so a later one
/// can still report a match.
fn findDynamicFunction(
    environment: *const env.Env,
    allocator: std.mem.Allocator,
    name: []const u8,
    absolute: bool,
    receiver_style: bool,
    params: []const types.TypeRef,
) std.mem.Allocator.Error!?env.DynamicResolution {
    const found = try environment.findDynamicFunctionScoped(allocator, name, absolute, receiver_style, params);
    if (environment.types.alloc_failed) return error.OutOfMemory;
    return found;
}

/// Records what each call runs without rejecting any expression for its types.
/// Its types are those that the tree shows, `dyn` elsewhere.
const UncheckedCompiler = struct {
    /// For its scope, its names and its operator rule.
    checker: Checker,

    /// What `cel.index` and `cel.iterVar` resolve to without their literal
    /// arguments: no block is that deep, so nothing is found.
    const no_binding: CallResolution = .{ .block_index = .{ .depth = std.math.maxInt(u32), .index = 0 } };

    fn walk(self: *UncheckedCompiler, index: ast.Index) parser.Error!types.TypeRef {
        const ty = try self.walkNode(index);
        self.checker.node_types[@backingInt(index)] = ty;
        return ty;
    }

    fn walkNode(self: *UncheckedCompiler, index: ast.Index) parser.Error!types.TypeRef {
        const c = &self.checker;
        const builtins = &c.env.types.builtins;
        return switch (c.ast.node(index).data) {
            .literal_int => builtins.int_type,
            .literal_uint => builtins.uint_type,
            .literal_double => builtins.double_type,
            .literal_string => builtins.string_type,
            .literal_bytes => builtins.bytes_type,
            .literal_bool => builtins.bool_type,
            .literal_null => builtins.null_type,
            .ident => |name_ref| self.walkIdent(index, name_ref),
            .unary => |unary| blk: {
                const operand = try self.walk(unary.expr);
                _ = c.unaryType(index, unary.op, operand) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
                break :blk try self.operatorResult(index, builtins.dyn_type);
            },
            .binary => |binary| blk: {
                const lhs = try self.walk(binary.left);
                const rhs = try self.walk(binary.right);
                // The rule tries the host overload that a checked compile
                // tries. A match of its type parameters ends with the node.
                const mark = c.type_mappings.mark();
                defer c.type_mappings.rollback(mark);
                _ = c.binaryType(index, binary.op, lhs, rhs) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
                break :blk try self.operatorResult(index, switch (binary.op) {
                    .logical_and, .logical_or, .less, .less_equal, .greater, .greater_equal, .equal, .not_equal, .in_set => builtins.bool_type,
                    .add, .subtract, .multiply, .divide, .remainder => builtins.dyn_type,
                });
            },
            .conditional => |conditional| blk: {
                _ = try self.walk(conditional.condition);
                _ = try self.walk(conditional.then_expr);
                _ = try self.walk(conditional.else_expr);
                break :blk builtins.dyn_type;
            },
            .list => |range| blk: {
                for (0..range.len) |i| _ = try self.walk(c.ast.list_items.items[range.start + i].value);
                break :blk try c.env.types.listOf(builtins.dyn_type);
            },
            .map => |range| blk: {
                for (0..range.len) |i| {
                    const entry = c.ast.map_entries.items[range.start + i];
                    _ = try self.walk(entry.key);
                    _ = try self.walk(entry.value);
                }
                break :blk try c.env.types.mapOf(builtins.dyn_type, builtins.dyn_type);
            },
            .index => |access| blk: {
                _ = try self.walk(access.target);
                _ = try self.walk(access.index);
                break :blk builtins.dyn_type;
            },
            .select => |select| blk: {
                if (!select.optional and !c.qualifiedExprShadowedByLocal(index)) {
                    if (try resolve.joinQualifiedExpr(parser.Error, c, index)) |name| {
                        defer c.allocator.free(name.text);
                        _ = try self.walkName(index, name.text, name.absolute);
                    }
                }
                _ = try self.walk(select.target);
                break :blk builtins.dyn_type;
            },
            .call => |call| self.walkCall(index, call),
            .receiver_call => |call| self.walkReceiverCall(index, call),
            .message => |msg| self.walkMessage(index, msg),
        };
    }

    /// Records what a name that no macro binds can mean: its declaration, when
    /// there is one, and the names before it that the activation is asked for.
    /// Returns the type of a declared variable, else `dyn`.
    fn walkName(self: *UncheckedCompiler, index: ast.Index, name: []const u8, absolute: bool) parser.Error!types.TypeRef {
        const c = &self.checker;
        const named = resolve.lookupName(parser.Error, c, name, absolute) catch |err| return @errorCast(err);
        if (named) |found| {
            try c.record(index, found.entry);
            return if (found.entry.found == .variable) found.type else c.env.types.builtins.dyn_type;
        }
        try c.record(index, .{ .tries = std.math.maxInt(u32), .open = c.env.prefixes(name, absolute), .found = .none });
        return c.env.types.builtins.dyn_type;
    }

    /// The result type of the overload that the operator rule recorded, else
    /// `otherwise`.
    fn operatorResult(self: *UncheckedCompiler, index: ast.Index, otherwise: types.TypeRef) parser.Error!types.TypeRef {
        const ref = self.checker.operator_resolutions[@backingInt(index)] orelse return otherwise;
        return check_overload.overloadResult(&self.checker, ref);
    }

    fn walkMessage(self: *UncheckedCompiler, index: ast.Index, msg: ast.MessageInit) parser.Error!types.TypeRef {
        const c = &self.checker;
        for (0..msg.fields.len) |i| _ = try self.walk(c.ast.field_inits.items[msg.fields.start + i].value);
        var storage: std.ArrayListUnmanaged(u8) = .empty;
        defer storage.deinit(c.allocator);
        var small: [256]u8 = undefined;
        const name = try resolve.joinNameRefInto(parser.Error, c, msg.name, &storage, small[0..]);
        const desc = try c.env.lookupMessageScoped(c.allocator, name, msg.name.absolute) orelse return c.env.types.builtins.dyn_type;
        try c.record(index, .{ .found = .{ .type_name = desc.name } });
        return c.env.types.messageOf(desc.name);
    }

    fn walkIdent(self: *UncheckedCompiler, index: ast.Index, name_ref: ast.NameRef) parser.Error!types.TypeRef {
        const c = &self.checker;
        if (!name_ref.absolute and name_ref.segments.len == 1) {
            if (c.scope.lookupName(.{ .ident = c.ast.name_segments.items[name_ref.segments.start] })) |ty| return ty;
        }
        var storage: std.ArrayListUnmanaged(u8) = .empty;
        defer storage.deinit(c.allocator);
        var small: [256]u8 = undefined;
        const name = try resolve.joinNameRefInto(parser.Error, c, name_ref, &storage, small[0..]);
        return self.walkName(index, name, name_ref.absolute);
    }

    /// Records the macro of the node and walks its arguments, each in the
    /// scope that it is evaluated in. A binder that is no name binds nothing,
    /// and the macro then fails when it is evaluated.
    fn walkMacro(self: *UncheckedCompiler, index: ast.Index, macro: MacroCall, range: ast.Range) parser.Error!void {
        const c = &self.checker;
        c.resolutions[@backingInt(index)] = .{ .macro = macro };
        const args = c.ast.expr_ranges.items[range.start..][0..range.len];
        const shape = compiler_program.macroArguments(macro, args.len);

        // Only `cel.bind` has arguments between the binders and the body, its
        // value, whose type the bound name has.
        var bound_ty = c.env.types.builtins.dyn_type;
        for (args[shape.binders..shape.body]) |arg| bound_ty = try self.walk(arg);

        var bound: usize = 0;
        defer for (0..bound) |_| {
            _ = c.scope.popName();
        };
        for (args[0..shape.binders]) |arg| {
            const ref = scope_mod.bindingRefOf(c.ast, arg) orelse continue;
            try c.scope.pushName(c.allocator, ref, bound_ty);
            bound += 1;
        }
        for (args[shape.body..]) |arg| _ = try self.walk(arg);
    }

    /// `cel.block`: each slot sees the slots before it.
    fn walkBlock(self: *UncheckedCompiler, index: ast.Index, range: ast.Range) parser.Error!void {
        const c = &self.checker;
        c.resolutions[@backingInt(index)] = .{ .macro = .block };
        const args = c.ast.expr_ranges.items[range.start..][0..range.len];
        const slots = switch (c.ast.node(args[0]).data) {
            .list => |list| list,
            else => {
                for (args) |arg| _ = try self.walk(arg);
                return;
            },
        };
        try c.scope.openFrame(c.allocator);
        defer c.scope.closeFrame();
        for (0..slots.len) |i| {
            const ty = try self.walk(c.ast.list_items.items[slots.start + i].value);
            try c.scope.appendSlot(c.allocator, ty);
        }
        _ = try self.walk(args[1]);
    }

    /// The type of `cel.bind`, `cel.block`, `cel.index` or `cel.iterVar`: that
    /// of the slot or binding that a read finds, else `dyn`. Null when the call
    /// is none of them.
    fn walkCelMacro(self: *UncheckedCompiler, index: ast.Index, name: []const u8, args: ast.Range) parser.Error!?types.TypeRef {
        const c = &self.checker;
        const dyn_type = c.env.types.builtins.dyn_type;
        const resolution = &c.resolutions[@backingInt(index)];
        if (std.mem.eql(u8, name, "bind") and args.len == 3) {
            try self.walkMacro(index, .bind, args);
        } else if (std.mem.eql(u8, name, "block") and args.len == 2) {
            try self.walkBlock(index, args);
        } else if (std.mem.eql(u8, name, "index") and args.len == 1) {
            const arg = c.ast.expr_ranges.items[args.start];
            _ = try self.walk(arg);
            // Without an open block this is depth 0, which nothing has then.
            const depth = c.scope.depth() -| 1;
            if (scope_mod.u32Literal(c.ast, arg)) |slot| {
                resolution.* = .{ .block_index = .{ .depth = depth, .index = slot } };
                return c.scope.slot(depth, slot) orelse dyn_type;
            }
            resolution.* = no_binding;
        } else if (std.mem.eql(u8, name, "iterVar") and args.len == 2) {
            for (c.ast.expr_ranges.items[args.start..][0..args.len]) |arg| _ = try self.walk(arg);
            if (scope_mod.iterVarOf(c.ast, args)) |ref| {
                resolution.* = .{ .iter_var = ref };
                return c.scope.lookupName(.{ .iter_var = ref }) orelse dyn_type;
            }
            resolution.* = no_binding;
        } else return null;
        return dyn_type;
    }

    fn walkCall(self: *UncheckedCompiler, index: ast.Index, call: ast.Call) parser.Error!types.TypeRef {
        const c = &self.checker;
        const builtins = &c.env.types.builtins;
        const simple = c.nameRefText(call.name);
        if (!call.name.absolute and simple != null and std.mem.eql(u8, simple.?, "has") and call.args.len == 1) {
            try self.walkMacro(index, .has, call.args);
            return builtins.bool_type;
        }
        var storage: std.ArrayListUnmanaged(u8) = .empty;
        defer storage.deinit(c.allocator);
        var small: [256]u8 = undefined;
        const name = try resolve.joinNameRefInto(parser.Error, c, call.name, &storage, small[0..]);
        if (!call.name.absolute and std.mem.startsWith(u8, name, "cel.")) {
            if (try self.walkCelMacro(index, name["cel.".len..], call.args)) |ty| return ty;
        }

        var params = InlineList(types.TypeRef, 8).init(c.allocator);
        defer params.deinit();
        try self.walkArgs(call.args, &params);
        if (try self.enumConstructor(index, name, call.name.absolute, call.args)) |ty| return ty;
        return try self.resolveFunction(index, name, call.name.absolute, false, params.items(), .{ .rest = call.args }) orelse builtins.dyn_type;
    }

    fn walkArgs(self: *UncheckedCompiler, range: ast.Range, params: *InlineList(types.TypeRef, 8)) parser.Error!void {
        for (self.checker.ast.expr_ranges.items[range.start..][0..range.len]) |arg| {
            try params.append(try self.walk(arg));
        }
    }

    fn enumConstructor(self: *UncheckedCompiler, index: ast.Index, name: []const u8, absolute: bool, args: ast.Range) parser.Error!?types.TypeRef {
        const c = &self.checker;
        if (c.env.enum_mode != .strong or args.len != 1) return null;
        const found = try c.env.findEnumScoped(c.allocator, name, absolute) orelse return null;
        c.resolutions[@backingInt(index)] = .{ .enum_ctor = found.decl.name };
        return try c.env.types.import(found.types, found.decl.ty);
    }

    /// `Checker.resolveFunction` over the types that the tree shows. A match of
    /// its type parameters ends with the call.
    fn resolveFunction(
        self: *UncheckedCompiler,
        index: ast.Index,
        name: []const u8,
        absolute: bool,
        receiver_style: bool,
        params: []const types.TypeRef,
        arguments: check_overload.Arguments,
    ) parser.Error!?types.TypeRef {
        const c = &self.checker;
        const mark = c.type_mappings.mark();
        defer c.type_mappings.rollback(mark);
        // The only errors of a resolution are those of an allocation.
        const result = c.resolveFunction(index, name, absolute, receiver_style, params, arguments) catch |err| return @errorCast(err);
        var found = result orelse return null;
        // A checked compile alone says what a type parameter of the result
        // stands for.
        switch (c.resolutions[@backingInt(index)]) {
            .custom => |resolved| found = try check_overload.overloadResult(c, resolved.ref),
            else => {},
        }
        return c.substituteType(found, true) catch |err| return @errorCast(err);
    }

    fn walkReceiverCall(self: *UncheckedCompiler, index: ast.Index, call: ast.ReceiverCall) parser.Error!types.TypeRef {
        const c = &self.checker;
        const builtins = &c.env.types.builtins;
        const name = c.ast.strings.get(call.name);
        if (c.receiverTargetIsNamespace(call.target, "cel")) {
            if (try self.walkCelMacro(index, name, call.args)) |ty| return ty;
        }

        if (self.receiverMacro(name, call.args.len)) |macro| {
            const target = try self.walk(call.target);
            try self.walkMacro(index, macro, call.args);
            return switch (macro) {
                .all, .exists, .exists_one => builtins.bool_type,
                .filter, .map, .map_filter, .transform_list, .transform_list_filter => try c.env.types.listOf(builtins.dyn_type),
                .opt_map, .opt_flat_map => try c.env.types.optionalOf(builtins.dyn_type),
                .transform_map, .transform_map_filter, .transform_map_entry, .transform_map_entry_filter => try c.env.types.mapOf(builtins.dyn_type, builtins.dyn_type),
                .sort_by => target,
                .has, .bind, .block => unreachable,
            };
        }

        // Slot 0 takes the target type for the receiver lookup.
        var params = InlineList(types.TypeRef, 8).init(c.allocator);
        defer params.deinit();
        try params.append(builtins.dyn_type);
        try self.walkArgs(call.args, &params);

        // A target that spells a name can qualify a function, as in
        // `math.greatest`.
        if (!c.qualifiedExprShadowedByLocal(call.target)) {
            if (try resolve.joinQualifiedCallName(parser.Error, c, call.target, call.name)) |qualified| {
                defer c.allocator.free(qualified.text);
                if (try self.enumConstructor(index, qualified.text, qualified.absolute, call.args)) |ty| return ty;
                if (try self.resolveFunction(index, qualified.text, qualified.absolute, false, params.items()[1..], .{ .rest = call.args })) |result| return result;
            }
        }

        params.itemsMut()[0] = try self.walk(call.target);
        return try self.resolveFunction(index, name, false, true, params.items(), .{ .target = call.target, .rest = call.args }) orelse builtins.dyn_type;
    }

    /// The comprehension or optional macro that a receiver call is.
    fn receiverMacro(self: *UncheckedCompiler, name: []const u8, args: u32) ?MacroCall {
        const environment = self.checker.env;
        const eql = std.mem.eql;
        if (args == 2 or args == 3) {
            if (eql(u8, name, "all")) return .all;
            if (eql(u8, name, "exists")) return .exists;
            if (eql(u8, name, "exists_one") or eql(u8, name, "existsOne")) return .exists_one;
            if (eql(u8, name, "map")) return if (args == 2) .map else .map_filter;
        }
        if (args == 2) {
            if (eql(u8, name, "filter")) return .filter;
            if (environment.optional_types) {
                if (eql(u8, name, "optMap")) return .opt_map;
                if (eql(u8, name, "optFlatMap")) return .opt_flat_map;
            }
            if (eql(u8, name, "sortBy") and environment.hasLibrary("cel.lib.ext.lists")) return .sort_by;
        }
        if ((args == 3 or args == 4) and environment.hasLibrary("cel.lib.ext.comprev2")) {
            if (eql(u8, name, "transformList")) return if (args == 3) .transform_list else .transform_list_filter;
            if (eql(u8, name, "transformMap")) return if (args == 3) .transform_map else .transform_map_filter;
            if (eql(u8, name, "transformMapEntry")) return if (args == 3) .transform_map_entry else .transform_map_entry_filter;
        }
        return null;
    }
};

const Checker = struct {
    allocator: std.mem.Allocator,
    env: *env.Env,
    ast: *const ast.Ast,
    resolutions: []CallResolution,
    operator_resolutions: []?env.ResolutionRef,
    /// The type of each binding.
    scope: scope_mod.Scope(types.TypeRef) = .{},
    type_mappings: typing.TypeMappings = .{},
    free_type_var_counter: u32 = 0,
    node_types: []types.TypeRef,
    /// The arguments that a call matched with a `type(T)` parameter.
    type_arguments: *std.AutoHashMapUnmanaged(ast.Index, void),
    free_branches: *std.AutoHashMapUnmanaged(ast.Index, void),
    /// The types that held a free type parameter where they were read.
    open_types: std.ArrayListUnmanaged(OpenType) = .empty,
    /// What the type value that a call returns denotes, when its declaration
    /// says it.
    call_denotes: std.AutoHashMapUnmanaged(ast.Index, types.Denoted) = .empty,
    /// What the program keeps of each name, and where each node's is.
    names: *std.ArrayListUnmanaged(Name),
    name_of: *[]u32,
    /// The static overloads of the calls that have several candidates.
    candidates: *std.ArrayListUnmanaged(env.ResolutionRef),

    pub const TypeMapping = typing.TypeMapping;

    const OpenType = struct {
        /// The type as it was then, with its free parameters.
        type: types.TypeRef,
        /// The branch of a conditional, null for the value of a binding.
        branch: ?ast.Index,
    };

    /// Notes the type of a branch or of the value of a binding when a type
    /// parameter is free in it, which the rest of the expression can fix.
    pub fn noteOpen(self: *Checker, ty: types.TypeRef, branch: ?ast.Index) Error!void {
        const now = try self.substituteType(ty, false);
        if (!self.env.types.holdsTypeParam(now)) return;
        try self.open_types.append(self.allocator, .{ .type = now, .branch = branch });
    }

    /// `scope.pushName`, for the name that a macro binds.
    pub fn bindName(self: *Checker, ref: BindingRef, ty: types.TypeRef) Error!void {
        try self.noteOpen(ty, null);
        try self.scope.pushName(self.allocator, ref, ty);
    }

    /// Records, of the noted types, each branch whose parameter the whole
    /// expression fixed, and returns whether it fixed that of a binding.
    fn judgeOpenTypes(self: *Checker) Error!bool {
        var binding = false;
        for (self.open_types.items) |open| {
            if (!self.wasFixed(open.type, try self.substituteType(open.type, false))) continue;
            if (open.branch) |branch| {
                try self.free_branches.put(self.allocator, branch, {});
            } else binding = true;
        }
        return binding;
    }

    /// Whether `after`, a substitution of `before`, has another type where
    /// `before` has a type parameter: `dyn` too, which keeps a later part from
    /// choosing. A parameter that became another one is still free.
    fn wasFixed(self: *Checker, before: types.TypeRef, after: types.TypeRef) bool {
        if (before == after) return false;
        const spec = self.env.types.spec(after);
        return switch (self.env.types.spec(before)) {
            .type_param => spec != .type_param,
            .list => |element| self.wasFixed(element, spec.list),
            .map => |map| self.wasFixed(map.key, spec.map.key) or self.wasFixed(map.value, spec.map.value),
            .abstract => |abstract| for (abstract.params, spec.abstract.params) |param, other| {
                if (self.wasFixed(param, other)) break true;
            } else false,
            .wrapper => |inner| self.wasFixed(inner, spec.wrapper),
            else => unreachable,
        };
    }

    const StaticResolution = check_overload.StaticResolution();

    const QualifiedName = resolve.QualifiedName;

    pub fn check(self: *Checker, index: ast.Index) Error!types.TypeRef {
        const node = self.ast.node(index);
        const ty = try switch (node.data) {
            .literal_int => self.env.types.builtins.int_type,
            .literal_uint => self.env.types.builtins.uint_type,
            .literal_double => self.env.types.builtins.double_type,
            .literal_string => self.env.types.builtins.string_type,
            .literal_bytes => self.env.types.builtins.bytes_type,
            .literal_bool => self.env.types.builtins.bool_type,
            .literal_null => self.env.types.builtins.null_type,
            .ident => |name_ref| self.checkIdent(index, name_ref),
            .unary => |u| self.checkUnary(index, u),
            .binary => |b| self.checkBinary(index, b),
            .conditional => |c| self.checkConditional(c),
            .list => |range| self.checkList(range),
            .map => |range| self.checkMap(range),
            .index => |access| self.checkIndex(access),
            .select => |select| self.checkSelect(index, select),
            .call => |call| self.checkCall(index, call),
            .receiver_call => |call| self.checkReceiverCall(index, call),
            .message => |msg| self.checkMessage(index, msg),
        };
        self.node_types[@backingInt(index)] = ty;
        return ty;
    }

    /// Replaces the type variables of the node types with what the whole
    /// expression bound them to. A variable that nothing bound is `dyn`.
    fn substituteNodeTypes(self: *Checker) Error!void {
        var done: std.AutoHashMapUnmanaged(types.TypeRef, types.TypeRef) = .empty;
        defer done.deinit(self.allocator);
        for (self.node_types) |*ty| {
            switch (self.env.types.spec(ty.*)) {
                .list, .map, .abstract, .wrapper, .type_param => {},
                else => continue,
            }
            const entry = try done.getOrPut(self.allocator, ty.*);
            if (!entry.found_existing) entry.value_ptr.* = try self.substituteType(ty.*, true);
            ty.* = entry.value_ptr.*;
        }
    }

    fn record(self: *Checker, index: ast.Index, name: Name) std.mem.Allocator.Error!void {
        if (self.name_of.len == 0) {
            self.name_of.* = try self.allocator.alloc(u32, self.ast.nodes.items.len);
            @memset(self.name_of.*, 0);
        }
        try self.names.append(self.allocator, name);
        self.name_of.*[@backingInt(index)] = @intCast(self.names.items.len);
    }

    fn checkIdent(self: *Checker, index: ast.Index, name_ref: ast.NameRef) Error!types.TypeRef {
        if (!name_ref.absolute and name_ref.segments.len == 1) {
            const id = self.ast.name_segments.items[name_ref.segments.start];
            if (self.scope.lookupName(.{ .ident = id })) |ty| return ty;
        }
        const named = try self.lookupIdent(name_ref) orelse return Error.UndefinedIdentifier;
        try self.record(index, named.entry);
        return named.type;
    }

    /// The declaration or type that an identifier which no macro binds names.
    fn lookupIdent(self: *Checker, name_ref: ast.NameRef) Error!?resolve.Named {
        var storage: std.ArrayListUnmanaged(u8) = .empty;
        defer storage.deinit(self.allocator);
        var small: [256]u8 = undefined;
        const name = try self.joinNameRefInto(name_ref, &storage, small[0..]);
        return resolve.lookupName(Error, self, name, name_ref.absolute);
    }

    /// What the value of the node denotes, when it is a type value and the
    /// check knows: from a type name, a message name, the standard `type`
    /// function or a declaration with a `type(T)` result. The node is checked,
    /// in the scope that is open now.
    pub fn denotes(self: *Checker, index: ast.Index) Error!?types.Denoted {
        switch (self.ast.node(index).data) {
            .ident => |name_ref| {
                if (!name_ref.absolute and name_ref.segments.len == 1 and
                    self.scope.binds(self.ast.name_segments.items[name_ref.segments.start])) return null;
                const named = try self.lookupIdent(name_ref) orelse return null;
                return named.denotes;
            },
            .select => |select| {
                const named = try self.lookupSelect(index, select) orelse return null;
                return named.denotes;
            },
            .call, .receiver_call => {
                switch (self.resolutions[@backingInt(index)]) {
                    .custom, .several => return self.call_denotes.get(index),
                    else => {},
                }
                const argument = self.typeCallArgument(index) orelse return null;
                if (try self.denotes(argument)) |known| return .{ .type = known.type, .depth = known.depth + 1 };
                return .{ .type = self.node_types[@backingInt(argument)] };
            },
            else => return null,
        }
    }

    /// The argument of a call of the standard `type` function.
    fn typeCallArgument(self: *Checker, index: ast.Index) ?ast.Index {
        // No prefix gives a receiver call this name.
        const call = switch (self.ast.node(index).data) {
            .call => |call| call,
            else => return null,
        };
        const resolved = switch (self.resolutions[@backingInt(index)]) {
            .dynamic => |resolved| resolved,
            else => return null,
        };
        if (self.env.dynamicFunctionAt(resolved.ref).implementation != stdlib.evalType) return null;
        return self.ast.expr_ranges.items[call.args.start];
    }

    /// Keeps each node whose denotation a match of `type(T)` reads: the
    /// argument, and down through its `type` calls each type value.
    fn keepTypeArguments(self: *Checker, overload: *const env.Overload, arguments: check_overload.Arguments) std.mem.Allocator.Error!void {
        for (overload.denoted_params, 0..) |param, i| {
            if (param == null) continue;
            var node = arguments.at(self.ast, i);
            try self.type_arguments.put(self.allocator, node, {});
            while (self.typeCallArgument(node)) |argument| {
                // Only a type value denotes anything: any other argument of
                // `type` is read by its static type, which no rewrite changes.
                if (self.node_types[@backingInt(argument)] != self.env.types.builtins.type_type) break;
                try self.type_arguments.put(self.allocator, argument, {});
                node = argument;
            }
        }
    }

    fn checkUnary(self: *Checker, index: ast.Index, unary: ast.Unary) Error!types.TypeRef {
        return self.unaryType(index, unary.op, try self.check(unary.expr));
    }

    /// The type of a unary operator on an operand of `operand_ty`. Records the
    /// overload that it runs when that is a host's.
    fn unaryType(self: *Checker, index: ast.Index, op: ast.UnaryOp, operand_ty: types.TypeRef) Error!types.TypeRef {
        const operand_base = self.unwrapWrapperType(operand_ty) orelse operand_ty;
        return switch (op) {
            .logical_not => if (self.isBoolish(operand_ty))
                self.env.types.builtins.bool_type
            else if (try self.resolveUnaryOperator(index, op, operand_ty)) |resolved|
                resolved
            else
                Error.InvalidUnaryOperand,
            .negate => switch (self.env.types.spec(operand_base)) {
                .int, .double => operand_base,
                .dyn, .type_param => self.env.types.builtins.dyn_type,
                else => if (try self.resolveUnaryOperator(index, op, operand_ty)) |resolved|
                    resolved
                else
                    Error.InvalidUnaryOperand,
            },
        };
    }

    fn checkBinary(self: *Checker, index: ast.Index, binary: ast.Binary) Error!types.TypeRef {
        const lhs = try self.check(binary.left);
        const rhs = try self.check(binary.right);
        return self.binaryType(index, binary.op, lhs, rhs);
    }

    /// The type of a binary operator on operands of these types. Records the
    /// overload that it runs when that is a host's: one for `==` or `!=`, and
    /// else one that the built-in rule rejects the operands for.
    fn binaryType(self: *Checker, index: ast.Index, op: ast.BinaryOp, lhs: types.TypeRef, rhs: types.TypeRef) Error!types.TypeRef {
        const lhs_spec = self.env.types.spec(lhs);
        const rhs_spec = self.env.types.spec(rhs);
        const lhs_base = self.unwrapWrapperType(lhs) orelse lhs;
        const rhs_base = self.unwrapWrapperType(rhs) orelse rhs;
        const lhs_base_spec = self.env.types.spec(lhs_base);
        const rhs_base_spec = self.env.types.spec(rhs_base);

        return switch (op) {
            // CEL's own: no overload replaces them.
            .logical_or, .logical_and => if (self.isBoolish(lhs) and self.isBoolish(rhs))
                self.env.types.builtins.bool_type
            else
                Error.InvalidBinaryOperand,
            .equal, .not_equal => if (try self.resolveBinaryOperator(index, op, lhs, rhs)) |resolved|
                resolved
            else
                self.env.types.builtins.bool_type,
            .less, .less_equal, .greater, .greater_equal => blk: {
                if ((lhs_base == rhs_base and self.env.types.isSimpleComparable(lhs_base)) or lhs_spec == .dyn or rhs_spec == .dyn or lhs_base_spec == .dyn or rhs_base_spec == .dyn) {
                    break :blk self.env.types.builtins.bool_type;
                }
                if (try self.joinMatching(lhs_base, rhs_base, types.TypeProvider.isSimpleComparable) != null) {
                    break :blk self.env.types.builtins.bool_type;
                }
                if (lhs_base_spec == .type_param or rhs_base_spec == .type_param) break :blk self.env.types.builtins.bool_type;
                if (try self.resolveBinaryOperator(index, op, lhs, rhs)) |resolved| break :blk resolved;
                // Numbers of different types compare, after a host's operator
                // for them was asked.
                if (self.env.types.isNumeric(lhs_base) and self.env.types.isNumeric(rhs_base)) break :blk self.env.types.builtins.bool_type;
                break :blk Error.InvalidBinaryOperand;
            },
            .add => blk: {
                if (lhs_base == rhs_base and self.env.types.isNumeric(lhs_base)) break :blk lhs_base;
                if (lhs == rhs and (lhs_spec == .string or lhs_spec == .bytes or lhs_spec == .list)) break :blk lhs;
                if (try self.joinMatching(lhs_base, rhs_base, types.TypeProvider.isNumeric)) |joined| break :blk joined;
                if (lhs_base_spec == .type_param or rhs_base_spec == .type_param) break :blk self.env.types.builtins.dyn_type;
                switch (lhs_spec) {
                    .list => |lhs_elem| switch (rhs_spec) {
                        .list => |rhs_elem| {
                            const elem_ty = try self.joinTypes(lhs_elem, rhs_elem);
                            break :blk try self.env.types.listOf(elem_ty);
                        },
                        else => {},
                    },
                    else => {},
                }
                if (lhs_base == self.env.types.builtins.timestamp_type and rhs_base == self.env.types.builtins.duration_type) break :blk lhs_base;
                if (lhs_base == self.env.types.builtins.duration_type and rhs_base == self.env.types.builtins.timestamp_type) break :blk rhs_base;
                if (lhs_base == self.env.types.builtins.duration_type and rhs_base == self.env.types.builtins.duration_type) break :blk lhs_base;
                if (lhs_spec == .dyn or rhs_spec == .dyn or lhs_base_spec == .dyn or rhs_base_spec == .dyn) break :blk self.env.types.builtins.dyn_type;
                if (try self.resolveBinaryOperator(index, op, lhs, rhs)) |resolved| break :blk resolved;
                break :blk Error.InvalidBinaryOperand;
            },
            .subtract, .multiply, .divide, .remainder => blk: {
                if (op == .subtract) {
                    if (lhs_base == self.env.types.builtins.timestamp_type and rhs_base == self.env.types.builtins.timestamp_type) break :blk self.env.types.builtins.duration_type;
                    if (lhs_base == self.env.types.builtins.timestamp_type and rhs_base == self.env.types.builtins.duration_type) break :blk lhs_base;
                    if (lhs_base == self.env.types.builtins.duration_type and rhs_base == self.env.types.builtins.duration_type) break :blk lhs_base;
                }
                if (lhs_base == rhs_base and self.env.types.isNumeric(lhs_base)) break :blk lhs_base;
                if (try self.joinMatching(lhs_base, rhs_base, types.TypeProvider.isNumeric)) |joined| break :blk joined;
                if (lhs_base_spec == .type_param or rhs_base_spec == .type_param) break :blk self.env.types.builtins.dyn_type;
                if (lhs_spec == .dyn or rhs_spec == .dyn or lhs_base_spec == .dyn or rhs_base_spec == .dyn) break :blk self.env.types.builtins.dyn_type;
                if (try self.resolveBinaryOperator(index, op, lhs, rhs)) |resolved| break :blk resolved;
                break :blk Error.InvalidBinaryOperand;
            },
            .in_set => switch (rhs_spec) {
                .list => |elem_ty| self.memberType(index, lhs, elem_ty, rhs),
                .map => |m| self.memberType(index, lhs, m.key, rhs),
                .dyn => self.env.types.builtins.bool_type,
                // A value is no member of itself, whatever its type.
                .type_param => if (lhs != rhs) self.env.types.builtins.bool_type else Error.InvalidBinaryOperand,
                else => if (try self.resolveBinaryOperator(index, op, lhs, rhs)) |resolved|
                    resolved
                else
                    Error.InvalidBinaryOperand,
            },
        };
    }

    /// The type of `in` for a value of `lhs` in the container `rhs`, whose
    /// elements or keys have the type `member`.
    fn memberType(self: *Checker, index: ast.Index, lhs: types.TypeRef, member: types.TypeRef, rhs: types.TypeRef) Error!types.TypeRef {
        const bool_type = self.env.types.builtins.bool_type;
        const lhs_spec = self.env.types.spec(lhs);
        const member_spec = self.env.types.spec(member);
        if (lhs == member or lhs_spec == .dyn or lhs_spec == .type_param or member_spec == .dyn or member_spec == .type_param or
            (self.unwrapWrapperType(lhs) orelse lhs) == (self.unwrapWrapperType(member) orelse member)) return bool_type;
        if (try self.resolveBinaryOperator(index, .in_set, lhs, rhs)) |resolved| return resolved;
        // Such as `[]` in a list of lists.
        const mark = self.type_mappings.mark();
        if (try self.isAssignableType(member, lhs)) return bool_type;
        self.type_mappings.rollback(mark);
        return Error.InvalidBinaryOperand;
    }

    /// The type that `accepts` and that both operands of an operator fit, if
    /// there is one. A failed match leaves no type mapping.
    fn joinMatching(
        self: *Checker,
        lhs: types.TypeRef,
        rhs: types.TypeRef,
        comptime accepts: fn (*const types.TypeProvider, types.TypeRef) bool,
    ) Error!?types.TypeRef {
        const mark = self.type_mappings.mark();
        if (try self.isAssignableType(lhs, rhs)) {
            const joined = try self.mostGeneral(lhs, rhs);
            if (accepts(self.env.types, joined)) return joined;
        }
        self.type_mappings.rollback(mark);
        if (try self.isAssignableType(rhs, lhs)) {
            const joined = try self.mostGeneral(rhs, lhs);
            if (accepts(self.env.types, joined)) return joined;
        }
        self.type_mappings.rollback(mark);
        return null;
    }

    fn checkConditional(self: *Checker, conditional: ast.Conditional) Error!types.TypeRef {
        const cond_ty = try self.check(conditional.condition);
        if (!self.isBoolish(cond_ty)) return Error.InvalidConditionalCondition;

        const then_ty = try self.checkBranch(conditional.then_expr);
        const else_ty = try self.checkBranch(conditional.else_expr);
        return try self.joinTypes(then_ty, else_ty);
    }

    fn checkBranch(self: *Checker, branch: ast.Index) Error!types.TypeRef {
        const ty = try self.check(branch);
        try self.noteOpen(ty, branch);
        return ty;
    }

    fn checkList(self: *Checker, range: ast.Range) Error!types.TypeRef {
        if (range.len == 0) return self.env.types.listOf(try self.newTypeVar());

        const first_item = self.ast.list_items.items[range.start];
        var elem_ty = try self.checkOptionalLiteralElement(first_item.optional, first_item.value);
        var i: usize = 1;
        while (i < range.len) : (i += 1) {
            const item = self.ast.list_items.items[range.start + i];
            const next_ty = try self.checkOptionalLiteralElement(item.optional, item.value);
            elem_ty = try self.joinTypes(elem_ty, next_ty);
        }
        return self.env.types.listOf(elem_ty);
    }

    fn checkMap(self: *Checker, range: ast.Range) Error!types.TypeRef {
        if (range.len == 0) return self.env.types.mapOf(
            try self.newTypeVar(),
            try self.newTypeVar(),
        );

        const first = self.ast.map_entries.items[range.start];
        var key_ty = try self.check(first.key);
        var val_ty = try self.checkOptionalLiteralElement(first.optional, first.value);
        if (!self.isValidMapKey(key_ty)) return Error.InvalidMapKeyType;

        var i: usize = 1;
        while (i < range.len) : (i += 1) {
            const entry = self.ast.map_entries.items[range.start + i];
            const next_key = try self.check(entry.key);
            const next_value = try self.checkOptionalLiteralElement(entry.optional, entry.value);
            if (!self.isValidMapKey(next_key)) return Error.InvalidMapKeyType;
            key_ty = try self.joinTypes(key_ty, next_key);
            if (!self.isValidMapKey(key_ty)) return Error.InvalidMapKeyType;
            val_ty = try self.joinTypes(val_ty, next_value);
        }
        return self.env.types.mapOf(key_ty, val_ty);
    }

    fn checkIndex(self: *Checker, access: ast.IndexAccess) Error!types.TypeRef {
        const target_ty = try self.check(access.target);
        const index_ty = try self.check(access.index);
        return self.indexType(target_ty, index_ty, access.optional);
    }

    pub fn indexType(self: *Checker, target_ty: types.TypeRef, index_ty: types.TypeRef, optional: bool) Error!types.TypeRef {
        const optional_inner = self.optionalInnerType(target_ty);
        const base_ty = optional_inner orelse target_ty;
        // An index that nothing has typed, such as an element of `[]`, fits.
        const untyped = self.env.types.spec(index_ty) == .type_param;
        const result_ty = try switch (self.env.types.spec(base_ty)) {
            .list => |elem_ty| if (index_ty == self.env.types.builtins.int_type or self.env.types.spec(index_ty) == .dyn or untyped)
                elem_ty
            else
                Error.InvalidIndexOperand,
            .map => |m| if (m.key == self.env.types.builtins.dyn_type or
                index_ty == m.key or
                self.env.types.spec(m.key) == .type_param or
                self.env.types.spec(index_ty) == .dyn or untyped)
                m.value
            else
                Error.InvalidIndexOperand,
            .dyn, .type_param => self.env.types.builtins.dyn_type,
            else => Error.InvalidIndexOperand,
        };
        if (optional or optional_inner != null) {
            return try self.env.types.optionalOf(result_ty);
        }
        return result_ty;
    }

    fn checkSelect(self: *Checker, index: ast.Index, select: ast.Select) Error!types.TypeRef {
        if (try self.lookupSelect(index, select)) |named| {
            try self.record(index, named.entry);
            return named.type;
        }
        return self.selectType(try self.check(select.target), select);
    }

    /// The declaration or type that a select names as a whole.
    pub fn lookupSelect(self: *Checker, index: ast.Index, select: ast.Select) Error!?resolve.Named {
        if (select.optional or self.qualifiedExprShadowedByLocal(index)) return null;
        return resolve.lookupQualifiedExpr(Error, self, index);
    }

    pub fn selectType(self: *Checker, target_ty: types.TypeRef, select: ast.Select) Error!types.TypeRef {
        const optional_inner = self.optionalInnerType(target_ty);
        const base_ty = optional_inner orelse target_ty;
        const result_ty = try switch (self.env.types.spec(base_ty)) {
            .map => |m| if (m.key == self.env.types.builtins.string_type or self.env.types.spec(m.key) == .dyn or self.env.types.spec(m.key) == .type_param)
                m.value
            else
                Error.InvalidSelectOperand,
            .message => |name| blk: {
                const found = self.env.findMessage(name) orelse break :blk Error.UnknownMessageType;
                break :blk self.fieldType(found, select.field);
            },
            .host_scalar => |name| blk: {
                const found = self.env.findMessage(name) orelse break :blk self.env.types.builtins.dyn_type;
                break :blk self.fieldType(found, select.field);
            },
            .dyn, .type_param => self.env.types.builtins.dyn_type,
            else => Error.InvalidSelectOperand,
        };
        if (select.optional or optional_inner != null) {
            return try self.env.types.optionalOf(result_ty);
        }
        return result_ty;
    }

    /// The type of a field of the message, as a type of the compile.
    fn fieldType(self: *Checker, found: env.Declared(*const schema.MessageDecl), name: strings.StringTable.Id) Error!types.TypeRef {
        const field = found.decl.lookupField(self.ast.strings.get(name)) orelse return Error.UnknownMessageField;
        return self.env.types.import(found.types, field.ty);
    }

    fn checkCall(self: *Checker, index: ast.Index, call: ast.Call) Error!types.TypeRef {
        const simple_name = self.nameRefText(call.name);
        if (!call.name.absolute and simple_name != null and std.mem.eql(u8, simple_name.?, "has")) {
            return self.checkHasMacro(index, call);
        }
        var joined_storage: std.ArrayListUnmanaged(u8) = .empty;
        defer joined_storage.deinit(self.allocator);
        var joined_small: [256]u8 = undefined;
        const joined_name = try self.joinNameRefInto(call.name, &joined_storage, joined_small[0..]);
        if (!call.name.absolute and std.mem.eql(u8, joined_name, "cel.bind")) {
            return self.checkBindMacro(index, call);
        }
        if (!call.name.absolute and std.mem.eql(u8, joined_name, "cel.block")) {
            return self.checkBlockMacro(index, call);
        }
        if (!call.name.absolute and std.mem.eql(u8, joined_name, "cel.index")) {
            return self.checkBlockIndexCall(index, call);
        }
        if (!call.name.absolute and std.mem.eql(u8, joined_name, "cel.iterVar")) {
            return self.checkIterVarCall(index, call);
        }
        if (self.env.enum_mode == .strong) {
            if (try self.env.findEnumScoped(self.allocator, joined_name, call.name.absolute)) |found| {
                return self.checkEnumCtor(index, call.args, try self.env.types.import(found.types, found.decl.ty));
            }
        }

        var args = InlineList(types.TypeRef, 8).init(self.allocator);
        defer args.deinit();
        try self.checkArgs(call.args, &args);
        return try self.resolveFunction(index, joined_name, call.name.absolute, false, args.items(), .{ .rest = call.args }) orelse Error.InvalidCall;
    }

    /// A call of a strong enum's name converts its argument to the enum.
    fn checkEnumCtor(self: *Checker, index: ast.Index, args: ast.Range, enum_ty: types.TypeRef) Error!types.TypeRef {
        if (args.len != 1) return Error.InvalidCall;
        const arg_ty = try self.check(self.ast.expr_ranges.items[args.start]);
        if (arg_ty != self.env.types.builtins.int_type and
            arg_ty != self.env.types.builtins.string_type and
            self.env.types.spec(arg_ty) != .dyn)
        {
            return Error.InvalidCall;
        }
        self.resolutions[@backingInt(index)] = .{ .enum_ctor = self.env.types.spec(enum_ty).enum_type };
        return enum_ty;
    }

    fn checkArgs(self: *Checker, range: ast.Range, out: *InlineList(types.TypeRef, 8)) Error!void {
        for (self.ast.expr_ranges.items[range.start..][0..range.len]) |arg| {
            try out.append(try self.check(arg));
        }
    }

    /// Finds the functions that a call of `name` with `params` can run, records
    /// them for the node, and returns the result type that they agree on, or
    /// `dyn`. Null when there is none.
    fn resolveFunction(
        self: *Checker,
        index: ast.Index,
        name: []const u8,
        absolute: bool,
        receiver_style: bool,
        params: []const types.TypeRef,
        arguments: check_overload.Arguments,
    ) Error!?types.TypeRef {
        var static = InlineList(StaticResolution, 4).init(self.allocator);
        defer static.deinit();
        const hidden = try check_overload.collectStaticOverloads(Error, self, name, absolute, receiver_style, params, arguments, &static);
        const found = static.items();

        var dynamic: ?env.DynamicResolution = null;
        if (!hidden) {
            const mark = self.type_mappings.mark();
            // A matcher reads what each type is and binds none.
            var bound = InlineList(types.TypeRef, 8).init(self.allocator);
            defer bound.deinit();
            var read = params;
            for (params) |param| {
                if (!self.env.types.holdsTypeParam(param)) continue;
                for (params) |each| try bound.append(try self.boundType(each));
                read = bound.items();
                break;
            }
            // A receiver function has no container scope.
            dynamic = try findDynamicFunction(self.env, self.allocator, name, absolute or receiver_style, receiver_style, read);
            if (found.len != 0) self.type_mappings.rollback(mark);
        }

        const resolution = &self.resolutions[@backingInt(index)];
        if (found.len == 0) {
            const only = dynamic orelse return null;
            resolution.* = .{ .dynamic = .{ .ref = only.ref, .receiver_style = receiver_style } };
            return only.result;
        }

        for (found) |candidate| try self.keepTypeArguments(self.env.overloadAt(candidate.ref), arguments);

        if (found.len == 1 and dynamic == null) {
            // The only candidate, so the types that its match binds stay.
            const only = (try check_overload.matchOverload(Error, self, found[0].ref, params, arguments)).?;
            if (only.denotes) |known| try self.call_denotes.put(self.allocator, index, known);
            const implementation = self.env.overloadAt(only.ref).implementation;
            resolution.* = if (implementation == &stdlib.evalOptionalOr or implementation == &stdlib.evalOptionalOrValue)
                .{ .optional_or = .{ .unwrap = implementation == &stdlib.evalOptionalOrValue } }
            else
                .{ .custom = .{ .ref = only.ref, .receiver_style = receiver_style } };
            return only.result;
        }

        const start: u32 = @intCast(self.candidates.items.len);
        var result = found[0].result;
        var known_value = found[0].denotes;
        for (found) |candidate| {
            try self.candidates.append(self.allocator, candidate.ref);
            if (candidate.result != result) result = self.env.types.builtins.dyn_type;
            if (!std.meta.eql(candidate.denotes, known_value)) known_value = null;
        }
        if (dynamic) |last| {
            if (last.result != result) result = self.env.types.builtins.dyn_type;
        } else if (known_value) |known| {
            try self.call_denotes.put(self.allocator, index, known);
        }
        resolution.* = .{ .several = .{
            .start = start,
            .len = @intCast(found.len),
            .dynamic = if (dynamic) |last| last.ref else null,
            .receiver_style = receiver_style,
        } };
        return result;
    }

    fn checkBindMacro(self: *Checker, index: ast.Index, call: ast.Call) Error!types.TypeRef {
        return check_macro.checkBindMacro(Error, self, index, call);
    }

    fn checkBlockMacro(self: *Checker, index: ast.Index, call: ast.Call) Error!types.TypeRef {
        return check_macro.checkBlockMacro(Error, self, index, call);
    }

    fn checkBlockIndexCall(self: *Checker, index: ast.Index, call: ast.Call) Error!types.TypeRef {
        return check_macro.checkBlockIndexCall(Error, self, index, call);
    }

    fn checkIterVarCall(self: *Checker, index: ast.Index, call: ast.Call) Error!types.TypeRef {
        return check_macro.checkIterVarCall(Error, self, index, call);
    }

    fn checkReceiverCall(self: *Checker, index: ast.Index, call: ast.ReceiverCall) Error!types.TypeRef {
        if (self.receiverTargetIsNamespace(call.target, "cel")) {
            const synthetic = ast.Call{
                .name = .{
                    .absolute = false,
                    .segments = .{ .start = 0, .len = 0 },
                },
                .args = call.args,
            };
            const field_name = self.ast.strings.get(call.name);
            if (std.mem.eql(u8, field_name, "bind")) {
                return self.checkBindMacro(index, synthetic);
            }
            if (std.mem.eql(u8, field_name, "block")) {
                return self.checkBlockMacro(index, synthetic);
            }
            if (std.mem.eql(u8, field_name, "index")) {
                return self.checkBlockIndexCall(index, synthetic);
            }
            if (std.mem.eql(u8, field_name, "iterVar")) {
                return self.checkIterVarCall(index, synthetic);
            }
        }
        if (try self.checkReceiverMacro(index, call)) |macro_ty| {
            return macro_ty;
        }

        // Slot 0 takes the target type for the receiver lookup. Each argument
        // is checked once: a second check doubles the work at each level.
        var args = InlineList(types.TypeRef, 8).init(self.allocator);
        defer args.deinit();
        try args.append(self.env.types.builtins.dyn_type);
        var args_checked = false;

        if (!self.qualifiedExprShadowedByLocal(call.target)) {
            if (try self.joinQualifiedCallName(call.target, call.name)) |qualified| {
                defer self.allocator.free(qualified.text);
                if (self.env.enum_mode == .strong) {
                    if (try self.env.findEnumScoped(self.allocator, qualified.text, qualified.absolute)) |found| {
                        return self.checkEnumCtor(index, call.args, try self.env.types.import(found.types, found.decl.ty));
                    }
                }
                try self.checkArgs(call.args, &args);
                args_checked = true;
                if (try self.resolveFunction(index, qualified.text, qualified.absolute, false, args.items()[1..], .{ .rest = call.args })) |result| {
                    return result;
                }
            }
        }

        const target_ty = try self.check(call.target);
        if (!args_checked) try self.checkArgs(call.args, &args);
        args.itemsMut()[0] = target_ty;

        const field_name = self.ast.strings.get(call.name);
        return try self.resolveFunction(index, field_name, false, true, args.items(), .{ .target = call.target, .rest = call.args }) orelse Error.InvalidCall;
    }

    fn checkHasMacro(self: *Checker, index: ast.Index, call: ast.Call) Error!types.TypeRef {
        return check_macro.checkHasMacro(Error, self, index, call);
    }

    fn checkReceiverMacro(self: *Checker, index: ast.Index, call: ast.ReceiverCall) Error!?types.TypeRef {
        return check_macro.checkReceiverMacro(Error, self, index, call);
    }

    fn receiverTargetIsNamespace(self: *Checker, target: ast.Index, namespace: []const u8) bool {
        return check_macro.receiverTargetIsNamespace(self, target, namespace);
    }

    fn instantiateType(
        self: *Checker,
        ty: types.TypeRef,
        instantiations: *InlineList(TypeMapping, 8),
    ) Error!types.TypeRef {
        return check_overload.instantiateType(Error, self, ty, instantiations);
    }

    fn resolveUnaryOperator(
        self: *Checker,
        index: ast.Index,
        op: ast.UnaryOp,
        operand: types.TypeRef,
    ) Error!?types.TypeRef {
        return check_overload.resolveUnaryOperator(self, index, op, operand);
    }

    fn resolveBinaryOperator(
        self: *Checker,
        index: ast.Index,
        op: ast.BinaryOp,
        lhs: types.TypeRef,
        rhs: types.TypeRef,
    ) Error!?types.TypeRef {
        return check_overload.resolveBinaryOperator(self, index, op, lhs, rhs);
    }

    fn checkMessage(self: *Checker, index: ast.Index, msg: ast.MessageInit) Error!types.TypeRef {
        var name_storage: std.ArrayListUnmanaged(u8) = .empty;
        defer name_storage.deinit(self.allocator);
        var name_small: [256]u8 = undefined;
        const name = try self.joinNameRefInto(msg.name, &name_storage, name_small[0..]);
        const found = try self.env.findMessageScoped(self.allocator, name, msg.name.absolute) orelse return Error.UnknownMessageType;
        const desc = found.decl;
        try self.record(index, .{ .found = .{ .type_name = desc.name } });

        for (0..msg.fields.len) |i| {
            const field_init = self.ast.field_inits.items[msg.fields.start + i];
            for (0..i) |j| {
                const prev = self.ast.field_inits.items[msg.fields.start + j];
                if (prev.name == field_init.name) return Error.DuplicateMessageField;
            }
            const field_name = self.ast.strings.get(field_init.name);
            const field = desc.lookupField(field_name) orelse return Error.UnknownMessageField;
            const expr_ty = if (field_init.optional)
                try self.checkOptionalLiteralElement(true, field_init.value)
            else
                try self.check(field_init.value);
            const field_ty = try self.env.types.import(found.types, field.ty);
            if (!try self.isFieldAssignmentValid(field_ty, field.encoding, expr_ty)) {
                return Error.InvalidMessageField;
            }
        }

        return self.env.types.messageOf(desc.name);
    }

    fn checkOptionalLiteralElement(self: *Checker, optional: bool, value_index: ast.Index) Error!types.TypeRef {
        const expr_ty = try self.check(value_index);
        if (!optional) return expr_ty;
        if (self.optionalInnerType(expr_ty)) |inner| return inner;
        return switch (self.env.types.spec(expr_ty)) {
            .dyn, .type_param => self.env.types.builtins.dyn_type,
            else => Error.InvalidOptionalLiteral,
        };
    }

    pub fn optionalInnerType(self: *Checker, ty: types.TypeRef) ?types.TypeRef {
        return typing.optionalInnerType(self, ty);
    }

    pub fn isBoolish(self: *Checker, ref: types.TypeRef) bool {
        return typing.isBoolish(self, ref);
    }

    fn unwrapWrapperType(self: *Checker, ref: types.TypeRef) ?types.TypeRef {
        return typing.unwrapWrapperType(self, ref);
    }

    fn joinTypes(self: *Checker, previous: types.TypeRef, current: types.TypeRef) Error!types.TypeRef {
        return typing.joinTypes(Error, self, previous, current);
    }

    pub fn boundType(self: *Checker, ty: types.TypeRef) Error!types.TypeRef {
        return typing.boundType(Error, self, ty);
    }

    pub fn newTypeVar(self: *Checker) Error!types.TypeRef {
        return typing.newTypeVar(Error, self);
    }

    pub fn substituteType(self: *Checker, ty: types.TypeRef, type_param_to_dyn: bool) Error!types.TypeRef {
        return typing.substituteType(Error, self, ty, type_param_to_dyn);
    }

    fn mostGeneral(self: *Checker, a: types.TypeRef, b: types.TypeRef) Error!types.TypeRef {
        return typing.mostGeneral(Error, self, a, b);
    }

    pub fn isAssignableType(self: *Checker, expected: types.TypeRef, actual: types.TypeRef) Error!bool {
        return typing.isAssignableType(Error, self, expected, actual);
    }

    fn isFieldAssignmentValid(self: *Checker, field_ty: types.TypeRef, encoding: schema.FieldEncoding, expr_ty: types.TypeRef) Error!bool {
        return typing.isFieldAssignmentValid(Error, self, field_ty, encoding, expr_ty);
    }

    fn isValidMapKey(self: *Checker, ref: types.TypeRef) bool {
        return typing.isValidMapKey(self, ref);
    }

    pub fn parseU32LiteralArg(self: *Checker, index: ast.Index) Error!u32 {
        return scope_mod.u32Literal(self.ast, index) orelse Error.InvalidMacro;
    }

    fn nameRefText(self: *Checker, name_ref: ast.NameRef) ?[]const u8 {
        _ = name_ref.absolute;
        if (name_ref.segments.len != 1) return null;
        const id = self.ast.name_segments.items[name_ref.segments.start];
        return self.ast.strings.get(id);
    }

    fn joinQualifiedCallName(self: *Checker, target: ast.Index, field: strings.StringTable.Id) Error!?QualifiedName {
        return resolve.joinQualifiedCallName(Error, self, target, field);
    }

    fn joinNameRefInto(
        self: *Checker,
        name_ref: ast.NameRef,
        dynamic: *std.ArrayListUnmanaged(u8),
        fixed: []u8,
    ) Error![]const u8 {
        return resolve.joinNameRefInto(Error, self, name_ref, dynamic, fixed);
    }

    fn qualifiedExprShadowedByLocal(self: *Checker, index: ast.Index) bool {
        return resolve.qualifiedExprShadowedByLocal(self, index);
    }
};

test "checker rejects unresolved identifiers invalid macros and duplicate message fields" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    _ = try environment.addMessage("Account");
    try environment.addMessageField("Account", "user_id", environment.types.builtins.string_type);

    try std.testing.expectError(
        Error.UndefinedIdentifier,
        compile(std.testing.allocator, &environment, "missing_name"),
    );
    try std.testing.expectError(
        Error.InvalidMacro,
        compile(std.testing.allocator, &environment, "1.all(x, true)"),
    );
    try std.testing.expectError(
        Error.DuplicateMessageField,
        compile(std.testing.allocator, &environment, "Account{user_id: 'a', user_id: 'b'}"),
    );
    try std.testing.expectError(
        Error.InvalidMacro,
        compile(std.testing.allocator, &environment, "has(google.protobuf.Timestamp{}.seconds)"),
    );
}

test "checker infers dyn for heterogeneous literals and conditionals" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var list_program = try compile(std.testing.allocator, &environment, "[1, 'two']");
    defer list_program.deinit();
    switch (environment.types.spec(list_program.result_type)) {
        .list => |elem_ty| try std.testing.expectEqual(environment.types.builtins.dyn_type, elem_ty),
        else => return error.TestUnexpectedResult,
    }

    var map_program = try compile(std.testing.allocator, &environment, "{'a': 1, 'b': 'two'}");
    defer map_program.deinit();
    switch (environment.types.spec(map_program.result_type)) {
        .map => |m| {
            try std.testing.expectEqual(environment.types.builtins.string_type, m.key);
            try std.testing.expectEqual(environment.types.builtins.dyn_type, m.value);
        },
        else => return error.TestUnexpectedResult,
    }

    var conditional_program = try compile(std.testing.allocator, &environment, "true ? 1 : 'two'");
    defer conditional_program.deinit();
    try std.testing.expectEqual(environment.types.builtins.dyn_type, conditional_program.result_type);
}

test "prepareEnvironment installs standard library once" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    try environment.addVarTyped("x", environment.types.builtins.int_type);
    try prepareEnvironment(&environment);
    try prepareEnvironment(&environment);
    try std.testing.expect(environment.hasLibrary(stdlib.standard_library.name));

    var first = try compile(std.testing.allocator, &environment, "x + 1");
    defer first.deinit();
    var second = try compile(std.testing.allocator, &environment, "x + 2");
    defer second.deinit();
}

test "extended env reuses parent declarations and isolates local schema edits" {
    var base = try env.Env.initDefault(std.testing.allocator);
    defer base.deinit();

    const request_ty = try base.addMessage("example.Request");
    try base.addMessageField("example.Request", "id", base.types.builtins.string_type);
    try base.addVarTyped("req", request_ty);

    var child = try base.extend(std.testing.allocator);
    defer child.deinit();
    try child.addVarTyped("enabled", child.types.builtins.bool_type);
    try child.addMessageField("example.Request", "region", child.types.builtins.string_type);

    var child_program = try compile(
        std.testing.allocator,
        &child,
        "req.id == 'a' && req.region == 'us' && enabled",
    );
    defer child_program.deinit();
    try std.testing.expectEqual(child.types.builtins.bool_type, child_program.result_type);

    try std.testing.expectError(
        Error.UnknownMessageField,
        compile(std.testing.allocator, &base, "req.region"),
    );
    try std.testing.expectError(
        Error.UndefinedIdentifier,
        compile(std.testing.allocator, &base, "enabled"),
    );
}

test "checker infers literal types" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const b = environment.types.builtins;
    const cases = [_]struct { expr: []const u8, expected: types.TypeRef }{
        .{ .expr = "42", .expected = b.int_type },
        .{ .expr = "0", .expected = b.int_type },
        .{ .expr = "9223372036854775807", .expected = b.int_type },
        .{ .expr = "42u", .expected = b.uint_type },
        .{ .expr = "0u", .expected = b.uint_type },
        .{ .expr = "3.14", .expected = b.double_type },
        .{ .expr = "0.0", .expected = b.double_type },
        .{ .expr = ".5", .expected = b.double_type },
        .{ .expr = "1e10", .expected = b.double_type },
        .{ .expr = "'hello'", .expected = b.string_type },
        .{ .expr = "''", .expected = b.string_type },
        .{ .expr = "'multi word string'", .expected = b.string_type },
        .{ .expr = "b'abc'", .expected = b.bytes_type },
        .{ .expr = "b''", .expected = b.bytes_type },
        .{ .expr = "true", .expected = b.bool_type },
        .{ .expr = "false", .expected = b.bool_type },
        .{ .expr = "null", .expected = b.null_type },
    };
    for (cases) |case| {
        var program = try compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        try std.testing.expectEqual(case.expected, program.result_type);
    }
}

test "checker infers composite literal types" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    // Homogeneous list -> list(int)
    {
        var program = try compile(std.testing.allocator, &environment, "[1, 2, 3]");
        defer program.deinit();
        switch (environment.types.spec(program.result_type)) {
            .list => |elem_ty| try std.testing.expectEqual(environment.types.builtins.int_type, elem_ty),
            else => return error.TestUnexpectedResult,
        }
    }

    // Map literal -> map(string, int)
    {
        var program = try compile(std.testing.allocator, &environment, "{'a': 1, 'b': 2}");
        defer program.deinit();
        switch (environment.types.spec(program.result_type)) {
            .map => |m| {
                try std.testing.expectEqual(environment.types.builtins.string_type, m.key);
                try std.testing.expectEqual(environment.types.builtins.int_type, m.value);
            },
            else => return error.TestUnexpectedResult,
        }
    }
}

test "checker infers arithmetic and concatenation types" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const b = environment.types.builtins;
    const cases = [_]struct { expr: []const u8, expected: types.TypeRef }{
        .{ .expr = "1 + 2", .expected = b.int_type },
        .{ .expr = "10 - 3", .expected = b.int_type },
        .{ .expr = "2 * 3", .expected = b.int_type },
        .{ .expr = "7 % 3", .expected = b.int_type },
        .{ .expr = "10 / 2", .expected = b.int_type },
        .{ .expr = "1u + 2u", .expected = b.uint_type },
        .{ .expr = "1.0 + 2.0", .expected = b.double_type },
        .{ .expr = "6.0 / 2.0", .expected = b.double_type },
        .{ .expr = "1.5 - 0.5", .expected = b.double_type },
        .{ .expr = "2.0 * 3.0", .expected = b.double_type },
        .{ .expr = "'hello' + ' world'", .expected = b.string_type },
        .{ .expr = "'' + ''", .expected = b.string_type },
        .{ .expr = "b'ab' + b'cd'", .expected = b.bytes_type },
        .{ .expr = "-1", .expected = b.int_type },
        .{ .expr = "-1.5", .expected = b.double_type },
        .{ .expr = "!true", .expected = b.bool_type },
        .{ .expr = "!false", .expected = b.bool_type },
    };
    for (cases) |case| {
        var program = try compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        try std.testing.expectEqual(case.expected, program.result_type);
    }

    // List concatenation returns list(int)
    {
        var program = try compile(std.testing.allocator, &environment, "[1, 2] + [3, 4]");
        defer program.deinit();
        switch (environment.types.spec(program.result_type)) {
            .list => |elem_ty| try std.testing.expectEqual(b.int_type, elem_ty),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "checker comparison and logical ops return bool" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const cases = [_][]const u8{
        "1 < 2",
        "1 <= 2",
        "1 > 2",
        "1 >= 2",
        "1 == 2",
        "1 != 2",
        "'a' < 'b'",
        "'a' == 'a'",
        "1.0 < 2.0",
        "true == false",
        "true && false",
        "true || false",
        "false && true",
        "false || true",
        "1 in [1, 2, 3]",
        "'a' in {'a': 1, 'b': 2}",
    };
    for (cases) |expr| {
        var program = try compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        try std.testing.expectEqual(environment.types.builtins.bool_type, program.result_type);
    }
}

test "checker ternary type inference" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const b = environment.types.builtins;
    const cases = [_]struct { expr: []const u8, expected: types.TypeRef }{
        .{ .expr = "true ? 1 : 2", .expected = b.int_type },
        .{ .expr = "false ? 1 : 2", .expected = b.int_type },
        .{ .expr = "true ? 'a' : 'b'", .expected = b.string_type },
        .{ .expr = "true ? 1 : 'two'", .expected = b.dyn_type },
        .{ .expr = "true ? true : false", .expected = b.bool_type },
        .{ .expr = "true ? 1.0 : 2.0", .expected = b.double_type },
    };
    for (cases) |case| {
        var program = try compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        try std.testing.expectEqual(case.expected, program.result_type);
    }
}

test "checker select and index type inference" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    const msg_ty = try environment.addMessage("Foo");
    try environment.addMessageField("Foo", "name", b.string_type);
    try environment.addMessageField("Foo", "count", b.int_type);
    try environment.addVarTyped("foo", msg_ty);
    const map_ty = try environment.types.mapOf(b.string_type, b.int_type);
    try environment.addVarTyped("m", map_ty);
    const list_ty = try environment.types.listOf(b.string_type);
    try environment.addVarTyped("items", list_ty);
    try environment.addVarTyped("d", b.dyn_type);

    const cases = [_]struct { expr: []const u8, expected: types.TypeRef }{
        .{ .expr = "foo.name", .expected = b.string_type },
        .{ .expr = "foo.count", .expected = b.int_type },
        .{ .expr = "m.key", .expected = b.int_type },
        .{ .expr = "m['key']", .expected = b.int_type },
        .{ .expr = "items[0]", .expected = b.string_type },
        .{ .expr = "d[0]", .expected = b.dyn_type },
        .{ .expr = "d.field", .expected = b.dyn_type },
    };
    for (cases) |case| {
        var program = try compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        try std.testing.expectEqual(case.expected, program.result_type);
    }
}

test "checker function and macro return types" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const msg_ty = try environment.addMessage("Msg");
    try environment.addMessageField("Msg", "field", environment.types.builtins.string_type);
    try environment.addVarTyped("m", msg_ty);

    const b = environment.types.builtins;

    // Functions and macros that return bool
    const bool_cases = [_][]const u8{
        "'hello'.contains('lo')",
        "'hello'.contains('')",
        "'hello'.startsWith('he')",
        "'hello'.endsWith('lo')",
        "[1, 2, 3].all(x, x > 0)",
        "[1, 2, 3].exists(x, x == 2)",
        "[1, 2, 3].exists_one(x, x == 2)",
        "has(m.field)",
    };
    for (bool_cases) |expr| {
        var program = try compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        try std.testing.expectEqual(b.bool_type, program.result_type);
    }

    // Functions that return int
    const int_cases = [_][]const u8{
        "'hello'.size()",
        "[1,2].size()",
        "size('test')",
        "size([1])",
    };
    for (int_cases) |expr| {
        var program = try compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        try std.testing.expectEqual(b.int_type, program.result_type);
    }

    // Macros that return list
    const list_cases = [_][]const u8{
        "[1, 2, 3].filter(x, x > 1)",
        "[1, 2, 3].map(x, x * 2)",
    };
    for (list_cases) |expr| {
        var program = try compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        switch (environment.types.spec(program.result_type)) {
            .list => {},
            else => return error.TestUnexpectedResult,
        }
    }
}

test "checker rejects invalid expressions" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const msg_ty = try environment.addMessage("Msg");
    try environment.addMessageField("Msg", "name", environment.types.builtins.string_type);
    try environment.addVarTyped("m", msg_ty);

    const cases = [_]struct { expr: []const u8, expected_error: Error }{
        .{ .expr = "1 + true", .expected_error = Error.InvalidBinaryOperand },
        .{ .expr = "1 + 'x'", .expected_error = Error.InvalidBinaryOperand },
        .{ .expr = "true + false", .expected_error = Error.InvalidBinaryOperand },
        .{ .expr = "-'hello'", .expected_error = Error.InvalidUnaryOperand },
        .{ .expr = "-true", .expected_error = Error.InvalidUnaryOperand },
        .{ .expr = "!42", .expected_error = Error.InvalidUnaryOperand },
        .{ .expr = "NonExistent{}", .expected_error = Error.UnknownMessageType },
        .{ .expr = "m.no_such_field", .expected_error = Error.UnknownMessageField },
        .{ .expr = "1.all(x, true)", .expected_error = Error.InvalidMacro },
        .{ .expr = "'s'.all(x, true)", .expected_error = Error.InvalidMacro },
        .{ .expr = "1 ? 2 : 3", .expected_error = Error.InvalidConditionalCondition },
        .{ .expr = "'s' ? 2 : 3", .expected_error = Error.InvalidConditionalCondition },
        .{ .expr = "{1.0: 'bad'}", .expected_error = Error.InvalidMapKeyType },
        .{ .expr = "{[1]: 'bad'}", .expected_error = Error.InvalidMapKeyType },
    };
    for (cases) |case| {
        try std.testing.expectError(case.expected_error, compile(std.testing.allocator, &environment, case.expr));
    }
}

test "checker unchecked compile type inference" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.dyn_type);

    const b = environment.types.builtins;
    const cases = [_]struct { expr: []const u8, expected: types.TypeRef }{
        .{ .expr = "1 + 2", .expected = b.dyn_type },
        .{ .expr = "1 * 3", .expected = b.dyn_type },
        .{ .expr = "1 < 2", .expected = b.bool_type },
        .{ .expr = "1 == 2", .expected = b.bool_type },
        .{ .expr = "true && false", .expected = b.bool_type },
        .{ .expr = "x.field", .expected = b.dyn_type },
        .{ .expr = "x[0]", .expected = b.dyn_type },
    };
    for (cases) |case| {
        var program = try compileUnchecked(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        try std.testing.expectEqual(case.expected, program.result_type);
    }

    // Unchecked list literal -> list(dyn)
    {
        var program = try compileUnchecked(std.testing.allocator, &environment, "[1, 2]");
        defer program.deinit();
        switch (environment.types.spec(program.result_type)) {
            .list => |elem_ty| try std.testing.expectEqual(b.dyn_type, elem_ty),
            else => return error.TestUnexpectedResult,
        }
    }

    // Unchecked map literal -> map(dyn, dyn)
    {
        var program = try compileUnchecked(std.testing.allocator, &environment, "{'a': 1}");
        defer program.deinit();
        switch (environment.types.spec(program.result_type)) {
            .map => |m| {
                try std.testing.expectEqual(b.dyn_type, m.key);
                try std.testing.expectEqual(b.dyn_type, m.value);
            },
            else => return error.TestUnexpectedResult,
        }
    }
}

test "checker empty literal types" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    {
        var program = try compile(std.testing.allocator, &environment, "[]");
        defer program.deinit();
        switch (environment.types.spec(program.result_type)) {
            .list => {},
            else => return error.TestUnexpectedResult,
        }
    }
    {
        var program = try compile(std.testing.allocator, &environment, "{}");
        defer program.deinit();
        switch (environment.types.spec(program.result_type)) {
            .map => {},
            else => return error.TestUnexpectedResult,
        }
    }
}

test "checker container scoped name resolution" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.setContainer("my.pkg");
    try environment.addVarTyped("my.pkg.x", environment.types.builtins.int_type);

    var program = try compile(std.testing.allocator, &environment, "x + 1");
    defer program.deinit();
    try std.testing.expectEqual(environment.types.builtins.int_type, program.result_type);
}

test "checker type conversions return expected types" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const b = environment.types.builtins;
    const cases = [_]struct { expr: []const u8, expected: types.TypeRef }{
        .{ .expr = "int(1.5)", .expected = b.int_type },
        .{ .expr = "int('42')", .expected = b.int_type },
        .{ .expr = "uint(42)", .expected = b.uint_type },
        .{ .expr = "double(1)", .expected = b.double_type },
        .{ .expr = "double('1.5')", .expected = b.double_type },
        .{ .expr = "string(42)", .expected = b.string_type },
        .{ .expr = "string(true)", .expected = b.string_type },
        .{ .expr = "string(1.5)", .expected = b.string_type },
        .{ .expr = "bool(true)", .expected = b.bool_type },
        .{ .expr = "bytes('abc')", .expected = b.bytes_type },
    };
    for (cases) |case| {
        var program = try compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        try std.testing.expectEqual(case.expected, program.result_type);
    }
}

test "checker message construction returns message type" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    _ = try environment.addMessage("Msg");
    try environment.addMessageField("Msg", "name", environment.types.builtins.string_type);

    var program = try compile(std.testing.allocator, &environment, "Msg{name: 'hello'}");
    defer program.deinit();
    switch (environment.types.spec(program.result_type)) {
        .message => |name| try std.testing.expect(std.mem.eql(u8, "Msg", name)),
        else => return error.TestUnexpectedResult,
    }
}

/// Calls of `countedMatch` since a test reset it.
var counted_matches: usize = 0;

/// A matcher for `counted(x)`, which has the type of `x`. It runs once per
/// check of its call, and gives up after many calls so that a checker that
/// checks a node again and again fails fast.
fn countedMatch(_: *const env.Env, params: []const types.TypeRef) ?types.TypeRef {
    counted_matches += 1;
    if (params.len != 1 or counted_matches > 1000) return null;
    return params[0];
}

fn unusedImpl(_: std.mem.Allocator, _: []const @import("../env/value.zig").Value) env.EvalError!@import("../env/value.zig").Value {
    return .null;
}

test "checker checks each node of nested has and receiver calls once" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("s", environment.types.builtins.string_type);
    _ = try environment.addDynamicFunction("counted", false, countedMatch, unusedImpl);

    const levels = 80;
    const nests = [_][3][]const u8{
        .{ "has({'a': counted(", "true", ")}.a)" },
        .{ "has([counted(", "true", ")][0])" },
        .{ "s.contains(counted(", "true", ") ? 'a' : 'b')" },
    };
    for (nests) |nest| {
        const source = try repeated(nest[0], nest[1], nest[2], levels);
        defer std.testing.allocator.free(source);

        counted_matches = 0;
        var program = try compile(std.testing.allocator, &environment, source);
        defer program.deinit();
        try std.testing.expectEqual(levels, counted_matches);
    }

    // The expressions that the doubled checks made exponential.
    const triggers = [_][3][]const u8{
        .{ "has({'a': ", "true", "}.a)" },
        .{ "s.contains(", "true", " ? 'a' : 'b')" },
    };
    for (triggers) |trigger| {
        const source = try repeated(trigger[0], trigger[1], trigger[2], 100);
        defer std.testing.allocator.free(source);

        const start = cpu_time.threadNanoseconds();
        var program = try compile(std.testing.allocator, &environment, source);
        defer program.deinit();
        try std.testing.expect(cpu_time.threadNanoseconds() - start < std.time.ns_per_s);
    }
}

test "checker keeps the errors of a has argument" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const message = try environment.addMessage("Msg");
    try environment.addMessageField("Msg", "name", environment.types.builtins.string_type);
    try environment.addVarTyped("m", message);
    try environment.addVarTyped("numbers", try environment.types.mapOf(environment.types.builtins.int_type, environment.types.builtins.int_type));
    try environment.addVarTyped("list", try environment.types.listOf(environment.types.builtins.int_type));

    const cases = [_]struct { source: []const u8, expected: Error }{
        .{ .source = "has(numbers.a)", .expected = Error.InvalidSelectOperand },
        .{ .source = "has(m.other)", .expected = Error.UnknownMessageField },
        .{ .source = "has(list['a'])", .expected = Error.InvalidIndexOperand },
        .{ .source = "has(list[missing])", .expected = Error.UndefinedIdentifier },
    };
    for (cases) |case| {
        try std.testing.expectError(case.expected, compile(std.testing.allocator, &environment, case.source));
    }
}

test "compile leaves no derived type in the environment" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(@import("../library/list_ext.zig").list_library);
    try environment.addVarTyped("s", environment.types.builtins.string_type);
    var warm_up = try compile(std.testing.allocator, &environment, "true");
    warm_up.deinit();
    const before = environment.types.items.len;

    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    for (0..20) |depth| {
        source.clearRetainingCapacity();
        for (0..depth) |_| try source.append(std.testing.allocator, '[');
        try source.appendSlice(std.testing.allocator, "{s: [[].first()]}");
        for (0..depth) |_| try source.append(std.testing.allocator, ']');
        try source.appendSlice(std.testing.allocator, " == []");

        var checked = try compile(std.testing.allocator, &environment, source.items);
        checked.deinit();
        var unchecked = try compileUnchecked(std.testing.allocator, &environment, source.items);
        unchecked.deinit();
        try source.appendSlice(std.testing.allocator, " && missing");
        try std.testing.expectError(Error.UndefinedIdentifier, compile(std.testing.allocator, &environment, source.items));
    }
    try std.testing.expectEqual(before, environment.types.items.len);
}

test "compile keeps a derived result type in the environment" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var program = try compile(std.testing.allocator, &environment, "{'a': [[optional.of(1u)]]}");
    defer program.deinit();
    const name = try program.outputType(std.testing.allocator);
    defer std.testing.allocator.free(name);
    try std.testing.expectEqualStrings("map(string, list(list(optional_type)))", name);
    const uint_optional = try environment.types.optionalOf(environment.types.builtins.uint_type);
    const expected = try environment.types.mapOf(
        environment.types.builtins.string_type,
        try environment.types.listOf(try environment.types.listOf(uint_optional)),
    );
    try std.testing.expectEqual(expected, program.result_type);
}

/// Matches any one argument when it can allocate a type for it.
fn allocatingMatch(environment: *const env.Env, params: []const types.TypeRef) ?types.TypeRef {
    if (params.len != 1) return null;
    const inner = environment.types.listOf(params[0]) catch return null;
    const outer = environment.types.listOf(inner) catch return null;
    return environment.types.listOf(outer) catch return null;
}

fn anyMatch(environment: *const env.Env, params: []const types.TypeRef) ?types.TypeRef {
    if (params.len != 1) return null;
    return environment.types.builtins.dyn_type;
}

fn compileAndFree(allocator: std.mem.Allocator, environment: *env.Env, mode: CompileMode, source: []const u8) !void {
    var program = switch (mode) {
        .checked => try compile(allocator, environment, source),
        .unchecked => try compileUnchecked(allocator, environment, source),
    };
    program.deinit();
}

test "compile returns OutOfMemory for each failed allocation" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(@import("../library/list_ext.zig").list_library);
    try environment.addLibrary(@import("../library/comprehensions_ext.zig").two_var_comprehensions_library);
    try environment.setContainer(&@as([300]u8, @splat('a')));
    const message = try environment.addMessage("Msg");
    try environment.addMessageField("Msg", "name", environment.types.builtins.string_type);
    try environment.addVarTyped("m", message);
    // The first matcher fails to allocate, and the second one matches.
    _ = try environment.addDynamicFunction("wrap", false, allocatingMatch, unusedImpl);
    _ = try environment.addDynamicFunction("wrap", false, anyMatch, unusedImpl);
    _ = try environment.addDynamicFunction("wrap", true, allocatingMatch, unusedImpl);
    _ = try environment.addDynamicFunction("wrap", true, anyMatch, unusedImpl);

    const sources = [_][]const u8{
        "size([wrap(1u), 1.wrap()])",
        "Msg{name: 'a'}.name == m.name",
        "[[1]].flatten().first().hasValue() && [1, 2].sortBy(x, x) == []",
        "has(m.name) && [m.name].all(x, x in [] || [[], {}] != [])",
        "[1].zip(['a']) == [] && [[1u]].first().hasValue()",
        // A receiver call on a name joins it, to look up a qualified function.
        "optional.of([1]).optMap(q, [q]).hasValue() && m.name.size() > 0",
        "[1].transformMap(k, v, [v]) == {}",
    };
    for ([_]CompileMode{ .checked, .unchecked }) |mode| {
        for (sources) |source| {
            // The first compile adds the result type to the environment.
            try compileAndFree(std.testing.allocator, &environment, mode, source);
            try std.testing.checkAllAllocationFailures(std.testing.allocator, compileAndFree, .{ &environment, mode, source });
        }
    }
}

/// The fastest of three compiles of a list of `elements` empty lists.
fn emptyListsCompileTime(environment: *env.Env, elements: usize) !u64 {
    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.append(std.testing.allocator, '[');
    for (0..elements) |_| try source.appendSlice(std.testing.allocator, "[],");
    try source.append(std.testing.allocator, ']');

    var fastest: u64 = std.math.maxInt(u64);
    for (0..3) |_| {
        const start = cpu_time.threadNanoseconds();
        var program = try compile(std.testing.allocator, environment, source.items);
        fastest = @min(fastest, cpu_time.threadNanoseconds() - start);
        program.deinit();
    }
    return fastest;
}

test "checker compiles a list of empty lists in linear time" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const small = try emptyListsCompileTime(&environment, 200);
    const large = try emptyListsCompileTime(&environment, 2000);
    // Ten times the elements. Linear time is 10 times as long, and cubic time
    // is 1000 times as long.
    try std.testing.expect(large < 40 * small);
}

test "long logical chains compile, evaluate and round-trip" {
    const Activation = @import("../eval/activation.zig").Activation;
    const optimize = @import("../compiler/optimize.zig");
    const unparse = @import("../parse/unparse.zig");

    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("t", environment.types.builtins.bool_type);
    try environment.addVarTyped("f", environment.types.builtins.bool_type);
    try environment.addVarTyped("zero", environment.types.builtins.int_type);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.put("t", .{ .bool = true });
    try activation.put("f", .{ .bool = false });
    try activation.put("zero", .{ .int = 0 });

    const operands = 10_000;
    const failing = "1 / zero == 1";
    const cases = [_]struct { op: []const u8, fill: []const u8, one: []const u8, expected: env.EvalError!bool }{
        .{ .op = " && ", .fill = "t", .one = "t", .expected = true },
        .{ .op = " && ", .fill = "t", .one = "f", .expected = false },
        .{ .op = " || ", .fill = "f", .one = "f", .expected = false },
        .{ .op = " || ", .fill = "f", .one = "t", .expected = true },
        .{ .op = " && ", .fill = "t", .one = failing, .expected = error.DivisionByZero },
        .{ .op = " || ", .fill = "f", .one = failing, .expected = error.DivisionByZero },
    };
    for (cases) |case| {
        // `one` sits in the middle, after an operand that fails when the
        // result does not depend on the error.
        var source: std.ArrayListUnmanaged(u8) = .empty;
        defer source.deinit(std.testing.allocator);
        for (0..operands) |i| {
            if (i != 0) try source.appendSlice(std.testing.allocator, case.op);
            try source.appendSlice(std.testing.allocator, if (i == operands / 2) case.one else case.fill);
        }

        var compiled = try compile(std.testing.allocator, &environment, source.items);
        defer compiled.deinit();
        var optimized = try compile(std.testing.allocator, &environment, source.items);
        defer optimized.deinit();
        try optimize.optimize(std.testing.allocator, &optimized, &environment, &.{
            optimize.constantFolding,
            optimize.precompileArguments,
        });
        const text = try unparse.unparse(std.testing.allocator, &compiled.ast);
        defer std.testing.allocator.free(text);
        var reparsed = try compile(std.testing.allocator, &environment, text);
        defer reparsed.deinit();

        for ([_]*const Program{ &compiled, &optimized, &reparsed }) |program| {
            if (program.evaluate(std.testing.allocator, &activation, .{})) |result| {
                try std.testing.expectEqual(try case.expected, result.bool);
            } else |err| {
                try std.testing.expectError(err, case.expected);
            }
        }
    }
}

test "an absorbed error stays absorbed across a long logical chain" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const cases = [_]struct { op: []const u8, fill: []const u8, decides: []const u8, expected: bool }{
        .{ .op = " && ", .fill = "true", .decides = "false", .expected = false },
        .{ .op = " || ", .fill = "false", .decides = "true", .expected = true },
    };
    for (cases) |case| {
        var source: std.ArrayListUnmanaged(u8) = .empty;
        defer source.deinit(std.testing.allocator);
        try source.appendSlice(std.testing.allocator, "1 / 0 == 1");
        for (0..200) |i| {
            try source.appendSlice(std.testing.allocator, case.op);
            try source.appendSlice(std.testing.allocator, if (i == 199) case.decides else case.fill);
        }
        var program = try compile(std.testing.allocator, &environment, source.items);
        defer program.deinit();
        const result = try program.evaluate(std.testing.allocator, .{}, .{});
        try std.testing.expectEqual(case.expected, result.bool);
    }
}

/// `head` followed by `stages` maps that each nest their input `inner` lists
/// deep, so that the depths of the type multiply.
fn appendDeepeningChain(source: *std.ArrayListUnmanaged(u8), head: []const u8, stages: usize, inner: usize) !void {
    const allocator = std.testing.allocator;
    try source.appendSlice(allocator, head);
    for (0..stages) |_| {
        try source.appendSlice(allocator, ".map(a, ");
        for (0..inner) |_| try source.append(allocator, '[');
        try source.append(allocator, 'a');
        for (0..inner) |_| try source.append(allocator, ']');
        try source.append(allocator, ')');
    }
}

test "compile widens a type that would nest too deep to dyn" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(std.testing.allocator);

    // A type within the limit stays whole.
    try appendDeepeningChain(&source, "[1]", 1, 240);
    var whole = try compile(std.testing.allocator, &environment, source.items);
    defer whole.deinit();
    const whole_name = try whole.outputType(std.testing.allocator);
    defer std.testing.allocator.free(whole_name);
    try std.testing.expect(std.mem.indexOf(u8, whole_name, "(int)") != null);

    // 190 stages of 240 lists are 45,000 deep. The join of the two arms of the
    // conditional took time quadratic in that depth.
    source.clearRetainingCapacity();
    try source.appendSlice(std.testing.allocator, "true ? ");
    try appendDeepeningChain(&source, "[1]", 190, 240);
    try source.appendSlice(std.testing.allocator, " : ");
    try appendDeepeningChain(&source, "[1u]", 190, 240);
    const start = cpu_time.threadNanoseconds();
    var program = try compile(std.testing.allocator, &environment, source.items);
    defer program.deinit();
    try std.testing.expect(cpu_time.threadNanoseconds() - start < 20 * std.time.ns_per_s);
    const name = try program.outputType(std.testing.allocator);
    defer std.testing.allocator.free(name);
    try std.testing.expect(name.len <= types.max_derived_type_depth * "list()".len);
}

test "checker joins deep types in time linear in their depth" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(std.testing.allocator);

    // `t` and `u` are maps 240 deep that differ at the leaf, and each `[t, u]`
    // joins them.
    const depth = 240;
    for ([_][2][]const u8{ .{ "cel.bind(t, ", "1" }, .{ "cel.bind(u, ", "'a'" } }) |binding| {
        try source.appendSlice(std.testing.allocator, binding[0]);
        for (0..depth) |_| try source.appendSlice(std.testing.allocator, "{1: ");
        try source.appendSlice(std.testing.allocator, binding[1]);
        for (0..depth) |_| try source.append(std.testing.allocator, '}');
        try source.appendSlice(std.testing.allocator, ", ");
    }
    for (0..200) |_| try source.appendSlice(std.testing.allocator, "[t, u] == [] || ");
    try source.appendSlice(std.testing.allocator, "true))");

    const start = cpu_time.threadNanoseconds();
    var program = try compile(std.testing.allocator, &environment, source.items);
    defer program.deinit();
    try std.testing.expect(cpu_time.threadNanoseconds() - start < std.time.ns_per_s);
}

/// `pair(x)` has the type `pair(T, T)` for the type `T` of `x`.
fn addPair(environment: *env.Env) !void {
    const param = try environment.types.typeParamOf("P");
    const pair = try environment.types.abstractOfParams("pair", &.{ param, param });
    _ = try environment.addFunction("pair", false, &.{param}, pair, unusedImpl);
}

test "compile widens a type that doubles at each level" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try addPair(&environment);
    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(std.testing.allocator);

    // Each operand binds the type of one empty list to a list of maps whose
    // key and value are the type of the next.
    const levels = 100;
    try source.appendSlice(std.testing.allocator, "cel.block([");
    for (0..levels + 1) |_| try source.appendSlice(std.testing.allocator, "[],");
    try source.appendSlice(std.testing.allocator, "], ");
    for (0..levels) |i| {
        try @import("../util/fmt.zig").appendFormat(&source, std.testing.allocator, "[cel.index({d}), [{{cel.index({d})[0]: cel.index({d})[0]}}]] == [] && ", .{ i, i + 1, i + 1 });
    }
    try source.appendSlice(std.testing.allocator, "true ? cel.index(0) : [])");

    const maps = try source.toOwnedSlice(std.testing.allocator);
    defer std.testing.allocator.free(maps);
    // A host's type with two parameters branches in the same way.
    for (0..levels) |_| try source.appendSlice(std.testing.allocator, "pair(");
    try source.append(std.testing.allocator, '1');
    for (0..levels) |_| try source.append(std.testing.allocator, ')');

    for ([_][]const u8{ maps, source.items }) |text| {
        const start = cpu_time.threadNanoseconds();
        var program = try compile(std.testing.allocator, &environment, text);
        defer program.deinit();
        try std.testing.expect(cpu_time.threadNanoseconds() - start < std.time.ns_per_s);
        const name = try program.outputType(std.testing.allocator);
        defer std.testing.allocator.free(name);
        try std.testing.expect(name.len <= types.max_derived_type_size * "optional_type".len);
    }
}

test "compile widens a long chain of type parameters from the top" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(std.testing.allocator);

    // Each `&&` operand binds the type of one empty list to a list of the
    // next, so the result type walks one mapping per binding. A recursion over
    // all of them exhausts the stack at 100,000 bindings.
    const bindings = 1000;
    try source.appendSlice(std.testing.allocator, "cel.block([");
    for (0..bindings) |_| try source.appendSlice(std.testing.allocator, "[],");
    try source.appendSlice(std.testing.allocator, "], ");
    for (0..bindings - 1) |i| {
        if (i != 0) try source.appendSlice(std.testing.allocator, " && ");
        try @import("../util/fmt.zig").appendFormat(&source, std.testing.allocator, "[cel.index({d}), [cel.index({d})]] == []", .{ i, i + 1 });
    }
    try source.appendSlice(std.testing.allocator, " ? [] : cel.index(0))");

    var program = try compile(std.testing.allocator, &environment, source.items);
    defer program.deinit();
    const name = try program.outputType(std.testing.allocator);
    defer std.testing.allocator.free(name);
    try std.testing.expectEqual((types.max_derived_type_depth - 1) * "list()".len + "dyn".len, name.len);
}

test {
    _ = check_macro;
    _ = check_overload;
}
