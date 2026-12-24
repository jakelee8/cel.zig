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

test "unchecked compile rejects only what does not parse" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();

    // A literal and an operator that always gives a bool keep a type. No
    // name or operand type is checked.
    for ([_][2][]const u8{
        .{ "1", "int" },
        .{ "1u", "uint" },
        .{ "1.5", "double" },
        .{ "'hello'", "string" },
        .{ "true", "bool" },
        .{ "null", "null_type" },
        .{ "1 < 2", "bool" },
        .{ "1 == 2", "bool" },
        .{ "true && false", "bool" },
        .{ "has(x.y)", "bool" },
        .{ "1 + 2", "dyn" },
        .{ "1 + 'hello'", "dyn" },
        .{ "true + 1", "dyn" },
        .{ "undefined_var", "dyn" },
        .{ "x.field", "dyn" },
        .{ "x[0]", "dyn" },
        .{ "[1, 2, 3]", "list(dyn)" },
        .{ "{'a': 1}", "map(dyn, dyn)" },
    }) |case| {
        errdefer std.debug.print("expression: {s}\n", .{case[0]});
        var program = try compile(allocator, &environment, case[0]);
        defer program.deinit();
        const name = try program.outputType(allocator);
        defer allocator.free(name);
        try std.testing.expectEqualStrings(case[1], name);
    }
    try std.testing.expectError(error.ExpectedExpression, compile(allocator, &environment, "1 +"));
}

const activation_mod = @import("../eval/activation.zig");
const types = @import("../env/types.zig");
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
