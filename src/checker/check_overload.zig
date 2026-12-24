const std = @import("std");
const ast = @import("../parse/ast.zig");
const env = @import("../env/env.zig");
const InlineList = @import("../util/inline_list.zig").InlineList;
const types = @import("../env/types.zig");

pub fn StaticResolution() type {
    return struct {
        ref: env.ResolutionRef,
        result: types.TypeRef,
        /// What the result denotes, when it is a type value that the
        /// declaration says more of.
        denotes: ?types.Denoted,
    };
}

/// The nodes of the arguments of a call, the target of a receiver call first.
pub const Arguments = struct {
    target: ?ast.Index = null,
    rest: ast.Range,

    pub fn at(self: Arguments, tree: *const ast.Ast, i: usize) ast.Index {
        if (self.target) |target| {
            if (i == 0) return target;
            return tree.expr_ranges.items[self.rest.start + i - 1];
        }
        return tree.expr_ranges.items[self.rest.start + i];
    }
};

/// The static overloads that accept the arguments, over all prefixes and
/// parents, in the order in which they run. Returns true when the fit can never
/// refuse the last one for these arguments, so that every later one is hidden.
/// Each overload is matched from the same state of the type mappings, which is
/// the state on return.
pub fn collectStaticOverloads(comptime ErrorType: type, self: anytype, name: []const u8, absolute: bool, receiver_style: bool, params: []const types.TypeRef, arguments: Arguments, out: *InlineList(StaticResolution(), 4)) ErrorType!bool {
    // A receiver function has no container scope.
    var names = self.env.candidates(name, absolute or receiver_style);
    defer names.deinit(self.allocator);
    while (try names.next(self.allocator)) |full| {
        var scope: ?*const env.Env = self.env;
        var depth: u32 = 0;
        while (scope) |current| : ({
            scope = current.parent;
            depth += 1;
        }) {
            for (current.overloads.items, 0..) |*overload, i| {
                if (overload.receiver_style != receiver_style) continue;
                if (overload.params.len != params.len) continue;
                if (!std.mem.eql(u8, overload.name, full)) continue;
                if (!self.env.admitsOverload(current.types, overload)) continue;
                const mark = self.type_mappings.mark();
                defer self.type_mappings.rollback(mark);
                const ref: env.ResolutionRef = .{ .depth = depth, .index = @intCast(i) };
                const resolved = try matchOverload(ErrorType, self, ref, params, arguments) orelse continue;
                try out.append(resolved);
                if (try alwaysFits(ErrorType, self, current, overload, params)) return true;
            }
        }
    }
    return false;
}

/// Matches the overload at `ref`, of the name and the arity of the call, with
/// the argument types. The mappings of a match stay.
pub fn matchOverload(comptime ErrorType: type, self: anytype, ref: env.ResolutionRef, params: []const types.TypeRef, arguments: Arguments) ErrorType!?StaticResolution() {
    const found = self.env.declaredOverload(ref);
    const overload = found.decl;

    var instantiations = InlineList(@TypeOf(self.*).TypeMapping, 8).init(self.allocator);
    defer instantiations.deinit();
    var candidate_params = InlineList(types.TypeRef, 8).init(self.allocator);
    defer candidate_params.deinit();
    try candidate_params.ensureTotalCapacity(overload.params.len);
    for (overload.params) |param_ty| {
        const param = try self.env.types.import(found.types, param_ty);
        try candidate_params.append(try instantiateType(ErrorType, self, param, &instantiations));
    }
    const result = try self.env.types.import(found.types, overload.result);
    const candidate_result = try instantiateType(ErrorType, self, result, &instantiations);

    const mark = self.type_mappings.mark();
    for (candidate_params.items(), params, 0..) |expected, actual, position| {
        if (!(try self.isAssignableType(expected, actual))) break;
        if (position >= overload.denoted_params.len) continue;
        const declared = overload.denoted_params[position] orelse continue;
        const wanted = try instantiateType(ErrorType, self, try self.env.types.import(found.types, declared.type), &instantiations);
        const given = try denotedAt(ErrorType, self, arguments.at(self.ast, position), declared.depth) orelse break;
        if (!(try self.isAssignableType(wanted, given))) break;
    } else {
        var denotes: ?types.Denoted = null;
        if (overload.result_denoted) |declared| {
            const ty = try instantiateType(ErrorType, self, try self.env.types.import(found.types, declared.type), &instantiations);
            denotes = .{ .type = try self.substituteType(ty, false), .depth = declared.depth };
        }
        return .{
            .ref = ref,
            .result = try self.substituteType(candidate_result, false),
            .denotes = denotes,
        };
    }
    self.type_mappings.rollback(mark);
    return null;
}

/// Whether each parameter is `dyn`, a type parameter, or the type of its
/// argument with no `dyn` and no free type in it.
fn alwaysFits(comptime ErrorType: type, self: anytype, scope: *const env.Env, overload: *const env.Overload, params: []const types.TypeRef) ErrorType!bool {
    for (overload.params, params) |declared, actual| {
        switch (scope.types.spec(declared)) {
            .dyn, .type_param => continue,
            else => {},
        }
        const param = try self.env.types.import(scope.types, declared);
        if (param != try self.substituteType(actual, false) or !self.env.types.isExact(param)) return false;
    }
    return true;
}

