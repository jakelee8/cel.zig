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

    // A constant that a full name comes before still asks the activation, so
    // the optimizer evaluates no macro over it.
    try environment.setContainer("c");
    try environment.addConst("limit", environment.types.builtins.int_type, int(10));
    try activation.put("c.limit", int(1000));
    var folded = try cel.compiler.compile.compileUnchecked(gpa, &environment, "[50].all(x, x <= limit)");
    defer folded.deinit();
    try cel.compiler.optimize.optimize(gpa, &folded, &environment, &.{cel.compiler.optimize.constantFolding});
    try std.testing.expect(try holds(&folded, &activation));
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
    // Nor is one that the program does not read.
    var other = try cel.compile(gpa, &environment, "y == 1");
    defer other.deinit();
    var unread = try other.evaluate(gpa, .{ .x = @as(u64, 1) << 63, .y = @as(i64, 1) }, .{});
    defer unread.deinit(gpa);
    try std.testing.expect(unread.bool);
    // The longest name wins, in either order of the fields.
    var full = try cel.compile(gpa, &environment, "acme.x == 1u && .x == 2");
    defer full.deinit();
    for ([_]anyerror!cel.Value{
        full.evaluate(gpa, .{ .@"acme.x" = @as(u32, 1), .x = @as(u32, 2) }, .{}),
        full.evaluate(gpa, .{ .x = @as(u32, 2), .@"acme.x" = @as(u32, 1) }, .{}),
    }) |held_by_order| try std.testing.expect((try held_by_order).bool);
}

test "a struct field reaches a variable through its abbreviation" {
    var environment = try cel.Env.init(gpa, &.{
        cel.abbreviation("a.x"),
        cel.variable("a.x", cel.UintType),
    });
    defer environment.deinit();
    var program = try cel.compile(gpa, &environment, "x == 3u");
    defer program.deinit();
    var result = try program.evaluate(gpa, .{ .x = @as(u32, 3) }, .{});
    defer result.deinit(gpa);
    try std.testing.expect(result.bool);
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
        for ([_][]const u8{ "true && ok", "(true && ok) == dyn('yes')", "ok" }) |source| {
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
        "cel.block([1 / 0, u, cel.index(0) + 1], true)",
    }) |source| try expectBool(&environment, &activation, source, true);

    for ([_][]const u8{ "cel.bind(x, 1 / 0, x == 1)", "cel.block([1 / 0], cel.index(0) == 1)", "optional.none().orValue(1 / 0) == 1" }) |source| {
        var program = try cel.compile(gpa, &environment, source);
        defer program.deinit();
        try std.testing.expectError(error.DivisionByZero, cel.evaluate(gpa, &program, &activation, .{}));
    }
    for ([_][]const u8{ "has(dyn([1]).a)", "has(dyn(s).a)", "has(m.a)", "has(dyn(null).a)" }) |source| {
        var tested = try cel.compile(gpa, &environment, source);
        defer tested.deinit();
        try std.testing.expectError(error.NoSuchField, cel.evaluate(gpa, &tested, &activation, .{}));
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
    _ = try environment.addMessage("M");
    const b = environment.types.builtins;
    // Of the fields only `n` has no presence of its own.
    try environment.addProtobufField("M", "n", 1, b.int_type, .{ .singular = .{ .scalar = .int64 } });
    try environment.addProtobufField("M", "w", 2, b.int_type, .{ .singular = .{ .message = "google.protobuf.Int64Value" } });
    try environment.addProtobufField("M", "v", 3, b.dyn_type, .{ .singular = .{ .message = "google.protobuf.Value" } });
    try environment.addProtobufField("M", "s", 4, try environment.types.mapOf(b.string_type, b.dyn_type), .{ .singular = .{ .message = "google.protobuf.Struct" } });
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    for ([_][]const u8{
        "optional.ofNonZeroValue(timestamp(0)).hasValue()",
        "optional.ofNonZeroValue(optional.of(false)).hasValue()",
        "optional.ofNonZeroValue(optional.none()).hasValue()",
        "!optional.ofNonZeroValue(timestamp('0001-01-01T00:00:00Z')).hasValue()",
        "!optional.ofNonZeroValue(-0.0).hasValue()",
        "!optional.ofNonZeroValue(M{}).hasValue()",
        "!optional.ofNonZeroValue(M{n: 0}).hasValue()",
        "optional.ofNonZeroValue(M{w: 0}).hasValue()",
        "optional.ofNonZeroValue(M{v: null}).hasValue()",
        "optional.ofNonZeroValue(M{s: {}}).hasValue()",
    }) |source| try expectBool(&environment, &activation, source, true);
}

/// A host function that returns `tag`.
fn says(comptime tag: []const u8) cel.env.env.FunctionImpl {
    return struct {
        fn call(allocator: std.mem.Allocator, _: []const cel.Value) cel.env.EvalError!cel.Value {
            return cel.value.string(allocator, tag);
        }
    }.call;
}

fn yes(_: std.mem.Allocator, _: []const cel.Value) cel.env.EvalError!cel.Value {
    return .{ .bool = true };
}

