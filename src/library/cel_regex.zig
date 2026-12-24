//! The `matches` builtin, the `cel.re2` library and the regex extension
//! library. Two engines serve `matches`: `regex_engine.zig`, the small one of
//! the standard library, and `re2/`, which `cel.re2` adds. Only the functions
//! of the two libraries refer to `re2/`, so a program that names neither holds
//! none of it.

const std = @import("std");
const cel_env = @import("../env/env.zig");
const value_mod = @import("../env/value.zig");
const engine = @import("regex_engine.zig");
const re2 = @import("re2/regexp.zig");
const stdlib = @import("stdlib.zig");
const alloc_check = @import("../util/alloc_check.zig");
const cpu_time = @import("../util/cpu_time.zig");
const limits = @import("../eval/limits.zig");

const Program = engine.Program;

pub const Error = engine.Error;

/// A match span in byte coordinates.
pub const Match = engine.Match;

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
    return programMatches(allocator, &program, text);
}

fn programMatches(allocator: std.mem.Allocator, program: *const Program, text: []const u8) Error!bool {
    var searcher = try engine.Searcher.init(allocator, program, text);
    defer searcher.deinit(allocator);
    return searcher.exists();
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
    const result = programMatches(allocator, program, args[0].string) catch |err| return evalError(err);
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
    .install = installRe2Library,
};