/// The type that a `type(T)` parameter of `depth` matches `T` with for the
/// argument at `node`: what it denotes at that depth, `dyn` when nothing is
/// known. A deeper type value leaves `T` the type `type`. Null when the
/// argument is a type value of a lower depth.
fn denotedAt(comptime ErrorType: type, self: anytype, node: ast.Index, depth: u32) ErrorType!?types.TypeRef {
    const known = try self.denotes(node) orelse return self.env.types.builtins.dyn_type;
    if (known.depth < depth) return null;
    return if (known.depth > depth) self.env.types.builtins.type_type else known.type;
}

pub fn instantiateType(comptime ErrorType: type, self: anytype, ty: types.TypeRef, instantiations: anytype) ErrorType!types.TypeRef {
    return switch (self.env.types.spec(ty)) {
        .type_param => blk: {
            for (instantiations.items()) |mapping| {
                if (mapping.param == ty) break :blk mapping.replacement;
            }
            const fresh = try self.newTypeVar();
            try instantiations.append(.{
                .param = ty,
                .replacement = fresh,
            });
            break :blk fresh;
        },
        .list => |elem| self.env.types.listOf(try instantiateType(ErrorType, self, elem, instantiations)),
        .map => |pair| self.env.types.mapOf(
            try instantiateType(ErrorType, self, pair.key, instantiations),
            try instantiateType(ErrorType, self, pair.value, instantiations),
        ),
        .abstract => |abstract_ty| blk: {
            var params: std.ArrayListUnmanaged(types.TypeRef) = .empty;
            defer params.deinit(self.allocator);
            try params.ensureTotalCapacity(self.allocator, abstract_ty.params.len);
            for (abstract_ty.params) |param| {
                params.appendAssumeCapacity(try instantiateType(ErrorType, self, param, instantiations));
            }
            break :blk try self.env.types.abstractOfParams(abstract_ty.name, params.items);
        },
        .wrapper => |inner| self.env.types.wrapperOf(try instantiateType(ErrorType, self, inner, instantiations)),
        else => ty,
    };
}

/// The result type of the overload at `ref`, as a type of the compile.
pub fn overloadResult(self: anytype, ref: env.ResolutionRef) error{OutOfMemory}!types.TypeRef {
    const found = self.env.declaredOverload(ref);
    return self.env.types.import(found.types, found.decl.result);
}

pub fn resolveUnaryOperator(self: anytype, index: ast.Index, op: ast.UnaryOp, operand: types.TypeRef) !?types.TypeRef {
    const overload_ref = self.env.findOverload(env.unaryOperatorName(op), false, &.{operand}) orelse return null;
    self.operator_resolutions[@backingInt(index)] = overload_ref;
    return try overloadResult(self, overload_ref);
}

pub fn resolveBinaryOperator(self: anytype, index: ast.Index, op: ast.BinaryOp, lhs: types.TypeRef, rhs: types.TypeRef) !?types.TypeRef {
    const overload_ref = self.env.findOverload(env.binaryOperatorName(op), false, &.{ lhs, rhs }) orelse return null;
    self.operator_resolutions[@backingInt(index)] = overload_ref;
    return try overloadResult(self, overload_ref);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const checker = @import("check.zig");
const value = @import("../env/value.zig");

fn dummyImpl(_: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
    return .{ .bool = true };
}

test "custom function overload resolves through compile" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const b = environment.types.builtins;

    // Register custom function: myFunc(int) -> string
    _ = try environment.addFunction("myFunc", false, &.{b.int_type}, b.string_type, dummyImpl);

    var program = try checker.compile(std.testing.allocator, &environment, "myFunc(42)");
    defer program.deinit();
    try std.testing.expectEqual(b.string_type, program.result_type);
}

test "custom receiver-style function resolves through compile" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const b = environment.types.builtins;

    // Register custom receiver function: string.myMethod() -> bool
    _ = try environment.addFunction("myMethod", true, &.{b.string_type}, b.bool_type, dummyImpl);

    var program = try checker.compile(std.testing.allocator, &environment, "'hello'.myMethod()");
    defer program.deinit();
    try std.testing.expectEqual(b.bool_type, program.result_type);
}

test "overload resolution picks matching parameter types" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const b = environment.types.builtins;

    // Two overloads: convert(int) -> string, convert(string) -> int
    _ = try environment.addFunction("convert", false, &.{b.int_type}, b.string_type, dummyImpl);
    _ = try environment.addFunction("convert", false, &.{b.string_type}, b.int_type, dummyImpl);

    const cases = [_]struct { expr: []const u8, expected: types.TypeRef }{
        .{ .expr = "convert(1)", .expected = b.string_type },
        .{ .expr = "convert('hello')", .expected = b.int_type },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        try std.testing.expectEqual(case.expected, program.result_type);
    }
}

