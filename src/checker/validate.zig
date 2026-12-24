const std = @import("std");
const ast = @import("../parse/ast.zig");
const env = @import("../env/env.zig");
const cel_time = @import("../library/cel_time.zig");
const value_mod = @import("../env/value.zig");
const optimize = @import("../compiler/optimize.zig");
const program_mod = @import("../compiler/program.zig");
const stdlib = @import("../library/stdlib.zig");
const strings = @import("../parse/string_table.zig");
const types = @import("../env/types.zig");

pub const Program = program_mod.Program;
pub const MacroCall = program_mod.MacroCall;
pub const CallResolution = program_mod.CallResolution;

pub const Issue = struct {
    message: []const u8,
    offset: u32,
    severity: Severity,
    owned: bool = false,

    pub const Severity = enum { warning, err };
};

pub const ValidationResult = struct {
    issues: std.ArrayListUnmanaged(Issue),
    allocator: std.mem.Allocator,

    pub fn hasErrors(self: *const ValidationResult) bool {
        for (self.issues.items) |issue| {
            if (issue.severity == .err) return true;
        }
        return false;
    }

    pub fn deinit(self: *ValidationResult) void {
        for (self.issues.items) |issue| {
            if (issue.owned) {
                self.allocator.free(issue.message);
            }
        }
        self.issues.deinit(self.allocator);
    }
};

/// Reports what it finds in a checked program. It allocates a message that it
/// owns on `allocator`, which is also the result's.
pub const Validator = *const fn (
    allocator: std.mem.Allocator,
    program: *const Program,
    result: *ValidationResult,
) anyerror!void;

/// Runs the validators of `environment` on `program`, those of the parents
/// first. An error of a validator other than OutOfMemory is an issue.
pub fn runEnvValidators(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    program: *const Program,
    result: *ValidationResult,
) std.mem.Allocator.Error!void {
    if (environment.parent) |parent| try runEnvValidators(allocator, parent, program, result);
    for (environment.validators.items) |validator| {
        validator(allocator, program, result) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try result.issues.append(allocator, .{ .message = @errorName(err), .offset = 0, .severity = .err }),
        };
    }
}

/// Appends an error whose message the result owns.
fn report(
    allocator: std.mem.Allocator,
    result: *ValidationResult,
    offset: u32,
    comptime format: []const u8,
    args: anytype,
) std.mem.Allocator.Error!void {
    const message = try std.fmt.allocPrint(allocator, format, args);
    errdefer allocator.free(message);
    try result.issues.append(allocator, .{ .message = message, .offset = offset, .severity = .err, .owned = true });
}

pub fn validate(
    allocator: std.mem.Allocator,
    program: *const Program,
    validators: []const Validator,
) !ValidationResult {
    var result = ValidationResult{
        .issues = .empty,
        .allocator = allocator,
    };
    errdefer result.deinit();

    for (validators) |v| {
        try v(allocator, program, &result);
    }
    return result;
}

// ---------------------------------------------------------------------------
// Built-in validators
// ---------------------------------------------------------------------------

const default_max_comprehension_depth: u32 = 4;
const default_max_nodes: u32 = 10_000;

/// Validate that comprehension (macro) nesting does not exceed a limit.
pub fn comprehensionDepthValidator(
    allocator: std.mem.Allocator,
    program: *const Program,
    result: *ValidationResult,
) anyerror!void {
    return comprehensionDepthValidatorWithLimit(allocator, program, result, default_max_comprehension_depth);
}

/// `comprehensionDepthValidator` with another limit.
pub fn comprehensionDepth(comptime limit: u32) Validator {
    return struct {
        fn run(allocator: std.mem.Allocator, program: *const Program, result: *ValidationResult) anyerror!void {
            return comprehensionDepthValidatorWithLimit(allocator, program, result, limit);
        }
    }.run;
}

