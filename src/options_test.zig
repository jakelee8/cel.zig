//! The environment options: abbreviations, validators, parse limits, optional
//! types and host macros.

const std = @import("std");
const cel = @import("cel.zig");
const repeated = @import("parse/test_source.zig").repeated;

const gpa = std.testing.allocator;
const Template = cel.Template;
const CallSite = cel.parse.macro.CallSite;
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

/// Reports the first string of the expression, with a message that it does not
/// own.
fn quotes(allocator: std.mem.Allocator, program: *const cel.Program, result: *cel.ValidationResult) anyerror!void {
    const root = program.ast.node(program.ast.root.?);
    try result.issues.append(allocator, .{ .message = program.ast.strings.getText(root.data.literal_string), .offset = 0, .severity = .err });
}

test "an issue keeps its message when the program is rejected" {
    var environment = try cel.Env.init(gpa, &.{cel.validators(&.{quotes})});
    defer environment.deinit();
    var outcome = try cel.compileWithIssues(gpa, &environment, "'not allowed'");
    defer outcome.deinit();
    try std.testing.expectEqualStrings("not allowed", outcome.issues.issues.items[0].message);
    var result = cel.compileWithDiagnostic(gpa, &environment, "'not allowed'");
    defer result.deinit();
    try std.testing.expectEqualStrings("not allowed", result.err.message);
}

fn hostTime(allocator: std.mem.Allocator, args: []const cel.Value) cel.env.EvalError!cel.Value {
    return args[0].clone(allocator);
}

