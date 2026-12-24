const std = @import("std");
const prefix_index = @import("../util/prefix_index.zig");

pub const StringTable = struct {
    pub const Id = enum(u32) { _ };

    items: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Finds the id of a text. Expression text chooses the keys.
    index: prefix_index.PrefixIndex = .{},

    pub fn deinit(self: *StringTable, allocator: std.mem.Allocator) void {
        for (self.items.items) |item| {
            allocator.free(item);
        }
        self.items.deinit(allocator);
        self.index.deinit(allocator);
    }

    pub fn intern(
        self: *StringTable,
        allocator: std.mem.Allocator,
        text: []const u8,
    ) !Id {
        const probe: prefix_index.Bytes = .{ .slice = text };
        const texts: Texts = .{ .items = self.items.items };
        const missing = switch (self.index.find(texts, probe)) {
            .item => |existing| return @fromBackingInt(@intCast(existing)),
            .missing => |position| position,
        };

        const owned = try allocator.dupe(u8, text);
        errdefer allocator.free(owned);

        const next_index: u31 = @intCast(self.items.items.len);
        try self.items.append(allocator, owned);
        errdefer _ = self.items.pop();

        try self.index.insert(allocator, probe, missing, next_index);
        return @fromBackingInt(@intCast(next_index));
    }

    const Texts = struct {
        items: []const []const u8,

        pub fn key(self: Texts, id: u32) prefix_index.Bytes {
            return .{ .slice = self.items[id] };
        }
    };

    pub fn get(self: *const StringTable, id: Id) []const u8 {
        return self.items.items[@backingInt(id)];
    }
};

test "a string table keeps one copy of each text" {
    const allocator = std.testing.allocator;
    var table = StringTable{};
    defer table.deinit(allocator);

    // The empty text, texts that begin one another and a hundred numbers.
    var ids: [104]StringTable.Id = undefined;
    for ([_]bool{ false, true }) |again| {
        for (0..ids.len) |i| {
            var buf: [8]u8 = undefined;
            const text = switch (i) {
                0 => "",
                1 => "a",
                2 => "ab",
                3 => "abc",
                else => try std.fmt.bufPrint(&buf, "{d}", .{i}),
            };
            const id = try table.intern(allocator, text);
            if (again) try std.testing.expectEqual(ids[i], id);
            ids[i] = id;
            try std.testing.expectEqualStrings(text, table.get(id));
        }
        try std.testing.expectEqual(ids.len, table.items.items.len);
    }
}
