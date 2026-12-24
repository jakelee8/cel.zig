//! The two engines of `matches`: Go's answers, which engine a call gets, and
//! what bounds the `cel.re2` engine.

const std = @import("std");
const cel = @import("../cel.zig");
const cel_regex = @import("cel_regex.zig");
const corpus = @import("regex_corpus.zig");
const re2 = @import("re2/regexp.zig");
const limits = @import("../eval/limits.zig");
const cpu_time = @import("../util/cpu_time.zig");

const gpa = std.testing.allocator;

/// Whether the small engine may accept what Go rejects: it takes counts whose
/// product is above 1000.
fn smallAcceptsMore(rejection: []const u8) bool {
    return std.mem.eql(u8, rejection, "invalid repeat count");
}

/// Whether `pattern` holds a count with a leading zero, which Go reads as
/// literal text and the small engine as a count.
fn hasLeadingZeroCount(pattern: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, pattern, from, "{0")) |at| : (from = at + 1) {
        if (at + 2 < pattern.len and std.ascii.isDigit(pattern[at + 2])) return true;
    }
    return false;
}

test "both engines answer as Go does, and the small one rejects what it lacks" {
    var scratch = re2.Scratch.init(gpa);
    defer scratch.deinit();
    var small_compared: usize = 0;
    for (corpus.cases) |case| {
        errdefer std.debug.print("pattern {x} text {x}\n", .{ case.pattern, case.text });
        const small = cel_regex.matches(gpa, case.text, case.pattern);
        const groups = case.groups orelse {
            try std.testing.expect(std.meta.isError(re2.compile(gpa, case.pattern)));
            if (!smallAcceptsMore(case.rejection)) try std.testing.expectError(error.InvalidPattern, small);
            continue;
        };
        var regexp = try re2.compile(gpa, case.pattern);
        defer regexp.deinit();
        try std.testing.expectEqual(groups, regexp.numSubexp());
        try std.testing.expectEqual(case.all.len != 0, try regexp.matchScratch(&scratch, case.text));
        var found = try regexp.matchesScratch(&scratch, case.text, -1);
        defer found.deinit();
        var at: usize = 0;
        while (try found.next()) |match| : (at += match.len) {
            try std.testing.expect(at + match.len <= case.all.len);
            try std.testing.expectEqualSlices(i64, case.all[at..][0..match.len], match);
        }
        try std.testing.expectEqual(case.all.len, at);

        // The small engine rejects a pattern or a text, or answers as Go does.
        const answer = small catch |err| switch (err) {
            error.InvalidPattern => continue,
            error.OutOfMemory => return err,
        };
        if (hasLeadingZeroCount(case.pattern)) continue;
        try std.testing.expectEqual(case.all.len != 0, answer);
        small_compared += 1;
    }
    try std.testing.expect(small_compared >= 500);
}

fn repeated(comptime unit: []const u8, comptime count: usize) *const [unit.len * count]u8 {
    const units: [count][unit.len]u8 = @splat(unit[0..unit.len].*);
    return @ptrCast(&units);
}

/// An environment with `libraries` and the string variables `s` and `p`.
fn environmentWith(libraries: []const cel.Library) !cel.Env {
    var environment = try cel.Env.initDefault(gpa);
    errdefer environment.deinit();
    for (libraries) |library| try environment.addLibrary(library);
    try environment.addVarTyped("s", environment.types.builtins.string_type);
    try environment.addVarTyped("p", environment.types.builtins.string_type);
    return environment;
}

fn run(program: *const cel.Program, s: []const u8, p: []const u8, options: cel.EvalOptions) !cel.Value {
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.putString("s", s);
    try activation.putString("p", p);
    return cel.evaluate(gpa, program, &activation, options);
}

fn expectValue(environment: *cel.Env, source: []const u8, expected: cel.Value) !void {
    errdefer std.debug.print("expression {s}\n", .{source});
    var program = try cel.compile(gpa, environment, source);
    defer program.deinit();
    var result = try run(&program, "", "", .{});
    defer result.deinit(gpa);
    try std.testing.expect(result.eql(expected));
}

