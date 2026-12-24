//! The `matches` builtin, the `cel.re2` library and the regex extension
//! library. Two engines serve `matches`: `regex_engine.zig`, the small one of
//! the standard library, and `re2/`, which `cel.re2` adds. Only the functions
//! of the two libraries refer to `re2/`, so a program that names neither holds
//! none of it.

const std = @import("std");
const cel_env = @import("../env/env.zig");
const value_mod = @import("../env/value.zig");
const utf8 = @import("../util/utf8.zig");
const engine = @import("regex_engine.zig");
const re2 = @import("re2/regexp.zig");
const stdlib = @import("stdlib.zig");
const alloc_check = @import("../util/alloc_check.zig");
const cpu_time = @import("../util/cpu_time.zig");
const limits = @import("../eval/limits.zig");

const Program = engine.Program;

pub const Error = engine.Error;

/// The error that an expression sees.
pub fn evalError(err: Error) cel_env.EvalError {
    return switch (err) {
        error.InvalidPattern => value_mod.RuntimeError.TypeMismatch,
        error.OutOfMemory => error.OutOfMemory,
    };
}

pub fn matches(allocator: std.mem.Allocator, text: []const u8, pattern_text: []const u8) Error!bool {
    var program = try Program.compile(allocator, pattern_text);
    defer program.deinit(allocator);
    return program.matches(allocator, text);
}

// ---------------------------------------------------------------------------
// Compile-time precompile interface for the matches() builtin.
//
// Allows the optimizer to compile a literal regex pattern once at program
// creation time. The CEL program keeps the compiled `engine.Program` as an
// opaque artifact and every eval call reuses it, skipping re-parsing.
// ---------------------------------------------------------------------------

/// Called at compile time. args[0] is the receiver text (typically
/// runtime data, so usually null). args[1] is the pattern -- if it's
/// a string literal we compile it once and cache the result.
pub fn prepareMatches(allocator: std.mem.Allocator, args: []const ?value_mod.Value) anyerror!*anyopaque {
    if (args.len != 2) return error.Skip;
    const pattern_val = args[1] orelse return error.Skip;
    if (pattern_val != .string) return error.Skip;
    var compiled = try Program.compile(allocator, pattern_val.string);
    errdefer compiled.deinit(allocator);
    const ptr = try allocator.create(Program);
    ptr.* = compiled;
    return @ptrCast(ptr);
}

/// Called at eval time when a precompiled pattern exists. Skips
/// pattern re-parsing and runs the matcher directly.
pub fn evalMatchesPrepared(
    allocator: std.mem.Allocator,
    ctx: *anyopaque,
    args: []const value_mod.Value,
) cel_env.EvalError!value_mod.Value {
    const program: *const Program = @ptrCast(@alignCast(ctx));
    if (args.len < 1 or args[0] != .string) return value_mod.RuntimeError.TypeMismatch;
    const result = program.matches(allocator, args[0].string) catch |err| return evalError(err);
    return .{ .bool = result };
}

/// Called once when the Program is deinit'd.
pub fn destroyMatchesPattern(allocator: std.mem.Allocator, ctx: *anyopaque) void {
    const program: *Program = @ptrCast(@alignCast(ctx));
    program.deinit(allocator);
    allocator.destroy(program);
}

pub const matches_precompile = cel_env.Precompile{
    .prepare = prepareMatches,
    .eval = evalMatchesPrepared,
    .destroy = destroyMatchesPattern,
};

// ---------------------------------------------------------------------------
// The `cel.re2` library
// ---------------------------------------------------------------------------

pub const re2_library = cel_env.Library{
    .name = "cel.lib.ext.re2",
    .pure = true,
    .install = installRe2Library,
};

fn installRe2Library(environment: *cel_env.Env) !void {
    for ([_]bool{ true, false }) |receiver_style| {
        _ = try environment.addRankedFunction("matches", receiver_style, stdlib.matchStringBinaryReceiver, evalRe2Matches, re2_precompile, .engine);
    }
}

const re2_precompile = cel_env.Precompile{
    .prepare = prepareRe2,
    .eval = evalRe2Prepared,
    .destroy = destroyRe2,
};

fn compileRe2(allocator: std.mem.Allocator, pattern: []const u8) Error!re2.Regexp {
    return re2.compile(allocator, pattern) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidPattern,
    };
}

/// The scratch is on the allocator of the function, which carries the limits
/// that the searches charge.
fn re2Matches(allocator: std.mem.Allocator, regexp: *const re2.Regexp, text: []const u8) cel_env.EvalError!value_mod.Value {
    var scratch = re2.Scratch.init(allocator);
    defer scratch.deinit();
    return .{ .bool = try regexp.matchScratch(&scratch, text) };
}

