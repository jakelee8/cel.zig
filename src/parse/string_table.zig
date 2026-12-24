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

test "string table interns values once" {
    var table = StringTable{};
    defer table.deinit(std.testing.allocator);

    const a = try table.intern(std.testing.allocator, "foo");
    const b = try table.intern(std.testing.allocator, "foo");
    const c = try table.intern(std.testing.allocator, "bar");

    try std.testing.expectEqual(a, b);
    try std.testing.expect(std.mem.eql(u8, "foo", table.get(a)));
    try std.testing.expect(std.mem.eql(u8, "bar", table.get(c)));
}

test "intern same string twice returns same id" {
    var table = StringTable{};
    defer table.deinit(std.testing.allocator);

    const id1 = try table.intern(std.testing.allocator, "hello");
    const id2 = try table.intern(std.testing.allocator, "hello");
    try std.testing.expectEqual(id1, id2);
    try std.testing.expectEqual(@as(usize, 1), table.items.items.len);
}

test "intern different strings returns different ids" {
    var table = StringTable{};
    defer table.deinit(std.testing.allocator);

    const id1 = try table.intern(std.testing.allocator, "alpha");
    const id2 = try table.intern(std.testing.allocator, "beta");
    const id3 = try table.intern(std.testing.allocator, "gamma");
    try std.testing.expect(id1 != id2);
    try std.testing.expect(id2 != id3);
    try std.testing.expect(id1 != id3);
    try std.testing.expectEqualStrings("alpha", table.get(id1));
    try std.testing.expectEqualStrings("beta", table.get(id2));
    try std.testing.expectEqualStrings("gamma", table.get(id3));
}

test "intern empty string" {
    var table = StringTable{};
    defer table.deinit(std.testing.allocator);

    const id = try table.intern(std.testing.allocator, "");
    try std.testing.expectEqualStrings("", table.get(id));

    const id2 = try table.intern(std.testing.allocator, "");
    try std.testing.expectEqual(id, id2);
}

test "intern long string" {
    var table = StringTable{};
    defer table.deinit(std.testing.allocator);

    const long: [1024]u8 = @splat('a');
    const id = try table.intern(std.testing.allocator, long[0..]);
    try std.testing.expectEqualStrings(long[0..], table.get(id));
}

test "intern many strings" {
    var table = StringTable{};
    defer table.deinit(std.testing.allocator);

    var ids: [100]StringTable.Id = undefined;
    for (0..100) |i| {
        var buf: [16]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
        ids[i] = try table.intern(std.testing.allocator, s);
    }
    try std.testing.expectEqual(@as(usize, 100), table.items.items.len);

    for (0..100) |i| {
        var buf: [16]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
        try std.testing.expectEqualStrings(s, table.get(ids[i]));
    }
}