pub fn comprehensionDepthValidatorWithLimit(
    allocator: std.mem.Allocator,
    program: *const Program,
    result: *ValidationResult,
    max_depth: u32,
) anyerror!void {
    if (program.ast.root == null) return;
    try walkComprehensionDepth(allocator, program, result, program.ast.root.?, 0, max_depth);
}

fn isComprehensionMacro(macro: MacroCall) bool {
    return switch (macro) {
        .all,
        .exists,
        .exists_one,
        .filter,
        .map,
        .map_filter,
        .sort_by,
        .transform_list,
        .transform_list_filter,
        .transform_map,
        .transform_map_filter,
        .transform_map_entry,
        .transform_map_entry_filter,
        .opt_map,
        .opt_flat_map,
        => true,
        .has, .bind, .block => false,
    };
}

fn walkComprehensionDepth(
    allocator: std.mem.Allocator,
    program: *const Program,
    result: *ValidationResult,
    index: ast.Index,
    current_depth: u32,
    max_depth: u32,
) anyerror!void {
    const idx = @backingInt(index);
    const node = program.ast.node(index);

    // Check if this node is a comprehension macro.
    var depth = current_depth;
    if (idx < program.call_resolution.items.len) {
        const res = program.call_resolution.items[idx];
        switch (res) {
            .macro => |m| {
                if (isComprehensionMacro(m)) {
                    depth += 1;
                    if (depth > max_depth) {
                        try report(allocator, result, node.where.start, "comprehension nesting depth {d} exceeds limit of {d}", .{ depth, max_depth });
                        return; // No need to descend further.
                    }
                }
            },
            else => {},
        }
    }

    var children = program.ast.children(index);
    while (children.next()) |child| try walkComprehensionDepth(allocator, program, result, child, depth, max_depth);
}

/// Validate that the total number of AST nodes does not exceed a limit.
pub fn nodeLimitValidator(
    allocator: std.mem.Allocator,
    program: *const Program,
    result: *ValidationResult,
) anyerror!void {
    return nodeLimitValidatorWithLimit(allocator, program, result, default_max_nodes);
}

/// `nodeLimitValidator` with another limit.
pub fn nodeLimit(comptime limit: u32) Validator {
    return struct {
        fn run(allocator: std.mem.Allocator, program: *const Program, result: *ValidationResult) anyerror!void {
            return nodeLimitValidatorWithLimit(allocator, program, result, limit);
        }
    }.run;
}

/// Counts the nodes of the tree. A node that a macro dropped, or that an
/// optimization replaced, is not part of it.
pub fn nodeLimitValidatorWithLimit(
    allocator: std.mem.Allocator,
    program: *const Program,
    result: *ValidationResult,
    max_nodes: u32,
) anyerror!void {
    const root = program.ast.root orelse return;
    const count = countNodes(&program.ast, root);
    if (count > max_nodes) {
        try report(allocator, result, 0, "expression has {d} nodes, exceeding limit of {d}", .{ count, max_nodes });
    }
}

fn countNodes(tree: *const ast.Ast, index: ast.Index) u32 {
    var count: u32 = 1;
    var children = tree.children(index);
    while (children.next()) |child| count += countNodes(tree, child);
    return count;
}

/// Reports each list whose elements, and each map whose keys or values, do not
/// have one static type. An optional element counts with its inner type. The
/// literals in the arguments of a `format` call are exempt, and so are the
/// slots of a `cel.block`.
pub fn homogeneousLiterals(
    allocator: std.mem.Allocator,
    program: *const Program,
    result: *ValidationResult,
) anyerror!void {
    if (program.ast.root) |root| try walkLiterals(allocator, program, result, root);
}

