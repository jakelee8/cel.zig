//! The environment options: abbreviations and validators.

const std = @import("std");
const cel = @import("cel.zig");

const gpa = std.testing.allocator;
const validate = cel.checker.validate;

fn expectInt(expected: i64, environment: *cel.Env, source: []const u8, activation: *const cel.Activation) !void {
    var program = try cel.compile(gpa, environment, source);
    defer program.deinit();
    var result = try cel.evaluate(gpa, &program, activation, .{});
    defer result.deinit(gpa);
    try std.testing.expectEqual(expected, result.int);
}

fn expectCompileError(expected: anyerror, environment: *cel.Env, source: []const u8) !void {
    if (cel.compile(gpa, environment, source)) |compiled| {
        var program = compiled;
        program.deinit();
        std.debug.print("compiled: {s}\n", .{source});
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(expected, err);
}

// ---------------------------------------------------------------------------
// Abbreviations
// ---------------------------------------------------------------------------

test "an abbreviated name is found under its qualifier only" {
    var environment = try cel.Env.init(gpa, &.{
        cel.container("ns"),
        cel.abbreviation("acme.v1.user"),
        cel.abbreviation("acme.v1.point"),
        cel.variable("acme.v1.user", cel.IntType),
        cel.variable("acme.v1.user.age", cel.IntType),
        cel.variable("ns.user", cel.IntType),
        cel.variable("user", cel.IntType),
        cel.variable("ns.other", cel.IntType),
    });
    defer environment.deinit();
    _ = try environment.addMessage("acme.v1.point");

    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.put("acme.v1.user", .{ .int = 1 });
    try activation.put("acme.v1.user.age", .{ .int = 2 });
    try activation.put("ns.user", .{ .int = 3 });
    try activation.put("user", .{ .int = 4 });
    try activation.put("ns.other", .{ .int = 5 });

    try expectInt(1, &environment, "user", &activation);
    try expectInt(2, &environment, "user.age", &activation);
    // A leading dot names the root, and another name keeps the container.
    try expectInt(4, &environment, ".user", &activation);
    try expectInt(5, &environment, "other", &activation);
    // A name that a macro binds comes first.
    try expectInt(9, &environment, "[9].map(user, user)[0]", &activation);

    var message = try cel.compile(gpa, &environment, "point{}");
    defer message.deinit();
    var built = try cel.evaluate(gpa, &message, &activation, .{});
    defer built.deinit(gpa);
    try std.testing.expectEqualStrings("acme.v1.point", built.message.name);

    var unknown = cel.Activation.init(gpa);
    defer unknown.deinit();
    try unknown.addUnknownVariable("acme.v1.user");
    var program = try cel.compile(gpa, &environment, "user");
    defer program.deinit();
    var result = try cel.evaluate(gpa, &program, &unknown, .{});
    defer result.deinit(gpa);
    try std.testing.expectEqualStrings("acme.v1.user", result.unknown.causes.items[0].trail.variable);
}

test "a child sees the abbreviations of its parent, and its own come first" {
    var parent = try cel.Env.init(gpa, &.{
        cel.abbreviation("a.x"),
        cel.variable("a.x", cel.IntType),
        cel.variable("b.x", cel.IntType),
    });
    defer parent.deinit();
    var child = try parent.extend(gpa);
    defer child.deinit();

    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.put("a.x", .{ .int = 1 });
    try activation.put("b.x", .{ .int = 2 });

    try expectInt(1, &child, "x", &activation);
    try child.addAbbreviation("b.x");
    try expectInt(2, &child, "x", &activation);
    try expectInt(1, &parent, "x", &activation);
}

test "abbreviations that cannot be" {
    var environment = try cel.Env.init(gpa, &.{cel.container("root.sub")});
    defer environment.deinit();
    for ([_][]const u8{ "name", "", ".a.b", "a..b", "a.b.", "a.root" }) |qualified| {
        try std.testing.expectError(error.InvalidAbbreviation, environment.addAbbreviation(qualified));
    }
    try environment.addAbbreviation("a.sub");
    try environment.addAbbreviation("a.sub");
    try std.testing.expectError(error.AbbreviationExists, environment.addAbbreviation("b.sub"));

    var child = try environment.extend(gpa);
    defer child.deinit();
    try std.testing.expectError(error.InvalidAbbreviation, child.setContainer("sub.x"));
    try child.setContainer("other");
}

fn acmeTimestamp(allocator: std.mem.Allocator, args: []const cel.Value) cel.env.EvalError!cel.Value {
    return args[0].clone(allocator);
}

test "the residual names what an abbreviation would capture" {
    var environment = try cel.Env.init(gpa, &.{
        cel.abbreviation("acme.timestamp"),
        cel.variable("start", cel.TimestampType),
        cel.variable("end", cel.TimestampType),
    });
    defer environment.deinit();
    const b = environment.types.builtins;
    _ = try environment.addFunction("acme.timestamp", false, &.{b.string_type}, b.string_type, acmeTimestamp);

    // The abbreviated name is the host's function, and no type.
    var call = try cel.compile(gpa, &environment, "timestamp('x')");
    defer call.deinit();
    try std.testing.expectEqual(b.string_type, call.result_type);
    try expectCompileError(error.UndefinedIdentifier, &environment, "timestamp");

    var program = try cel.compile(gpa, &environment, "start < end");
    defer program.deinit();
    var partial = cel.Activation.init(gpa);
    defer partial.deinit();
    try partial.put("start", .{ .timestamp = .{ .seconds = 100, .nanos = 0 } });
    try partial.addUnknownVariable("end");
    var evaluation = try cel.eval.residual.partialEvaluate(gpa, &program, &partial);
    defer evaluation.deinit();
    try std.testing.expectEqualStrings(".timestamp(\"1970-01-01T00:01:40Z\") < end", evaluation.residual);

    var again = try cel.compile(gpa, &environment, evaluation.residual);
    defer again.deinit();
}

// ---------------------------------------------------------------------------
// Validators
// ---------------------------------------------------------------------------

fn warns(allocator: std.mem.Allocator, _: *const cel.Program, result: *cel.ValidationResult) anyerror!void {
    try result.issues.append(allocator, .{ .message = "careful", .offset = 0, .severity = .warning });
}

fn fails(_: std.mem.Allocator, _: *const cel.Program, _: *cel.ValidationResult) anyerror!void {
    return error.Boom;
}

fn exhausts(_: std.mem.Allocator, _: *const cel.Program, _: *cel.ValidationResult) anyerror!void {
    return error.OutOfMemory;
}

test "validators of the parent run first, and a warning keeps the program" {
    var parent = try cel.Env.init(gpa, &.{cel.validators(&.{warns})});
    defer parent.deinit();
    var child = try parent.extend(gpa);
    defer child.deinit();

    var clean = try cel.compileWithIssues(gpa, &child, "[1, 2]");
    defer clean.deinit();
    try std.testing.expect(clean.program != null);
    try std.testing.expectEqualStrings("careful", clean.issues.issues.items[0].message);

    try child.addValidators(&.{ validate.homogeneousLiterals, fails });
    var outcome = try cel.compileWithIssues(gpa, &child, "[1, 'a', 2u]");
    defer outcome.deinit();
    try std.testing.expect(outcome.program == null);
    const issues = outcome.issues.issues.items;
    try std.testing.expectEqual(3, issues.len);
    try std.testing.expectEqualStrings("careful", issues[0].message);
    try std.testing.expectEqualStrings("expected type 'int' but found 'string'", issues[1].message);
    try std.testing.expectEqualStrings("Boom", issues[2].message);
    try std.testing.expectEqual(.err, issues[2].severity);

    try expectCompileError(error.ValidationFailed, &child, "1");
    try std.testing.expectError(error.ValidationFailed, cel.compileOptimized(gpa, &child, "1"));
    const tree = try cel.parseExpr(gpa, "1");
    try std.testing.expectError(error.ValidationFailed, cel.compileParsed(gpa, &child, tree));
    var unchecked = try cel.compileUnchecked(gpa, &child, "[1, 'a']");
    unchecked.deinit();
    // The parent has no validator that fails.
    var program = try cel.compile(gpa, &parent, "[1, 'a']");
    program.deinit();
}

test "a validator's OutOfMemory passes on" {
    var environment = try cel.Env.init(gpa, &.{cel.validators(&.{exhausts})});
    defer environment.deinit();
    try std.testing.expectError(error.OutOfMemory, cel.compileWithIssues(gpa, &environment, "1"));
}

test "the diagnostic of a validator has its line and column" {
    var environment = try cel.Env.init(gpa, &.{cel.validators(&.{validate.homogeneousLiterals})});
    defer environment.deinit();
    var result = cel.compileWithDiagnostic(gpa, &environment, "true &&\n['é', 1] != []");
    defer result.deinit();
    try std.testing.expectEqual(error.ValidationFailed, result.err.error_code);
    try std.testing.expectEqualStrings("expected type 'string' but found 'int'", result.err.message);
    try std.testing.expectEqual(2, result.err.line);
    try std.testing.expectEqual(7, result.err.column);
}

test "validators with a limit" {
    var environment = try cel.Env.init(gpa, &.{
        cel.validators(&.{ validate.nodeLimit(5), validate.comprehensionDepth(1) }),
    });
    defer environment.deinit();
    var program = try cel.compile(gpa, &environment, "[1, 2, 3, 4]");
    program.deinit();
    try expectCompileError(error.ValidationFailed, &environment, "[1, 2, 3, 4, 5]");
    var single = try cel.compile(gpa, &environment, "[1].all(x, true)");
    single.deinit();
    try expectCompileError(error.ValidationFailed, &environment, "[[1]].all(x, x.all(y, true))");
}

test "homogeneous literals, the cases of cel-go" {
    var environment = try cel.Env.init(gpa, &.{
        cel.variable("name", cel.StringType),
        cel.withLibrary(cel.strings),
        cel.validators(&.{validate.homogeneousLiterals}),
    });
    defer environment.deinit();

    const passes = [_][]const u8{
        "name in ['hello', 'world']",
        "name in ['hello', ?optional.ofNonZeroValue('')]",
        "name in [?optional.ofNonZeroValue(''), 'hello', ?optional.of('')]",
        "name in {'hello': false, 'world': true}",
        "{'hello': false, ?'world': optional.ofNonZeroValue(true)}",
        "{?'hello': optional.ofNonZeroValue(false), 'world': true}",
        "[?dyn(1)]",
        "[?dyn(1), ?dyn('hello')]",
        "[?dyn(1), dyn('hello')]",
        "[dyn('hello'), ?dyn(1)]",
        "{?'k': dyn(1)}",
        "{?'k1': dyn(1), 'k2': dyn('hello')}",
        "[[], [1]]",
        "'%s %s'.format([1, 'a'])",
        "'%s'.format([[{1: 2, 'a': 'b'}]])",
        "cel.block([1, 'a'], cel.index(0))",
    };
    for (passes) |source| {
        var program = cel.compile(gpa, &environment, source) catch |err| {
            std.debug.print("rejected: {s}\n", .{source});
            return err;
        };
        program.deinit();
    }

    const Case = struct { source: []const u8, message: []const u8, column: u32 };
    const rejected = [_]Case{
        .{ .source = "name in ['hello', 0]", .message = "expected type 'string' but found 'int'", .column = 19 },
        .{ .source = "{'hello':'world', 1:'!'}", .message = "expected type 'string' but found 'int'", .column = 19 },
        .{ .source = "name in {'hello':'world', 'goodbye':true}", .message = "expected type 'string' but found 'bool'", .column = 37 },
        .{ .source = "[?dyn(1), 2]", .message = "expected type 'dyn' but found 'int'", .column = 11 },
        .{ .source = "[1, ?dyn(2)]", .message = "expected type 'int' but found 'dyn'", .column = 6 },
        .{ .source = "[?optional.of(1), ?dyn(2)]", .message = "expected type 'int' but found 'dyn'", .column = 20 },
        .{ .source = "{?'k1': dyn(1), 'k2': 2}", .message = "expected type 'dyn' but found 'int'", .column = 23 },
        .{ .source = "{'k1': 1, ?'k2': dyn(2)}", .message = "expected type 'int' but found 'dyn'", .column = 18 },
        .{ .source = "[[1], ['a']]", .message = "expected type 'list(int)' but found 'list(string)'", .column = 7 },
        .{ .source = "cel.block([[1, 'a']], cel.index(0))", .message = "expected type 'int' but found 'string'", .column = 16 },
        .{ .source = "cel.block([1], [cel.index(0), 'a'])", .message = "expected type 'int' but found 'string'", .column = 31 },
    };
    for (rejected) |case| {
        var result = cel.compileWithDiagnostic(gpa, &environment, case.source);
        defer result.deinit();
        errdefer std.debug.print("source: {s}\n", .{case.source});
        try std.testing.expect(result == .err);
        try std.testing.expectEqualStrings(case.message, result.err.message);
        try std.testing.expectEqual(case.column, result.err.column);
    }
}