test "cel.re2 and cel.regex give matches the RE2 syntax, the standard library does not" {
    var small = try environmentWith(&.{});
    defer small.deinit();
    for ([_]cel.Library{ cel.re2, cel.regex }) |library| {
        var environment = try environmentWith(&.{library});
        defer environment.deinit();
        for ([_][]const u8{ "'é'.matches('\\\\pL')", "matches('é', '\\\\pL')", "'é'.matches('(?i)É')", "!matches('a', '\\\\pN')" }) |source| {
            try expectValue(&environment, source, .{ .bool = true });
            inline for (.{ cel.compile, cel.compileOptimized }) |compile| {
                var program = try compile(gpa, &small, source);
                defer program.deinit();
                try std.testing.expectError(error.TypeMismatch, run(&program, "", "", .{}));
            }
        }
    }
    try expectValue(&small, "matches('abc', 'a.c') && 'abc'.matches('b') && !'ac'.matches('a.c')", .{ .bool = true });
}

test "an unchecked compile reaches both forms of matches" {
    inline for (.{ &.{}, &.{cel.re2} }) |libraries| {
        var environment = try environmentWith(libraries);
        defer environment.deinit();
        var program = try cel.compileUnchecked(gpa, &environment, "'ab'.matches('b') && matches('ab', 'a')");
        defer program.deinit();
        var result = try run(&program, "", "", .{});
        defer result.deinit(gpa);
        try std.testing.expect(result.bool);
    }
}

test "a program keeps the engine that it was compiled with" {
    var environment = try environmentWith(&.{});
    defer environment.deinit();
    var before = try cel.compileOptimized(gpa, &environment, "s.matches('\\\\pL')");
    defer before.deinit();
    var dynamic = try cel.compile(gpa, &environment, "s.matches(p)");
    defer dynamic.deinit();
    try environment.addLibrary(cel.re2);
    var after = try cel.compile(gpa, &environment, "s.matches(p)");
    defer after.deinit();

    try std.testing.expectError(error.TypeMismatch, run(&before, "é", "", .{}));
    try std.testing.expectError(error.TypeMismatch, run(&dynamic, "é", "\\pL", .{}));
    var result = try run(&after, "é", "\\pL", .{});
    defer result.deinit(gpa);
    try std.testing.expect(result.bool);
}

test "parent and child get the engine in each order of install and compile" {
    const Order = enum { parent_first, parent_after_child, child_first, child_after_compile };
    for (std.enums.values(Order)) |order| {
        errdefer std.debug.print("order {t}\n", .{order});
        var parent = try environmentWith(&.{});
        defer parent.deinit();
        if (order == .parent_first) try parent.addLibrary(cel.re2);
        var child = try parent.extend(gpa);
        defer child.deinit();
        if (order == .child_first) try child.addLibrary(cel.re2);
        // A compile installs the standard library in the child.
        if (order == .parent_after_child or order == .child_after_compile) {
            try expectValue(&child, "'a'.matches('a')", .{ .bool = true });
        }
        if (order == .parent_after_child) try parent.addLibrary(cel.re2);
        if (order == .child_after_compile) try child.addLibrary(cel.re2);
        try expectValue(&child, "'é'.matches('\\\\pL') && matches('é', '\\\\pL')", .{ .bool = true });
    }
}

fn sevenOfStrings(environment: *const cel.Env, params: []const cel.TypeRef) ?cel.TypeRef {
    const t = environment.types.builtins;
    if (params.len != 2 or params[0] != t.string_type or params[1] != t.string_type) return null;
    return t.int_type;
}

fn seven(_: std.mem.Allocator, _: []const cel.Value) cel.env.EvalError!cel.Value {
    return .{ .int = 7 };
}