/// `source` gives `expected` as a checked and as an unchecked program.
fn expectEitherWay(environment: *cel.Env, activation: *const cel.Activation, source: []const u8, expected: bool) !void {
    try expectBool(environment, activation, source, expected);
    errdefer std.debug.print("unchecked: {s}\n", .{source});
    var unchecked = try cel.compiler.compile.compileUnchecked(gpa, environment, source);
    defer unchecked.deinit();
    try std.testing.expectEqual(expected, try holds(&unchecked, activation));
}

test "the values of the arguments pick the overload" {
    var environment = try cel.Env.init(gpa, &.{
        cel.withLibrary(cel.strings),
        cel.withLibrary(cel.lists),
        cel.withLibrary(cel.network),
        cel.variable("data", cel.MapType(cel.StringType, cel.DynType)),
        cel.variable("t", cel.TimestampType),
        cel.variable("o", cel.OptionalType(cel.IntType)),
        cel.variable("d", cel.DoubleType),
    });
    defer environment.deinit();
    const b = environment.types.builtins;
    const list_int = try environment.types.listOf(b.int_type);
    const optional_int = try environment.types.optionalOf(b.int_type);
    _ = try environment.addFunction("ov", false, &.{b.null_type}, b.string_type, says("null"));
    _ = try environment.addFunction("ov", false, &.{b.int_type}, b.string_type, says("int"));
    _ = try environment.addFunction("ov", false, &.{b.string_type}, b.string_type, says("string"));
    _ = try environment.addFunction("ov", false, &.{b.timestamp_type}, b.string_type, says("timestamp"));
    _ = try environment.addFunction("ov", false, &.{list_int}, b.string_type, says("li"));
    _ = try environment.addFunction("ov", false, &.{optional_int}, b.string_type, says("oi"));
    _ = try environment.addFunction("k", false, &.{b.double_type}, b.bool_type, yes);

    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    var data: cel.Value = .{ .map = .empty };
    defer data.deinit(gpa);
    try data.map.append(gpa, .{ .key = try cel.value.string(gpa, "name"), .value = try cel.value.string(gpa, "eve") });
    var tags: cel.Value = .{ .list = .empty };
    try tags.list.append(gpa, int(1));
    try data.map.append(gpa, .{ .key = try cel.value.string(gpa, "tags"), .value = tags });
    try activation.put("data", data);
    try activation.put("t", .{ .timestamp = .{ .seconds = 0, .nanos = 0 } });
    var none = try cel.value.optionalSomeOwned(gpa, int(1));
    defer none.deinit(gpa);
    try activation.put("o", none);
    try activation.put("d", int(1));

    for ([_][]const u8{
        "ov('eve') == 'string'",
        "ov(data.name) == 'string'",
        "ov(data.tags) == 'li'",
        "ov(t) == 'timestamp'",
        "ov(o) == 'oi'",
        "ov(dyn(null)) == 'null'",
        "data.tags.reverse() == [1]",
        "dyn([1]).reverse() == [1]",
        "string(data.name) == 'eve'",
        "string(dyn(1)) == '1'",
        "string(dyn(timestamp(0))) == '1970-01-01T00:00:00Z'",
        "string(dyn(ip('1.2.3.4'))) == '1.2.3.4'",
        "optional.of(1).value() == 1",
        // The type of this argument is still free when the overloads are matched.
        "string(dyn(optional.of('abc')).value()) == 'abc'",
    }) |source| try expectEitherWay(&environment, &activation, source, true);

    // Candidates that disagree give `dyn`; an overload that always fits hides
    // the later ones.
    _ = try environment.addFunction("f", false, &.{b.int_type}, b.int_type, says("x"));
    _ = try environment.addFunction("f", false, &.{b.string_type}, b.string_type, says("x"));
    for ([_]struct { source: []const u8, result: cel.TypeRef }{
        .{ .source = "f(dyn(1))", .result = b.dyn_type },
        .{ .source = "f(1)", .result = b.int_type },
    }) |case| {
        var program = try cel.compile(gpa, &environment, case.source);
        defer program.deinit();
        try std.testing.expectEqual(case.result, program.result_type);
    }

    // A function never gets a value that it does not declare.
    for ([_][]const u8{ "k(dyn(1))", "k(d)", "ov(dyn(1u))", "ov(dyn(['a']))" }) |source| {
        var program = try cel.compile(gpa, &environment, source);
        defer program.deinit();
        try std.testing.expectError(error.NoMatchingOverload, cel.evaluate(gpa, &program, &activation, .{}));
    }
}

