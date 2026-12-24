//! What an expression means: which declaration each name stands for, which
//! function a call runs, and when an argument is read.

const std = @import("std");
const cel = @import("cel.zig");

const gpa = std.testing.allocator;

fn boolean(b: bool) cel.Value {
    return .{ .bool = b };
}

fn int(i: i64) cel.Value {
    return .{ .int = i };
}

/// The value of `program`, which must be a bool.
fn holds(program: *const cel.Program, activation: *const cel.Activation) !bool {
    var result = try cel.evaluate(gpa, program, activation, .{});
    defer result.deinit(gpa);
    if (result != .bool) return error.TestUnexpectedResult;
    return result.bool;
}

/// `source` gives `expected` as compiled, and optimized.
fn expectBool(environment: *cel.Env, activation: *const cel.Activation, source: []const u8, expected: bool) !void {
    errdefer std.debug.print("expression: {s}\n", .{source});
    var program = try cel.compile(gpa, environment, source);
    defer program.deinit();
    try std.testing.expectEqual(expected, try holds(&program, activation));
    var optimized = try cel.compileOptimized(gpa, environment, source);
    defer optimized.deinit();
    try std.testing.expectEqual(expected, try holds(&optimized, activation));
}

test "an activation entry that nothing declares changes no checked program" {
    var environment = try cel.Env.init(gpa, &.{
        cel.container("acme"),
        cel.variable("is_admin", cel.BoolType),
        cel.variable("acme.user", cel.StringType),
        cel.variable("user", cel.StringType),
        cel.constant("limit", cel.IntType, .{ .int = 10 }),
        cel.variable("n", cel.IntType),
    });
    defer environment.deinit();
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.put("is_admin", boolean(false));
    try activation.put("n", int(50));
    try activation.putString("user", "root");
    try activation.put("acme.is_admin", boolean(true));
    try activation.put("limit", int(1000));
    try activation.putString("int", "x");

    try expectBool(&environment, &activation, "is_admin", false);
    try expectBool(&environment, &activation, "n <= limit", false);
    try expectBool(&environment, &activation, "type(n) == int", true);
    // `acme.user` is what `user` names here, and it has no value.
    var program = try cel.compile(gpa, &environment, "user == 'root'");
    defer program.deinit();
    try std.testing.expectError(error.UndefinedVariable, cel.evaluate(gpa, &program, &activation, .{}));
}

test "a constant or a message of a near scope wins over a variable of an outer one" {
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.put("k", int(2));
    try activation.putString("Timestamp", "var");
    try activation.put("M", int(2));
    {
        var environment = try cel.Env.init(gpa, &.{
            cel.container("c"),
            cel.constant("c.k", cel.IntType, .{ .int = 1 }),
            cel.variable("k", cel.IntType),
            cel.variable("M", cel.IntType),
        });
        defer environment.deinit();
        _ = try environment.addMessage("c.M");
        try environment.addMessageField("c.M", "f", environment.types.builtins.int_type);
        try expectBool(&environment, &activation, "k == 1", true);
        try expectBool(&environment, &activation, "type(M{f: 1}) == M", true);
    }
    var environment = try cel.Env.init(gpa, &.{
        cel.container("google.protobuf"),
        cel.variable("Timestamp", cel.StringType),
    });
    defer environment.deinit();
    try expectBool(&environment, &activation, "type(timestamp(0)) == Timestamp", true);
}

test "no later declaration changes a program" {
    var parent = try cel.Env.initDefault(gpa);
    defer parent.deinit();
    const b = parent.types.builtins;
    try parent.addVarTyped("x", b.bool_type);
    try parent.addVarTyped("a.x", b.bool_type);
    try parent.addConst("k", b.int_type, int(1));
    var child = try parent.extend(gpa);
    defer child.deinit();
    var checked = try cel.compile(gpa, &child, "x || k != 1");
    defer checked.deinit();
    var unchecked = try cel.compiler.compile.compileUnchecked(gpa, &child, "x || k != 1");
    defer unchecked.deinit();

    try parent.addAbbreviation("a.x");
    try child.setContainer("a");
    try child.addConst("k", b.int_type, int(2));
    try parent.addConst("k", b.int_type, int(3));

    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.put("x", boolean(false));
    try activation.put("a.x", boolean(true));
    try std.testing.expect(!try holds(&checked, &activation));
    try std.testing.expect(!try holds(&unchecked, &activation));
}

test "an unchecked program asks the activation for the names before the declaration" {
    var environment = try cel.Env.init(gpa, &.{
        cel.container("c"),
        cel.variable("k", cel.IntType),
    });
    defer environment.deinit();
    var program = try cel.compiler.compile.compileUnchecked(gpa, &environment, "k == 5 && a.b == 7 && other == 1");
    defer program.deinit();
    // The program has its own copy of the container.
    try environment.setContainer("elsewhere");

    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.put("k", int(2));
    try activation.put("c.k", int(5));
    try activation.put("c.a.b", int(7));
    try activation.put("other", int(1));
    try std.testing.expect(try holds(&program, &activation));
}

test "a struct field goes to each variable that its name can mean" {
    var environment = try cel.Env.init(gpa, &.{
        cel.container("acme.v1"),
        cel.variable("acme.x", cel.UintType),
        cel.variable("x", cel.IntType),
        cel.variable("y", cel.IntType),
    });
    defer environment.deinit();
    var program = try cel.compile(gpa, &environment, "x == 3u && .x == 3 && y == 3");
    defer program.deinit();
    var result = try program.evaluate(gpa, .{ .x = @as(u32, 3), .y = @as(u32, 3) }, .{});
    defer result.deinit(gpa);
    try std.testing.expect(result.bool);
    // A value that only a `uint` variable holds is not refused for the other.
    var large = try cel.compile(gpa, &environment, "acme.x > 0u");
    defer large.deinit();
    var held = try large.evaluate(gpa, .{ .x = @as(u64, 1) << 63 }, .{});
    defer held.deinit(gpa);
    try std.testing.expect(held.bool);
}