test "a host matches is in front of both engines in every order" {
    for ([_]bool{ false, true }) |static| {
        for ([_]bool{ false, true }) |host_first| {
            for ([_][]const u8{ "matches", "acme.matches" }) |name| {
                errdefer std.debug.print("static {} host first {} name {s}\n", .{ static, host_first, name });
                var environment = try environmentWith(&.{});
                defer environment.deinit();
                if (std.mem.startsWith(u8, name, "acme.")) try environment.setContainer("acme");
                const t = environment.types.builtins;
                if (!host_first) try environment.addLibrary(cel.regex);
                if (static) {
                    _ = try environment.addFunction(name, false, &.{ t.string_type, t.string_type }, t.int_type, seven);
                } else {
                    _ = try environment.addDynamicFunction(name, false, sevenOfStrings, seven);
                }
                if (host_first) try environment.addLibrary(cel.regex);
                try expectValue(&environment, "matches('a', 'b')", .{ .int = 7 });
            }
        }
        // A receiver function, declared in the parent of the environment that
        // has the library.
        var parent = try environmentWith(&.{});
        defer parent.deinit();
        const t = parent.types.builtins;
        if (static) {
            _ = try parent.addFunction("matches", true, &.{ t.string_type, t.string_type }, t.int_type, seven);
        } else {
            _ = try parent.addDynamicFunction("matches", true, sevenOfStrings, seven);
        }
        var child = try parent.extend(gpa);
        defer child.deinit();
        try child.addLibrary(cel.regex);
        try expectValue(&child, "'a'.matches('b')", .{ .int = 7 });
    }
}

test "the attack patterns of the small engine finish on cel.re2" {
    const text = repeated("a", 10_000);
    var meter = limits.Meter.init(gpa, .{ .budget = 1 << 20 }).?;
    const allocator = meter.allocator();
    var scratch = re2.Scratch.init(allocator);
    defer scratch.deinit();
    for ([_]struct { pattern: []const u8, text: []const u8, match: bool }{
        .{ .pattern = "(a*)*", .text = text, .match = true },
        .{ .pattern = "(a|a)*b", .text = text, .match = false },
        .{ .pattern = "(a+)+$", .text = text, .match = true },
        .{ .pattern = "(a+)+$", .text = text ++ "!", .match = false },
    }) |case| {
        var regexp = try re2.compile(allocator, case.pattern);
        defer regexp.deinit();
        try std.testing.expectEqual(case.match, try regexp.matchScratch(&scratch, case.text));
    }
    // The thread has too little stack for a recursion over the openings.
    inline for (.{ "(", "(?:", "(?i:", "(?P<n>" }) |opening| {
        var failure: ?anyerror = null;
        const thread = try std.Thread.spawn(.{ .stack_size = 512 << 10 }, compileAndMatch, .{ repeated(opening, 10_000), &failure });
        thread.join();
        try std.testing.expect(failure != null);
    }
    for ([_][]const u8{
        "((a{1000}){1000}){1000}",
        "(((((a?){1000}){1000}){1000}){1000}){1000}",
        repeated("a{1000}", 10),
        repeated("a", 10_000),
    }) |pattern| {
        try std.testing.expectError(error.TooLarge, re2.compile(gpa, pattern) catch |err| switch (err) {
            error.InvalidRepeatSize => error.TooLarge,
            else => err,
        });
    }
    // 10,000 instructions, of which two are `fail` and `match`.
    var largest = try re2.compile(gpa, repeated("a{1000}", 9) ++ "a{998}");
    defer largest.deinit();
    try std.testing.expectEqual(10_000, largest.prog.insts.len);
    try std.testing.expectError(error.TooLarge, re2.compile(gpa, repeated("a{1000}", 9) ++ "a{999}"));
}

test "the one-pass analysis gives up where its tables would multiply a class" {
    var scratch = re2.Scratch.init(gpa);
    defer scratch.deinit();
    // Each of the capture instructions before the class would copy its ranges.
    const groups = repeated("(", 10) ++ "\\pL" ++ repeated(")", 10);
    for ([_]struct { pattern: []const u8, letters: usize, one_pass: bool }{
        .{ .pattern = "^" ++ groups ++ "$", .letters = 1, .one_pass = true },
        .{ .pattern = "^(?:" ++ groups ++ "){40}$", .letters = 40, .one_pass = false },
    }) |case| {
        var regexp = try re2.compile(gpa, case.pattern);
        defer regexp.deinit();
        try std.testing.expectEqual(case.one_pass, regexp.onepass != null);
        const text = repeated("é", 40)[0 .. case.letters * "é".len];
        try std.testing.expect(try regexp.matchScratch(&scratch, text));
        try std.testing.expect(!try regexp.matchScratch(&scratch, text[0 .. text.len - "é".len]));
    }
}