test "a parameter of each well-known type accepts its values at run time" {
    var environment = try cel.Env.initDefault(gpa);
    defer environment.deinit();
    const t = &environment.types.builtins;
    _ = try environment.addEnum("acme.Color");
    try environment.addEnumValue("acme.Color", "RED", 1);
    _ = try environment.addMessage("acme.M");
    const cases = [_]struct { name: []const u8, param: []const u8, fits: []const u8, refused: ?[]const u8 }{
        .{ .name = "st", .param = "google.protobuf.Struct", .fits = "{'a': 1}", .refused = "[1]" },
        .{ .name = "lv", .param = "google.protobuf.ListValue", .fits = "[1]", .refused = "1" },
        .{ .name = "va", .param = "google.protobuf.Value", .fits = "1", .refused = null },
        .{ .name = "an", .param = "google.protobuf.Any", .fits = "'a'", .refused = null },
        .{ .name = "bw", .param = "google.protobuf.BoolValue", .fits = "null", .refused = "1" },
        .{ .name = "iw", .param = "google.protobuf.Int64Value", .fits = "1", .refused = "1u" },
        .{ .name = "uw", .param = "google.protobuf.UInt32Value", .fits = "1u", .refused = "1" },
        .{ .name = "dw", .param = "google.protobuf.FloatValue", .fits = "1.5", .refused = "1" },
        .{ .name = "sw", .param = "google.protobuf.StringValue", .fits = "'a'", .refused = "b'a'" },
        .{ .name = "yw", .param = "google.protobuf.BytesValue", .fits = "b'a'", .refused = "'a'" },
        .{ .name = "nv", .param = "google.protobuf.NullValue", .fits = "null", .refused = "0" },
        .{ .name = "ts", .param = "google.protobuf.Timestamp", .fits = "timestamp(0)", .refused = "0" },
        .{ .name = "du", .param = "google.protobuf.Duration", .fits = "duration('1s')", .refused = "1" },
        .{ .name = "me", .param = "acme.M", .fits = "acme.M{}", .refused = "{}" },
    };
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    for (cases) |case| {
        const param = try environment.types.messageOf(case.param);
        _ = try environment.addFunction(case.name, false, &.{param}, t.bool_type, yes);
        try expectFit(&environment, &activation, case.name, case.fits, case.refused);
    }
    const others = [_]struct { name: []const u8, param: cel.TypeRef, fits: []const u8, refused: []const u8 }{
        .{ .name = "ty", .param = t.type_type, .fits = "int", .refused = "1" },
        .{ .name = "nu", .param = t.null_type, .fits = "null", .refused = "0" },
        .{ .name = "en", .param = try environment.types.enumOf("acme.Color"), .fits = "acme.Color.RED", .refused = "'RED'" },
        .{ .name = "op", .param = try environment.types.optionalOf(t.dyn_type), .fits = "optional.none()", .refused = "1" },
        .{ .name = "li", .param = try environment.types.listOf(t.int_type), .fits = "[]", .refused = "['a']" },
        .{ .name = "mp", .param = try environment.types.mapOf(t.string_type, t.int_type), .fits = "{}", .refused = "{'a': 'b'}" },
        .{ .name = "wr", .param = try environment.types.wrapperOf(t.int_type), .fits = "null", .refused = "'a'" },
        .{ .name = "ho", .param = try environment.types.hostScalarOf("acme.M"), .fits = "acme.M{}", .refused = "1" },
    };
    for (others) |case| {
        _ = try environment.addFunction(case.name, false, &.{case.param}, t.bool_type, yes);
        try expectFit(&environment, &activation, case.name, case.fits, case.refused);
    }
}

/// `name(dyn(fits))` runs, and `name(dyn(refused))` finds no overload.
fn expectFit(environment: *cel.Env, activation: *const cel.Activation, name: []const u8, fits: []const u8, refused: ?[]const u8) !void {
    errdefer std.debug.print("function: {s}\n", .{name});
    var buffer: [128]u8 = undefined;
    try expectBool(environment, activation, try std.fmt.bufPrint(&buffer, "{s}(dyn({s}))", .{ name, fits }), true);
    const source = try std.fmt.bufPrint(&buffer, "{s}(dyn({s}))", .{ name, refused orelse return });
    var program = try cel.compile(gpa, environment, source);
    defer program.deinit();
    try std.testing.expectError(error.NoMatchingOverload, cel.evaluate(gpa, &program, activation, .{}));
}

/// The well-known messages that a field can have, each with a literal.
const well_known_messages = [_][2][]const u8{
    .{ "Any", "google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.Int64Value', value: b'\\x08\\x01'}" },
    .{ "Value", "google.protobuf.Value{number_value: 1.0}" },
    .{ "Struct", "google.protobuf.Struct{fields: {'a': true}}" },
    .{ "ListValue", "google.protobuf.ListValue{values: [true]}" },
    .{ "BoolValue", "google.protobuf.BoolValue{value: true}" },
    .{ "BytesValue", "google.protobuf.BytesValue{value: b'a'}" },
    .{ "DoubleValue", "google.protobuf.DoubleValue{value: 1.5}" },
    .{ "FloatValue", "google.protobuf.FloatValue{value: 1.5}" },
    .{ "Int32Value", "google.protobuf.Int32Value{value: 1}" },
    .{ "Int64Value", "google.protobuf.Int64Value{value: 1}" },
    .{ "UInt32Value", "google.protobuf.UInt32Value{value: 1u}" },
    .{ "UInt64Value", "google.protobuf.UInt64Value{value: 1u}" },
    .{ "StringValue", "google.protobuf.StringValue{value: 'a'}" },
    .{ "Timestamp", "google.protobuf.Timestamp{seconds: 1}" },
    .{ "Duration", "google.protobuf.Duration{seconds: 1}" },
};

