const std = @import("std");

pub fn InlineList(comptime T: type, comptime inline_capacity: usize) type {
    return struct {
        allocator: std.mem.Allocator,
        dynamic: std.ArrayListUnmanaged(T) = .empty,
        inline_storage: [inline_capacity]T = undefined,
        inline_len: usize = 0,
        using_dynamic: bool = false,

        const Self = @This();

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            self.dynamic.deinit(self.allocator);
        }

        pub fn clearRetainingCapacity(self: *Self) void {
            if (self.using_dynamic) {
                self.dynamic.clearRetainingCapacity();
            } else {
                self.inline_len = 0;
            }
        }

        pub fn items(self: *const Self) []const T {
            return if (self.using_dynamic) self.dynamic.items else self.inline_storage[0..self.inline_len];
        }

        pub fn itemsMut(self: *Self) []T {
            return if (self.using_dynamic) self.dynamic.items else self.inline_storage[0..self.inline_len];
        }

        pub fn ensureTotalCapacity(self: *Self, total_len: usize) !void {
            if (self.using_dynamic) {
                try self.dynamic.ensureTotalCapacity(self.allocator, total_len);
                return;
            }
            if (total_len <= inline_capacity) return;

            try self.dynamic.ensureTotalCapacity(self.allocator, total_len);
            self.dynamic.appendSliceAssumeCapacity(self.inline_storage[0..self.inline_len]);
            self.using_dynamic = true;
        }

        pub fn append(self: *Self, item: T) !void {
            if (self.using_dynamic) {
                try self.dynamic.append(self.allocator, item);
                return;
            }
            if (self.inline_len < inline_capacity) {
                self.inline_storage[self.inline_len] = item;
                self.inline_len += 1;
                return;
            }

            try self.ensureTotalCapacity(self.inline_len + 1);
            self.dynamic.appendAssumeCapacity(item);
        }

        pub fn appendAssumeCapacity(self: *Self, item: T) void {
            if (self.using_dynamic) {
                self.dynamic.appendAssumeCapacity(item);
                return;
            }
            std.debug.assert(self.inline_len < inline_capacity);
            self.inline_storage[self.inline_len] = item;
            self.inline_len += 1;
        }
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "inline list keeps its items in both modes" {
    // Cases: (capacity, values_to_add, expect_dynamic)
    const cases = .{
        .{ 4, &[_]u32{ 10, 20, 30 }, false }, // within capacity
        .{ 2, &[_]u32{ 1, 2 }, false }, // exactly at capacity
        .{ 2, &[_]u32{ 1, 2, 3 }, true }, // spills
        .{ 1, &[_]u32{ 1, 2, 3, 4, 5 }, true }, // spills with many
    };
    inline for (cases) |case| {
        var list = InlineList(u32, case[0]).init(std.testing.allocator);
        defer list.deinit();
        for (case[1]) |v| try list.append(v);
        try std.testing.expectEqual(case[2], list.using_dynamic);
        try std.testing.expectEqualSlices(u32, case[1], list.items());
        list.itemsMut()[0] = 99;
        try std.testing.expectEqual(@as(u32, 99), list.items()[0]);
        list.clearRetainingCapacity();
        try std.testing.expectEqual(@as(usize, 0), list.items().len);
    }

    // ensureTotalCapacity spills only past the inline capacity, and keeps the
    // items.
    var list = InlineList(u32, 2).init(std.testing.allocator);
    defer list.deinit();
    list.appendAssumeCapacity(10);
    try list.ensureTotalCapacity(2);
    try std.testing.expect(!list.using_dynamic);
    try list.ensureTotalCapacity(10);
    try std.testing.expect(list.using_dynamic);
    try std.testing.expectEqualSlices(u32, &.{10}, list.items());
}