test "a pattern of many `[:` without `:]` compiles in linear time" {
    var times: [2]u64 = undefined;
    for (&times, [_]usize{ 9_000, 90_000 }) |*time, count| {
        const pattern = try gpa.alloc(u8, 2 * count + 3);
        defer gpa.free(pattern);
        for (0..count) |i| pattern[1 + 2 * i ..][0..2].* = "[:".*;
        pattern[0] = '[';
        pattern[pattern.len - 2 ..][0..2].* = "x]".*;
        time.* = std.math.maxInt(u64);
        for (0..3) |_| {
            const start = cpu_time.threadNanoseconds();
            var regexp = try re2.compile(gpa, pattern);
            time.* = @min(time.*, cpu_time.threadNanoseconds() - start);
            regexp.deinit();
        }
    }
    // Ten times the length: 10 times the time when linear, 100 when not.
    try std.testing.expect(times[1] < 30 * times[0]);
}

fn compileAndMatch(pattern: []const u8, failure: *?anyerror) void {
    var regexp = re2.compile(std.heap.page_allocator, pattern) catch |err| {
        failure.* = err;
        return;
    };
    defer regexp.deinit();
    var scratch = re2.Scratch.init(std.heap.page_allocator);
    defer scratch.deinit();
    if (regexp.matchScratch(&scratch, "a")) |_| {} else |err| failure.* = err;
}

/// Patterns with a tree of the height `height`: nested groups, nested repeats
/// and both, around one letter.
fn highPatterns(comptime height: usize) [3][]const u8 {
    const levels = height - 1;
    return comptime .{
        // A capture group is one level.
        repeated("(", levels) ++ "a" ++ repeated(")", levels),
        // A repeat is one level, and a group that does not capture none.
        repeated("(?:", levels) ++ "a" ++ repeated(")*)+", levels / 2) ++ repeated(")*", levels % 2),
        // A concatenation in a capture group under a repeat: three levels.
        repeated("(b", levels / 3) ++ repeated("(", levels % 3) ++ "a" ++ repeated(")", levels % 3) ++ repeated("){1,1}", levels / 3),
    };
}

test "cel.re2 refuses a pattern whose tree is higher than 250" {
    for (highPatterns(250)) |pattern| {
        errdefer std.debug.print("pattern {s}\n", .{pattern});
        var regexp = try re2.compile(gpa, pattern);
        regexp.deinit();
    }
    for (highPatterns(251)) |pattern| {
        errdefer std.debug.print("pattern {s}\n", .{pattern});
        try std.testing.expectError(error.NestingDepth, re2.compile(gpa, pattern));
    }
}

test "the deepest patterns of cel.re2 compile within a bounded stack" {
    const deepest = highPatterns(250) ++ [_][]const u8{
        // A counted repeat makes a tree as deep as its count, and a chain of
        // empty instructions is as long as the program.
        "a{0,1000}",
        repeated("(", 248) ++ "a{0,1000}" ++ repeated(")", 248),
        "^" ++ repeated("()", 300) ++ "a$",
    };
    for (deepest) |pattern| {
        errdefer std.debug.print("pattern {s}\n", .{pattern});
        var failure: ?anyerror = null;
        const thread = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, compileAndMatch, .{ pattern, &failure });
        thread.join();
        try std.testing.expectEqual(null, failure);
    }
}

