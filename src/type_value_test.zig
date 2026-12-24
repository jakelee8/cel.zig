//! Declarations with `type(T)` parameters and results, and what an expression
//! is known to denote.

const std = @import("std");
const cel = @import("cel.zig");

const gpa = std.testing.allocator;
const TypeRef = cel.TypeRef;

fn lastArgument(allocator: std.mem.Allocator, args: []const cel.Value) cel.env.EvalError!cel.Value {
    return args[args.len - 1].clone(allocator);
}

fn first(allocator: std.mem.Allocator, args: []const cel.Value) cel.env.EvalError!cel.Value {
    return args[0].clone(allocator);
}

fn typeValueMatcher(environment: *const cel.Env, _: []const TypeRef) ?TypeRef {
    return environment.types.builtins.type_type;
}

/// `cast(dyn, type(T)) -> T`.
fn addCast(environment: *cel.Env) !void {
    const param = try environment.types.typeParamOf("T");
    _ = try environment.addFunctionSignature(
        "cast",
        false,
        &.{ .{ .value = environment.types.builtins.dyn_type }, .{ .type_value = .{ .type = param } } },
        .{ .value = param },
        first,
    );
}

fn testEnv() !cel.Env {
    var environment = try cel.Env.init(gpa, &.{
        cel.variable("d", cel.DynType),
        cel.variable("x", cel.IntType),
    });
    errdefer environment.deinit();
    try addCast(&environment);
    try environment.addMessageField("acme.Account", "name", environment.types.builtins.string_type);
    return environment;
}

/// The result type of `source`, as `outputType` writes it.
fn expectType(environment: *cel.Env, source: []const u8, expected: []const u8) !void {
    var program = cel.compile(gpa, environment, source) catch |err| {
        std.debug.print("{s}\n", .{source});
        return err;
    };
    defer program.deinit();
    const actual = try program.outputType(gpa);
    defer gpa.free(actual);
    std.testing.expectEqualStrings(expected, actual) catch |err| {
        std.debug.print("{s}\n", .{source});
        return err;
    };
}

fn writeType(provider: *const cel.TypeProvider, out: *std.ArrayListUnmanaged(u8), ty: TypeRef) !void {
    switch (provider.spec(ty)) {
        .list => |element| {
            try out.appendSlice(gpa, "list(");
            try writeType(provider, out, element);
            try out.append(gpa, ')');
        },
        .map => |pair| {
            try out.appendSlice(gpa, "map(");
            try writeType(provider, out, pair.key);
            try out.appendSlice(gpa, ", ");
            try writeType(provider, out, pair.value);
            try out.append(gpa, ')');
        },
        else => try out.appendSlice(gpa, provider.displayName(ty)),
    }
}

/// What `source` denotes: `depth` and the type, or "nothing".
fn expectDenotes(environment: *cel.Env, source: []const u8, depth: u32, expected: []const u8) !void {
    var program = cel.compile(gpa, environment, source) catch |err| {
        std.debug.print("{s}\n", .{source});
        return err;
    };
    defer program.deinit();
    const denoted = program.resultDenotes() orelse {
        try std.testing.expectEqualStrings(expected, "nothing");
        return;
    };
    // A denoted type is one of the environment's table, as the result type is.
    var actual: std.ArrayListUnmanaged(u8) = .empty;
    defer actual.deinit(gpa);
    try writeType(environment.types, &actual, denoted.type);
    std.testing.expectEqualStrings(expected, actual.items) catch |err| {
        std.debug.print("{s}\n", .{source});
        return err;
    };
    try std.testing.expectEqual(depth, denoted.depth);
}