fn walkLiterals(
    allocator: std.mem.Allocator,
    program: *const Program,
    result: *ValidationResult,
    index: ast.Index,
) std.mem.Allocator.Error!void {
    const tree = &program.ast;
    switch (tree.node(index).data) {
        .list => |range| {
            var expected: ?types.TypeRef = null;
            for (tree.list_items.items[range.start..][0..range.len]) |item| {
                if (try expectType(allocator, program, result, &expected, item.value, item.optional)) break;
            }
        },
        .map => |range| {
            var key: ?types.TypeRef = null;
            var val: ?types.TypeRef = null;
            for (tree.map_entries.items[range.start..][0..range.len]) |entry| {
                _ = try expectType(allocator, program, result, &key, entry.key, false);
                _ = try expectType(allocator, program, result, &val, entry.value, entry.optional);
            }
        },
        .receiver_call => |call| {
            if (std.mem.eql(u8, tree.strings.get(call.name), "format")) return walkLiterals(allocator, program, result, call.target);
        },
        .call => |call| {
            if (call.name.segments.len == 1 and
                std.mem.eql(u8, tree.strings.get(tree.name_segments.items[call.name.segments.start]), "format")) return;
        },
        else => {},
    }
    // The list of a block is no value: its items are bindings.
    const slots = blockSlots(program, index);
    var children = tree.children(index);
    while (children.next()) |child| {
        if (child == slots) {
            var items = tree.children(child);
            while (items.next()) |item| try walkLiterals(allocator, program, result, item);
        } else try walkLiterals(allocator, program, result, child);
    }
}

/// The list that names the slots of `index`, when it is a `cel.block`.
fn blockSlots(program: *const Program, index: ast.Index) ?ast.Index {
    const resolution = program.call_resolution.items[@backingInt(index)];
    if (resolution != .macro or resolution.macro != .block) return null;
    const args = switch (program.ast.node(index).data) {
        .call => |call| call.args,
        .receiver_call => |call| call.args,
        else => return null,
    };
    return program.ast.expr_ranges.items[args.start];
}

/// Reports the node when its type is not `expected`, which the first one sets.
fn expectType(
    allocator: std.mem.Allocator,
    program: *const Program,
    result: *ValidationResult,
    expected: *?types.TypeRef,
    index: ast.Index,
    optional: bool,
) std.mem.Allocator.Error!bool {
    var ty = program.nodeType(index);
    if (optional) switch (program.typeSpec(ty)) {
        .abstract => |abstract_ty| if (std.mem.eql(u8, abstract_ty.name, "optional_type") and abstract_ty.params.len == 1) {
            ty = abstract_ty.params[0];
        },
        else => {},
    };
    const wanted = expected.* orelse {
        expected.* = ty;
        return false;
    };
    if (wanted == ty) return false;
    const wanted_name = try program.formatType(allocator, wanted);
    defer allocator.free(wanted_name);
    const found_name = try program.formatType(allocator, ty);
    defer allocator.free(found_name);
    try report(allocator, result, program.ast.node(index).where.start, "expected type '{s}' but found '{s}'", .{ wanted_name, found_name });
    return true;
}

/// Validate that the literal patterns of `matches` calls are valid for the
/// engine that each call resolved to.
pub fn regexValidator(
    allocator: std.mem.Allocator,
    program: *const Program,
    result: *ValidationResult,
) anyerror!void {
    for (program.call_resolution.items, program.ast.nodes.items) |resolution, node| {
        const function = switch (resolution) {
            .dynamic => |dynamic| program.env.dynamicFunctionAt(dynamic.ref),
            else => continue,
        };
        if (!std.mem.eql(u8, function.name, "matches")) continue;
        const precompile = function.precompile orelse continue;

        // The arguments as `precompileArguments` hands them to `prepare`. The
        // pattern is the second one of `s.matches(p)` and `matches(s, p)`.
        var buffer: [16]?value_mod.Value = undefined;
        var count: usize = 0;
        if (!optimize.gatherArgs(program, node, &buffer, &count) or count < 2) continue;
        const pattern = switch (buffer[1] orelse continue) {
            .string => |text| text,
            else => continue,
        };

        const prepared = precompile.prepare(allocator, buffer[0..count]) catch |err| {
            if (err == error.Skip) continue;
            if (env.isResourceError(err)) return err;
            const message = try std.fmt.allocPrint(allocator, "invalid regex pattern: \"{s}\"", .{pattern});
            errdefer allocator.free(message);
            try result.issues.append(allocator, .{
                .message = message,
                .offset = node.where.start,
                .severity = .err,
                .owned = true,
            });
            continue;
        };
        precompile.destroy(allocator, prepared);
    }
}

