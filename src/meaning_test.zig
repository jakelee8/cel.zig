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
    }) |source| try expectEitherWay(&environment, &activation, source, true);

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

test "candidates that disagree give dyn" {
    var environment = try cel.Env.initDefault(gpa);
    defer environment.deinit();
    const b = environment.types.builtins;
    _ = try environment.addFunction("f", false, &.{b.int_type}, b.int_type, says("x"));
    _ = try environment.addFunction("f", false, &.{b.string_type}, b.string_type, says("x"));
    try environment.addVarTyped("d", b.dyn_type);
    for ([_]struct { source: []const u8, result: cel.TypeRef }{
        .{ .source = "f(d)", .result = b.dyn_type },
        // The first overload always fits an int, so it hides the other.
        .{ .source = "f(1)", .result = b.int_type },
    }) |case| {
        var program = try cel.compile(gpa, &environment, case.source);
        defer program.deinit();
        try std.testing.expectEqual(case.result, program.result_type);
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
        "1.5 <= 2u",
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
}

test "a host operator for numbers of different types still runs" {
    var environment = try cel.Env.initDefault(gpa);
    defer environment.deinit();
    const b = environment.types.builtins;
    _ = try environment.addBinaryOperator(.less, b.int_type, b.double_type, b.string_type, says("host"));
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try expectBool(&environment, &activation, "(1 < 1.5) == 'host'", true);
}

/// The CPU time to compile a list of `items` entries `z`, whose type holds one
/// free type in two places at each of `levels` levels of maps.
fn repeatedTypeTime(environment: *cel.Env, comptime levels: usize, items: usize) !u64 {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);
    for (0..levels + 1) |i| try source.print(gpa, "cel.bind(a{d},[],", .{i});
    try source.appendSlice(gpa, "[[");
    for (1..levels + 1) |i| try source.print(gpa, "[a{d}[0],{{a{d}[0]:a{d}[0]}}],", .{ i, i - 1, i - 1 });
    try source.print(gpa, "1].size(),cel.bind(z,a{d}[0],[z", .{levels});
    for (1..items) |_| try source.appendSlice(gpa, ",z");
    try source.appendSlice(gpa, "].size())]");
    try source.appendNTimes(gpa, ')', levels + 1);
    const start = cel.util.cpu_time.threadNanoseconds();
    var program = try cel.compile(gpa, environment, source.items);
    program.deinit();
    return cel.util.cpu_time.threadNanoseconds() - start;
}

test "equal types join without a walk" {
    var environment = try cel.Env.initDefault(gpa);
    defer environment.deinit();
    const once = try repeatedTypeTime(&environment, 9, 1);
    const many = try repeatedTypeTime(&environment, 9, 3000);
    // A walk of the type per item took more than a second in ReleaseFast.
    try std.testing.expect(many < once + 500 * std.time.ns_per_ms);
}

test "a type keeps its place while the provider grows" {
    var provider = try cel.TypeProvider.init(gpa);
    defer provider.deinit();
    var ty = provider.builtins.int_type;
    var made: [2000]cel.TypeRef = undefined;
    for (&made) |*slot| {
        ty = try provider.listOf(ty);
        slot.* = ty;
    }
    var element = provider.builtins.int_type;
    for (made) |slot| {
        try std.testing.expectEqual(element, provider.spec(slot).list);
        element = slot;
    }
}