test "the time literal validator judges only the standard functions" {
    for ([_]cel.EnvOption{ cel.abbreviation("acme.timestamp"), cel.container("acme") }) |option| {
        var environment = try cel.Env.init(gpa, &.{ option, cel.validators(&.{validate.timeLiteralValidator}) });
        defer environment.deinit();
        const string_type = environment.types.builtins.string_type;
        _ = try environment.addFunction("acme.timestamp", false, &.{string_type}, string_type, hostTime);
        var program = try cel.compile(gpa, &environment, "timestamp('x')");
        program.deinit();
        try expectCompileError(error.ValidationFailed, &environment, ".timestamp('x')");
    }
    var environment = try cel.Env.init(gpa, &.{cel.validators(&.{validate.timeLiteralValidator})});
    defer environment.deinit();
    try expectCompileError(error.ValidationFailed, &environment, "duration('long')");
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
    try environment.addVarTyped("iv", try environment.types.messageOf("google.protobuf.Int64Value"));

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
        // A wrapper is read as its scalar, at each depth.
        "[iv, 1]",
        "[1, iv]",
        "[[iv], [1]]",
        "{'a': iv, 'b': 1}",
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

// ---------------------------------------------------------------------------
// Parse limits
// ---------------------------------------------------------------------------

const many_selects = 200;
/// The receiver under `many_selects` selects.
const selects = blk: {
    var chain: Template = .target;
    for (0..many_selects) |_| {
        const inner = chain;
        chain = .{ .select = .{ .target = &inner, .field = "a" } };
    }
    break :blk chain;
};

fn expectLimit(limits: cel.ParseLimits, expected: ?anyerror, source: []const u8) !void {
    if (cel.parse.parseWithOptions(gpa, source, .{ .limits = limits })) |parsed| {
        var tree = parsed;
        tree.deinit();
        try std.testing.expectEqual(expected, null);
    } else |err| try std.testing.expectEqual(expected, @as(?anyerror, err));
}

test "each parse limit at its bound and one beyond" {
    try expectLimit(.{ .source_bytes = 5 }, null, "1 + 1");
    try expectLimit(.{ .source_bytes = 4 }, error.ExpressionTooLarge, "1 + 1");
    try expectLimit(.{ .nodes = 3 }, null, "1 + 1");
    try expectLimit(.{ .nodes = 2 }, error.ExpressionTooLarge, "1 + 1");
    try expectLimit(.{ .nesting_depth = 3 }, null, "((1))");
    try expectLimit(.{ .nesting_depth = 3 }, error.ExpressionNestingExceeded, "(((x)))");
    try expectLimit(.{ .nesting_depth = 2 }, error.ExpressionNestingExceeded, "!!1");
    const two_additions = 2 * cel.parse.parser.stackWeight(.arithmetic);
    try expectLimit(.{ .stack_bytes = two_additions }, null, "1 + 1 + 1");
    try expectLimit(.{ .stack_bytes = two_additions - 1 }, error.ExpressionNestingExceeded, "1 + 1 + 1");
    // No limit: a weight above u32 saturates. A macro makes the selects that
    // get there, so that the source, which takes most of the memory, is short.
    const calls = std.math.maxInt(u32) / cel.parse.parser.stackWeight(.select) / many_selects + 1;
    {
        const tall = try repeated("", "x", ".m()", calls);
        defer gpa.free(tall);
        const endless = try std.mem.concat(gpa, u8, &.{ tall, " && a && b" });
        defer gpa.free(endless);
        const unlimited = std.math.maxInt(u32);
        var tree = try cel.parse.parseWithOptions(gpa, endless, .{
            .limits = .{ .stack_bytes = unlimited, .macro_nodes = unlimited },
            .macros = &.{.{ .name = "m", .receiver = true, .args = 0, .expand = gives(&selects) }},
        });
        defer tree.deinit();
        // The chain keeps each operand.
        var links: usize = 0;
        for (tree.nodes.items) |node| links += @intFromBool(node.data == .binary);
        try std.testing.expectEqual(2, links);
    }

    // The defaults, and limits above them.
    const parens = try repeated("(", "x", ")", 250);
    defer gpa.free(parens);
    try expectLimit(.{}, error.ExpressionNestingExceeded, parens);
    try expectLimit(.{ .nesting_depth = 251 }, null, parens);
    const chain = try repeated("1 + ", "1", "", 700);
    defer gpa.free(chain);
    try expectLimit(.{}, error.ExpressionNestingExceeded, chain);
    try expectLimit(.{ .stack_bytes = 8 * 1024 * 1024 }, null, chain);
}

test "parse limits hold for a compile from source and pass to a child" {
    var parent = try cel.Env.init(gpa, &.{cel.parseLimits(.{ .nodes = 3 })});
    defer parent.deinit();
    var child = try parent.extend(gpa);
    defer child.deinit();

    try expectCompileError(error.ExpressionTooLarge, &parent, "1 + 2 + 3");
    try expectCompileError(error.ExpressionTooLarge, &child, "1 + 2 + 3");
    try std.testing.expectError(error.ExpressionTooLarge, cel.compileUnchecked(gpa, &child, "1 + 2 + 3"));
    // A finished tree was parsed under its own limits.
    const tree = try cel.parseExpr(gpa, "1 + 2 + 3");
    var program = try cel.compileParsed(gpa, &child, tree);
    program.deinit();

    child.setParseLimits(.{});
    var wide = try cel.compile(gpa, &child, "1 + 2 + 3");
    wide.deinit();
    try expectCompileError(error.ExpressionTooLarge, &parent, "1 + 2 + 3");
}

// ---------------------------------------------------------------------------
// Optional types off
// ---------------------------------------------------------------------------

test "without optional types their syntax is an error" {
    var environment = try cel.Env.init(gpa, &.{
        cel.variable("x", cel.DynType),
        cel.message("M", &.{ cel.field("f", cel.IntType), cel.field("g", cel.IntType) }),
    });
    defer environment.deinit();
    const sources = [_][]const u8{
        "x.?a",
        "x[?0]",
        "{?'a': x}",
        "{'a': 1, ?'b': x}",
        "[?x]",
        "[1, ?x]",
        "M{?f: x}",
        "M{f: 1, ?g: x}",
    };
    for (sources) |source| {
        var program = try cel.compile(gpa, &environment, source);
        program.deinit();
    }
    environment.setOptionalTypes(false);
    for (sources) |source| try expectCompileError(error.UnexpectedToken, &environment, source);
    var program = try cel.compile(gpa, &environment, "x ? [x] : [1]");
    program.deinit();
}

test "without optional types a finished tree that holds their syntax is refused" {
    var environment = try cel.Env.init(gpa, &.{ cel.optionalTypes(false), cel.variable("d", cel.DynType) });
    defer environment.deinit();
    for ([_][]const u8{ "d.?a", "d[?'a']", "[?d]", "{?'a': d}", "google.protobuf.Int64Value{?value: d}", "has(d.?a)", "[1].map(x, !d.?a)" }) |source| {
        errdefer std.debug.print("source: {s}\n", .{source});
        try std.testing.expectError(error.UnexpectedToken, cel.compileParsed(gpa, &environment, try cel.parseExpr(gpa, source)));
        try std.testing.expectError(error.UnexpectedToken, cel.compileParsedUnchecked(gpa, &environment, try cel.parseExpr(gpa, source)));
    }
    var program = try cel.compileParsed(gpa, &environment, try cel.parseExpr(gpa, "d.a[0] in [d, {'a': d}]"));
    program.deinit();
}

test "without optional types no function that holds one is found" {
    const gone = [_][]const u8{
        "optional.of(1)",
        "optional.none()",
        "optional.ofNonZeroValue(1)",
        "o.value()",
        "o.hasValue()",
        "o.orValue(1)",
        "o.or(o)",
        "o.optMap(o, o)",
        "o.optFlatMap(o, o)",
        "[1].first()",
        "[1].last()",
        "format.named('date')",
    };
    const stays = [_][]const u8{
        "[1].size()",
        "json.marshal([1])",
        "'%d'.format([1])",
        "[2, 1].sort()",
        "'a'.upperAscii()",
        "math.abs(-1)",
    };
    var parent = try cel.Env.init(gpa, &.{
        cel.variable("o", comptime cel.OptionalType(cel.IntType)),
        cel.withLibrary(cel.lists),
        cel.withLibrary(cel.json),
        cel.withLibrary(cel.strings),
        cel.withLibrary(cel.math),
        cel.withLibrary(cel.format),
        cel.withLibrary(cel.sets),
        cel.withLibrary(cel.maps),
        cel.withLibrary(cel.hash),
        cel.withLibrary(cel.network),
        cel.withLibrary(cel.semver),
        cel.withLibrary(cel.urls),
        cel.withLibrary(cel.jsonpatch),
        cel.withLibrary(cel.comprehensions),
        cel.withLibrary(cel.protos),
        cel.withLibrary(cel.regex),
    });
    defer parent.deinit();
    // A child of a parent that has no standard library yet adds its own.
    try cel.prepareEnvironment(&parent);
    var child = try parent.extend(gpa);
    defer child.deinit();

    child.setOptionalTypes(false);
    for (gone) |source| {
        var program = cel.compile(gpa, &parent, source) catch |err| blk: {
            // The macros bind a name, which these two do not give them.
            try std.testing.expect(std.mem.indexOf(u8, source, "opt") != null and err == error.InvalidMacro);
            break :blk null;
        };
        if (program) |*found| found.deinit();
        // Without the function, `optional` is no declared name.
        const missing = if (std.mem.startsWith(u8, source, "optional.") or std.mem.startsWith(u8, source, "format.")) error.UndefinedIdentifier else error.InvalidCall;
        try expectCompileError(missing, &child, source);
    }
    for (stays) |source| {
        var program = try cel.compile(gpa, &child, source);
        program.deinit();
    }

    // Set in the parent, a child has it too, also for a library that it adds.
    parent.setOptionalTypes(false);
    var second = try parent.extend(gpa);
    defer second.deinit();
    try second.addLibrary(cel.regex);
    try expectCompileError(error.UndefinedIdentifier, &second, "optional.of(1)");
    try expectCompileError(error.InvalidCall, &second, "[1].first()");
    var unchecked = try cel.compileUnchecked(gpa, &second, "optional.of(1)");
    defer unchecked.deinit();
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try std.testing.expectError(error.UndefinedVariable, cel.evaluate(gpa, &unchecked, &activation, .{}));
}

// ---------------------------------------------------------------------------
// Host macros
// ---------------------------------------------------------------------------

const arg0: Template = .{ .arg = 0 };
const arg1: Template = .{ .arg = 1 };
const target: Template = .target;
const literal_one: Template = .{ .int = 1 };
const zero: Template = .{ .int = 0 };
const fresh0: Template = .{ .fresh = 0 };
const doubled: Template = .{ .binary = .{ .op = .add, .left = &arg0, .right = &arg0 } };
const two: Template = .{ .binary = .{ .op = .add, .left = &literal_one, .right = &literal_one } };
const positive: Template = .{ .binary = .{ .op = .greater, .left = &fresh0, .right = &zero } };
const all_positive: Template = .{ .receiver_call = .{ .target = &target, .name = "all", .args = &.{ &fresh0, &positive } } };
const above: Template = .{ .binary = .{ .op = .greater, .left = &fresh0, .right = &arg0 } };
const all_above: Template = .{ .receiver_call = .{ .target = &target, .name = "all", .args = &.{ &fresh0, &above } } };

fn gives(comptime template: *const Template) @FieldType(cel.Macro, "expand") {
    return struct {
        fn expand(_: ?*anyopaque, _: std.mem.Allocator, _: CallSite) std.mem.Allocator.Error!?*const Template {
            return template;
        }
    }.expand;
}

const twice: cel.Macro = .{ .name = "twice", .args = 1, .expand = gives(&doubled) };

fn expectUnparsed(expected: []const u8, program: *const cel.Program) !void {
    const text = try cel.unparseProgram(gpa, program);
    defer gpa.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

test "a macro that uses its argument twice makes a tree" {
    var environment = try cel.Env.init(gpa, &.{
        cel.variable("l", comptime cel.ListType(cel.IntType)),
        cel.macro(twice),
        cel.macro(.{ .name = "two", .args = 0, .expand = gives(&two) }),
    });
    defer environment.deinit();
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();

    var program = try cel.compile(gpa, &environment, "twice([1, 2].map(x, x)[1])");
    defer program.deinit();
    try expectUnparsed("[1, 2].map(x, x)[1] + [1, 2].map(x, x)[1]", &program);
    // Every node has one parent: the tree has each node once.
    var seen = try std.DynamicBitSetUnmanaged.initEmpty(gpa, program.ast.nodes.items.len);
    defer seen.deinit(gpa);
    try markTree(&program.ast, program.ast.root.?, &seen);
    try std.testing.expectEqual(program.ast.nodes.items.len, seen.count());
    var result = try cel.evaluate(gpa, &program, &activation, .{});
    defer result.deinit(gpa);
    try std.testing.expectEqual(4, result.int);

    // One template node in two places is made twice.
    var sum = try cel.compile(gpa, &environment, "two()");
    defer sum.deinit();
    try std.testing.expectEqual(3, sum.ast.nodes.items.len);
    try expectUnparsed("1 + 1", &sum);
}

fn markTree(tree: *const cel.parse.ast.Ast, index: cel.parse.ast.Index, seen: *std.DynamicBitSetUnmanaged) !void {
    try std.testing.expect(!seen.isSet(@backingInt(index)));
    seen.set(@backingInt(index));
    var children = tree.children(index);
    while (children.next()) |child| try markTree(tree, child, seen);
}

test "what a macro makes counts against its limit" {
    var environment = try cel.Env.init(gpa, &.{cel.macro(twice)});
    defer environment.deinit();
    // The addition and the copy of the argument.
    environment.setParseLimits(.{ .macro_nodes = 2 });
    var program = try cel.compile(gpa, &environment, "twice(1)");
    program.deinit();
    environment.setParseLimits(.{ .macro_nodes = 1 });
    try expectCompileError(error.ExpressionTooLarge, &environment, "twice(1)");

    environment.setParseLimits(.{});
    const nested = try repeated("twice(", "1", ")", 40);
    defer gpa.free(nested);
    try expectCompileError(error.ExpressionTooLarge, &environment, nested);
}

test "a fresh name meets no name of the source" {
    var environment = try cel.Env.init(gpa, &.{
        cel.variable("l", comptime cel.ListType(cel.IntType)),
        cel.variable("_m0", cel.IntType),
        cel.macro(.{ .name = "allPositive", .receiver = true, .args = 0, .expand = gives(&all_positive) }),
        cel.macro(.{ .name = "allAbove", .receiver = true, .args = 1, .expand = gives(&all_above) }),
    });
    defer environment.deinit();
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    var list: cel.Value = .{ .list = .empty };
    defer list.deinit(gpa);
    try list.list.append(gpa, .{ .int = 3 });
    try activation.put("l", list);
    try activation.put("_m0", .{ .int = 2 });

    var program = try cel.compile(gpa, &environment, "l.allAbove(_m0)");
    defer program.deinit();
    try expectUnparsed("l.all(__m0, __m0 > _m0)", &program);
    var result = try cel.evaluate(gpa, &program, &activation, .{});
    defer result.deinit(gpa);
    try std.testing.expect(result.bool);
    var again = try cel.compile(gpa, &environment, "l.all(__m0, __m0 > _m0)");
    again.deinit();

    // 100 KB of underscores before an `m`, in a string.
    const source = try repeated("_", "m", "", 100_000);
    defer gpa.free(source);
    const guarded = try std.mem.concat(gpa, u8, &.{ "l.allPositive() && '", source, "' != ''" });
    defer gpa.free(guarded);
    var long = try cel.compile(gpa, &environment, guarded);
    defer long.deinit();
    const text = try cel.unparseProgram(gpa, &long);
    defer gpa.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "l.all(_"));
    try std.testing.expectEqual(100_001, std.mem.indexOfScalar(u8, text, 'm').? - "l.all(".len);
    try std.testing.expect(std.mem.startsWith(u8, text["l.all(".len + 100_001 ..], "m0, "));
    var reparsed = try cel.compile(gpa, &environment, text);
    reparsed.deinit();
}