/// Declares for each well-known message `X` of `well_known_messages` the
/// variable `vX`, the function `pX(X)`, and in the message `M` the fields `fX`
/// and `lX`, a list, as `cel.message` does, and `gX` as `addProtobufField`
/// does.
fn declareWellKnown(environment: *cel.Env) !void {
    var buffer: [128]u8 = undefined;
    _ = try environment.addMessage("M");
    for (well_known_messages, 0..) |known, i| {
        const full = try std.fmt.allocPrint(gpa, "google.protobuf.{s}", .{known[0]});
        defer gpa.free(full);
        const ty = try environment.types.messageOf(full);
        try environment.addVarTyped(try std.fmt.bufPrint(&buffer, "v{s}", .{known[0]}), ty);
        _ = try environment.addFunction(try std.fmt.bufPrint(&buffer, "p{s}", .{known[0]}), false, &.{ty}, environment.types.builtins.bool_type, yes);
        try environment.addMessageField("M", try std.fmt.bufPrint(&buffer, "f{s}", .{known[0]}), ty);
        try environment.addMessageField("M", try std.fmt.bufPrint(&buffer, "l{s}", .{known[0]}), try environment.types.listOf(ty));
        try environment.addProtobufField("M", try std.fmt.bufPrint(&buffer, "g{s}", .{known[0]}), @intCast(i + 1), ty, .{ .singular = .{ .message = full } });
    }
}

test "a well-known message is the type of its values wherever it is declared" {
    var environment = try cel.Env.initDefault(gpa);
    defer environment.deinit();
    try declareWellKnown(&environment);
    const b = environment.types.builtins;
    const null_value = try environment.types.messageOf("google.protobuf.NullValue");
    try environment.addVarTyped("vNull", null_value);
    _ = try environment.addFunction("pNull", false, &.{null_value}, b.bool_type, yes);

    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.put("vNull", .null);
    // An `Any` and a `Value` can be used as whatever they hold.
    try environment.addVarTyped("x", try environment.types.messageOf("google.protobuf.Any"));
    var key = "n".*;
    var entries: [1]cel.value.MapEntry = .{.{ .key = .{ .string = &key }, .value = int(1) }};
    try activation.put("x", .{ .map = .fromOwnedSlice(&entries) });
    var buffer: [1024]u8 = undefined;
    for (well_known_messages) |known| {
        const name, const literal = known;
        var made = try cel.compile(gpa, &environment, literal);
        defer made.deinit();
        var held = try cel.evaluate(gpa, &made, &activation, .{});
        defer held.deinit(gpa);
        try activation.put(try std.fmt.bufPrint(&buffer, "v{s}", .{name}), held);

        var sources: [4][]const u8 = undefined;
        sources[0] = literal;
        sources[1] = try std.fmt.allocPrint(gpa, "v{s}", .{name});
        sources[2] = try std.fmt.allocPrint(gpa, "M{{f{s}: v{s}}}.f{s}", .{ name, name, name });
        sources[3] = try std.fmt.allocPrint(gpa, "M{{l{s}: [v{s}]}}.l{s}[0]", .{ name, name, name });
        defer for (sources[1..]) |source| gpa.free(source);
        for (sources) |source| {
            const expression = try std.fmt.bufPrint(&buffer, "p{0s}({1s}) && M{{f{0s}: {1s}}}.f{0s} == v{0s} && M{{g{0s}: {1s}}}.g{0s} == v{0s} && M{{l{0s}: [{1s}]}}.l{0s}[0] == v{0s} && {1s} == v{0s}", .{ name, source });
            try expectBool(&environment, &activation, expression, true);
        }
    }
    for ([_][]const u8{
        "pNull(vNull) && pNull(null) && pNull([vNull][0]) && vNull == null && [vNull, null][0] == null",
        "x.n == 1 && x.n + 1 == 2 && vAny + 1 == 2 && vValue + 1.0 == 2.0",
        // The declaration keeps the message, whose name says how a field is
        // encoded.
        "type(M{fValue: 1}.fValue) == double",
        "M{}.fInt64Value == null && M{}.gUInt64Value == null",
    }) |source| try expectBool(&environment, &activation, source, true);

    var narrow = try cel.compile(gpa, &environment, "M{fInt32Value: 3000000000}");
    defer narrow.deinit();
    try std.testing.expectError(error.Overflow, cel.evaluate(gpa, &narrow, &activation, .{}));

    for ([_]struct { anyerror, []const u8 }{
        .{ error.InvalidMessageField, "M{fStruct: null}" },
        .{ error.InvalidMessageField, "M{fListValue: null}" },
        .{ error.InvalidCall, "pStruct(null)" },
        .{ error.InvalidSelectOperand, "google.protobuf.Int64Value{value: 1}.value" },
    }) |case| {
        errdefer std.debug.print("expression: {s}\n", .{case[1]});
        try std.testing.expectError(case[0], cel.compile(gpa, &environment, case[1]));
    }

    var from_struct = try cel.compile(gpa, &environment, "vUInt64Value == 5u");
    defer from_struct.deinit();
    var result = try from_struct.evaluate(gpa, .{ .vUInt64Value = @as(i64, 5) }, .{});
    defer result.deinit(gpa);
    try std.testing.expect(result.bool);
}