/// Validate that duration() and timestamp() calls with string literal
/// arguments use valid formats.
pub fn timeLiteralValidator(
    allocator: std.mem.Allocator,
    program: *const Program,
    result: *ValidationResult,
) anyerror!void {
    if (program.ast.root) |root| try walkTimeLiterals(allocator, program, result, root);
}

/// Walks the tree, which leaves out an argument that a macro dropped. A call is
/// judged by the function that it resolved to: under its name there can be one
/// of the host, through a container or an abbreviation.
fn walkTimeLiterals(
    allocator: std.mem.Allocator,
    program: *const Program,
    result: *ValidationResult,
    index: ast.Index,
) std.mem.Allocator.Error!void {
    var children = program.ast.children(index);
    while (children.next()) |child| try walkTimeLiterals(allocator, program, result, child);

    const node = program.ast.node(index);
    const resolution = program.call_resolution.items[@backingInt(index)];
    if (node.data != .call or node.data.call.args.len < 1 or resolution != .dynamic) return;
    const literal = switch (program.ast.node(program.ast.expr_ranges.items[node.data.call.args.start]).data) {
        .literal_string => |id| program.ast.strings.get(id),
        else => return,
    };
    const implementation = program.env.dynamicFunctionAt(resolution.dynamic.ref).implementation;
    if (implementation == &stdlib.evalDuration) {
        _ = cel_time.parseDuration(literal) catch {
            try report(allocator, result, node.where.start, "invalid duration literal: \"{s}\"", .{literal});
        };
    } else if (implementation == &stdlib.evalTimestamp) {
        _ = cel_time.parseTimestamp(literal) catch {
            try report(allocator, result, node.where.start, "invalid timestamp literal: \"{s}\"", .{literal});
        };
    }
}

// ---------------------------------------------------------------------------
// Default validation
// ---------------------------------------------------------------------------

