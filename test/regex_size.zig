//! The smallest program that matches a pattern that it gets at run time, to
//! measure what each regex engine adds to a binary. `zig build regex-sizes`
//! builds it.

const builtin = @import("builtin");
const std = @import("std");
const cel = @import("cel");
const config = @import("config");

pub const cel_options: cel.Options = .{ .regex_unicode = config.unicode };

const freestanding = builtin.os.tag == .freestanding;

fn matches(allocator: std.mem.Allocator, text: []const u8, pattern: []const u8) !bool {
    var environment = try cel.Env.initDefault(allocator);
    defer environment.deinit();
    if (config.re2) try environment.addLibrary(cel.re2);
    try environment.addVarTyped("s", environment.types.builtins.string_type);
    try environment.addVarTyped("p", environment.types.builtins.string_type);
    var program = try cel.compile(allocator, &environment, "s.matches(p)");
    defer program.deinit();
    var activation = cel.Activation.init(allocator);
    defer activation.deinit();
    try activation.putString("s", text);
    try activation.putString("p", pattern);
    return (try cel.evaluate(allocator, &program, &activation, .{})).bool;
}

fn exported(text: [*]const u8, text_len: usize, pattern: [*]const u8, pattern_len: usize) callconv(.c) bool {
    return matches(std.heap.wasm_allocator, text[0..text_len], pattern[0..pattern_len]) catch false;
}

/// A native build matches `$TEXT` against `$PATTERN`: 0 for a match, 1 for
/// none, 2 for a failure. A freestanding build exports `matches` instead.
pub fn main() u8 {
    if (freestanding) return 0;
    const text = std.c.getenv("TEXT") orelse return 2;
    const pattern = std.c.getenv("PATTERN") orelse return 2;
    const found = matches(std.heap.c_allocator, std.mem.span(text), std.mem.span(pattern)) catch return 2;
    return @intFromBool(!found);
}

comptime {
    if (freestanding) @export(&exported, .{ .name = "matches" });
}