test "an operator of a host takes the type of the values, not a well-known message" {
    var environment = try cel.Env.initDefault(gpa);
    defer environment.deinit();
    const b = environment.types.builtins;
    for ([_][]const u8{ "Any", "Value", "Struct", "ListValue", "NullValue", "Int64Value" }) |name| {
        errdefer std.debug.print("type: {s}\n", .{name});
        const full = try std.fmt.allocPrint(gpa, "google.protobuf.{s}", .{name});
        defer gpa.free(full);
        const ty = try environment.types.messageOf(full);
        try std.testing.expectError(error.InvalidOperator, environment.addUnaryOperator(.negate, ty, b.string_type, says("host")));
        try std.testing.expectError(error.InvalidOperator, environment.addBinaryOperator(.add, b.int_type, try environment.types.listOf(ty), b.string_type, says("host")));
    }
    _ = try environment.addUnaryOperator(.negate, b.timestamp_type, b.string_type, says("host"));
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try expectBool(&environment, &activation, "-timestamp(0) == 'host'", true);
}

test "the first of two overloads that a value fits runs" {
    var environment = try cel.Env.initDefault(gpa);
    defer environment.deinit();
    const t = environment.types;
    const b = t.builtins;
    const m = try environment.addMessage("t.M");
    const any = try t.messageOf("google.protobuf.Any");
    const map = try t.mapOf(b.string_type, b.dyn_type);
    const structure = try t.messageOf("google.protobuf.Struct");
    const int32 = try t.messageOf("google.protobuf.Int32Value");
    const int64 = try t.messageOf("google.protobuf.Int64Value");
    try environment.addVarTyped("i", int64);
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.put("i", int(1));
    const cases = [_]struct { name: []const u8, first: cel.TypeRef, second: cel.TypeRef, argument: []const u8, result: cel.TypeRef }{
        .{ .name = "a", .first = any, .second = b.int_type, .argument = "1", .result = b.string_type },
        .{ .name = "v", .first = try t.messageOf("google.protobuf.Value"), .second = b.int_type, .argument = "1", .result = b.string_type },
        .{ .name = "b", .first = b.int_type, .second = any, .argument = "1", .result = b.string_type },
        .{ .name = "c", .first = any, .second = m, .argument = "t.M{}", .result = b.string_type },
        .{ .name = "d", .first = int32, .second = int64, .argument = "i", .result = b.string_type },
        .{ .name = "e", .first = int64, .second = int32, .argument = "1", .result = b.dyn_type },
        .{ .name = "g", .first = structure, .second = map, .argument = "{'a': 1}", .result = b.dyn_type },
        .{ .name = "h", .first = map, .second = structure, .argument = "{'a': dyn(1)}", .result = b.dyn_type },
    };
    var buffer: [64]u8 = undefined;
    for (cases) |case| {
        errdefer std.debug.print("function: {s}\n", .{case.name});
        _ = try environment.addFunction(case.name, false, &.{case.first}, b.string_type, says("first"));
        _ = try environment.addFunction(case.name, false, &.{case.second}, b.bool_type, says("second"));
        const source = try std.fmt.bufPrint(&buffer, "{s}({s}) == 'first'", .{ case.name, case.argument });
        try expectBool(&environment, &activation, source, true);
        var program = try cel.compile(gpa, &environment, source[0 .. source.len - " == 'first'".len]);
        defer program.deinit();
        try std.testing.expectEqual(case.result, program.result_type);
    }

    // A wrapper argument fits its scalar too: its value and its null run
    // different functions.
    _ = try environment.addFunction("w", false, &.{b.int_type}, b.string_type, says("int"));
    _ = try environment.addFunction("w", false, &.{try t.wrapperOf(b.int_type)}, b.string_type, says("null"));
    try environment.addVarTyped("none", int64);
    try activation.put("none", .null);
    try expectBool(&environment, &activation, "w(i) == 'int' && w(none) == 'null'", true);
}