test "an argument that a macro drops is not part of the program" {
    var environment = try cel.Env.init(gpa, &.{
        cel.macro(.{ .name = "first", .args = 2, .expand = gives(&arg0) }),
        cel.validators(&.{ validate.timeLiteralValidator, validate.regexValidator, validate.nodeLimit(1) }),
    });
    defer environment.deinit();
    for ([_][]const u8{ "duration('bogus')", "'a'.matches('[')", "matches('a', '[')" }) |dropped| {
        const source = try std.fmt.allocPrint(gpa, "first(1, {s})", .{dropped});
        defer gpa.free(source);
        var program = try cel.compile(gpa, &environment, source);
        program.deinit();
        try expectCompileError(error.ValidationFailed, &environment, dropped);
    }
}

fn notMine(_: ?*anyopaque, _: std.mem.Allocator, _: CallSite) std.mem.Allocator.Error!?*const Template {
    return null;
}

/// `pick(..)` with any number of arguments: the last one, when it is a literal.
fn lastLiteral(context: ?*anyopaque, arena: std.mem.Allocator, call: CallSite) std.mem.Allocator.Error!?*const Template {
    const calls: *u32 = @ptrCast(@alignCast(context.?));
    calls.* += 1;
    if (call.args.len == 0 or call.arg(call.args.len - 1).data != .literal_int) return null;
    const template = try arena.create(Template);
    template.* = .{ .arg = @intCast(call.args.len - 1) };
    return template;
}

