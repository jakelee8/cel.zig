const std = @import("std");
const ast = @import("../parse/ast.zig");
const env = @import("../env/env.zig");
const parser = @import("../parse/parser.zig");
const compile_mod = @import("compile.zig");
const program_mod = @import("program.zig");

pub const Program = program_mod.Program;

pub fn compile(
    allocator: std.mem.Allocator,
    environment: *env.Env,
    source: []const u8,
) parser.Error!Program {
    return compile_mod.compileUnchecked(allocator, environment, source);
}

pub fn compileParsed(
    analysis_allocator: std.mem.Allocator,
    environment: *env.Env,
    tree: ast.Ast,
) parser.Error!Program {
    return compile_mod.compileParsedUnchecked(analysis_allocator, environment, tree);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const types = @import("../env/types.zig");

test "unchecked compile returns expected types for expressions" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();

    const b = environment.types.builtins;
    const list_dyn = try environment.types.listOf(b.dyn_type);
    const map_dyn_dyn = try environment.types.mapOf(b.dyn_type, b.dyn_type);

    // Unchecked mode returns concrete types for literals and dyn for compound ops.
    const cases = [_]struct { expr: []const u8, expected: types.TypeRef }{
        .{ .expr = "1", .expected = b.int_type },
        .{ .expr = "1u", .expected = b.uint_type },
        .{ .expr = "1.5", .expected = b.double_type },
        .{ .expr = "\"hello\"", .expected = b.string_type },
        .{ .expr = "true", .expected = b.bool_type },
        .{ .expr = "null", .expected = b.null_type },
        .{ .expr = "1 + 2", .expected = b.dyn_type },
        .{ .expr = "1.5 * 3.0", .expected = b.dyn_type },
        .{ .expr = "[1, 2, 3]", .expected = list_dyn },
        .{ .expr = "{\"a\": 1}", .expected = map_dyn_dyn },
    };

    for (cases) |c| {
        var prog = try compile(allocator, &environment, c.expr);
        defer prog.deinit();
        try std.testing.expectEqual(c.expected, prog.result_type);
    }
}

test "unchecked compile does not reject undefined identifiers" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();

    // In checked mode this would fail with UndefinedIdentifier.
    // Unchecked mode should accept it.
    var prog = try compile(allocator, &environment, "undefined_var");
    defer prog.deinit();
    try std.testing.expectEqual(environment.types.builtins.dyn_type, prog.result_type);
}

test "unchecked compile does not reject type mismatches" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();

    const cases = [_][]const u8{
        "1 + \"hello\"",
        "true + 1",
    };

    for (cases) |expr| {
        var prog = try compile(allocator, &environment, expr);
        defer prog.deinit();
        try std.testing.expectEqual(environment.types.builtins.dyn_type, prog.result_type);
    }
}

test "unchecked compile still rejects parse errors" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();

    const bad_cases = [_][]const u8{
        "",
        "1 +",
        "(((",
    };

    for (bad_cases) |source| {
        const result = compile(allocator, &environment, source);
        try std.testing.expect(if (result) |_| false else |_| true);
        if (result) |_| {} else |_| {}
    }
}

test "unchecked compile recognizes macros" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();

    // has() is a well-known macro in CEL; unchecked returns bool_type for it.
    var prog = try compile(allocator, &environment, "has(x.y)");
    defer prog.deinit();
    try std.testing.expectEqual(environment.types.builtins.bool_type, prog.result_type);

    // Verify it recorded a macro call resolution.
    var found_macro = false;
    for (prog.call_resolution.items) |res| {
        switch (res) {
            .macro => |m| {
                if (m == .has) {
                    found_macro = true;
                    break;
                }
            },
            else => {},
        }
    }
    try std.testing.expect(found_macro);
}

const activation_mod = @import("../eval/activation.zig");
const cel = @import("../cel.zig");
const value = @import("../env/value.zig");

