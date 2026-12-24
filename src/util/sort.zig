//! A merge sort whose comparison can fail, so that a limit of an evaluation can
//! stop it.

const std = @import("std");

/// Sorts `items`, keeping the order of equal ones. After an error, `items` still
/// holds each item once, in some order.
pub fn mergeSort(
    comptime T: type,
    comptime E: type,
    allocator: std.mem.Allocator,
    items: []T,
    context: anytype,
    comptime lessThan: fn (@TypeOf(context), T, T) E!bool,
) (std.mem.Allocator.Error || E)!void {
    if (items.len < 2) return;
    const buffer = try allocator.alloc(T, items.len / 2);
    defer allocator.free(buffer);
    try sortRange(T, E, items, buffer, context, lessThan);
}

fn sortRange(
    comptime T: type,
    comptime E: type,
    items: []T,
    buffer: []T,
    context: anytype,
    comptime lessThan: fn (@TypeOf(context), T, T) E!bool,
) E!void {
    if (items.len < 2) return;
    const mid = items.len / 2;
    try sortRange(T, E, items[0..mid], buffer, context, lessThan);
    try sortRange(T, E, items[mid..], buffer, context, lessThan);

    @memcpy(buffer[0..mid], items[0..mid]);
    var left: usize = 0;
    var right = mid;
    var out: usize = 0;
    // The gap from `out` to `right` has the size of what is left in `buffer`.
    defer @memcpy(items[out..right], buffer[left..mid]);
    while (left < mid and right < items.len) : (out += 1) {
        if (try lessThan(context, items[right], buffer[left])) {
            items[out] = items[right];
            right += 1;
        } else {
            items[out] = buffer[left];
            left += 1;
        }
    }
}

test "mergeSort keeps the order of equal items and each item after an error" {
    const Item = struct { key: u8, at: usize };
    const Compare = struct {
        allowed: *usize,
        fn lessThan(self: @This(), a: Item, b: Item) error{Stop}!bool {
            if (self.allowed.* == 0) return error.Stop;
            self.allowed.* -= 1;
            return a.key < b.key;
        }
    };
    var prng = std.Random.DefaultPrng.init(1);
    for (0..40) |len| {
        var items: [40]Item = undefined;
        for (items[0..len], 0..) |*item, i| item.* = .{ .key = prng.random().uintLessThan(u8, 5), .at = i };
        const original = items;
        for (0..300) |stop_after| {
            items = original;
            var allowed: usize = stop_after;
            const result = mergeSort(Item, error{Stop}, std.testing.allocator, items[0..len], Compare{ .allowed = &allowed }, Compare.lessThan);
            var seen: [40]bool = @splat(false);
            for (items[0..len]) |item| {
                try std.testing.expect(!seen[item.at]);
                seen[item.at] = true;
            }
            if (result) |_| {
                for (items[1..@max(len, 1)], items[0..len -| 1]) |b, a| {
                    try std.testing.expect(a.key < b.key or (a.key == b.key and a.at < b.at));
                }
                break;
            } else |_| {}
        }
    }
}