fn evalRe2Matches(allocator: std.mem.Allocator, args: []const value_mod.Value) cel_env.EvalError!value_mod.Value {
    if (args.len != 2 or args[0] != .string or args[1] != .string) return value_mod.RuntimeError.TypeMismatch;
    var regexp = compileRe2(allocator, args[1].string) catch |err| return evalError(err);
    defer regexp.deinit();
    return re2Matches(allocator, &regexp, args[0].string);
}

fn prepareRe2(allocator: std.mem.Allocator, args: []const ?value_mod.Value) anyerror!*anyopaque {
    if (args.len != 2) return error.Skip;
    const pattern = args[1] orelse return error.Skip;
    if (pattern != .string) return error.Skip;
    const regexp = try allocator.create(re2.Regexp);
    errdefer allocator.destroy(regexp);
    regexp.* = try compileRe2(allocator, pattern.string);
    return regexp;
}

fn evalRe2Prepared(allocator: std.mem.Allocator, ctx: *anyopaque, args: []const value_mod.Value) cel_env.EvalError!value_mod.Value {
    if (args.len != 2 or args[0] != .string) return value_mod.RuntimeError.TypeMismatch;
    return re2Matches(allocator, @ptrCast(@alignCast(ctx)), args[0].string);
}

fn destroyRe2(allocator: std.mem.Allocator, ctx: *anyopaque) void {
    const regexp: *re2.Regexp = @ptrCast(@alignCast(ctx));
    regexp.deinit();
    allocator.destroy(regexp);
}

// ---------------------------------------------------------------------------
// Regex extension library: the functions of cel-go's `regex`, and `find` and
// `findAll`. All run on `re2/`, with leftmost-first matches.
// ---------------------------------------------------------------------------

pub const regex_library = cel_env.Library{
    .name = "cel.lib.ext.regex",
    .pure = true,
    .install = installRegexLibrary,
};

fn installRegexLibrary(environment: *cel_env.Env) !void {
    const t = environment.types.builtins;
    const str = t.string_type;
    const int = t.int_type;
    const list_str = try environment.types.listOf(str);
    const optional_str = try environment.types.optionalOf(str);

    // The functions need captures and leftmost-first matches, so all patterns
    // of the environment go to this engine.
    try environment.addLibrary(re2_library);
    _ = try environment.addFunction("find", true, &.{ str, str }, str, evalFind);
    _ = try environment.addFunction("findAll", true, &.{ str, str }, list_str, evalFindAll);
    _ = try environment.addFunction("findAll", true, &.{ str, str, int }, list_str, evalFindAllLimit);
    _ = try environment.addFunction("regex.extract", false, &.{ str, str }, optional_str, evalExtract);
    _ = try environment.addFunction("regex.extractAll", false, &.{ str, str }, list_str, evalExtractAll);
    _ = try environment.addFunction("regex.replace", false, &.{ str, str, str }, str, evalReplace);
    for ([_][]const u8{ "regex.replace", "regex.replaceN" }) |name| {
        _ = try environment.addFunction(name, false, &.{ str, str, str, int }, str, evalReplaceCount);
    }
}

/// The arguments of a call that takes strings only.
fn strings(comptime count: usize, args: []const value_mod.Value) cel_env.EvalError![count][]const u8 {
    if (args.len != count) return value_mod.RuntimeError.TypeMismatch;
    var out: [count][]const u8 = undefined;
    for (&out, args) |*text, arg| {
        if (arg != .string) return value_mod.RuntimeError.TypeMismatch;
        text.* = arg.string;
    }
    return out;
}

/// The first match, or `""`.
fn evalFind(allocator: std.mem.Allocator, args: []const value_mod.Value) cel_env.EvalError!value_mod.Value {
    const text, const pattern = try strings(2, args);
    var regexp = compileRe2(allocator, pattern) catch |err| return evalError(err);
    defer regexp.deinit();
    var scratch = re2.Scratch.init(allocator);
    defer scratch.deinit();
    const found = try regexp.findIndexScratch(&scratch, text);
    return value_mod.string(allocator, if (found) |match| text[match.start..match.end] else "");
}