fn pickFunction(_: std.mem.Allocator, args: []const cel.Value) cel.env.EvalError!cel.Value {
    return .{ .int = -args[0].int };
}

test "which macro takes a call" {
    var calls: u32 = 0;
    var parent = try cel.Env.init(gpa, &.{
        cel.macro(.{ .name = "pick", .args = null, .context = &calls, .expand = lastLiteral }),
        cel.macro(.{ .name = "pick", .args = 1, .expand = notMine }),
        cel.variable("x", cel.IntType),
    });
    defer parent.deinit();
    const int_type = parent.types.builtins.int_type;
    _ = try parent.addFunction("pick", false, &.{int_type}, int_type, pickFunction);
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.put("x", .{ .int = 5 });

    // The exact count comes before any count, and null leaves the call.
    try expectInt(-7, &parent, "pick(7)", &activation);
    try std.testing.expectEqual(0, calls);
    try expectInt(9, &parent, "pick(x, 9)", &activation);
    try std.testing.expectEqual(1, calls);
    // A leading dot names a function.
    try expectCompileError(error.InvalidCall, &parent, ".pick(x, 9)");

    // The child's macro comes first, whatever its count.
    var child = try parent.extend(gpa);
    defer child.deinit();
    try child.addMacro(.{ .name = "pick", .args = null, .expand = gives(&two) });
    try expectInt(2, &child, "pick(7)", &activation);
    try expectInt(-7, &parent, "pick(7)", &activation);
    try std.testing.expectError(error.MacroExists, child.addMacro(.{ .name = "pick", .args = null, .expand = notMine }));
    try child.addMacro(.{ .name = "pick", .args = 1, .expand = notMine });
    try child.addMacro(.{ .name = "pick", .receiver = true, .args = 1, .expand = notMine });

    const standard = [_][]const u8{
        "has",    "all",        "exists",        "exists_one",   "existsOne",         "filter", "map", "sortBy",
        "optMap", "optFlatMap", "transformList", "transformMap", "transformMapEntry",
    };
    for (standard) |name| {
        try std.testing.expectError(error.MacroExists, child.addMacro(.{ .name = name, .args = 7, .expand = notMine }));
    }
}