/// A host function that returns the arguments it received, as a list.
fn echo(allocator: std.mem.Allocator, args: []const value.Value) env.EvalError!value.Value {
    var out: value.Value = .{ .list = .empty };
    errdefer out.deinit(allocator);
    try out.list.ensureTotalCapacity(allocator, args.len);
    for (args) |arg| out.list.appendAssumeCapacity(try arg.clone(allocator));
    return out;
}

fn host(_: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
    return .{ .int = -1 };
}

/// What `program` gives equals the value of the literal `expected`.
fn expectValue(environment: *env.Env, program: *const Program, activation: *const activation_mod.Activation, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    var actual = try program.evaluate(allocator, activation, .{});
    defer actual.deinit(allocator);
    var literal = try compile_mod.compile(allocator, environment, expected);
    defer literal.deinit();
    var want = try literal.evaluate(allocator, activation, .{});
    defer want.deinit(allocator);
    try std.testing.expect(value.Value.eql(actual, want));
}

test "unchecked calls pass a host function only the arguments it declared" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.init(allocator, &.{
        cel.variable("s", cel.StringType),
        cel.withLibrary(cel.sets),
        cel.withLibrary(cel.lists),
        cel.withLibrary(cel.math),
        cel.withLibrary(cel.comprehensions),
    });
    defer environment.deinit();
    const b = environment.types.builtins;
    const list_dyn = try environment.types.listOf(b.dyn_type);
    _ = try environment.addFunction("foo", true, &.{b.int_type}, list_dyn, echo);
    _ = try environment.addFunction("bar", false, &.{b.string_type}, list_dyn, echo);
    _ = try environment.addFunction("ns.pair", false, &.{ b.int_type, b.int_type }, list_dyn, echo);
    var activation = activation_mod.Activation.init(allocator);
    defer activation.deinit();
    try activation.putString("s", "str");

    // Null stands for NoMatchingOverload.
    for ([_]struct { source: []const u8, expected: ?[]const u8 }{
        .{ .source = "1.foo()", .expected = "[1]" },
        .{ .source = "'s'.foo(1)", .expected = null },
        .{ .source = "s.foo()", .expected = null },
        .{ .source = "ns.pair(1, 2)", .expected = "[1, 2]" },
        .{ .source = "[1].all(s, bar(s) == [s])", .expected = null },
        .{ .source = "[1].sortBy(s, bar(s))", .expected = null },
        .{ .source = "cel.bind(s, 1, bar(s))", .expected = null },
        .{ .source = "cel.bind(s, 'v', bar(s))", .expected = "['v']" },
        .{ .source = "cel.bind(v, bar(s), v)", .expected = "['str']" },
        .{ .source = "cel.block(['v'], bar(cel.index(0)))", .expected = "['v']" },
        .{ .source = "cel.block([1, 2], cel.index(1))", .expected = "2" },
        .{ .source = "cel.block([1, cel.block([5], cel.index(0))], cel.index(0))", .expected = "1" },
        .{ .source = "cel.block([1], cel.index(1))", .expected = null },
        .{ .source = "cel.block([1], cel.index(s))", .expected = null },
        .{ .source = "cel.index(0)", .expected = null },
        .{ .source = "[7].map(cel.iterVar(0, 1), cel.iterVar(0, 1))", .expected = "[7]" },
        .{ .source = "[[1, 2]].map(cel.iterVar(0, 0), cel.iterVar(0, 0).map(cel.iterVar(1, 0), cel.iterVar(1, 0)))", .expected = "[[1, 2]]" },
        .{ .source = "[7].map(cel.iterVar(0, 0), cel.iterVar(0, 1))", .expected = null },
        .{ .source = "[1, 2].transformList(i, v, i + v)", .expected = "[1, 3]" },
        .{ .source = "math.greatest(1, 2)", .expected = "2" },
        .{ .source = "sets.contains([1], [1])", .expected = "true" },
        .{ .source = "'abc'.size()", .expected = "3" },
        .{ .source = "has({'a': 1}.a)", .expected = "true" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.source});
        var program = try compile(allocator, &environment, case.source);
        defer program.deinit();
        if (case.expected) |expected| {
            try expectValue(&environment, &program, &activation, expected);
        } else {
            try std.testing.expectError(error.NoMatchingOverload, program.evaluate(allocator, &activation, .{}));
        }
    }
}