/// The texts of `group` in at most `limit` matches, all for a negative limit.
/// An empty text of a group other than 0, the whole match, is left out.
fn matchTexts(allocator: std.mem.Allocator, regexp: *const re2.Regexp, text: []const u8, group: usize, limit: i64) cel_env.EvalError!value_mod.Value {
    var scratch = re2.Scratch.init(allocator);
    defer scratch.deinit();
    var found = try regexp.matchesScratchN(&scratch, text, limit, 2 * (group + 1));
    defer found.deinit();

    var out: value_mod.Value = .{ .list = .empty };
    errdefer out.deinit(allocator);
    while (try found.next()) |match| {
        const start = match[2 * group];
        const end = match[2 * group + 1];
        // A group that did not take part has -1 for both.
        if (group != 0 and start == end) continue;
        try out.list.ensureUnusedCapacity(allocator, 1);
        out.list.appendAssumeCapacity(try value_mod.string(allocator, text[@intCast(start)..@intCast(end)]));
    }
    return out;
}

fn evalFindAll(allocator: std.mem.Allocator, args: []const value_mod.Value) cel_env.EvalError!value_mod.Value {
    const text, const pattern = try strings(2, args);
    var regexp = compileRe2(allocator, pattern) catch |err| return evalError(err);
    defer regexp.deinit();
    return matchTexts(allocator, &regexp, text, 0, -1);
}

fn evalFindAllLimit(allocator: std.mem.Allocator, args: []const value_mod.Value) cel_env.EvalError!value_mod.Value {
    if (args.len != 3 or args[2] != .int) return value_mod.RuntimeError.TypeMismatch;
    const text, const pattern = try strings(2, args[0..2]);
    var regexp = compileRe2(allocator, pattern) catch |err| return evalError(err);
    defer regexp.deinit();
    return matchTexts(allocator, &regexp, text, 0, args[2].int);
}

/// The one capture group of the pattern, or 0 for the whole match when it has
/// none.
fn onlyGroup(regexp: *const re2.Regexp) cel_env.EvalError!usize {
    const groups = regexp.numSubexp();
    if (groups > 1) return value_mod.RuntimeError.TypeMismatch;
    return groups;
}

fn evalExtractAll(allocator: std.mem.Allocator, args: []const value_mod.Value) cel_env.EvalError!value_mod.Value {
    const text, const pattern = try strings(2, args);
    var regexp = compileRe2(allocator, pattern) catch |err| return evalError(err);
    defer regexp.deinit();
    return matchTexts(allocator, &regexp, text, try onlyGroup(&regexp), -1);
}

/// None when nothing matches, and for an empty capture group.
fn evalExtract(allocator: std.mem.Allocator, args: []const value_mod.Value) cel_env.EvalError!value_mod.Value {
    const text, const pattern = try strings(2, args);
    var regexp = compileRe2(allocator, pattern) catch |err| return evalError(err);
    defer regexp.deinit();
    const group = try onlyGroup(&regexp);

    var scratch = re2.Scratch.init(allocator);
    defer scratch.deinit();
    const match = try regexp.findSubmatchIndexScratch(&scratch, text) orelse return value_mod.optionalNone();
    const start = match[2 * group];
    const end = match[2 * group + 1];
    if (group != 0 and start == end) return value_mod.optionalNone();
    return value_mod.optionalSomeOwned(allocator, try value_mod.string(allocator, text[@intCast(start)..@intCast(end)]));
}

fn evalReplace(allocator: std.mem.Allocator, args: []const value_mod.Value) cel_env.EvalError!value_mod.Value {
    const text, const pattern, const replacement = try strings(3, args);
    return replace(allocator, text, pattern, replacement, -1);
}

fn evalReplaceCount(allocator: std.mem.Allocator, args: []const value_mod.Value) cel_env.EvalError!value_mod.Value {
    if (args.len != 4 or args[3] != .int) return value_mod.RuntimeError.TypeMismatch;
    const text, const pattern, const replacement = try strings(3, args[0..3]);
    return replace(allocator, text, pattern, replacement, args[3].int);
}

/// Replaces at most `count` matches, all for a negative count. As in cel-go, a
/// count of 0 does not compile the pattern, and `replacement` is read only for
/// a match.
fn replace(
    allocator: std.mem.Allocator,
    text: []const u8,
    pattern: []const u8,
    replacement: []const u8,
    count: i64,
) cel_env.EvalError!value_mod.Value {
    if (count == 0) return value_mod.string(allocator, text);
    var regexp = compileRe2(allocator, pattern) catch |err| return evalError(err);
    defer regexp.deinit();
    var scratch = re2.Scratch.init(allocator);
    defer scratch.deinit();
    var found = try regexp.matchesScratch(&scratch, text, count);
    defer found.deinit();

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var copied: usize = 0;
    while (try found.next()) |match| {
        try out.appendSlice(allocator, text[copied..@intCast(match[0])]);
        // A match costs a step, and reads the replacement again, also where it
        // writes nothing. A literal pattern is found without the engine, which
        // charges nothing then.
        if (limits.Meter.of(allocator)) |meter| try meter.spend(limits.step + replacement.len);
        try appendReplacement(allocator, &out, replacement, text, match);
        copied = @intCast(match[1]);
    }
    try out.appendSlice(allocator, text[copied..]);
    return .{ .string = try out.toOwnedSlice(allocator) };
}

