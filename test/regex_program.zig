//! A program that evaluates `matches`, built with and without `cel.re2` and
//! its Unicode tables. `zig build test` runs each build and looks for the
//! symbols of the engine in it.

const std = @import("std");
const cel = @import("cel");
const config = @import("config");

pub const cel_options: cel.Options = .{ .regex_unicode = config.unicode };

/// A match, no match or an invalid pattern, which an expression sees as
/// `TypeMismatch`.
const Answer = enum { yes, no, invalid };

const Case = struct { pattern: []const u8, text: []const u8, answer: Answer };

/// What holds for both engines, with and without the tables.
const common = [_]Case{
    .{ .pattern = "a(b|c)+$", .text = "abcb", .answer = .yes },
    .{ .pattern = "é[é]", .text = "éé", .answer = .yes },
    .{ .pattern = "(?i)abc", .text = "ABC", .answer = .yes },
    .{ .pattern = "(?i)k", .text = "\u{212A}", .answer = .yes },
    .{ .pattern = "(?i)ſ", .text = "S", .answer = .yes },
    .{ .pattern = "(?i)[a-z]+$", .text = "Ab\u{17F}\u{212A}", .answer = .yes },
    .{ .pattern = "(?i)[^k]", .text = "\u{212A}", .answer = .no },
    .{ .pattern = "(?i)\\x{3042}", .text = "\u{3042}", .answer = .yes },
};

/// What `cel.re2` answers with its tables.
const with_tables = [_]Case{
    .{ .pattern = "(?i)é", .text = "É", .answer = .yes },
    .{ .pattern = "(?i)[^é]", .text = "É", .answer = .no },
    .{ .pattern = "(?i)[a-é]", .text = "É", .answer = .yes },
    .{ .pattern = "\\pL", .text = "é", .answer = .yes },
    .{ .pattern = "\\PL", .text = "é", .answer = .no },
    .{ .pattern = "\\p{Any}", .text = "é", .answer = .yes },
};

fn check(environment: *cel.Env, allocator: std.mem.Allocator, case: Case) !void {
    var program = try cel.compile(allocator, environment, "s.matches(p)");
    defer program.deinit();
    var activation = cel.Activation.init(allocator);
    defer activation.deinit();
    try activation.putString("s", case.text);
    try activation.putString("p", case.pattern);
    const answer: Answer = if (cel.evaluate(allocator, &program, &activation, .{})) |result|
        if (result.bool) .yes else .no
    else |err| switch (err) {
        error.TypeMismatch => .invalid,
        else => return err,
    };
    if (answer != case.answer) {
        std.debug.print("pattern {s}: {t}, expected {t}\n", .{ case.pattern, answer, case.answer });
        return error.TestUnexpectedResult;
    }
}

pub fn main() !void {
    var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(debug_allocator.deinit() == .ok);
    const allocator = debug_allocator.allocator();

    var environment = try cel.Env.initDefault(allocator);
    defer environment.deinit();
    if (config.re2) try environment.addLibrary(cel.re2);
    try environment.addVarTyped("s", environment.types.builtins.string_type);
    try environment.addVarTyped("p", environment.types.builtins.string_type);

    for (common) |case| try check(&environment, allocator, case);
    if (config.re2) {
        for (with_tables) |case| {
            var expected = case;
            // Without the tables, the pattern is invalid: a missed case fold
            // or class would make a deny rule fail to match.
            if (!config.unicode) expected.answer = .invalid;
            try check(&environment, allocator, expected);
        }
    }
}