fn installRe2Library(environment: *cel_env.Env) !void {
    for ([_]bool{ true, false }) |receiver_style| {
        _ = try environment.addFallbackFunction("matches", receiver_style, stdlib.matchStringBinaryReceiver, evalRe2Matches, re2_precompile, .engine);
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

/// The program of a function that returns match spans. A quantifier that
/// prefers the shorter match has no meaning under longest match.
fn compileLongest(allocator: std.mem.Allocator, pattern_text: []const u8) Error!Program {
    var program = try Program.compile(allocator, pattern_text);
    if (program.has_lazy) {
        program.deinit(allocator);
        return error.InvalidPattern;
    }
    return program;
}

/// Find the first match of `pattern_text` in `text`: the longest one at the
/// leftmost start. Returns null if no match.
pub fn findFirst(allocator: std.mem.Allocator, text: []const u8, pattern_text: []const u8) Error!?Match {
    var program = try compileLongest(allocator, pattern_text);
    defer program.deinit(allocator);
    var searcher = try engine.Searcher.init(allocator, &program, text);
    defer searcher.deinit(allocator);
    return searcher.find(0);
}

/// Find all non-overlapping matches of `pattern_text` in `text`. An empty
/// match may follow a match directly.
pub fn findAll(allocator: std.mem.Allocator, text: []const u8, pattern_text: []const u8) Error![]Match {
    var program = try compileLongest(allocator, pattern_text);
    defer program.deinit(allocator);
    var searcher = try engine.Searcher.init(allocator, &program, text);
    defer searcher.deinit(allocator);

    var results: std.ArrayListUnmanaged(Match) = .empty;
    errdefer results.deinit(allocator);
    var from: usize = 0;
    while (from <= text.len) {
        const match = try searcher.find(from) orelse break;
        try results.append(allocator, match);
        from = match.end;
        // Step over one character after an empty match.
        if (match.end == match.start) {
            from += if (from < text.len) std.unicode.utf8ByteSequenceLength(text[from]) catch unreachable else 1;
        }
    }
    return results.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Regex extension library (extract, extractAll, replace, replaceN)
// ---------------------------------------------------------------------------

const types = @import("../env/types.zig");

pub const regex_library = cel_env.Library{
    .name = "cel.lib.ext.regex",
    .install = installRegexLibrary,
};

fn installRegexLibrary(environment: *cel_env.Env) !void {
    const t = environment.types.builtins;
    const str = t.string_type;
    const int = t.int_type;
    const list_str = try environment.types.listOf(str);

    // The functions need captures and leftmost-first matches, so all patterns
    // of the environment go to this engine.
    try environment.addLibrary(re2_library);
    _ = try environment.addFunction("find", true, &.{ str, str }, str, evalFind);
    _ = try environment.addFunction("findAll", true, &.{ str, str }, list_str, evalFindAllMatches);
    _ = try environment.addFunction("findAll", true, &.{ str, str, int }, list_str, evalFindAllLimit);
    _ = try environment.addFunction("regex.extract", false, &.{ str, str }, str, evalExtract);
    _ = try environment.addFunction("regex.extractAll", false, &.{ str, str }, list_str, evalFindAllMatches);
    _ = try environment.addFunction("regex.replace", false, &.{ str, str, str }, str, evalReplace);
    _ = try environment.addFunction("regex.replaceN", false, &.{ str, str, str, int }, str, evalReplaceN);
}

fn evalFind(allocator: std.mem.Allocator, args: []const value_mod.Value) cel_env.EvalError!value_mod.Value {
    if (args.len != 2 or args[0] != .string or args[1] != .string)
        return value_mod.RuntimeError.TypeMismatch;
    const m = findFirst(allocator, args[0].string, args[1].string) catch |err| return evalError(err);
    if (m) |match| return .{ .string = try allocator.dupe(u8, args[0].string[match.start..match.end]) };
    return .{ .string = try allocator.dupe(u8, "") };
}

fn evalFindAllMatches(allocator: std.mem.Allocator, args: []const value_mod.Value) cel_env.EvalError!value_mod.Value {
    return evalFindAllWithLimit(allocator, args, null);
}

fn evalFindAllLimit(allocator: std.mem.Allocator, args: []const value_mod.Value) cel_env.EvalError!value_mod.Value {
    if (args.len != 3 or args[2] != .int) return value_mod.RuntimeError.TypeMismatch;
    return evalFindAllWithLimit(allocator, args[0..2], args[2].int);
}

fn evalFindAllWithLimit(
    allocator: std.mem.Allocator,
    args: []const value_mod.Value,
    limit: ?i64,
) cel_env.EvalError!value_mod.Value {
    if (args.len != 2 or args[0] != .string or args[1] != .string)
        return value_mod.RuntimeError.TypeMismatch;
    const all = findAll(allocator, args[0].string, args[1].string) catch |err| return evalError(err);
    defer allocator.free(all);

    const bounded_len: usize = if (limit) |n|
        if (n < 0) all.len else @min(all.len, @as(usize, @intCast(n)))
    else
        all.len;

    var out: value_mod.Value = .{ .list = .empty };
    errdefer out.deinit(allocator);
    try out.list.ensureTotalCapacity(allocator, bounded_len);
    for (all[0..bounded_len]) |m| {
        out.list.appendAssumeCapacity(.{ .string = try allocator.dupe(u8, args[0].string[m.start..m.end]) });
    }
    return out;
}

fn evalExtract(allocator: std.mem.Allocator, args: []const value_mod.Value) cel_env.EvalError!value_mod.Value {
    if (args.len != 2 or args[0] != .string or args[1] != .string)
        return value_mod.RuntimeError.TypeMismatch;
    const text = args[0].string;
    const pattern = args[1].string;

    const found = findFirst(allocator, text, pattern) catch |err| return evalError(err);
    const m = found orelse return value_mod.RuntimeError.NoMatchingOverload;

    return .{ .string = try allocator.dupe(u8, text[m.start..m.end]) };
}

fn evalReplace(allocator: std.mem.Allocator, args: []const value_mod.Value) cel_env.EvalError!value_mod.Value {
    if (args.len != 3 or args[0] != .string or args[1] != .string or args[2] != .string)
        return value_mod.RuntimeError.TypeMismatch;
    return replaceImpl(allocator, args[0].string, args[1].string, args[2].string, 1);
}

fn evalReplaceN(allocator: std.mem.Allocator, args: []const value_mod.Value) cel_env.EvalError!value_mod.Value {
    if (args.len != 4 or args[0] != .string or args[1] != .string or args[2] != .string or args[3] != .int)
        return value_mod.RuntimeError.TypeMismatch;
    const count_raw = args[3].int;
    if (count_raw < 0) return value_mod.RuntimeError.InvalidIndex;
    const count: usize = @intCast(count_raw);
    return replaceImpl(allocator, args[0].string, args[1].string, args[2].string, count);
}

fn replaceImpl(
    allocator: std.mem.Allocator,
    text: []const u8,
    pattern: []const u8,
    replacement: []const u8,
    max_count: usize,
) cel_env.EvalError!value_mod.Value {
    const all = findAll(allocator, text, pattern) catch |err| return evalError(err);
    defer allocator.free(all);

    const limit = @min(all.len, max_count);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);

    var prev_end: usize = 0;
    for (all[0..limit]) |m| {
        try buf.appendSlice(allocator, text[prev_end..m.start]);
        try buf.appendSlice(allocator, replacement);
        prev_end = m.end;
    }
    try buf.appendSlice(allocator, text[prev_end..]);

    return .{ .string = try buf.toOwnedSlice(allocator) };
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

test "regex.extract returns first match" {
    const compile_mod = @import("../compiler/compile.zig");
    const eval_impl = @import("../eval/eval.zig");
    const env_mod = @import("../env/env.zig");
    const Activation = @import("../eval/activation.zig").Activation;

    var environment = try env_mod.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(regex_library);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected: []const u8 }{
        .{ .expr = "regex.extract('hello world', 'w..ld')", .expected = "world" },
        .{ .expr = "regex.extract('foobar', 'o+b')", .expected = "oob" },
        .{ .expr = "regex.extract('abcabc', 'abc')", .expected = "abc" },
    };
    for (cases) |case| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.expected, result.string);
    }
}

