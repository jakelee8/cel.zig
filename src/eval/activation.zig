const std = @import("std");
const partial = @import("partial.zig");
const value = @import("../env/value.zig");

pub const Activation = struct {
    allocator: std.mem.Allocator,
    vars: std.StringHashMapUnmanaged(value.Value) = .empty,
    unknown_patterns: std.ArrayListUnmanaged(partial.AttributePattern) = .empty,

    pub fn init(allocator: std.mem.Allocator) Activation {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Activation) void {
        self.clearRetainingCapacity();
        self.vars.deinit(self.allocator);
        self.unknown_patterns.deinit(self.allocator);
    }

    pub fn clearRetainingCapacity(self: *Activation) void {
        var it = self.vars.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.vars.clearRetainingCapacity();
        for (self.unknown_patterns.items) |*pattern| pattern.deinit(self.allocator);
        self.unknown_patterns.clearRetainingCapacity();
    }

    pub fn put(self: *Activation, name: []const u8, val: value.Value) !void {
        const owned_val = try val.clone(self.allocator);
        // putOwned consumes owned_val on both success and failure, so no
        // errdefer needed here.
        try self.putOwned(name, owned_val);
    }

    /// Takes ownership of `val`. On any error path the caller's value is
    /// deinit'd before returning, so callers (including putString/putBytes)
    /// don't need their own errdefer when they pass freshly-allocated values.
    pub fn putOwned(self: *Activation, name: []const u8, val: value.Value) !void {
        var owned = val;
        errdefer owned.deinit(self.allocator);

        if (self.vars.getPtr(name)) |existing| {
            existing.deinit(self.allocator);
            existing.* = owned;
            return;
        }

        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        try self.vars.put(self.allocator, owned_name, owned);
    }

    pub fn putString(self: *Activation, name: []const u8, text: []const u8) !void {
        return self.putOwned(name, .{ .string = try self.allocator.dupe(u8, text) });
    }

    pub fn putBytes(self: *Activation, name: []const u8, data: []const u8) !void {
        return self.putOwned(name, .{ .bytes = try self.allocator.dupe(u8, data) });
    }

    pub fn get(self: *const Activation, name: []const u8) ?value.Value {
        return self.vars.get(name);
    }

    pub fn addUnknownPattern(self: *Activation, pattern: *const partial.AttributePattern) !void {
        var owned = try pattern.clone(self.allocator);
        errdefer owned.deinit(self.allocator);
        try self.unknown_patterns.append(self.allocator, owned);
    }

    pub fn addUnknownVariable(self: *Activation, name: []const u8) !void {
        var pattern = try partial.AttributePattern.init(self.allocator, name);
        errdefer pattern.deinit(self.allocator);
        try self.unknown_patterns.append(self.allocator, pattern);
    }
};

test "an activation gives the last value that was put under a name" {
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    try std.testing.expect(activation.get("x") == null);

    try activation.put("x", .{ .int = 1 });
    try activation.put("z", .{ .bool = true });
    try activation.putString("name", "first");
    try activation.putBytes("data", "\x01\x02\x03");
    try activation.putOwned("greeting", .{ .string = try std.testing.allocator.dupe(u8, "hello") });
    // A replaced value is freed.
    try activation.put("x", .{ .int = 99 });
    try activation.putString("name", "second");

    try std.testing.expectEqual(99, activation.get("x").?.int);
    try std.testing.expectEqual(true, activation.get("z").?.bool);
    try std.testing.expectEqualStrings("second", activation.get("name").?.string);
    try std.testing.expectEqualStrings("\x01\x02\x03", activation.get("data").?.bytes);
    try std.testing.expectEqualStrings("hello", activation.get("greeting").?.string);
    for ([_][]const u8{ "y", "", "xyz" }) |missing| try std.testing.expect(activation.get(missing) == null);

    activation.clearRetainingCapacity();
    try std.testing.expect(activation.get("name") == null);
    try std.testing.expect(activation.get("x") == null);
    try activation.putString("name", "third");
    try std.testing.expectEqualStrings("third", activation.get("name").?.string);
}

test "an activation holds unknown patterns until it is cleared" {
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    try activation.addUnknownVariable("request");
    var pattern = try partial.AttributePattern.init(std.testing.allocator, "response");
    defer pattern.deinit(std.testing.allocator);
    try pattern.qualString(std.testing.allocator, "body");
    try activation.addUnknownPattern(&pattern);
    try std.testing.expectEqual(2, activation.unknown_patterns.items.len);
    try std.testing.expectEqualStrings("request", activation.unknown_patterns.items[0].variable);
    try std.testing.expectEqualStrings("response", activation.unknown_patterns.items[1].variable);
    try std.testing.expectEqual(1, activation.unknown_patterns.items[1].qualifiers.items.len);

    activation.clearRetainingCapacity();
    try std.testing.expectEqual(0, activation.unknown_patterns.items.len);
}

fn putString(allocator: std.mem.Allocator) !void {
    var activation = Activation.init(allocator);
    defer activation.deinit();
    try activation.putString("k", "v");
}

test "a put that runs out of memory leaves nothing behind" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, putString, .{});
}