test "a wrapper is read as its scalar wherever one is wanted" {
    var environment = try cel.Env.init(gpa, &.{
        cel.withLibrary(cel.strings),
        cel.withLibrary(cel.lists),
        cel.withLibrary(cel.math),
        cel.withLibrary(cel.sets),
        cel.withLibrary(cel.maps),
    });
    defer environment.deinit();
    const b = environment.types.builtins;
    environment.setEnumMode(.strong);
    _ = try environment.addEnum("acme.E");
    try environment.addEnumValue("acme.E", "ONE", 1);

    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    var one: [1]cel.Value = .{int(1)};
    var two: [2]cel.Value = .{ int(0), int(5) };
    var text = "1".*;
    var long = "1970-01-01T00:00:00Z".*;
    var second = "1s".*;
    var zone = "UTC".*;
    var letter = "a".*;
    var keys: [2]cel.value.MapEntry = .{ .{ .key = .{ .string = &text }, .value = int(1) }, .{ .key = .{ .string = &letter }, .value = int(1) } };
    for ([_]struct { []const u8, []const u8, cel.Value }{
        .{ "sv", "StringValue", .{ .string = &text } },
        .{ "tv", "StringValue", .{ .string = &long } },
        .{ "du", "StringValue", .{ .string = &second } },
        .{ "zv", "StringValue", .{ .string = &zone } },
        .{ "yv", "BytesValue", .{ .bytes = &letter } },
        .{ "iv", "Int64Value", int(1) },
        .{ "bv", "BoolValue", boolean(true) },
        .{ "dv", "DoubleValue", .{ .double = 1.5 } },
        .{ "uv", "UInt64Value", .{ .uint = 1 } },
        .{ "nv", "Int64Value", .null },
        .{ "lv", "ListValue", .{ .list = .fromOwnedSlice(&two) } },
        .{ "st", "Struct", .{ .map = .fromOwnedSlice(keys[1..]) } },
    }) |variable| {
        const full = try std.fmt.allocPrint(gpa, "google.protobuf.{s}", .{variable[1]});
        defer gpa.free(full);
        try environment.addVarTyped(variable[0], try environment.types.messageOf(full));
        try activation.put(variable[0], variable[2]);
    }
    const wrapped_int = try environment.types.messageOf("google.protobuf.Int64Value");
    try environment.addVarTyped("ms", try environment.types.mapOf(b.string_type, wrapped_int));
    try activation.put("ms", .{ .map = .fromOwnedSlice(&keys) });
    try environment.addVarTyped("wk", try environment.types.mapOf(try environment.types.messageOf("google.protobuf.StringValue"), b.int_type));
    try activation.put("wk", .{ .map = .fromOwnedSlice(&keys) });
    try environment.addVarTyped("ws", try environment.types.listOf(wrapped_int));
    try activation.put("ws", .{ .list = .fromOwnedSlice(&one) });

    for ([_][]const u8{
        "sv + 'a' == '1a'",
        "sv + sv == '11'",
        "yv + b'a' == b'aa'",
        "yv + yv == b'aa'",
        "iv + 1 == 2",
        "-iv == -1",
        "-dv == -1.5",
        "iv < 2",
        "sv < '2'",
        "bv && true",
        "!bv == false",
        "(bv ? 1 : 2) == 1",
        "[1, 2][iv] == 2",
        "lv[iv] == 5",
        "{'1': 1}[sv] == 1",
        "{1: 1}[iv] == 1",
        "st[zv == '' ? sv : 'a'] == 1",
        "sv in ['1']",
        "iv in [1]",
        "'1' in [sv]",
        "sv in {'1': 1}",
        "size(sv) == 1",
        "sv.size() == 1",
        "sv.startsWith('1')",
        "sv.matches('1')",
        "size(yv) == 1",
        "string(iv) == '1'",
        "int(sv) == 1",
        "double(iv) == 1.0",
        "uint(iv) == 1u",
        "bytes(sv) == b'1'",
        "bool(sv)",
        "timestamp(tv) == timestamp(0)",
        "duration(du) == duration('1s')",
        "timestamp(iv) == timestamp(1)",
        "int(uv) == 1",
        "string(yv) == 'a'",
        "{sv: 1}['1'] == 1",
        "{iv: 1}[1] == 1",
        "timestamp(0).getHours(zv) == 0",
        "dyn(iv) == 1",
        "type(iv) == int",
        "lv + [1] == [0, 5, 1]",
        "lv + lv == [0, 5, 0, 5]",
        "iv != null",
        "[sv, 'a'][0] == '1'",
        "[iv, 1].sort() == [1, 1]",
        "[iv].sort() == [1]",
        "[1, iv].sort() == [1, 1]",
        "[sv, 'a'].sort() == ['1', 'a']",
        "math.greatest([iv, 1]) == 1",
        "math.greatest(iv, 1) == 1",
        "math.least([dv, 1.0]) == 1.0",
        "math.least(ws) == 1 && math.greatest(ws) + 1 == 2",
        "ws.sum() + 1 == 2 && ws.min() + 1 == 2 && ws.isSorted()",
        "ws.indexOf(1) == 0 && ws.lastIndexOf(iv) == 0 && [1].indexOf(iv) == 0",
        // A `dyn` and a wrapper fit at each depth.
        "[[iv]].indexOf([1]) == 0 && [[1]].lastIndexOf([iv]) == 0",
        "[st].indexOf({'a': 1}) == 0 && [{'a': 1}].indexOf(st) == 0 && [[1]].indexOf([dyn(1)]) == 0",
        "[iv, 2].sortBy(x, x) == [1, 2]",
        "[1, 2].sortBy(x, iv) == [1, 2]",
        "[1, 2].sortBy(x, x + iv) == [1, 2]",
        "[iv, 1].distinct() == [1]",
        "[sv, 'a'].join(',') == '1,a'",
        "['a', 'b'].join(sv) == 'a1b'",
        "'a%s'.format([sv]) == 'a1'",
        "sv.format(['a']) == '1'",
        "[iv, 1].slice(iv, iv) == []",
        "sets.contains([iv], [1])",
        "[iv, 1].map(x, x + 1) == [2, 2]",
        "[sv].map(x, {x: 1}) == [{'1': 1}]",
        "[bv].all(x, x)",
        "[bv].filter(x, x) == [true]",
        "[1].map(x, bv, x) == [1]",
        "ms[sv] == 1",
        "ms.a == 1",
        "sv in ms",
        "wk[sv] == 1",
        "wk.a == 1",
        "wk['a'] == 1",
        "{'a': iv}['a'] + 1 == 2",
        "{'a': iv}.a + 1 == 2",
        "{'a': 1}.merge({'a': iv}).a + 1 == 2",
        "{'a': iv}.merge({'a': 1}).a + 1 == 2",
        "(bv ? iv : 1) + 1 == 2",
        "(bv ? sv : 'a') + 'b' == '1b'",
        "optional.of(iv).orValue(1) + 1 == 2",
        "optional.of(1).orValue(iv) + 1 == 2",
        "[1, 2][?iv] == optional.of(2)",
        "!{'a': 1}[?sv].hasValue()",
        "has({'a': 1}.a)",
        "timestamp(0) + duration(du) == timestamp(1)",
        "[iv] + [1] == [1, 1]",
        "[[iv], [1]] == [[1], [1]]",
        "[iv] == [1]",
        "[iv] in [[1]]",
        "uv + 1u == 2u",
        "iv == 1.0",
        "iv < 1.5",
        "lists.range(iv) == [0]",
        "sv.charAt(iv) == ''",
        "sv.substring(iv, iv) == ''",
        "sv.replace(sv, sv, iv) == '1'",
        "sv.split(sv) == ['', '']",
        "math.abs(iv) == 1",
        "math.bitAnd(iv, 1) == 1",
        "!math.isNaN(dv)",
        "[iv, 1].flatten() == [1, 1]",
        "ws.first() == optional.of(1)",
        "lv.sort() == [0, 5]",
        "base64.encode(yv) == 'YQ=='",
        "optional.ofNonZeroValue(iv).hasValue()",
        "optional.of(iv).optMap(x, x + 1) == optional.of(2)",
        "[iv, 1][0] + 1 == 2",
        "acme.E(iv) == acme.E.ONE",
        // A wrapper holds null too.
        "nv == null && [nv, 1][0] == null && {'a': nv}.a == null",
    }) |source| try expectEitherWay(&environment, &activation, source, true);

    // Null is refused at run time, where the scalar is wanted.
    for ([_]struct { anyerror, []const u8 }{
        .{ error.TypeMismatch, "nv + 1 == 2" },
        .{ error.InvalidIndex, "[1, 2][nv] == 1" },
    }) |case| {
        errdefer std.debug.print("expression: {s}\n", .{case[1]});
        var program = try cel.compile(gpa, &environment, case[1]);
        defer program.deinit();
        try std.testing.expectError(case[0], cel.evaluate(gpa, &program, &activation, .{}));
    }
    for ([_]struct { anyerror, []const u8 }{
        .{ error.InvalidBinaryOperand, "iv in [1.0]" },
        .{ error.InvalidBinaryOperand, "iv + dv" },
        .{ error.InvalidCall, "[iv].contains(1)" },
        .{ error.InvalidCall, "[[iv]].indexOf(['a'])" },
    }) |case| {
        errdefer std.debug.print("expression: {s}\n", .{case[1]});
        try std.testing.expectError(case[0], cel.compile(gpa, &environment, case[1]));
    }

    // A value is passed on with its type, and the wrapper is the common type
    // of the two.
    for ([_][2][]const u8{
        .{ "[1, iv]", "list(wrapper(int))" },
        .{ "true ? 1 : iv", "wrapper(int)" },
        .{ "ws.first()", "optional_type" },
        .{ "{sv: 1}", "map(string, int)" },
    }) |case| {
        var program = try cel.compile(gpa, &environment, case[0]);
        defer program.deinit();
        const output = try program.outputType(gpa);
        defer gpa.free(output);
        try std.testing.expectEqualStrings(case[1], output);
    }
}