fn echo(allocator: std.mem.Allocator, args: []const cel.Value) cel.env.EvalError!cel.Value {
    return args[0].clone(allocator);
}

test "compileExpanded reads written text without expanding it once more" {
    // `check(x)` becomes `!check(x)`, a call of the function `check`.
    const call: Template = .{ .call = .{ .name = "check", .args = &.{&arg0} } };
    const negated: Template = .{ .unary = .{ .op = .logical_not, .expr = &call } };
    var environment = try cel.Env.init(gpa, &.{
        cel.variable("b", cel.BoolType),
        cel.variable("u", cel.BoolType),
        cel.macro(.{ .name = "check", .args = 1, .expand = gives(&negated) }),
    });
    defer environment.deinit();
    _ = try environment.addFunction("check", false, &.{environment.types.builtins.bool_type}, environment.types.builtins.bool_type, echo);
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.put("b", .{ .bool = true });
    try activation.addUnknownVariable("u");

    var program = try cel.compile(gpa, &environment, "check(b) || u");
    defer program.deinit();
    var partial = try cel.eval.residual.partialEvaluate(gpa, &program, &activation);
    defer partial.deinit();
    const unparsed = try cel.unparseProgram(gpa, &program);
    defer gpa.free(unparsed);
    try std.testing.expectEqualStrings("!check(b) || u", unparsed);

    var full = cel.Activation.init(gpa);
    defer full.deinit();
    try full.put("b", .{ .bool = true });
    try full.put("u", .{ .bool = false });
    for ([_][]const u8{ partial.residual, unparsed }) |text| {
        var again = try cel.compileExpanded(gpa, &environment, text);
        defer again.deinit();
        var result = try cel.evaluate(gpa, &again, &full, .{});
        defer result.deinit(gpa);
        try std.testing.expect(!result.bool);
    }
}

fn saysListOfStrings(allocator: std.mem.Allocator, _: []const cel.Value) cel.env.EvalError!cel.Value {
    return cel.value.string(allocator, "strings");
}

fn saysListOfInts(allocator: std.mem.Allocator, _: []const cel.Value) cel.env.EvalError!cel.Value {
    return cel.value.string(allocator, "ints");
}