/// Appends `replacement`, with `\0` to `\9` for a group of `match` and `\\`
/// for a backslash. Another backslash, or a group that the pattern does not
/// have, is an error.
fn appendReplacement(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    replacement: []const u8,
    text: []const u8,
    match: []const i64,
) cel_env.EvalError!void {
    var rest = replacement;
    while (std.mem.indexOfScalar(u8, rest, '\\')) |at| {
        try utf8.appendValid(out, allocator, rest[0..at]);
        if (at + 1 == rest.len) return value_mod.RuntimeError.TypeMismatch;
        switch (rest[at + 1]) {
            '\\' => try out.append(allocator, '\\'),
            '0'...'9' => |digit| {
                const group: usize = digit - '0';
                if (2 * group >= match.len) return value_mod.RuntimeError.TypeMismatch;
                const start = match[2 * group];
                if (start >= 0) try out.appendSlice(allocator, text[@intCast(start)..@intCast(match[2 * group + 1])]);
            },
            else => return value_mod.RuntimeError.TypeMismatch,
        }
        rest = rest[at + 2 ..];
    }
    try utf8.appendValid(out, allocator, rest);
}

test "regex matcher covers upstream string suite patterns" {
    try std.testing.expect(try matches(std.testing.allocator, "hubba", "ubb"));
    try std.testing.expect(!(try matches(std.testing.allocator, "", "foo|bar")));
    try std.testing.expect(try matches(std.testing.allocator, "cows", ""));
    try std.testing.expect(try matches(std.testing.allocator, "abcd", "bc"));
    try std.testing.expect(try matches(std.testing.allocator, "grey", "gr(a|e)y"));
    try std.testing.expect(try matches(std.testing.allocator, "banana", "ba(na)*"));
    try std.testing.expect(try matches(std.testing.allocator, "mañana", "a+ñ+a+"));
    try std.testing.expect(try matches(std.testing.allocator, "🐱😀😀", "(a|😀){2}"));
}

test "matches returns true for exact and partial patterns" {
    const cases = [_]struct { text: []const u8, pattern: []const u8, expected: bool }{
        // Exact match
        .{ .text = "hello", .pattern = "hello", .expected = true },
        // Wildcard .* matches anything
        .{ .text = "hello world", .pattern = "h.*d", .expected = true },
        .{ .text = "hello", .pattern = ".*", .expected = true },
        // Alternation
        .{ .text = "cat", .pattern = "cat|dog", .expected = true },
        .{ .text = "dog", .pattern = "cat|dog", .expected = true },
        .{ .text = "bird", .pattern = "cat|dog", .expected = false },
        // Quantifiers: +, ?, *
        .{ .text = "aab", .pattern = "a+b", .expected = true },
        .{ .text = "b", .pattern = "a+b", .expected = false },
        .{ .text = "ab", .pattern = "a?b", .expected = true },
        .{ .text = "b", .pattern = "a?b", .expected = true },
        .{ .text = "aab", .pattern = "a*b", .expected = true },
        .{ .text = "b", .pattern = "a*b", .expected = true },
        // Dot matches any single char
        .{ .text = "abc", .pattern = "a.c", .expected = true },
        .{ .text = "ac", .pattern = "a.c", .expected = false },
        // Partial match (substring matching)
        .{ .text = "foobar", .pattern = "oba", .expected = true },
        .{ .text = "foobar", .pattern = "xyz", .expected = false },
        // Empty string and empty pattern
        .{ .text = "", .pattern = "", .expected = true },
        .{ .text = "abc", .pattern = "", .expected = true },
        .{ .text = "", .pattern = "a", .expected = false },
        // Escaped special chars
        .{ .text = "a.b", .pattern = "a\\.b", .expected = true },
        .{ .text = "axb", .pattern = "a\\.b", .expected = false },
        .{ .text = "a*b", .pattern = "a\\*b", .expected = true },
        .{ .text = "a+b", .pattern = "a\\+b", .expected = true },
        // Groups
        .{ .text = "ababab", .pattern = "(ab)+", .expected = true },
        .{ .text = "cd", .pattern = "(ab)+", .expected = false },
        // Nested groups
        .{ .text = "abcabc", .pattern = "(a(bc))+", .expected = true },
        // Repeat counts {n}, {n,m}, {n,}
        .{ .text = "aaa", .pattern = "a{3}", .expected = true },
        .{ .text = "aa", .pattern = "a{3}", .expected = false },
        .{ .text = "aa", .pattern = "a{1,3}", .expected = true },
        .{ .text = "aaaa", .pattern = "a{2,}", .expected = true },
        .{ .text = "a", .pattern = "a{2,}", .expected = false },
    };
    for (cases) |case| {
        const result = try matches(std.testing.allocator, case.text, case.pattern);
        try std.testing.expectEqual(case.expected, result);
    }
}