test "overload resolution with multiple parameters" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const b = environment.types.builtins;

    // multi(int, string) -> bool
    _ = try environment.addFunction("multi", false, &.{ b.int_type, b.string_type }, b.bool_type, dummyImpl);

    var program = try checker.compile(std.testing.allocator, &environment, "multi(1, 'a')");
    defer program.deinit();
    try std.testing.expectEqual(b.bool_type, program.result_type);
}

test "overload resolution rejects mismatched parameter count" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const b = environment.types.builtins;

    // Only: singleArg(int) -> bool
    _ = try environment.addFunction("singleArg", false, &.{b.int_type}, b.bool_type, dummyImpl);

    // Calling with wrong number of args should fail
    try std.testing.expectError(
        checker.Error.InvalidCall,
        checker.compile(std.testing.allocator, &environment, "singleArg(1, 2)"),
    );
    try std.testing.expectError(
        checker.Error.InvalidCall,
        checker.compile(std.testing.allocator, &environment, "singleArg()"),
    );
}

test "overload resolution rejects mismatched parameter type" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const b = environment.types.builtins;

    // Only: typedFunc(int) -> bool
    _ = try environment.addFunction("typedFunc", false, &.{b.int_type}, b.bool_type, dummyImpl);

    // Calling with string should fail
    try std.testing.expectError(
        checker.Error.InvalidCall,
        checker.compile(std.testing.allocator, &environment, "typedFunc('hello')"),
    );
}

test "receiver-style vs function-style are distinct overloads" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const b = environment.types.builtins;

    // function-style: toStr(int) -> string
    _ = try environment.addFunction("toStr", false, &.{b.int_type}, b.string_type, dummyImpl);
    // receiver-style: int.toStr() -> bool (different result to distinguish)
    _ = try environment.addFunction("toStr", true, &.{b.int_type}, b.bool_type, dummyImpl);

    // function-style call
    var program1 = try checker.compile(std.testing.allocator, &environment, "toStr(1)");
    defer program1.deinit();
    try std.testing.expectEqual(b.string_type, program1.result_type);

    // receiver-style call
    var program2 = try checker.compile(std.testing.allocator, &environment, "1.toStr()");
    defer program2.deinit();
    try std.testing.expectEqual(b.bool_type, program2.result_type);
}

test "generic type parameter instantiation in custom functions" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const b = environment.types.builtins;
    const type_a = try environment.types.typeParamOf("A");
    const list_a = try environment.types.listOf(type_a);

    // identity(list(A)) -> A  (extracts element type)
    _ = try environment.addFunction("first", false, &.{list_a}, type_a, dummyImpl);

    // Call with list(int) -> should resolve A=int, return int
    try environment.addVarTyped("nums", try environment.types.listOf(b.int_type));
    var program = try checker.compile(std.testing.allocator, &environment, "first(nums)");
    defer program.deinit();
    try std.testing.expectEqual(b.int_type, program.result_type);
}

test "generic type parameter instantiation with list result" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const b = environment.types.builtins;
    const type_a = try environment.types.typeParamOf("T");
    const list_t = try environment.types.listOf(type_a);

    // wrap(T) -> list(T)
    _ = try environment.addFunction("wrap", false, &.{type_a}, list_t, dummyImpl);

    var program = try checker.compile(std.testing.allocator, &environment, "wrap(42)");
    defer program.deinit();
    const expected = try environment.types.listOf(b.int_type);
    try std.testing.expectEqual(expected, program.result_type);
}

test "stdlib overloads resolve for standard operations" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const b = environment.types.builtins;

    // stdlib provides size() as a receiver on string and list
    const cases = [_]struct { expr: []const u8, expected: types.TypeRef }{
        .{ .expr = "size('hello')", .expected = b.int_type },
        .{ .expr = "'hello'.size()", .expected = b.int_type },
        .{ .expr = "size([1, 2])", .expected = b.int_type },
        .{ .expr = "[1, 2].size()", .expected = b.int_type },
        .{ .expr = "'hello'.contains('lo')", .expected = b.bool_type },
        .{ .expr = "'hello'.startsWith('he')", .expected = b.bool_type },
        .{ .expr = "'hello'.endsWith('lo')", .expected = b.bool_type },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        try std.testing.expectEqual(case.expected, program.result_type);
    }
}

test "a host cannot declare && or ||" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;

    for ([_]ast.BinaryOp{ .logical_and, .logical_or }) |op| {
        try std.testing.expectError(error.InvalidOperator, environment.addBinaryOperator(op, b.int_type, b.int_type, b.bool_type, dummyImpl));
        // A function under the operator's name is not taken for the operator.
        _ = try environment.addFunction(env.binaryOperatorName(op), false, &.{ b.int_type, b.int_type }, b.bool_type, dummyImpl);
    }
    for ([_][]const u8{ "1 && 2", "1 || 2" }) |source| {
        try std.testing.expectError(error.InvalidBinaryOperand, checker.compile(std.testing.allocator, &environment, source));
    }
}
