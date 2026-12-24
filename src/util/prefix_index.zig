//! An index of byte sequences that expression text chooses. It is a binary radix
//! (crit-bit) tree, so a lookup costs at most nine steps per byte of its own
//! key and one comparison, whatever the index holds. A hash map with a fixed
//! seed lets data choose keys that all collide.
//!
//! The index holds item ids, and the items hold the bytes. A key has a method
//! `byte(i)` that returns byte `i`, or null past the end. `items.key(id)`
//! returns such a key for a held item. A caller looks a key up with `find`,
//! and adds a missing one with `insert` at the place that `find` returned.

const std = @import("std");

pub const PrefixIndex = struct {
    /// One node for each item after the first.
    nodes: std.ArrayListUnmanaged(Node) = .empty,
    root: ?Ref = null,

    const Ref = packed struct(u32) {
        is_item: bool,
        index: u31,
    };

    /// A position of a key reads as nine bits: one that tells that the byte
    /// exists, then the eight bits of the byte. So a prefix of a key and a key
    /// with zero bytes are different keys.
    pub const Position = struct {
        byte: u32,
        bit: u4,

        fn of(self: Position, key: anytype) u1 {
            const byte: u9 = key.byte(self.byte) orelse return 0;
            return @truncate((0x100 | byte) >> (8 - self.bit));
        }

        fn before(self: Position, other: Position) bool {
            return self.byte < other.byte or (self.byte == other.byte and self.bit < other.bit);
        }

        /// The first position at which two keys differ, or null when they are
        /// equal.
        fn ofDifference(a: anytype, b: anytype) ?Position {
            var i: u32 = 0;
            while (true) : (i += 1) {
                const x: ?u8 = a.byte(i);
                const y: ?u8 = b.byte(i);
                if (x == null or y == null) {
                    return if (x == null and y == null) null else .{ .byte = i, .bit = 0 };
                }
                const differing = x.? ^ y.?;
                if (differing != 0) return .{ .byte = i, .bit = 1 + @as(u4, @clz(differing)) };
            }
        }
    };

    /// The items below a node agree up to `position` and differ there.
    const Node = struct {
        position: Position,
        children: [2]Ref,
        /// One item below this node.
        item: u32,
    };

    pub fn deinit(self: *PrefixIndex, allocator: std.mem.Allocator) void {
        self.nodes.deinit(allocator);
    }

    pub const Found = union(enum) {
        /// The item whose key equals the one that was sought.
        item: u32,
        /// The first position at which the key differs from the items that are
        /// nearest to it, or null when the index is empty.
        missing: ?Position,
    };

    pub fn find(self: *const PrefixIndex, items: anytype, key: anytype) Found {
        const id = self.nearest(key) orelse return .{ .missing = null };
        const position = Position.ofDifference(key, items.key(id)) orelse return .{ .item = id };
        return .{ .missing = position };
    }

    /// Adds item `id`, whose key `find` did not find. `missing` is what it
    /// returned, with no insert since.
    pub fn insert(
        self: *PrefixIndex,
        allocator: std.mem.Allocator,
        key: anytype,
        missing: ?Position,
        id: u31,
    ) std.mem.Allocator.Error!void {
        const leaf: Ref = .{ .is_item = true, .index = id };
        const position = missing orelse {
            self.root = leaf;
            return;
        };
        try self.nodes.ensureUnusedCapacity(allocator, 1);

        // The new node goes above the first node that splits at a later position.
        var link: *Ref = &self.root.?;
        while (!link.is_item) {
            const node = &self.nodes.items[link.index];
            if (!node.position.before(position)) break;
            link = &node.children[node.position.of(key)];
        }
        const side = position.of(key);
        var children: [2]Ref = undefined;
        children[side] = leaf;
        children[1 - side] = link.*;
        // `link` can point into `nodes`, which has room, so it does not move.
        link.* = .{ .is_item = false, .index = @intCast(self.nodes.items.len) };
        self.nodes.appendAssumeCapacity(.{ .position = position, .children = children, .item = id });
    }

    /// The one held item that can equal `key`: each other item differs from it
    /// at a position where `key` agrees with this one. Null when the index is
    /// empty.
    fn nearest(self: *const PrefixIndex, key: anytype) ?u32 {
        var ref = self.root orelse return null;
        while (!ref.is_item) {
            const node = &self.nodes.items[ref.index];
            // The items below agree past the end of `key`, so any of them does.
            if (node.position.byte > 0 and key.byte(node.position.byte - 1) == null) return node.item;
            ref = node.children[node.position.of(key)];
        }
        return ref.index;
    }
};

/// A key that is a byte slice.
pub const Bytes = struct {
    slice: []const u8,

    pub fn byte(self: Bytes, i: u32) ?u8 {
        return if (i < self.slice.len) self.slice[i] else null;
    }
};

const TestItems = struct {
    texts: []const []const u8,

    pub fn key(self: TestItems, id: u32) Bytes {
        return .{ .slice = self.texts[id] };
    }
};

fn buildAndFind(allocator: std.mem.Allocator, texts: []const []const u8, absent: []const []const u8) !void {
    const items: TestItems = .{ .texts = texts };
    var index: PrefixIndex = .{};
    defer index.deinit(allocator);
    for (texts, 0..) |text, i| {
        const key: Bytes = .{ .slice = text };
        try index.insert(allocator, key, index.find(items, key).missing, @intCast(i));
    }
    for (texts, 0..) |text, i| {
        try std.testing.expectEqual(@as(u32, @intCast(i)), index.find(items, Bytes{ .slice = text }).item);
    }
    for (absent) |text| try std.testing.expect(index.find(items, Bytes{ .slice = text }) == .missing);
}

test "prefix index tells apart prefixes, zero bytes and the empty text" {
    const texts = [_][]const u8{ "abc", "ab", "a", "ab\x00", "ab\x00\x00", "\x00", "", "b", "abd", "\xff", "abcd" };
    const absent = [_][]const u8{ "ac", "abc\x00", "\x00\x00", "abce", "c", "aa", "ab\x01", "abcde" };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, buildAndFind, .{ &texts, &absent });
    try buildAndFind(std.testing.allocator, &.{}, &.{ "", "a" });
}

test "prefix index holds a long chain of prefixes" {
    // Each text `a..ac` splits from the others one byte later, so the tree is a
    // path, and the lookup of `a` stops at its own end.
    const count = 1999;
    var buffer: [count + 1]u8 = @splat('a');
    var texts: [count + 1][]const u8 = undefined;
    var storage: std.ArrayListUnmanaged(u8) = .empty;
    defer storage.deinit(std.testing.allocator);
    try storage.ensureTotalCapacity(std.testing.allocator, count * (count + 3) / 2);
    for (texts[0..count], 1..) |*text, len| {
        buffer[len] = 'c';
        const start = storage.items.len;
        storage.appendSliceAssumeCapacity(buffer[0 .. len + 1]);
        text.* = storage.items[start..];
        buffer[len] = 'a';
    }
    texts[count] = "a";
    try buildAndFind(std.testing.allocator, &texts, &.{ "", "aa", "ac\x00" });
}