test "matches with unicode patterns" {
    const cases = [_]struct { text: []const u8, pattern: []const u8, expected: bool }{
        .{ .text = "café", .pattern = "caf.", .expected = true },
        .{ .text = "über", .pattern = ".ber", .expected = true },
        .{ .text = "日本語", .pattern = "日.語", .expected = true },
        .{ .text = "🎉🎊", .pattern = "🎉🎊", .expected = true },
        .{ .text = "🎉🎊", .pattern = "🎉.", .expected = true },
        .{ .text = "αβγ", .pattern = "α+β+γ+", .expected = true },
        .{ .text = "ñoño", .pattern = "ñ.ñ.", .expected = true },
    };
    for (cases) |case| {
        const result = try matches(std.testing.allocator, case.text, case.pattern);
        try std.testing.expectEqual(case.expected, result);
    }
}

test "matches rejects invalid regex patterns" {
    const invalid_patterns = [_][]const u8{
        "(abc", // unclosed group
        "abc)", // unmatched close paren
        "\\", // trailing backslash
        "a{", // unclosed brace
        "a{3,1}", // max < min
        "a{}", // empty braces
    };
    for (invalid_patterns) |pattern| {
        try std.testing.expectError(Error.InvalidPattern, matches(std.testing.allocator, "test", pattern));
    }
}

test "matches via CEL eval integration" {
    const compile_mod = @import("../compiler/compile.zig");
    const eval_impl = @import("../eval/eval.zig");
    const env_mod = @import("../env/env.zig");
    const Activation = @import("../eval/activation.zig").Activation;

    var environment = try env_mod.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected: bool }{
        .{ .expr = "'hello'.matches('hello')", .expected = true },
        .{ .expr = "'hello'.matches('h.*o')", .expected = true },
        .{ .expr = "'hello'.matches('xyz')", .expected = false },
        .{ .expr = "'foobar'.matches('o+b')", .expected = true },
        .{ .expr = "'abc'.matches('a.c')", .expected = true },
        .{ .expr = "'ac'.matches('a.c')", .expected = false },
        .{ .expr = "'gray'.matches('gr(a|e)y')", .expected = true },
        .{ .expr = "'grey'.matches('gr(a|e)y')", .expected = true },
        .{ .expr = "'gruy'.matches('gr(a|e)y')", .expected = false },
        .{ .expr = "'aab'.matches('a+b')", .expected = true },
        .{ .expr = "'b'.matches('a+b')", .expected = false },
        .{ .expr = "''.matches('')", .expected = true },
        .{ .expr = "'test'.matches('')", .expected = true },
        .{ .expr = "''.matches('a')", .expected = false },
        .{ .expr = "'a.b'.matches('a\\\\.b')", .expected = true },
        .{ .expr = "'axb'.matches('a\\\\.b')", .expected = false },
        .{ .expr = "'ababab'.matches('(ab)+')", .expected = true },
        .{ .expr = "'aaa'.matches('a{3}')", .expected = true },
        .{ .expr = "'aa'.matches('a{3}')", .expected = false },
    };
    for (cases) |case| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected, result.bool);
    }
}

test {
    _ = @import("regex_table_test.zig");
    _ = @import("re2/root.zig");
    _ = @import("re2_test.zig");
}

fn repeated(comptime unit: []const u8, comptime count: usize) *const [unit.len * count]u8 {
    const units: [count][unit.len]u8 = @splat(unit[0..unit.len].*);
    return @ptrCast(&units);
}

test "nested repeats of nullable groups finish on long text" {
    const text = repeated("a", 10_000);
    // The meter counts the steps of the searches. The four take under 16 steps
    // for each character of the text, and a search that tries the ways to
    // repeat one by one runs out of the budget.
    var meter = limits.Meter.init(std.testing.allocator, .{ .budget = 4 * text.len }).?;
    const gpa = meter.allocator();
    try std.testing.expect(try matches(gpa, text, "(a*)*"));
    try std.testing.expect(!try matches(gpa, text, "(a|a)*b"));
    try std.testing.expect(try matches(gpa, text, "(a+)+$"));
    try std.testing.expect(!try matches(gpa, text ++ "!", "(a+)+$"));
    // The searches charge the meter that bounds them.
    try std.testing.expect(meter.spent > text.len * limits.step);
}