test "budget, deadline and cancel stop each search loop of cel.re2" {
    var cancelled: std.atomic.Value(bool) = .init(true);
    const long = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(long);
    @memset(long, 'a');

    const Loop = struct { pattern: []const u8, text: []const u8, one_pass: bool };
    for ([_]Loop{
        .{ .pattern = "^a*b$", .text = long, .one_pass = true },
        // A short text of a small program goes to the backtracker.
        .{ .pattern = "(a|a)*b", .text = long[0..10_000], .one_pass = false },
        // A long one goes to the Pike VM.
        .{ .pattern = "(a|a)*b", .text = long, .one_pass = false },
    }) |loop| {
        var regexp = try re2.compile(gpa, loop.pattern);
        defer regexp.deinit();
        try std.testing.expectEqual(loop.one_pass, regexp.onepass != null);

        var meter = limits.Meter.init(gpa, .{ .budget = std.math.maxInt(u64) }).?;
        var scratch = re2.Scratch.init(meter.allocator());
        defer scratch.deinit();
        // The first search allocates the storage of the engine, so that the
        // next ones charge in their loops alone.
        const start = meter.spent;
        try std.testing.expect(!try regexp.matchScratch(&scratch, loop.text));
        const steps = meter.spent - start;
        // At least one step for each byte.
        try std.testing.expect(steps >= loop.text.len * limits.step);

        meter.limit = meter.spent + steps / 2;
        meter.check_at = 0;
        try std.testing.expectError(error.CostBudgetExceeded, regexp.matchScratch(&scratch, loop.text));

        meter = limits.Meter.init(meter.child, .{ .deadline_ns = 0 }).?;
        try std.testing.expectError(error.DeadlineExceeded, regexp.matchScratch(&scratch, loop.text));

        meter = limits.Meter.init(meter.child, .{ .cancel = &cancelled }).?;
        try std.testing.expectError(error.Cancelled, regexp.matchScratch(&scratch, loop.text));
    }
}

test "a pattern above the limits of cel.re2 is refused before its work" {
    const patterns = [_][]const u8{
        "(?i)" ++ repeated("[b-\u{1E942}]", 1000),
        repeated("a{1000}", 3000),
    };
    var environment = try environmentWith(&.{cel.re2});
    defer environment.deinit();
    for (patterns) |pattern| {
        const source = try std.mem.concat(gpa, u8, &.{ "'x'.matches('", pattern, "')" });
        defer gpa.free(source);
        // Without the limits, a compile of either pattern allocates over
        // 24 MB: a range for each code point, or an instruction for each repeat.
        const bound = 8 << 20;

        var program = try cel.compile(gpa, &environment, source);
        defer program.deinit();
        var counting = std.testing.FailingAllocator.init(gpa, .{});
        var activation = cel.Activation.init(gpa);
        defer activation.deinit();
        try std.testing.expectError(error.TypeMismatch, cel.evaluate(counting.allocator(), &program, &activation, .{}));
        try std.testing.expect(counting.allocated_bytes < bound);

        counting = std.testing.FailingAllocator.init(gpa, .{});
        var optimized = try cel.compileOptimized(counting.allocator(), &environment, source);
        defer optimized.deinit();
        try std.testing.expect(counting.allocated_bytes < bound);
        try std.testing.expectError(error.TypeMismatch, run(&optimized, "", "", .{}));

        counting = std.testing.FailingAllocator.init(gpa, .{});
        var issues = try cel.checker.validate.validate(counting.allocator(), &program, &.{cel.checker.validate.regexValidator});
        defer issues.deinit();
        try std.testing.expect(issues.hasErrors());
        try std.testing.expect(counting.allocated_bytes < bound);
    }
}

test "regexValidator accepts what the engine of the call accepts" {
    var small = try environmentWith(&.{});
    defer small.deinit();
    var large = try environmentWith(&.{cel.re2});
    defer large.deinit();
    for ([_]struct { environment: *cel.Env, issues: usize }{
        .{ .environment = &small, .issues = 3 },
        .{ .environment = &large, .issues = 1 },
    }) |case| {
        var program = try cel.compile(gpa, case.environment, "s.matches('\\\\pL') || matches(s, '\\\\pL') || matches(s, '(')");
        defer program.deinit();
        var issues = try cel.checker.validate.validate(gpa, &program, &.{cel.checker.validate.regexValidator});
        defer issues.deinit();
        try std.testing.expectEqual(case.issues, issues.issues.items.len);
    }
}