fn expectCompileError(expected: anyerror, environment: *cel.Env, source: []const u8) !void {
    if (cel.compile(gpa, environment, source)) |compiled| {
        var program = compiled;
        program.deinit();
        std.debug.print("compiled: {s}\n", .{source});
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(expected, err);
}

test "a type(T) parameter binds what its argument denotes" {
    var environment = try testEnv();
    defer environment.deinit();

    try expectType(&environment, "cast(d, int)", "int");
    try expectType(&environment, "cast(d, list)", "list(dyn)");
    try expectType(&environment, "cast(d, map)", "map(dyn, dyn)");
    try expectType(&environment, "cast(d, type(1u))", "uint");
    try expectType(&environment, "cast(d, type([1]))", "list(int)");
    try expectType(&environment, "cast(d, google.protobuf.Timestamp)", "google.protobuf.Timestamp");
    try expectType(&environment, "cast(d, acme.Account).name", "string");
    // A type of a type is a type value: `T` is `type`.
    try expectType(&environment, "cast(d, type(int))", "type");
    // Nothing is known of these.
    try expectType(&environment, "cast(d, d)", "dyn");
    try expectType(&environment, "cast(d, true ? int : string)", "dyn");
    try expectType(&environment, "cast(d, dyn(int))", "dyn");
    try expectType(&environment, "cast(d, cast(d, type))", "dyn");
    try expectType(&environment, "[int].map(t, cast(d, t))[0]", "dyn");
    try expectType(&environment, "cel.bind(int, string, cast(d, int))", "dyn");
    try expectType(&environment, "[type(1)].map(int, cast(d, int))[0]", "dyn");
    try expectCompileError(error.InvalidCall, &environment, "[1].map(int, cast(d, int))");

    try expectCompileError(error.InvalidCall, &environment, "cast(d, 1)");
    try expectCompileError(error.InvalidBinaryOperand, &environment, "cast(d, int) + 'a'");
    var program = try cel.compile(gpa, &environment, "cast(x, int) + 1 == 8 && cast(d, type('')) == 'a'");
    defer program.deinit();
    var result = try program.evaluate(gpa, .{ .x = 7, .d = "a" }, .{});
    defer result.deinit(gpa);
    // `cast` here returns its first argument.
    try std.testing.expect(result.bool);
}

test "a variable, a strong enum and a host type function denote nothing known" {
    {
        var environment = try testEnv();
        defer environment.deinit();
        try environment.addVarTyped("int", environment.types.builtins.type_type);
        try environment.addVarTyped("acme.Account", environment.types.builtins.type_type);
        try expectType(&environment, "cast(d, int)", "dyn");
        try expectType(&environment, "cast(d, acme.Account)", "dyn");
        try expectDenotes(&environment, "int", 1, "nothing");
    }
    {
        var environment = try testEnv();
        defer environment.deinit();
        environment.setEnumMode(.strong);
        try environment.addEnumValue("acme.Color", "RED", 0);
        try expectType(&environment, "cast(d, acme.Color)", "dyn");
    }
    {
        var environment = try testEnv();
        defer environment.deinit();
        _ = try environment.addDynamicFunction("type", false, typeValueMatcher, first);
        try expectType(&environment, "cast(d, type(1))", "dyn");
    }
    {
        var environment = try testEnv();
        defer environment.deinit();
        _ = try environment.addDynamicFunction("acme.type", false, typeValueMatcher, first);
        try expectType(&environment, "cast(d, type(1))", "int");
        try environment.setContainer("acme");
        try expectType(&environment, "cast(d, type(1))", "dyn");
        try expectType(&environment, "cast(d, .type(1))", "int");
        try expectType(&environment, "cast(d, Account).name", "string");
    }
}

test "results and depths of type values" {
    var environment = try testEnv();
    defer environment.deinit();
    const builtins = environment.types.builtins;
    const param = try environment.types.typeParamOf("T");
    const list_param = try environment.types.listOf(param);
    const listed: cel.Param = .{ .type_value = .{ .type = list_param } };
    _ = try environment.addFunctionSignature("listOf", false, &.{.{ .type_value = .{ .type = param } }}, listed, first);
    _ = try environment.addFunctionSignature("listed", false, &.{ .{ .type_value = .{ .type = param } }, .{ .value = param } }, listed, first);
    _ = try environment.addFunctionSignature(
        "unwrap",
        false,
        &.{.{ .type_value = .{ .type = param, .depth = 2 } }},
        .{ .type_value = .{ .type = param } },
        first,
    );
    _ = try environment.addFunctionSignature("unknownType", false, &.{}, .{ .type_value = .{ .type = param } }, first);

    try expectType(&environment, "listOf(double)", "type");
    try expectDenotes(&environment, "listOf(double)", 1, "list(double)");
    try expectDenotes(&environment, "listOf(listOf(double))", 1, "list(list(double))");
    try expectDenotes(&environment, "listOf(type(listOf(double)))", 1, "list(type)");
    try expectDenotes(&environment, "type(listOf(double))", 2, "list(double)");
    try expectType(&environment, "cast(d, listOf(double))", "list(double)");
    // `T` is never bound, and bound by a later argument.
    try expectDenotes(&environment, "listOf(type([]))", 1, "list(list(dyn))");
    try expectDenotes(&environment, "listed(type([]), [1])", 1, "list(list(int))");
    try expectDenotes(&environment, "unknownType()", 1, "dyn");

    try expectDenotes(&environment, "unwrap(type(int))", 1, "int");
    try expectDenotes(&environment, "unwrap(type(type(int)))", 1, "type");
    try expectCompileError(error.InvalidCall, &environment, "unwrap(type(d))");
    try expectCompileError(error.InvalidCall, &environment, "unwrap(int)");

    try expectDenotes(&environment, "int", 1, "int");
    try expectDenotes(&environment, "type(1)", 1, "int");
    try expectDenotes(&environment, "type(type(1))", 2, "int");
    try expectDenotes(&environment, "type(x)", 1, "int");
    try expectDenotes(&environment, "acme.Account", 1, "acme.Account");
    try expectDenotes(&environment, "1", 1, "nothing");
    try expectDenotes(&environment, "true ? int : int", 1, "nothing");

    try std.testing.expectError(error.InvalidTypeDepth, environment.addFunctionSignature(
        "zero",
        false,
        &.{.{ .type_value = .{ .type = builtins.int_type, .depth = 0 } }},
        .{ .value = builtins.int_type },
        first,
    ));
    try std.testing.expectError(error.InvalidTypeDepth, environment.addFunctionSignature(
        "zero",
        false,
        &.{},
        .{ .type_value = .{ .type = builtins.int_type, .depth = 0 } },
        first,
    ));
}

test "an argument of a type(T) parameter stays as it is written" {
    var environment = try testEnv();
    defer environment.deinit();
    try environment.addVarTyped("y", environment.types.builtins.int_type);

    const cases = [_]struct { source: []const u8, rewritten: []const u8 }{
        .{ .source = "cast(x, true ? int : string)", .rewritten = "cast(x, true ? int : string)" },
        .{ .source = "cast(x, true ? d : int)", .rewritten = "cast(x, true ? d : int)" },
        // What is inside it is folded as ever.
        .{ .source = "cast(x, type(1 + 1))", .rewritten = "cast(x, type(2))" },
    };
    for (cases) |case| {
        var program = try cel.compileOptimized(gpa, &environment, case.source);
        defer program.deinit();
        const text = try cel.unparseProgram(gpa, &program);
        defer gpa.free(text);
        try std.testing.expectEqualStrings(case.rewritten, text);
    }

    var program = try cel.compile(gpa, &environment, "cast(y, true ? int : string) == x");
    defer program.deinit();
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.put("x", .{ .int = 1 });
    try activation.addUnknownVariable("y");
    var partial = try cel.eval.residual.partialEvaluate(gpa, &program, &activation);
    defer partial.deinit();
    // A known name inside the argument is still written from its value.
    try std.testing.expectEqualStrings("cast(y, true ? .int : string) == 1", partial.residual);
}

test "a residual keeps each type value that a type(T) match reads" {
    var environment = try testEnv();
    defer environment.deinit();
    try environment.addVarTyped("s", environment.types.builtins.string_type);
    const param = try environment.types.typeParamOf("T");
    const list_param = try environment.types.listOf(param);
    _ = try environment.addFunctionSignature(
        "pick",
        false,
        &.{ .{ .type_value = .{ .type = param, .depth = 2 } }, .{ .value = param } },
        .{ .value = param },
        lastArgument,
    );
    _ = try environment.addFunctionSignature(
        "listOf",
        false,
        &.{.{ .type_value = .{ .type = param } }},
        .{ .type_value = .{ .type = list_param } },
        first,
    );

    for ([_][]const u8{ "pick(type(type(d)), s)", "pick(type(listOf(int)), [s.size()])" }) |source| {
        errdefer std.debug.print("{s}\n", .{source});
        var program = try cel.compile(gpa, &environment, source);
        defer program.deinit();
        var activation = cel.Activation.init(gpa);
        defer activation.deinit();
        try activation.put("d", .{ .int = 1 });
        try activation.addUnknownVariable("s");
        var partial = try cel.eval.residual.partialEvaluate(gpa, &program, &activation);
        defer partial.deinit();
        var again = try cel.compile(gpa, &environment, partial.residual);
        again.deinit();
    }
}

test "an unchecked compile finds a type(T) overload by exact types" {
    var environment = try testEnv();
    defer environment.deinit();
    var program = try cel.compileUnchecked(gpa, &environment, "cast(d, type(1))");
    defer program.deinit();
    const output = try program.outputType(gpa);
    defer gpa.free(output);
    try std.testing.expectEqualStrings("dyn", output);
    try std.testing.expect(program.resultDenotes() == null);
    var result = try program.evaluate(gpa, .{ .d = 3 }, .{});
    defer result.deinit(gpa);
    try std.testing.expectEqual(@as(i64, 3), result.int);
}

test "optional types off hides a type value of an optional" {
    for ([_]bool{ true, false }) |enabled| {
        var environment = try cel.Env.init(gpa, &.{cel.optionalTypes(enabled)});
        defer environment.deinit();
        const builtins = environment.types.builtins;
        const optional_int: cel.Param = .{ .type_value = .{ .type = try environment.types.optionalOf(builtins.int_type) } };
        _ = try environment.addFunctionSignature("takes", false, &.{optional_int}, .{ .value = builtins.int_type }, lastArgument);
        _ = try environment.addFunctionSignature("gives", false, &.{}, optional_int, lastArgument);
        if (enabled) {
            try expectType(&environment, "takes(dyn(1)) + 1", "int");
            try expectType(&environment, "gives()", "type");
        } else {
            try expectCompileError(error.InvalidCall, &environment, "takes(dyn(1))");
            try expectCompileError(error.InvalidCall, &environment, "gives()");
        }
    }
}

test "a type(T) signature that the parent gets after extend" {
    var parent = try cel.Env.init(gpa, &.{cel.variable("d", cel.DynType)});
    defer parent.deinit();
    var warm = try cel.compile(gpa, &parent, "1");
    warm.deinit();
    var child = try parent.extend(gpa);
    defer child.deinit();
    for ([_][]const u8{ "own.A", "own.B", "own.C" }) |name| _ = try child.addHostType(name);

    const param = try parent.types.typeParamOf("T");
    const list_param = try parent.types.listOf(param);
    const map = try parent.types.mapOf(parent.types.builtins.string_type, list_param);
    _ = try parent.addFunctionSignature(
        "entries",
        false,
        &.{.{ .type_value = .{ .type = list_param } }},
        .{ .type_value = .{ .type = map } },
        first,
    );
    try addCast(&parent);
    try expectDenotes(&child, "entries(type([1.5]))", 1, "map(string, list(double))");
    try expectType(&child, "cast(d, entries(type([1.5])))", "map(string, list(double))");
}

fn compileSignatures(allocator: std.mem.Allocator, environment: *cel.Env) !void {
    var child = try environment.extend(allocator);
    defer child.deinit();
    try addCast(&child);
    var program = try cel.compile(allocator, &child, "cast(d, type([1]))[0] + 1 == 2 && cast(d, acme.Account).name == ''");
    program.deinit();
    var denoting = try cel.compile(allocator, &child, "type([cast(d, map)])");
    denoting.deinit();
}

test "allocation failures of a compile with type values" {
    var environment = try testEnv();
    defer environment.deinit();
    var warm = try cel.compile(gpa, &environment, "1");
    warm.deinit();
    try std.testing.checkAllAllocationFailures(gpa, compileSignatures, .{&environment});
}