test "regex limits on group depth, repeat counts and program size" {
    const gpa = std.testing.allocator;
    try std.testing.expect(try matches(gpa, "a", repeated("(", 250) ++ "a" ++ repeated(")", 250)));
    try std.testing.expectError(error.InvalidPattern, matches(gpa, "a", repeated("(", 251) ++ "a" ++ repeated(")", 251)));
    for ([_][]const u8{ "(", "(?:", "(?i:", "(?P<n>" }) |opening| {
        const deep = try gpa.alloc(u8, opening.len * 1_000_000);
        defer gpa.free(deep);
        for (0..1_000_000) |i| @memcpy(deep[i * opening.len ..][0..opening.len], opening);
        try std.testing.expectError(error.InvalidPattern, matches(gpa, "a", deep));
    }
    // 10,000 instructions, of which one is the final `match`.
    try std.testing.expect(try matches(gpa, repeated("a", 9999), repeated("a{1000}", 9) ++ "a{999}"));
    for ([_][]const u8{
        repeated("a{1000}", 10),
        "((a{1000}){1000}){1000}",
        "(((((a?){1000}){1000}){1000}){1000}){1000}",
        repeated("a", 10_000),
        repeated("|", 10_000),
    }) |pattern| {
        try std.testing.expectError(error.InvalidPattern, matches(gpa, "a", pattern));
    }
    // Copies of an empty group cost nothing.
    try std.testing.expect(try matches(gpa, "x", "((((?:){1000}){1000}){1000}){1000}x"));
}

/// The CPU time of the fastest of three compiles of `open`, `count` times
/// `item` and `close`. A pattern above the program size is compiled up to the
/// point that refuses it.
fn timeCompile(open: []const u8, item: []const u8, count: usize, close: []const u8) !u64 {
    const gpa = std.testing.allocator;
    var pattern: std.ArrayList(u8) = .empty;
    defer pattern.deinit(gpa);
    try pattern.appendSlice(gpa, open);
    for (0..count) |_| try pattern.appendSlice(gpa, item);
    try pattern.appendSlice(gpa, close);

    var fastest: u64 = std.math.maxInt(u64);
    for (0..3) |_| {
        const start = cpu_time.threadNanoseconds();
        var program = engine.Program.compile(gpa, pattern.items) catch |err| switch (err) {
            error.InvalidPattern => null,
            error.OutOfMemory => return err,
        };
        fastest = @min(fastest, cpu_time.threadNanoseconds() - start);
        if (program) |*compiled| compiled.deinit(gpa);
    }
    return fastest;
}

test "regex compile time does not multiply the length by the program size" {
    // Items that write no instruction, inside repeats that copy 9 or 9,000
    // times. The pattern is as long either way.
    for ([_][]const u8{ "()", "(?:)", "a{0}", "(()(){0})" }) |empty| {
        errdefer std.debug.print("item {s}\n", .{empty});
        const few = try timeCompile("(?:(?:", empty, 50_000, "a){1}){9}");
        const many = try timeCompile("(?:(?:", empty, 50_000, "a){1000}){9}");
        try std.testing.expect(many < 4 * few);
    }

    // `[:` with no `:]` after it is two members, in one class and in many.
    for ([_][3][]const u8{ .{ "[", "[:", "x]" }, .{ "", "[[:x]", "" } }) |shape| {
        errdefer std.debug.print("item {s}\n", .{shape[1]});
        const short = try timeCompile(shape[0], shape[1], 5_000, shape[2]);
        const long = try timeCompile(shape[0], shape[1], 50_000, shape[2]);
        // Ten times the length: 10 times the time when linear, 100 when not.
        try std.testing.expect(long < 30 * short);
    }
}

test "regex compiles empty items that a counted repeat copies" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "()", "(?:)", "a{0}", "(()(){0})" }) |empty| {
        var pattern: std.ArrayList(u8) = .empty;
        defer pattern.deinit(gpa);
        try pattern.appendSlice(gpa, "(?:(?:");
        for (0..50_000) |_| try pattern.appendSlice(gpa, empty);
        try pattern.appendSlice(gpa, "a){1000}){9}");
        try std.testing.expect(try matches(gpa, repeated("a", 9000), pattern.items));
    }
}

test "regex empty items keep their meaning" {
    const gpa = std.testing.allocator;
    // A repeat applies to an empty group that ends a sequence.
    for ([_][]const u8{ "^()*a$", "^a()(){0}b{0}$", "^(?:){2}a()?$" }) |pattern| {
        errdefer std.debug.print("pattern {s}\n", .{pattern});
        try std.testing.expect(try matches(gpa, "a", pattern));
    }
}