test "unchecked compile runs a host operator where checked compile does" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    _ = try environment.addBinaryOperator(.add, b.int_type, b.int_type, b.int_type, host);
    _ = try environment.addBinaryOperator(.equal, b.int_type, b.int_type, b.int_type, host);
    _ = try environment.addBinaryOperator(.less, b.string_type, b.int_type, b.string_type, host);
    _ = try environment.addUnaryOperator(.negate, b.string_type, b.int_type, host);
    var activation = activation_mod.Activation.init(allocator);
    defer activation.deinit();

    for ([_]struct { source: []const u8, expected: i64, result: types.TypeRef }{
        // The built-in rule takes `+` of two ints before a host can.
        .{ .source = "1 + 2", .expected = 3, .result = b.dyn_type },
        .{ .source = "1 == 1", .expected = -1, .result = b.int_type },
        .{ .source = "'a' < 2", .expected = -1, .result = b.string_type },
        .{ .source = "-'a'", .expected = -1, .result = b.int_type },
    }) |case| {
        var program = try compile(allocator, &environment, case.source);
        defer program.deinit();
        try std.testing.expectEqual(case.result, program.result_type);
        var actual = try program.evaluate(allocator, &activation, .{});
        defer actual.deinit(allocator);
        try std.testing.expectEqual(case.expected, actual.int);
    }
}

test "a host && or || is called wherever a program is evaluated" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    _ = try environment.addBinaryOperator(.logical_and, b.int_type, b.int_type, b.int_type, host);
    _ = try environment.addBinaryOperator(.logical_and, b.bool_type, b.int_type, b.bool_type, hostTrue);
    _ = try environment.addBinaryOperator(.logical_or, b.bool_type, b.int_type, b.bool_type, hostTrue);
    try environment.addVarTyped("n", b.int_type);
    try environment.addVarTyped("t", b.bool_type);
    var activation = activation_mod.Activation.init(allocator);
    defer activation.deinit();
    try activation.put("t", .{ .bool = false });
    try activation.addUnknownVariable("n");

    var known = activation_mod.Activation.init(allocator);
    defer known.deinit();
    for ([_]struct { source: []const u8, expected: []const u8 }{
        .{ .source = "1 && 2", .expected = "-1" },
        .{ .source = "false && 2", .expected = "true" },
        .{ .source = "true || 2", .expected = "true" },
    }) |case| {
        for ([_]*const fn (std.mem.Allocator, *env.Env, []const u8) anyerror!Program{ compileAny, cel.compileOptimized, compileUncheckedAny }) |mode| {
            var program = try mode(allocator, &environment, case.source);
            defer program.deinit();
            try expectValue(&environment, &program, &known, case.expected);
        }
    }

    // One operand decides nothing, so the residual keeps the operator.
    for ([_][]const u8{ "false && n", "true || n", "n && 2" }) |source| {
        var program = try cel.compileOptimized(allocator, &environment, source);
        defer program.deinit();
        var partial = try @import("../eval/residual.zig").partialEvaluate(allocator, &program, &activation);
        defer partial.deinit();
        try std.testing.expectEqualStrings(source, partial.residual);
    }
    var program = try cel.compile(allocator, &environment, "t && 2");
    defer program.deinit();
    var partial = try @import("../eval/residual.zig").partialEvaluate(allocator, &program, &activation);
    defer partial.deinit();
    try std.testing.expectEqual(true, partial.value.bool);
}

fn hostTrue(_: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
    return .{ .bool = true };
}

fn compileAny(allocator: std.mem.Allocator, environment: *env.Env, source: []const u8) anyerror!Program {
    return compile_mod.compile(allocator, environment, source);
}

fn compileUncheckedAny(allocator: std.mem.Allocator, environment: *env.Env, source: []const u8) anyerror!Program {
    return compile(allocator, environment, source);
}
