const std = @import("std");
const prefix_index = @import("../util/prefix_index.zig");

pub const StringTable = struct {
    /// The id of any bytes.
    pub const Id = enum(u32) { _ };

    /// The id of a text that is UTF-8, which is what a string literal can
    /// hold. Only `internText` gives one.
    pub const TextId = enum(u32) { _ };

    /// The id of a text that holds no backtick, so that backticks can quote it
    /// as a name. Only `internName` gives one.
    pub const NameId = enum(u32) { _ };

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

    /// Null for bytes that are not UTF-8.
    pub fn internText(self: *StringTable, allocator: std.mem.Allocator, text: []const u8) !?TextId {
        if (!std.unicode.utf8ValidateSlice(text)) return null;
        return @fromBackingInt(@backingInt(try self.intern(allocator, text)));
    }

    /// Null for a text that holds a backtick: CEL quotes a name in backticks,
    /// and nothing escapes one inside them.
    pub fn internName(self: *StringTable, allocator: std.mem.Allocator, text: []const u8) !?NameId {
        if (std.mem.indexOfScalar(u8, text, '`') != null) return null;
        return @fromBackingInt(@backingInt(try self.intern(allocator, text)));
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

    pub fn getText(self: *const StringTable, id: TextId) []const u8 {
        return self.items.items[@backingInt(id)];
    }

    pub fn getName(self: *const StringTable, id: NameId) []const u8 {
        return self.items.items[@backingInt(id)];
    }
};

test "a text that holds a backtick is no name" {
    const allocator = std.testing.allocator;
    var table = StringTable{};
    defer table.deinit(allocator);

    for ([_][]const u8{ "`", "a`b", "`a`" }) |text| {
        // Also when the table holds it as a string.
        _ = try table.intern(allocator, text);
        try std.testing.expectEqual(null, try table.internName(allocator, text));
    }
    for ([_][]const u8{ "", "a", "first name", "in" }) |text| {
        const name = (try table.internName(allocator, text)).?;
        try std.testing.expectEqualStrings(text, table.getName(name));
    }
}

test "bytes that are not UTF-8 are no text" {
    const allocator = std.testing.allocator;
    var table = StringTable{};
    defer table.deinit(allocator);

    _ = try table.intern(allocator, "a\xff");
    try std.testing.expectEqual(null, try table.internText(allocator, "a\xff"));
    for ([_][]const u8{ "", "a`b", "é✓" }) |text| {
        const id = (try table.internText(allocator, text)).?;
        try std.testing.expectEqualStrings(text, table.getText(id));
    }
}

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