test "a repeat count may have leading zeros" {
    try std.testing.expect(try matches(std.testing.allocator, "aa", "^a{02}$"));
}

test "matches on invalid UTF-8 text is a type mismatch, optimized or not" {
    const cel = @import("../cel.zig");
    const gpa = std.testing.allocator;

    var environment = try cel.Env.initDefault(gpa);
    defer environment.deinit();
    try environment.addVarTyped("s", environment.types.builtins.string_type);
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.putString("s", "a\xFF");

    inline for (.{ cel.compile, cel.compileOptimized }) |compile| {
        var alone = try compile(gpa, &environment, "s.matches('a')");
        defer alone.deinit();
        try std.testing.expectError(value_mod.RuntimeError.TypeMismatch, cel.evaluate(gpa, &alone, &activation, .{}));

        var absorbed = try compile(gpa, &environment, "s.matches('a') || true");
        defer absorbed.deinit();
        var result = try cel.evaluate(gpa, &absorbed, &activation, .{});
        defer result.deinit(gpa);
        try std.testing.expect(result.bool);
    }
}

/// Evaluates `source` in an environment with the regex library.
fn evaluateRegex(source: []const u8) !value_mod.Value {
    const cel = @import("../cel.zig");
    const gpa = std.testing.allocator;
    var environment = try cel.Env.initDefault(gpa);
    defer environment.deinit();
    try environment.addLibrary(regex_library);
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    var program = try cel.compile(gpa, &environment, source);
    defer program.deinit();
    return cel.evaluate(gpa, &program, &activation, .{});
}

test "regex functions answer as the cel-go examples and tests do" {
    for ([_][]const u8{
        "regex.replace('hello world hello', 'hello', 'hi') == 'hi world hi'",
        "regex.replace('banana', 'a', 'x', 0) == 'banana'",
        "regex.replace('banana', 'a', 'x', 1) == 'bxnana'",
        "regex.replace('banana', 'a', 'x', 2) == 'bxnxna'",
        "regex.replace('banana', 'a', 'x', 100) == 'bxnxnx'",
        "regex.replace('banana', 'a', 'x', -12) == 'bxnxnx'",
        "regex.replaceN('banana', 'a', 'x', 2) == 'bxnxna'",
        "regex.replaceN('banana', 'a', 'x', -1) == 'bxnxnx'",
        // A count of 0 returns the text before the pattern is compiled.
        "regex.replace('a', '(', 'x', 0) == 'a'",
        // The replacement is read only for a match.
        "regex.replace('a', 'z', '\\\\') == 'a'",
        "regex.replace('foo bar', '(fo)o (ba)r', r'\\2 \\1') == 'ba fo'",
        "regex.replace('abc', '^', 'start_') == 'start_abc'",
        "regex.replace('abc', '$', '_end') == 'abc_end'",
        "regex.replace('a-b', r'\\b', '|') == '|a|-|b|'",
        "regex.replace('foo bar', 'foo', r'\\\\') == '\\\\ bar'",
        "regex.replace('banana', 'ana', 'x') == 'bxna'",
        "regex.replace('abc', 'b(.)', r'x\\1') == 'axc'",
        "regex.replace('ac', 'a(b)?c', r'[\\1]') == '[]'",
        "regex.replace('foo bar baz', r'\\w+', r'(\\0)') == '(foo) (bar) (baz)'",
        "regex.replace('', 'a', 'b') == ''",
        "regex.replace('a1', r'(?P<n>\\d)', '${n}') == 'a${n}'",
        "regex.replace('hello ☃', '☃', '❄') == 'hello ❄'",
        "regex.replace('cat-dog cat-dog', '(cat)-(dog)', r'\\2-\\1', 1) == 'dog-cat cat-dog'",
        "regex.replace('abc def', r'(abc)', r'\\\\1') == r'\\1 def'",
        "regex.extract('hello world', 'hello(.*)') == optional.of(' world')",
        "regex.extract('item-A, item-B', r'item-(\\w+)') == optional.of('A')",
        "regex.extract('The color is red', r'The color is \\w+') == optional.of('The color is red')",
        "regex.extract('brand', 'brand') == optional.of('brand')",
        "regex.extract('hello world', 'goodbye (.*)') == optional.none()",
        "regex.extract('HELLO', 'hello') == optional.none()",
        "regex.extract('', r'\\w+') == optional.none()",
        // An empty group is none, an empty whole match is not.
        "regex.extract('ab', 'a(x*)b') == optional.none()",
        "regex.extract('ab', 'x*') == optional.of('')",
        "regex.extract('4122345432', '22').or(optional.of('777')) == optional.of('22')",
        "regex.extract('4122345432', '22').orValue('777') == '22'",
        "regex.extractAll('id:123, id:456', r'id:\\d+') == ['id:123', 'id:456']",
        "regex.extractAll('id:123, id:456', 'assa') == []",
        "regex.extractAll('Files: f_1.txt, f_2.csv', r'f_(\\d+)') == ['1', '2']",
        "regex.extractAll('testuser@', '(?P<username>.*)@') == ['testuser']",
        "regex.extractAll('banananana', '(ana)') == ['ana', 'ana']",
        "regex.extractAll('val=a, val=, val=c', 'val=([^,]*)') == ['a', 'c']",
        "regex.extractAll('key=, key=', 'key=([^,]*)') == []",
        "regex.extractAll('a b c', r'(\\S*)\\s*') == ['a', 'b', 'c']",
        "'abc ooob'.find('o+b') == 'ooob'",
        "'abc'.find('z+') == ''",
        // Leftmost-first, and lazy quantifiers.
        "'ab'.find('a|ab') == 'a'",
        "'aaa'.find('a+?') == 'a'",
        "'foo bar foo'.findAll('foo') == ['foo', 'foo']",
        "'foo bar foo'.findAll('foo', 1) == ['foo']",
        "'foo'.findAll('o', 0) == []",
        "'foo'.findAll('o', -1) == ['o', 'o']",
        // An empty match directly after a match is left out.
        "'baaac'.findAll('a*') == ['', 'aaa', '']",
    }) |source| {
        errdefer std.debug.print("expression {s}\n", .{source});
        var result = try evaluateRegex(source);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.bool);
    }
}