test "a pattern that is about no name of an expression changes nothing" {
    var environment = try cel.Env.init(gpa, &.{
        cel.variable("x", cel.MapType(cel.StringType, cel.DynType)),
        cel.variable("other", cel.IntType),
    });
    defer environment.deinit();
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    var empty: cel.Value = .{ .map = .empty };
    defer empty.deinit(gpa);
    try activation.put("x", empty);
    try activation.addUnknownVariable("other");
    try expectBool(&environment, &activation, "has(x.?none[1 / 0])", false);
}

test "a message with an unknown field is unknown before it is built" {
    var environment = try cel.Env.initDefault(gpa);
    defer environment.deinit();
    try environment.addVarTyped("y", environment.types.builtins.bytes_type);
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.addUnknownVariable("y");
    var program = try cel.compile(gpa, &environment, "google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.Struct', value: y} == {}");
    defer program.deinit();
    var result = try cel.evaluate(gpa, &program, &activation, .{});
    defer result.deinit(gpa);
    try std.testing.expect(result == .unknown);
}

test "a declared bool that holds another value is an error, however the program runs" {
    var environment = try cel.Env.init(gpa, &.{
        cel.variable("ok", cel.BoolType),
        cel.variable("role", cel.StringType),
    });
    defer environment.deinit();
    for ([_]cel.Value{ .{ .string = @constCast("no") }, .null }) |held| {
        var activation = cel.Activation.init(gpa);
        defer activation.deinit();
        try activation.put("ok", held);
        for ([_][]const u8{ "true && ok", "ok || false", "(true && ok) == dyn('yes')", "ok" }) |source| {
            var program = try cel.compile(gpa, &environment, source);
            defer program.deinit();
            try std.testing.expectError(error.TypeMismatch, cel.evaluate(gpa, &program, &activation, .{}));
            var optimized = try cel.compileOptimized(gpa, &environment, source);
            defer optimized.deinit();
            try std.testing.expectError(error.TypeMismatch, cel.evaluate(gpa, &optimized, &activation, .{}));
        }
    }
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    var optimized = try cel.compileOptimized(gpa, &environment, "!(role in [])");
    defer optimized.deinit();
    try std.testing.expectError(error.UndefinedVariable, cel.evaluate(gpa, &optimized, &activation, .{}));
}

test "an argument that is not needed is not read" {
    var environment = try cel.Env.initDefault(gpa);
    defer environment.deinit();
    try environment.addVarTyped("u", environment.types.builtins.bool_type);
    try environment.addVarTyped("s", environment.types.builtins.string_type);
    try environment.addVarTyped("m", environment.types.builtins.dyn_type);
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.addUnknownVariable("u");
    try activation.putString("s", "text");
    try activation.put("m", int(1));
    for ([_][]const u8{
        "optional.of(false).orValue(1 / 0 == 1) == false",
        "optional.of(1).or(optional.of(1 / 0)).value() == 1",
        "optional.of(1).orValue(u ? 1 : 2) == 1",
        "optional.none().orValue(2) == 2",
        "cel.bind(x, 1 / 0, true)",
        "cel.bind(x, u, true)",
        "cel.bind(x, 1 / 0, false && x == 1) == false",
        "cel.block([1 / 0, u], true)",
        "cel.block([1 / 0, cel.index(0) + 1], true)",
        "!has(dyn(s).a)",
        "!has(m.a)",
        "!has(dyn([1]).a)",
        "!has(dyn(null).a)",
    }) |source| try expectBool(&environment, &activation, source, true);

    for ([_][]const u8{ "cel.bind(x, 1 / 0, x == 1)", "cel.block([1 / 0], cel.index(0) == 1)", "optional.none().orValue(1 / 0) == 1" }) |source| {
        var program = try cel.compile(gpa, &environment, source);
        defer program.deinit();
        try std.testing.expectError(error.DivisionByZero, cel.evaluate(gpa, &program, &activation, .{}));
    }
    var program = try cel.compile(gpa, &environment, "cel.bind(x, u, x || false)");
    defer program.deinit();
    var result = try cel.evaluate(gpa, &program, &activation, .{});
    defer result.deinit(gpa);
    try std.testing.expect(result == .unknown);
    // A limit is not an error that waits for a reader.
    var limited = try cel.compile(gpa, &environment, "cel.bind(x, [1, 2, 3].map(i, i), true)");
    defer limited.deinit();
    try std.testing.expectError(error.CostBudgetExceeded, cel.evaluate(gpa, &limited, &activation, .{ .budget = 3 }));
}

test "optional.ofNonZeroValue knows the zero values of cel-go" {
    var environment = try cel.Env.initDefault(gpa);
    defer environment.deinit();
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    for ([_][]const u8{
        "optional.ofNonZeroValue(timestamp(0)).hasValue()",
        "optional.ofNonZeroValue(optional.of(false)).hasValue()",
        "optional.ofNonZeroValue(optional.none()).hasValue()",
        "!optional.ofNonZeroValue(timestamp('0001-01-01T00:00:00Z')).hasValue()",
        "!optional.ofNonZeroValue(-0.0).hasValue()",
        "!optional.ofNonZeroValue(duration('0s')).hasValue()",
    }) |source| try expectBool(&environment, &activation, source, true);
}
