//! Source text for the parser and checker tests.

const std = @import("std");

/// `levels` of `open` and `close` around `core`. The caller frees the result.
pub fn repeated(open: []const u8, core: []const u8, close: []const u8, levels: usize) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(std.testing.allocator);
    for (0..levels) |_| try out.appendSlice(std.testing.allocator, open);
    try out.appendSlice(std.testing.allocator, core);
    for (0..levels) |_| try out.appendSlice(std.testing.allocator, close);
    return out.toOwnedSlice(std.testing.allocator);
}