test "regex functions reject what cel-go rejects" {
    for ([_][]const u8{
        "regex.extract('foo bar', '(')",
        "regex.extractAll('foo bar', '[a-z')",
        "regex.replace('foo', '(', 'x')",
        "'foo'.find('(')",
        "'foo'.findAll('(', 0)",
        "regex.replace('id=123', r'id=(\\d+)', r'value: \\values')",
        "regex.replace('test', '(.)', r'\\2')",
        "regex.replace('id=123', r'id=(\\d+)', 'value: \\\\')",
        "regex.extract('phone: 415-5551212', r'phone: ((\\d{3})-)?')",
        "regex.extractAll('testuser@testdomain', '(.*)@([^.]*)')",
    }) |source| {
        errdefer std.debug.print("expression {s}\n", .{source});
        try std.testing.expectError(value_mod.RuntimeError.TypeMismatch, evaluateRegex(source));
    }
}

test "regex.replace charges the replacement that it reads for each match" {
    // 1,000 matches, each of which reads 2,000 bytes and writes nothing.
    const source = "regex.replace('" ++ repeated("a", 1000) ++ "', '(x*)a', r'" ++ repeated("\\1", 1000) ++ "')";
    const cel = @import("../cel.zig");
    const gpa = std.testing.allocator;
    var environment = try cel.Env.initDefault(gpa);
    defer environment.deinit();
    try environment.addLibrary(regex_library);
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    var program = try cel.compile(gpa, &environment, source);
    defer program.deinit();
    try std.testing.expectError(error.CostBudgetExceeded, cel.evaluate(gpa, &program, &activation, .{ .budget = 1000 }));
}

test "regex.replace charges a step for each match of a literal pattern" {
    var meter = limits.Meter.init(std.testing.allocator, .{ .budget = 1 << 20 }).?;
    const gpa = meter.allocator();
    var result = try replace(gpa, repeated("a", 1000), "a", "", -1);
    defer result.deinit(gpa);
    try std.testing.expectEqual(0, result.string.len);
    try std.testing.expect(meter.spent >= 1000 * limits.step);
}

fn prepareAndEval(allocator: std.mem.Allocator, pattern: []const u8) !void {
    const prepared = try prepareMatches(allocator, &.{ null, .{ .string = @constCast(pattern) } });
    defer destroyMatchesPattern(allocator, prepared);
    _ = try evalMatchesPrepared(allocator, prepared, &.{.{ .string = @constCast("abab") }});
}

fn matchAndFree(allocator: std.mem.Allocator, text: []const u8, pattern: []const u8) !void {
    _ = try matches(allocator, text, pattern);
}

test "the small engine reports each allocation failure as OutOfMemory" {
    const gpa = std.testing.allocator;
    const pattern = "(?i)[^x]\\W*(a|b){2,}";
    try std.testing.checkAllAllocationFailures(gpa, matchAndFree, .{ "abab ab!ab", pattern });
    try std.testing.checkAllAllocationFailures(gpa, prepareAndEval, .{pattern});
}