test "an operator of a host for wrappers of text comes before the built-in one" {
    var environment = try cel.Env.initDefault(gpa);
    defer environment.deinit();
    const b = environment.types.builtins;
    const wrapped = try environment.types.wrapperOf(b.string_type);
    try environment.addVarTyped("sv", wrapped);
    _ = try environment.addBinaryOperator(.add, wrapped, wrapped, b.string_type, says("host"));
    _ = try environment.addBinaryOperator(.add, wrapped, b.string_type, b.string_type, says("host"));
    _ = try environment.addBinaryOperator(.add, b.string_type, b.string_type, b.string_type, says("host"));
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.putString("sv", "a");
    for ([_][]const u8{ "sv + sv == 'host'", "sv + 'a' == 'host'", "'a' + 'a' == 'aa'" }) |source| {
        try expectBool(&environment, &activation, source, true);
    }
}

test "the types that the static rules of cel-go accept compile" {
    var environment = try cel.Env.init(gpa, &.{cel.withLibrary(cel.lists)});
    defer environment.deinit();
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    for ([_][]const u8{
        "1 < 1.5",
        "2u >= 1",
        "[] in [[1]] == false",
        "{} in [{}]",
        "[true].slice(0, 1)[0]",
        "[].slice(0, 0).all(i, [true][i])",
        "[].all(i, {1: true}[i])",
    }) |source| try expectBool(&environment, &activation, source, true);
    var program = try cel.compile(gpa, &environment, "[true].slice(0, 1)");
    defer program.deinit();
    const output = try program.outputType(gpa);
    defer gpa.free(output);
    try std.testing.expectEqualStrings("list(bool)", output);
    try std.testing.expectError(error.InvalidBinaryOperand, cel.compile(gpa, &environment, "'a' in [1]"));

    // A host operator for numbers of different types still runs.
    const b = environment.types.builtins;
    _ = try environment.addBinaryOperator(.less, b.int_type, b.double_type, b.string_type, says("host"));
    try expectBool(&environment, &activation, "(1 < 1.5) == 'host'", true);
}