test "compileExpandedUnchecked reads the text of an unchecked program with its meaning" {
    var environment = try cel.Env.init(gpa, &.{cel.variable("u", cel.BoolType)});
    defer environment.deinit();
    const b = environment.types.builtins;
    _ = try environment.addFunction("f", false, &.{try environment.types.listOf(b.string_type)}, b.string_type, saysListOfStrings);
    _ = try environment.addFunction("f", false, &.{try environment.types.listOf(b.int_type)}, b.string_type, saysListOfInts);
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.addUnknownVariable("u");

    // The tree shows no element type of `filter`, so both functions are
    // candidates, and the empty list fits the first. A checked compile knows a
    // list of ints, which leaves the second.
    var program = try cel.compileUnchecked(gpa, &environment, "f([1].filter(x, u)) == 'strings'");
    defer program.deinit();
    var partial = try cel.eval.residual.partialEvaluate(gpa, &program, &activation);
    defer partial.deinit();

    var full = cel.Activation.init(gpa);
    defer full.deinit();
    try full.put("u", .{ .bool = false });
    for ([_]struct { *const fn (std.mem.Allocator, *cel.Env, []const u8) anyerror!cel.Program, bool }{
        .{ expandedUnchecked, true },
        .{ expandedChecked, false },
    }) |case| {
        var again = try case[0](gpa, &environment, partial.residual);
        defer again.deinit();
        var result = try cel.evaluate(gpa, &again, &full, .{});
        defer result.deinit(gpa);
        try std.testing.expectEqual(case[1], result.bool);
    }
}

fn expandedUnchecked(allocator: std.mem.Allocator, environment: *cel.Env, text: []const u8) anyerror!cel.Program {
    return cel.compileExpandedUnchecked(allocator, environment, text);
}

fn expandedChecked(allocator: std.mem.Allocator, environment: *cel.Env, text: []const u8) anyerror!cel.Program {
    return cel.compileExpanded(allocator, environment, text);
}

test "what a template can and cannot say" {
    const missing: Template = .{ .arg = 3 };
    const nan: Template = .{ .double = std.math.nan(f64) };
    const not_text: Template = .{ .string = "\xff" };
    const again: Template = .{ .call = .{ .name = "again", .args = &.{&arg0} } };
    const root_name: Template = .{ .ident = ".x" };
    const deep = comptime blk: {
        var chain: Template = .{ .boolean = true };
        for (0..300) |_| {
            const inner = chain;
            chain = .{ .unary = .{ .op = .logical_not, .expr = &inner } };
        }
        break :blk chain;
    };
    const items: Template = .{ .list = &.{ &.{ .string = "a" }, &.{ .bytes = "b" }, &.null_value, &.{ .uint = 2 }, &.{ .double = 1.5 } } };
    const table: Template = .{ .map = &.{.{ .key = &literal_one, .value = &items }} };
    const pick: Template = .{ .index = .{ .target = &table, .index = &literal_one } };
    const choose: Template = .{ .conditional = .{ .condition = &arg0, .then = &pick, .otherwise = &pick } };
    const field: Template = .{ .select = .{ .target = &arg0, .field = "a" } };

    var environment = try cel.Env.init(gpa, &.{
        cel.container("ns"),
        cel.variable("x", cel.IntType),
        cel.variable("ns.x", cel.IntType),
        cel.macro(.{ .name = "missing", .args = 1, .expand = gives(&missing) }),
        cel.macro(.{ .name = "noTarget", .args = 0, .expand = gives(&target) }),
        cel.macro(.{ .name = "nan", .args = 0, .expand = gives(&nan) }),
        cel.macro(.{ .name = "notText", .args = 0, .expand = gives(&not_text) }),
        cel.macro(.{ .name = "again", .args = 1, .expand = gives(&again) }),
        cel.macro(.{ .name = "rootX", .args = 0, .expand = gives(&root_name) }),
        cel.macro(.{ .name = "deep", .args = 0, .expand = gives(&deep) }),
        cel.macro(.{ .name = "choose", .args = 1, .expand = gives(&choose) }),
        cel.macro(.{ .name = "field", .args = 1, .expand = gives(&field) }),
        cel.macro(.{ .name = "bind", .receiver = true, .args = 3, .expand = gives(&literal_one) }),
    });
    defer environment.deinit();
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.put("x", .{ .int = 1 });
    try activation.put("ns.x", .{ .int = 2 });

    try expectCompileError(error.InvalidMacro, &environment, "missing(1)");
    try expectCompileError(error.InvalidMacro, &environment, "noTarget()");
    try expectCompileError(error.InvalidMacro, &environment, "nan()");
    try expectCompileError(error.InvalidMacro, &environment, "notText()");
    try expectCompileError(error.ExpressionNestingExceeded, &environment, "deep()");
    // A call of a template is not expanded again.
    try expectCompileError(error.InvalidCall, &environment, "again(1)");
    try expectInt(1, &environment, "rootX()", &activation);
    var chosen = try cel.compile(gpa, &environment, "choose(true)");
    defer chosen.deinit();
    try expectUnparsed("true ? {1: [\"a\", b\"b\", null, 2u, 1.5]}[1] : {1: [\"a\", b\"b\", null, 2u, 1.5]}[1]", &chosen);
    var selected = try cel.compile(gpa, &environment, "field({'a': 1})");
    defer selected.deinit();
    try expectUnparsed("{\"a\": 1}.a", &selected);
    // `cel.bind` is the language's.
    try expectInt(4, &environment, "cel.bind(v, 4, v)", &activation);
    try expectInt(1, &environment, "x.bind(1, 2, 3)", &activation);
}

