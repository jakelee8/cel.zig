//! UTF-8 in text that is not checked, which activation strings are.

const std = @import("std");

/// Length of the unit that starts `text`: one valid UTF-8 sequence, or one byte
/// of invalid input.
pub fn unitLen(text: []const u8) usize {
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return 1;
    if (len > text.len or !std.unicode.utf8ValidateSlice(text[0..len])) return 1;
    return len;
}

/// Appends `text` with U+FFFD for each byte that is no UTF-8, as Go reads it
/// rune by rune.
pub fn appendValid(
    out: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    text: []const u8,
) std.mem.Allocator.Error!void {
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = unitLen(text[i..]);
        if (len == 1 and text[i] >= 0x80) {
            try out.appendSlice(allocator, text[start..i]);
            try out.appendSlice(allocator, "\u{fffd}");
            start = i + 1;
        }
        i += len;
    }
    try out.appendSlice(allocator, text[start..]);
}

test "a byte that is no UTF-8 becomes U+FFFD" {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try appendValid(&out, std.testing.allocator, "a\xffb\xc3\u{e9}\xe2\x82");
    try std.testing.expectEqualStrings("a\u{fffd}b\u{fffd}\u{e9}\u{fffd}\u{fffd}", out.items);
}