pub fn validateDefault(
    allocator: std.mem.Allocator,
    program: *const Program,
) !ValidationResult {
    return validate(allocator, program, &.{
        comprehensionDepthValidator,
        nodeLimitValidator,
        regexValidator,
    });
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const compile_mod = @import("../compiler/compile.zig");
const Env = @import("../env/env.zig").Env;

fn compileExpr(allocator: std.mem.Allocator, environment: *Env, expr: []const u8) !Program {
    return compile_mod.compile(allocator, environment, expr);
}

test "node count validation" {
    var environment = try Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const cases = [_]struct { expr: []const u8, max_nodes: u32, has_errors: bool }{
        .{ .expr = "1", .max_nodes = 10, .has_errors = false },
        .{ .expr = "1 + 2 + 3 + 4 + 5", .max_nodes = 3, .has_errors = true },
        .{ .expr = "1 + 2", .max_nodes = 100, .has_errors = false },
        .{ .expr = "1 + 2", .max_nodes = 3, .has_errors = false },
        .{ .expr = "1 + 2 + 3", .max_nodes = 2, .has_errors = true },
        .{ .expr = "true", .max_nodes = 1, .has_errors = false },
        .{ .expr = "true && false", .max_nodes = 2, .has_errors = true },
        .{ .expr = "'hello'", .max_nodes = 1, .has_errors = false },
        .{ .expr = "'hello' + ' ' + 'world'", .max_nodes = 2, .has_errors = true },
        .{ .expr = "1", .max_nodes = 0, .has_errors = true },
    };
    for (cases) |case| {
        var prog = try compileExpr(std.testing.allocator, &environment, case.expr);
        defer prog.deinit();
        var result = ValidationResult{ .issues = .empty, .allocator = std.testing.allocator };
        defer result.deinit();
        try nodeLimitValidatorWithLimit(std.testing.allocator, &prog, &result, case.max_nodes);
        try std.testing.expectEqual(case.has_errors, result.hasErrors());
    }
}

test "comprehension depth validation" {
    var environment = try Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    try environment.addVarTyped("xs", try environment.types.listOf(b.int_type));
    try environment.addVarTyped("ys", try environment.types.listOf(b.int_type));
    try environment.addVarTyped("zs", try environment.types.listOf(b.int_type));
    try environment.addVarTyped("ws", try environment.types.listOf(b.int_type));
    try environment.addVarTyped("vs", try environment.types.listOf(b.int_type));

    const cases = [_]struct { expr: []const u8, max_depth: u32, has_errors: bool }{
        // No comprehension.
        .{ .expr = "1 + 2", .max_depth = 1, .has_errors = false },
        // Single level — within limit.
        .{ .expr = "xs.all(x, x > 0)", .max_depth = 1, .has_errors = false },
        // Single level — within larger limit.
        .{ .expr = "xs.exists(x, x > 0)", .max_depth = 4, .has_errors = false },
        // Two levels — within limit.
        .{ .expr = "xs.all(x, ys.all(y, true))", .max_depth = 2, .has_errors = false },
        // Two levels — exceeds limit of 1.
        .{ .expr = "xs.all(x, ys.all(y, true))", .max_depth = 1, .has_errors = true },
        // Three levels — exceeds limit of 2.
        .{ .expr = "xs.all(x, ys.all(y, zs.all(z, true)))", .max_depth = 2, .has_errors = true },
        // Filter is also a comprehension.
        .{ .expr = "xs.filter(x, x > 0)", .max_depth = 1, .has_errors = false },
        // Map is also a comprehension.
        .{ .expr = "xs.map(x, x + 1)", .max_depth = 1, .has_errors = false },
        // exists_one is a comprehension.
        .{ .expr = "xs.exists_one(x, x > 0)", .max_depth = 1, .has_errors = false },
        // Default limit (4) — 4 levels should be fine.
        .{ .expr = "xs.all(x, ys.all(y, zs.all(z, ws.all(w, true))))", .max_depth = 4, .has_errors = false },
        // 5 levels exceeds default limit of 4.
        .{ .expr = "xs.all(x, ys.all(y, zs.all(z, ws.all(w, vs.all(v, true)))))", .max_depth = 4, .has_errors = true },
    };
    for (cases) |case| {
        var prog = try compileExpr(std.testing.allocator, &environment, case.expr);
        defer prog.deinit();
        var result = ValidationResult{ .issues = .empty, .allocator = std.testing.allocator };
        defer result.deinit();
        try comprehensionDepthValidatorWithLimit(std.testing.allocator, &prog, &result, case.max_depth);
        try std.testing.expectEqual(case.has_errors, result.hasErrors());
    }
}

test "regex pattern validation" {
    var environment = try Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const cases = [_]struct { expr: []const u8, has_errors: bool }{
        // Valid patterns.
        .{ .expr = "'hello'.matches('hello')", .has_errors = false },
        .{ .expr = "'hello'.matches('h.*o')", .has_errors = false },
        .{ .expr = "'test'.matches('a+')", .has_errors = false },
        .{ .expr = "'test'.matches('(a|b)+')", .has_errors = false },
        .{ .expr = "'test'.matches('')", .has_errors = false },
        .{ .expr = "'test'.matches('a{3}')", .has_errors = false },
        // Invalid patterns.
        .{ .expr = "'test'.matches('(abc')", .has_errors = true },
        .{ .expr = "'test'.matches('abc)')", .has_errors = true },
        .{ .expr = "'test'.matches('\\\\')", .has_errors = true },
        .{ .expr = "'test'.matches('a{}')", .has_errors = true },
        .{ .expr = "'test'.matches('a{3,1}')", .has_errors = true },
    };
    for (cases) |case| {
        var prog = try compileExpr(std.testing.allocator, &environment, case.expr);
        defer prog.deinit();
        var result = ValidationResult{ .issues = .empty, .allocator = std.testing.allocator };
        defer result.deinit();
        try regexValidator(std.testing.allocator, &prog, &result);
        try std.testing.expectEqual(case.has_errors, result.hasErrors());
    }
}

test "duration literal validation" {
    var environment = try Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const cases = [_]struct { expr: []const u8, has_errors: bool }{
        // Valid durations.
        .{ .expr = "duration('1s')", .has_errors = false },
        .{ .expr = "duration('500ms')", .has_errors = false },
        .{ .expr = "duration('1h30m')", .has_errors = false },
        .{ .expr = "duration('0')", .has_errors = false },
        .{ .expr = "duration('-1s')", .has_errors = false },
        // Invalid durations.
        .{ .expr = "duration('bogus')", .has_errors = true },
        .{ .expr = "duration('')", .has_errors = true },
        .{ .expr = "duration('abc123')", .has_errors = true },
    };
    for (cases) |case| {
        var prog = try compileExpr(std.testing.allocator, &environment, case.expr);
        defer prog.deinit();
        var result = ValidationResult{ .issues = .empty, .allocator = std.testing.allocator };
        defer result.deinit();
        try timeLiteralValidator(std.testing.allocator, &prog, &result);
        try std.testing.expectEqual(case.has_errors, result.hasErrors());
    }
}

test "timestamp literal validation" {
    var environment = try Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const cases = [_]struct { expr: []const u8, has_errors: bool }{
        // Valid timestamps.
        .{ .expr = "timestamp('2023-01-01T00:00:00Z')", .has_errors = false },
        .{ .expr = "timestamp('2023-06-15T12:30:00Z')", .has_errors = false },
        .{ .expr = "timestamp('2023-01-01T00:00:00+00:00')", .has_errors = false },
        // Invalid timestamps.
        .{ .expr = "timestamp('not-a-timestamp')", .has_errors = true },
        .{ .expr = "timestamp('')", .has_errors = true },
        .{ .expr = "timestamp('2023')", .has_errors = true },
        .{ .expr = "timestamp('12:00:00')", .has_errors = true },
    };
    for (cases) |case| {
        var prog = try compileExpr(std.testing.allocator, &environment, case.expr);
        defer prog.deinit();
        var result = ValidationResult{ .issues = .empty, .allocator = std.testing.allocator };
        defer result.deinit();
        try timeLiteralValidator(std.testing.allocator, &prog, &result);
        try std.testing.expectEqual(case.has_errors, result.hasErrors());
    }
}

test "validate runs multiple validators" {
    var environment = try Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var prog = try compileExpr(std.testing.allocator, &environment, "1 + 2");
    defer prog.deinit();

    // Both validators should run without issues.
    var result = try validate(std.testing.allocator, &prog, &.{
        nodeLimitValidator,
        regexValidator,
    });
    defer result.deinit();
    try std.testing.expect(!result.hasErrors());
}

test "validateDefault runs without errors on simple expressions" {
    var environment = try Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const cases = [_][]const u8{
        "1 + 2",
        "true",
        "'hello'",
        "1 == 2",
    };
    for (cases) |expr| {
        var prog = try compileExpr(std.testing.allocator, &environment, expr);
        defer prog.deinit();
        var result = try validateDefault(std.testing.allocator, &prog);
        defer result.deinit();
        try std.testing.expect(!result.hasErrors());
    }
}

test "ValidationResult.hasErrors distinguishes severity" {
    var result = ValidationResult{
        .issues = .empty,
        .allocator = std.testing.allocator,
    };
    defer result.deinit();

    // Empty — no errors.
    try std.testing.expect(!result.hasErrors());

    // Warning only — no errors.
    try result.issues.append(std.testing.allocator, .{
        .message = "just a warning",
        .offset = 0,
        .severity = .warning,
    });
    try std.testing.expect(!result.hasErrors());

    // Add an error — now has errors.
    try result.issues.append(std.testing.allocator, .{
        .message = "an error",
        .offset = 0,
        .severity = .err,
    });
    try std.testing.expect(result.hasErrors());
}