test "a template name that holds a backtick has no text" {
    const names = [_]Template{
        .{ .select = .{ .target = &arg0, .field = "a`b" } },
        .{ .ident = "a`b" },
        .{ .ident = ".a`b" },
        .{ .call = .{ .name = "f`g", .args = &.{&arg0} } },
        .{ .receiver_call = .{ .target = &arg0, .name = "f`g", .args = &.{} } },
    };
    inline for (names) |name| {
        var environment = try cel.Env.init(gpa, &.{
            cel.macro(.{ .name = "m", .args = 1, .expand = gives(&name) }),
        });
        defer environment.deinit();
        try std.testing.expectError(error.InvalidMacro, cel.compileUnchecked(gpa, &environment, "m({'a': 1})"));
    }
}

test "a template can name a declaration with a reserved word" {
    const names: Template = .{ .binary = .{
        .op = .add,
        .left = &.{ .ident = "if" },
        .right = &.{ .call = .{ .name = ".for", .args = &.{&arg0} } },
    } };
    var environment = try cel.Env.init(gpa, &.{
        cel.variable("if", cel.IntType),
        cel.macro(.{ .name = "m", .args = 1, .expand = gives(&names) }),
    });
    defer environment.deinit();
    const int = environment.types.builtins.int_type;
    _ = try environment.addFunction("for", false, &.{int}, int, firstArgument);
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.put("if", .{ .int = 2 });

    var program = try cel.compile(gpa, &environment, "m(3)");
    defer program.deinit();
    try expectUnparsed("`if` + .`for`(3)", &program);
    try expectInt(5, &environment, "`if` + .`for`(3)", &activation);
    try expectCompileError(error.ReservedIdentifier, &environment, "if + 1");
}

fn firstArgument(allocator: std.mem.Allocator, args: []const cel.Value) cel.env.EvalError!cel.Value {
    return args[0].clone(allocator);
}

/// Compiles `source` with each index of a literal string made a select, where
/// the string can be a name.
fn compileWithSelects(environment: *cel.Env, source: []const u8) !cel.Program {
    var tree = try cel.parseExpr(gpa, source);
    for (tree.nodes.items) |*node| {
        if (node.data != .index) continue;
        const access = node.data.index;
        const key = tree.node(access.index).data;
        if (key != .literal_string) continue;
        const name = tree.strings.internName(gpa, tree.strings.getText(key.literal_string)) catch |err| {
            tree.deinit();
            return err;
        } orelse continue;
        node.data = .{ .select = .{ .target = access.target, .field = name, .optional = access.optional } };
    }
    return cel.compileParsed(gpa, environment, tree);
}

test "a tree that a host changes reads a field by any name that has a text" {
    var environment = try cel.Env.init(gpa, &.{
        cel.message("M", &.{ cel.field("first name", cel.IntType), cel.field("a`b", cel.IntType) }),
        cel.variable("m", cel.ObjectType("M")),
    });
    defer environment.deinit();

    var program = try compileWithSelects(&environment, "has(m['first name']) && m['first name'] == 1");
    defer program.deinit();
    try expectUnparsed("has(m.`first name`) && m.`first name` == 1", &program);
    try std.testing.expectError(error.InvalidIndexOperand, compileWithSelects(&environment, "m['a`b'] == 1"));
}

// ---------------------------------------------------------------------------
// The rank of a dynamic function, with the other rules of its lookup
// ---------------------------------------------------------------------------

const Rank = cel.env.env.Rank;

fn returns(comptime number: i64) cel.env.env.FunctionImpl {
    return struct {
        fn call(_: std.mem.Allocator, _: []const cel.Value) cel.env.EvalError!cel.Value {
            return .{ .int = number };
        }
    }.call;
}

fn matchInt(environment: *const cel.Env, _: []const cel.TypeRef) ?cel.TypeRef {
    return environment.types.builtins.int_type;
}

fn matchOptional(environment: *const cel.Env, _: []const cel.TypeRef) ?cel.TypeRef {
    return environment.types.optionalOf(environment.types.builtins.int_type) catch null;
}

/// The host functions return their number, whatever type their matcher gives.
fn expectFound(expected: i64, environment: *cel.Env, source: []const u8) !void {
    errdefer std.debug.print("source: {s}\n", .{source});
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    inline for (.{ cel.compile, cel.compileUnchecked }) |compile| {
        var program = try compile(gpa, environment, source);
        defer program.deinit();
        var result = try cel.evaluate(gpa, &program, &activation, .{});
        defer result.deinit(gpa);
        try std.testing.expectEqual(expected, result.int);
    }
}

