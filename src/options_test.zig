//! The environment options: abbreviations.

const std = @import("std");
const cel = @import("cel.zig");

const gpa = std.testing.allocator;

fn expectInt(expected: i64, environment: *cel.Env, source: []const u8, activation: *const cel.Activation) !void {
    var program = try cel.compile(gpa, environment, source);
    defer program.deinit();
    var result = try cel.evaluate(gpa, &program, activation, .{});
    defer result.deinit(gpa);
    try std.testing.expectEqual(expected, result.int);
}

fn expectCompileError(expected: anyerror, environment: *cel.Env, source: []const u8) !void {
    try std.testing.expectError(expected, cel.compile(gpa, environment, source));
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