test "regex.extractAll returns all matches" {
    const compile_mod = @import("../compiler/compile.zig");
    const eval_impl = @import("../eval/eval.zig");
    const env_mod = @import("../env/env.zig");
    const Activation = @import("../eval/activation.zig").Activation;

    var environment = try env_mod.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(regex_library);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected: []const []const u8 }{
        .{ .expr = "regex.extractAll('abcabc', 'abc')", .expected = &.{ "abc", "abc" } },
        .{ .expr = "regex.extractAll('no match here', 'xyz')", .expected = &.{} },
        .{ .expr = "regex.extractAll('aaa', 'a')", .expected = &.{ "a", "a", "a" } },
    };
    for (cases) |case| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected.len, result.list.items.len);
        for (case.expected, 0..) |exp, i| {
            try std.testing.expectEqualStrings(exp, result.list.items[i].string);
        }
    }
}

test "regex.replace replaces first match" {
    const compile_mod = @import("../compiler/compile.zig");
    const eval_impl = @import("../eval/eval.zig");
    const env_mod = @import("../env/env.zig");
    const Activation = @import("../eval/activation.zig").Activation;

    var environment = try env_mod.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(regex_library);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected: []const u8 }{
        .{ .expr = "regex.replace('hello world', 'world', 'zig')", .expected = "hello zig" },
        .{ .expr = "regex.replace('aaa', 'a', 'b')", .expected = "baa" },
        .{ .expr = "regex.replace('foobar', 'xyz', 'nope')", .expected = "foobar" },
        .{ .expr = "regex.replace('abc', 'b', '')", .expected = "ac" },
    };
    for (cases) |case| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.expected, result.string);
    }
}

test "regex.replaceN replaces up to N matches" {
    const compile_mod = @import("../compiler/compile.zig");
    const eval_impl = @import("../eval/eval.zig");
    const env_mod = @import("../env/env.zig");
    const Activation = @import("../eval/activation.zig").Activation;

    var environment = try env_mod.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(regex_library);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected: []const u8 }{
        .{ .expr = "regex.replaceN('aaa', 'a', 'b', 2)", .expected = "bba" },
        .{ .expr = "regex.replaceN('aaa', 'a', 'b', 0)", .expected = "aaa" },
        .{ .expr = "regex.replaceN('aaa', 'a', 'b', 10)", .expected = "bbb" },
        .{ .expr = "regex.replaceN('abab', 'ab', 'x', 1)", .expected = "xab" },
    };
    for (cases) |case| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.expected, result.string);
    }
}