test "optional types off hide a function in each rank, also from a child" {
    for (std.enums.values(Rank)) |rank| {
        var parent = try cel.Env.initDefault(gpa);
        defer parent.deinit();
        _ = try parent.addRankedFunction("only", false, matchOptional, returns(1), null, rank);
        _ = try parent.addRankedFunction("both", false, matchOptional, returns(1), null, rank);
        _ = try parent.addRankedFunction("both", false, matchInt, returns(2), null, .default);
        var child = try parent.extend(gpa);
        defer child.deinit();
        child.setOptionalTypes(false);

        try expectFound(1, &parent, "only(0)");
        try expectFound(1, &parent, "both(0)");
        try expectCompileError(error.InvalidCall, &child, "only(0)");
        try expectFound(2, &child, "both(0)");
    }
}

test "all prefixes of one rank come before the next rank" {
    var parent = try cel.Env.init(gpa, &.{cel.container("a.b")});
    defer parent.deinit();
    var child = try parent.extend(gpa);
    defer child.deinit();
    _ = try child.addRankedFunction("a.b.f", false, matchInt, returns(1), null, .default);
    _ = try parent.addRankedFunction("a.f", false, matchInt, returns(2), null, .engine);
    try expectFound(2, &child, "f(0)");
    _ = try parent.addRankedFunction("f", false, matchInt, returns(3), null, .ordinary);
    try expectFound(3, &child, "f(0)");
    _ = try parent.addRankedFunction("a.b.f", false, matchInt, returns(4), null, .ordinary);
    try expectFound(4, &child, "f(0)");
    try expectFound(3, &child, ".f(0)");
}

// ---------------------------------------------------------------------------
// Allocation failures
// ---------------------------------------------------------------------------

const copies: Template = .{ .list = &.{ &arg0, &arg0, &fresh0 } };
const bound: Template = .{ .receiver_call = .{ .target = &.{ .ident = "cel" }, .name = "bind", .args = &.{ &fresh0, &arg1, &copies } } };

fn exerciseOptions(allocator: std.mem.Allocator) !void {
    var environment = try cel.Env.init(allocator, &.{
        cel.container("ns.sub"),
        cel.abbreviation("acme.thing"),
        cel.validators(&.{ validate.homogeneousLiterals, validate.nodeLimit(100), validate.comprehensionDepth(1), validate.timeLiteralValidator }),
        cel.parseLimits(.{ .nodes = 100 }),
        cel.optionalTypes(false),
        cel.macro(.{ .name = "copies", .args = 2, .expand = gives(&bound) }),
        cel.macro(.{ .name = "pick", .args = null, .expand = notMine }),
        cel.variable("acme.thing", cel.IntType),
    });
    defer environment.deinit();
    var child = try environment.extend(allocator);
    defer child.deinit();
    try child.addAbbreviation("acme.other");
    try child.addMacro(.{ .name = "local", .args = 0, .expand = gives(&two) });
    try child.addValidators(&.{fails});

    const source = "copies([{thing: [1, 2]}, [thing].size()], local())";
    var outcome = try cel.compileWithIssues(allocator, &environment, "copies([thing, 1], 2)");
    outcome.deinit();
    var rejected = try cel.compileWithIssues(allocator, &child,
        \\[1, 'a'] + [duration('x')] + [[1].all(a, [1].all(b, true))]
    );
    rejected.deinit();
    var unchecked = try cel.compileUnchecked(allocator, &child, source);
    unchecked.deinit();
}

test "allocation failures in the options and in an expansion" {
    try std.testing.checkAllAllocationFailures(gpa, exerciseOptions, .{});
}

fn restore(allocator: std.mem.Allocator, environment: *cel.Env, data: []const u8) !void {
    var program = try cel.restoreFromSource(allocator, environment, data);
    program.deinit();
}

test "restoreFromSource passes a resource failure and a validator's rejection on" {
    var environment = try cel.Env.init(gpa, &.{cel.validators(&.{cel.checker.validate.nodeLimit(3)})});
    defer environment.deinit();
    try cel.prepareEnvironment(&environment);
    const small = try cel.cacheSource(gpa, "1 + 2");
    defer gpa.free(small);
    try std.testing.checkAllAllocationFailures(gpa, restore, .{ &environment, small });
    const large = try cel.cacheSource(gpa, "1 + 2 + 3");
    defer gpa.free(large);
    try std.testing.expectError(error.ValidationFailed, restore(gpa, &environment, large));
    const broken = try cel.cacheSource(gpa, "1 +");
    defer gpa.free(broken);
    try std.testing.expectError(error.InvalidData, restore(gpa, &environment, broken));
}