/// A precompile of a host `matches` with flags, which fails on the flag `?`.
fn prepareFlags(allocator: std.mem.Allocator, args: []const ?cel.Value) anyerror!*anyopaque {
    if (args.len != 3) return error.TestUnexpectedResult;
    const flags = args[2] orelse return error.Skip;
    if (std.mem.eql(u8, flags.string, "?")) return error.InvalidFlags;
    return @ptrCast(try allocator.create(u8));
}

fn evalFlags(_: std.mem.Allocator, _: *anyopaque, _: []const cel.Value) cel.env.EvalError!cel.Value {
    return .{ .bool = true };
}

fn destroyFlags(allocator: std.mem.Allocator, ctx: *anyopaque) void {
    allocator.destroy(@as(*u8, @ptrCast(ctx)));
}

fn boolOfThree(environment: *const cel.Env, params: []const cel.TypeRef) ?cel.TypeRef {
    return if (params.len == 3) environment.types.builtins.bool_type else null;
}

fn trueOfThree(_: std.mem.Allocator, _: []const cel.Value) cel.env.EvalError!cel.Value {
    return .{ .bool = true };
}

test "regexValidator hands a host matches every argument of its call" {
    var environment = try environmentWith(&.{});
    defer environment.deinit();
    _ = try environment.addDynamicFunctionEx("matches", true, boolOfThree, trueOfThree, .{
        .prepare = prepareFlags,
        .eval = evalFlags,
        .destroy = destroyFlags,
    });
    for ([_]struct { source: []const u8, issues: usize }{
        // The pattern is the second argument of `prepare`, not the last.
        .{ .source = "s.matches('(', 'i')", .issues = 0 },
        .{ .source = "s.matches('b', '?')", .issues = 1 },
        .{ .source = "s.matches(p, '?')", .issues = 0 },
    }) |case| {
        errdefer std.debug.print("expression {s}\n", .{case.source});
        var program = try cel.compile(gpa, &environment, case.source);
        defer program.deinit();
        var issues = try cel.checker.validate.validate(gpa, &program, &.{cel.checker.validate.regexValidator});
        defer issues.deinit();
        try std.testing.expectEqual(case.issues, issues.issues.items.len);
    }
}

fn evaluateMatches(allocator: std.mem.Allocator, program: *const cel.Program, activation: *const cel.Activation) !void {
    var result = try cel.evaluate(allocator, program, activation, .{});
    result.deinit(allocator);
}

fn compileMatches(allocator: std.mem.Allocator, environment: *cel.Env) !void {
    var program = try cel.compileOptimized(allocator, environment, "s.matches('(?i)\\\\pL+[^x](a|b){2,}')");
    program.deinit();
}

test "matches reports each allocation failure of either engine" {
    inline for (.{ &.{}, &.{cel.re2} }, .{ "(?i)[^x]\\W*(a|b){2,}", "(?i)\\pL*[^x]\\W*(a|b){2,}" }) |libraries, pattern| {
        var environment = try environmentWith(libraries);
        defer environment.deinit();
        var activation = cel.Activation.init(gpa);
        defer activation.deinit();
        try activation.putString("s", "abab ab!ab");
        try activation.putString("p", pattern);
        for ([_][]const u8{ "s.matches(p)", "matches(s, p)", "s.matches('(?i)B!')" }) |source| {
            inline for (.{ cel.compile, cel.compileOptimized }) |compile| {
                var program = try compile(gpa, &environment, source);
                defer program.deinit();
                try std.testing.checkAllAllocationFailures(gpa, evaluateMatches, .{ &program, &activation });
            }
        }
    }
    var environment = try environmentWith(&.{cel.re2});
    defer environment.deinit();
    // The standard library is installed outside the failures.
    try cel.prepareEnvironment(&environment);
    try std.testing.checkAllAllocationFailures(gpa, compileMatches, .{&environment});
}