test "find and findAll receiver helpers work" {
    const compile_mod = @import("../compiler/compile.zig");
    const eval_impl = @import("../eval/eval.zig");
    const env_mod = @import("../env/env.zig");
    const Activation = @import("../eval/activation.zig").Activation;

    var environment = try env_mod.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(regex_library);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_][]const u8{
        "'abc ooob'.find('o+b') == 'ooob'",
        "'foo bar foo'.findAll('foo', 1) == ['foo']",
        "'abc'.find('z+') == ''",
        "'foo bar foo'.findAll('foo') == ['foo', 'foo']",
    };
    for (cases) |expr| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.bool);
    }
}

test "find helpers reject invalid patterns" {
    var text = try value_mod.string(std.testing.allocator, "abc");
    defer text.deinit(std.testing.allocator);
    var bad_pattern = try value_mod.string(std.testing.allocator, "(");
    defer bad_pattern.deinit(std.testing.allocator);

    try std.testing.expectError(value_mod.RuntimeError.TypeMismatch, evalFind(std.testing.allocator, &.{ text, bad_pattern }));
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
    // The meter counts the steps of the searches. The five take under 16 steps
    // for each character of the text, and a search that tries the ways to
    // repeat one by one runs out of the budget.
    var meter = limits.Meter.init(std.testing.allocator, 5 * text.len, null).?;
    const gpa = meter.allocator();
    try std.testing.expect(try matches(gpa, text, "(a*)*"));
    try std.testing.expect(!try matches(gpa, text, "(a|a)*b"));
    try std.testing.expect(try matches(gpa, text, "(a+)+$"));
    try std.testing.expect(!try matches(gpa, text ++ "!", "(a+)+$"));
    try std.testing.expectEqual(Match{ .start = 0, .end = text.len }, (try findFirst(gpa, text, "(a*)*")).?);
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

test "findAll keeps an empty match that follows a match" {
    const all = try findAll(std.testing.allocator, "baaaé", "a*");
    defer std.testing.allocator.free(all);
    try std.testing.expectEqualSlices(Match, &.{
        .{ .start = 0, .end = 0 },
        .{ .start = 1, .end = 4 },
        .{ .start = 4, .end = 4 },
        .{ .start = 6, .end = 6 },
    }, all);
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

fn searchAndFree(allocator: std.mem.Allocator, text: []const u8, pattern: []const u8) !void {
    _ = try matches(allocator, text, pattern);
    const all = try findAll(allocator, text, pattern);
    allocator.free(all);
}

fn prepareAndEval(allocator: std.mem.Allocator, pattern: []const u8) !void {
    const prepared = try prepareMatches(allocator, &.{ null, .{ .string = @constCast(pattern) } });
    defer destroyMatchesPattern(allocator, prepared);
    _ = try evalMatchesPrepared(allocator, prepared, &.{.{ .string = @constCast("abab") }});
}

fn libraryCallsAndFree(allocator: std.mem.Allocator) !void {
    for ([_]*const fn (std.mem.Allocator, []const value_mod.Value) cel_env.EvalError!value_mod.Value{
        evalFind,
        evalFindAllMatches,
        evalExtract,
    }) |function| {
        try alloc_check.callAndFree(allocator, function, &.{ .{ .string = @constCast("abab") }, .{ .string = @constCast("ab") } });
    }
    try alloc_check.callAndFree(allocator, evalReplace, &.{ .{ .string = @constCast("abab") }, .{ .string = @constCast("ab") }, .{ .string = @constCast("c") } });
}

test "regex functions report each allocation failure as OutOfMemory" {
    const gpa = std.testing.allocator;
    const pattern = "(?i)[^x]\\W*(a|b){2,}";
    try std.testing.checkAllAllocationFailures(gpa, searchAndFree, .{ "abab ab!ab", pattern });
    try std.testing.checkAllAllocationFailures(gpa, prepareAndEval, .{pattern});
    try std.testing.checkAllAllocationFailures(gpa, libraryCallsAndFree, .{});
}