/// The allocations of a compile of the list `entries`, where the type of `z`
/// holds one free type 32 times in five levels of pairs.
fn allocationsOfRepeatedType(environment: *cel.Env, comptime entries: []const u8) !usize {
    var counted = std.testing.FailingAllocator.init(gpa, .{});
    var program = try cel.compile(counted.allocator(), environment, "cel.bind(z, pair(pair(pair(pair(pair([]))))), " ++ entries ++ ")");
    program.deinit();
    return counted.allocations;
}

test "equal types join without a walk" {
    var environment = try cel.Env.initDefault(gpa);
    defer environment.deinit();
    const param = try environment.types.typeParamOf("A");
    const pair = try environment.types.abstractOfParams("pair", &.{ param, param });
    _ = try environment.addFunction("pair", false, &.{param}, pair, yes);
    const once = try allocationsOfRepeatedType(&environment, "[z]");
    const many = try allocationsOfRepeatedType(&environment, "[z,z,z,z,z,z,z,z,z]");
    // A walk of a pair allocates its parameters: 31 of them for each entry.
    try std.testing.expect(many < once + 8 * 8);

    // A generic call binds a new parameter, so the next walk is made again. It
    // enters each of the five levels once.
    _ = try environment.addFunction("id", false, &.{param}, param, yes);
    const one_call = try allocationsOfRepeatedType(&environment, "[id(z)]");
    const many_calls = try allocationsOfRepeatedType(&environment, "[id(z),id(z),id(z),id(z),id(z),id(z),id(z),id(z),id(z)]");
    // Less than one walk of the tree for each further call.
    try std.testing.expect(many_calls < one_call + 8 * 31);
}

test "a tracked evaluation reports its cost also when its first allocation fails" {
    var environment = try cel.Env.initDefault(gpa);
    defer environment.deinit();
    var program = try cel.compile(gpa, &environment, "1 + 1");
    defer program.deinit();
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var cost: u64 = 99;
    try std.testing.expectError(error.OutOfMemory, cel.eval.eval.evalTrackedWithOptions(failing.allocator(), &program, &activation, .{ .cost = &cost }));
    try std.testing.expectEqual(0, cost);
    var scratch = cel.EvalScratch.init(failing.allocator());
    defer scratch.deinit();
    cost = 99;
    try std.testing.expectError(error.OutOfMemory, cel.eval.eval.evalTrackedWithScratchOptions(&scratch, &program, &activation, .{ .cost = &cost }));
    try std.testing.expectEqual(0, cost);
}

/// Compiles a list or map literal nested seven deep for each of `rounds`
/// numbers, whose bits choose the levels, so that each compile adds types to
/// the table of `environment`. Then it reads its result type there.
fn compileNested(environment: *cel.Env, rounds: u32, failed: *std.atomic.Value(bool)) void {
    var source: [64]u8 = undefined;
    for (0..rounds) |n| {
        var len: usize = 0;
        for (0..7) |level| {
            const open: []const u8 = if (n >> @intCast(level) & 1 == 0) "[" else "{1:";
            @memcpy(source[len..][0..open.len], open);
            len += open.len;
        }
        source[len] = '1';
        len += 1;
        for (0..7) |level| {
            source[len] = if (n >> @intCast(6 - level) & 1 == 0) ']' else '}';
            len += 1;
        }
        var program = cel.compile(gpa, environment, source[0..len]) catch return failed.store(true, .monotonic);
        defer program.deinit();
        const found = std.meta.activeTag(environment.types.spec(program.result_type));
        if (found != @as(@TypeOf(found), if (n & 1 == 0) .list else .map)) failed.store(true, .monotonic);
        var child = environment.extend(gpa) catch return failed.store(true, .monotonic);
        child.deinit();
    }
}

test "threads compile in an environment, its parent and its child at once" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var parent = try cel.Env.init(gpa, &.{});
    defer parent.deinit();
    try cel.prepareEnvironment(&parent);
    var child = try parent.extend(gpa);
    defer child.deinit();
    var failed: std.atomic.Value(bool) = .init(false);
    var threads: [4]std.Thread = undefined;
    for (&threads, [_]*cel.Env{ &parent, &parent, &child, &child }) |*thread, environment| {
        thread.* = try std.Thread.spawn(.{}, compileNested, .{ environment, 128, &failed });
    }
    for (threads) |thread| thread.join();
    try std.testing.expect(!failed.load(.monotonic));
}
