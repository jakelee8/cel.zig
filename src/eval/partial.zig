const std = @import("std");
const values = @import("../env/value.zig");
const limits = @import("limits.zig");
const mergeSort = @import("../util/sort.zig").mergeSort;

pub const Qualifier = union(enum) {
    wildcard,
    string: []u8,
    int: i64,
    uint: u64,
    double: f64,
    bool: bool,

    pub fn clone(self: Qualifier, allocator: std.mem.Allocator) !Qualifier {
        return switch (self) {
            .wildcard, .int, .uint, .double, .bool => self,
            .string => |text| .{ .string = try allocator.dupe(u8, text) },
        };
    }

    pub fn deinit(self: *Qualifier, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .string => |text| allocator.free(text),
            else => {},
        }
    }

    pub fn eql(a: Qualifier, b: Qualifier) bool {
        const tag_a = std.meta.activeTag(a);
        const tag_b = std.meta.activeTag(b);
        if (tag_a != tag_b) return false;
        return switch (a) {
            .wildcard => true,
            .string => |text| std.mem.eql(u8, text, b.string),
            .int => |v| v == b.int,
            .uint => |v| v == b.uint,
            .double => |v| v == b.double,
            .bool => |v| v == b.bool,
        };
    }

    /// Whether `pattern` names the qualifier `actual`. Numbers match by value
    /// across int, uint and double, and no NaN or infinity matches.
    pub fn matchesPattern(actual: Qualifier, pattern: Qualifier) bool {
        if (pattern == .wildcard) return true;
        const number = actual.asNumber() orelse return actual.eql(pattern);
        const wanted = pattern.asNumber() orelse return false;
        // Only an infinity equals an infinity, so `actual` is the one to check.
        return number.eql(wanted) and (number != .double or std.math.isFinite(number.double));
    }

    fn asNumber(self: Qualifier) ?values.Value {
        return switch (self) {
            .int => |v| .{ .int = v },
            .uint => |v| .{ .uint = v },
            .double => |v| .{ .double = v },
            .wildcard, .string, .bool => null,
        };
    }
};

pub const AttributePattern = struct {
    variable: []u8,
    qualifiers: std.ArrayListUnmanaged(Qualifier) = .empty,

    pub fn init(allocator: std.mem.Allocator, variable: []const u8) !AttributePattern {
        return .{ .variable = try allocator.dupe(u8, variable) };
    }

    pub fn deinit(self: *AttributePattern, allocator: std.mem.Allocator) void {
        allocator.free(self.variable);
        for (self.qualifiers.items) |*qualifier| qualifier.deinit(allocator);
        self.qualifiers.deinit(allocator);
    }

    pub fn clone(self: *const AttributePattern, allocator: std.mem.Allocator) !AttributePattern {
        var out = try init(allocator, self.variable);
        errdefer out.deinit(allocator);
        try out.qualifiers.ensureTotalCapacity(allocator, self.qualifiers.items.len);
        for (self.qualifiers.items) |qualifier| {
            out.qualifiers.appendAssumeCapacity(try qualifier.clone(allocator));
        }
        return out;
    }

    pub fn qualString(self: *AttributePattern, allocator: std.mem.Allocator, value: []const u8) !void {
        const text = try allocator.dupe(u8, value);
        errdefer allocator.free(text);
        try self.qualifiers.append(allocator, .{ .string = text });
    }

    pub fn qualInt(self: *AttributePattern, allocator: std.mem.Allocator, value: i64) !void {
        try self.qualifiers.append(allocator, .{ .int = value });
    }

    pub fn qualUint(self: *AttributePattern, allocator: std.mem.Allocator, value: u64) !void {
        try self.qualifiers.append(allocator, .{ .uint = value });
    }

    pub fn qualBool(self: *AttributePattern, allocator: std.mem.Allocator, value: bool) !void {
        try self.qualifiers.append(allocator, .{ .bool = value });
    }

    pub fn wildcard(self: *AttributePattern, allocator: std.mem.Allocator) !void {
        try self.qualifiers.append(allocator, .wildcard);
    }

    pub fn overlapMatch(self: *const AttributePattern, trail: *const AttributeTrail) ?usize {
        if (!std.mem.eql(u8, self.variable, trail.variable)) return null;
        const shared = @min(self.qualifiers.items.len, trail.qualifiers.items.len);
        for (0..shared) |i| {
            if (!trail.qualifiers.items[i].matchesPattern(self.qualifiers.items[i])) return null;
        }
        return shared;
    }
};

pub const AttributeTrail = struct {
    variable: []u8,
    qualifiers: std.ArrayListUnmanaged(Qualifier) = .empty,

    pub fn init(allocator: std.mem.Allocator, variable: []const u8) !AttributeTrail {
        return .{ .variable = try allocator.dupe(u8, variable) };
    }

    pub fn deinit(self: *AttributeTrail, allocator: std.mem.Allocator) void {
        allocator.free(self.variable);
        for (self.qualifiers.items) |*qualifier| qualifier.deinit(allocator);
        self.qualifiers.deinit(allocator);
    }

    pub fn clone(self: *const AttributeTrail, allocator: std.mem.Allocator) !AttributeTrail {
        var out = try init(allocator, self.variable);
        errdefer out.deinit(allocator);
        try out.qualifiers.ensureTotalCapacity(allocator, self.qualifiers.items.len);
        for (self.qualifiers.items) |qualifier| {
            out.qualifiers.appendAssumeCapacity(try qualifier.clone(allocator));
        }
        return out;
    }

    pub fn append(self: *AttributeTrail, allocator: std.mem.Allocator, qualifier: Qualifier) !void {
        var owned = try qualifier.clone(allocator);
        errdefer owned.deinit(allocator);
        try self.qualifiers.append(allocator, owned);
    }

    pub fn eql(a: *const AttributeTrail, b: *const AttributeTrail) bool {
        if (!std.mem.eql(u8, a.variable, b.variable)) return false;
        if (a.qualifiers.items.len != b.qualifiers.items.len) return false;
        for (a.qualifiers.items, b.qualifiers.items) |lhs, rhs| {
            if (!lhs.eql(rhs)) return false;
        }
        return true;
    }
};

pub const UnknownCause = struct {
    expr_id: i64,
    trail: AttributeTrail,
};

pub const UnknownSet = struct {
    causes: std.ArrayListUnmanaged(UnknownCause) = .empty,

    pub fn deinit(self: *UnknownSet, allocator: std.mem.Allocator) void {
        for (self.causes.items) |*cause| cause.trail.deinit(allocator);
        self.causes.deinit(allocator);
    }

    pub fn clone(self: *const UnknownSet, allocator: std.mem.Allocator) !UnknownSet {
        var out: UnknownSet = .{};
        errdefer out.deinit(allocator);
        try out.causes.ensureTotalCapacity(allocator, self.causes.items.len);
        for (self.causes.items) |cause| {
            out.causes.appendAssumeCapacity(.{
                .expr_id = cause.expr_id,
                .trail = try cause.trail.clone(allocator),
            });
        }
        return out;
    }

    pub fn add(self: *UnknownSet, allocator: std.mem.Allocator, expr_id: i64, trail: AttributeTrail) !void {
        for (self.causes.items) |existing| {
            if (existing.expr_id == expr_id and existing.trail.eql(&trail)) {
                var temp = trail;
                temp.deinit(allocator);
                return;
            }
        }
        try self.causes.append(allocator, .{
            .expr_id = expr_id,
            .trail = trail,
        });
    }

    pub fn merge(self: *UnknownSet, allocator: std.mem.Allocator, other: *const UnknownSet) !void {
        for (other.causes.items) |cause| {
            var trail = try cause.trail.clone(allocator);
            errdefer trail.deinit(allocator);
            try self.add(allocator, cause.expr_id, trail);
        }
    }

    pub fn eql(a: *const UnknownSet, b: *const UnknownSet) bool {
        if (a.causes.items.len != b.causes.items.len) return false;
        for (a.causes.items) |lhs| {
            var found = false;
            for (b.causes.items) |rhs| {
                if (lhs.expr_id == rhs.expr_id and lhs.trail.eql(&rhs.trail)) {
                    found = true;
                    break;
                }
            }
            if (!found) return false;
        }
        return true;
    }
};

/// Gathers the causes of many unknown sets. `UnknownSet.merge` compares each
/// cause with every other one; this removes duplicates by a sort.
pub const UnknownCollector = struct {
    causes: std.ArrayListUnmanaged(UnknownCause) = .empty,

    pub fn deinit(self: *UnknownCollector, allocator: std.mem.Allocator) void {
        for (self.causes.items) |*cause| cause.trail.deinit(allocator);
        self.causes.deinit(allocator);
    }

    pub fn append(self: *UnknownCollector, allocator: std.mem.Allocator, set: *const UnknownSet) !void {
        if (self.causes.items.len + set.causes.items.len > self.causes.capacity) {
            // Before the list grows, so that its size stays near the number of
            // distinct causes. Room for twice that keeps removals far apart.
            try self.removeDuplicates(allocator);
            try self.causes.ensureTotalCapacity(allocator, 2 * (self.causes.items.len + set.causes.items.len));
        }
        for (set.causes.items) |cause| {
            self.causes.appendAssumeCapacity(.{
                .expr_id = cause.expr_id,
                .trail = try cause.trail.clone(allocator),
            });
        }
    }

    /// The distinct causes, each where it was first appended. Leaves the
    /// collector empty.
    pub fn finish(self: *UnknownCollector, allocator: std.mem.Allocator) !UnknownSet {
        try self.removeDuplicates(allocator);
        const set: UnknownSet = .{ .causes = self.causes };
        self.causes = .empty;
        return set;
    }

    fn removeDuplicates(self: *UnknownCollector, allocator: std.mem.Allocator) !void {
        const causes = self.causes.items;
        if (causes.len < 2) return;
        const order = try allocator.alloc(u32, causes.len);
        defer allocator.free(order);
        for (order, 0..) |*index, i| index.* = @intCast(i);
        const context: SortContext = .{ .causes = causes, .allocator = allocator };
        try mergeSort(u32, limits.Error, allocator, order, context, SortContext.lessThan);

        // The sort is stable, so a run of equal causes starts with the first.
        // The others are moved to the front of `order`.
        var first = order[0];
        var dropped: usize = 0;
        for (order[1..]) |index| {
            if (try context.compare(first, index) == .eq) {
                order[dropped] = index;
                dropped += 1;
            } else {
                first = index;
            }
        }
        if (dropped == 0) return;
        std.mem.sortUnstable(u32, order[0..dropped], {}, std.sort.asc(u32));
        var kept: usize = 0;
        var next: usize = 0;
        for (causes, 0..) |cause, i| {
            if (next < dropped and order[next] == i) {
                var duplicate = cause;
                duplicate.trail.deinit(allocator);
                next += 1;
            } else {
                causes[kept] = cause;
                kept += 1;
            }
        }
        self.causes.shrinkRetainingCapacity(kept);
    }

    const SortContext = struct {
        causes: []const UnknownCause,
        /// Carries the meter that the comparisons charge.
        allocator: std.mem.Allocator,

        fn lessThan(self: SortContext, a: u32, b: u32) limits.Error!bool {
            return try self.compare(a, b) == .lt;
        }

        /// `.eq` exactly where `UnknownSet.add` keeps one of the two.
        fn compare(self: SortContext, a: u32, b: u32) limits.Error!std.math.Order {
            const left = &self.causes[a];
            const right = &self.causes[b];
            try limits.charge(self.allocator, 1 + left.trail.qualifiers.items.len);
            var order = std.math.order(left.expr_id, right.expr_id);
            if (order != .eq) return order;
            order = try values.orderBytes(self.allocator, left.trail.variable, right.trail.variable);
            if (order != .eq) return order;
            const lhs = left.trail.qualifiers.items;
            const rhs = right.trail.qualifiers.items;
            const shared = @min(lhs.len, rhs.len);
            for (lhs[0..shared], rhs[0..shared]) |x, y| {
                order = try orderQualifiers(self.allocator, x, y);
                if (order != .eq) return order;
            }
            return std.math.order(lhs.len, rhs.len);
        }
    };
};

fn orderQualifiers(allocator: std.mem.Allocator, a: Qualifier, b: Qualifier) limits.Error!std.math.Order {
    const tags = std.math.order(@backingInt(a), @backingInt(b));
    if (tags != .eq) return tags;
    return switch (a) {
        .wildcard => .eq,
        .string => |text| try values.orderBytes(allocator, text, b.string),
        .int => |v| std.math.order(v, b.int),
        .uint => |v| std.math.order(v, b.uint),
        // By bits, so that NaN has a place. Adding zero makes -0.0 the 0.0
        // that it equals.
        .double => |v| std.math.order(@as(u64, @bitCast(v + 0.0)), @as(u64, @bitCast(b.double + 0.0))),
        .bool => |v| std.math.order(@intFromBool(v), @intFromBool(b.bool)),
    };
}

pub fn singletonUnknown(
    allocator: std.mem.Allocator,
    expr_id: i64,
    variable: []const u8,
    qualifiers: []const Qualifier,
) !UnknownSet {
    var trail = try AttributeTrail.init(allocator, variable);
    errdefer trail.deinit(allocator);
    for (qualifiers) |qualifier| {
        try trail.append(allocator, qualifier);
    }
    var set: UnknownSet = .{};
    try set.add(allocator, expr_id, trail);
    return set;
}

test "unknown sets merge and dedupe" {
    var set = try singletonUnknown(std.testing.allocator, 1, "x", &.{});
    defer set.deinit(std.testing.allocator);

    var other = try singletonUnknown(std.testing.allocator, 1, "x", &.{});
    defer other.deinit(std.testing.allocator);
    try set.merge(std.testing.allocator, &other);

    try std.testing.expectEqual(@as(usize, 1), set.causes.items.len);
}

test "a collector keeps the first of each cause, in order" {
    const allocator = std.testing.allocator;
    var collector: UnknownCollector = .{};
    defer collector.deinit(allocator);
    var expected: UnknownSet = .{};
    defer expected.deinit(allocator);

    var prng = std.Random.DefaultPrng.init(3);
    for (0..200) |_| {
        const id = prng.random().uintLessThan(u8, 40);
        var set = try singletonUnknown(allocator, id % 4, "x", &.{.{ .int = id }});
        defer set.deinit(allocator);
        try collector.append(allocator, &set);
        try expected.merge(allocator, &set);
    }
    var actual = try collector.finish(allocator);
    defer actual.deinit(allocator);
    try std.testing.expectEqual(expected.causes.items.len, actual.causes.items.len);
    for (expected.causes.items, actual.causes.items) |a, b| {
        try std.testing.expectEqual(a.expr_id, b.expr_id);
        try std.testing.expect(a.trail.eql(&b.trail));
    }
}

test "eval-limits-ignore-work-size: the sort of causes charges the bytes it compares" {
    const allocator = std.testing.allocator;
    var meter = limits.Meter.init(allocator, .{ .budget = 1 << 30 }).?;
    const metered = meter.allocator();
    var collector: UnknownCollector = .{};
    defer collector.deinit(metered);

    const len = 1 << 20;
    const key = try allocator.alloc(u8, len);
    defer allocator.free(key);
    @memset(key, 'a');
    for ([_]u8{ 'x', 'y' }) |last| {
        key[len - 1] = last;
        var set = try singletonUnknown(allocator, 1, "m", &.{.{ .string = key }});
        defer set.deinit(allocator);
        try collector.append(metered, &set);
    }
    const before = meter.spent;
    var causes = try collector.finish(metered);
    defer causes.deinit(metered);
    try std.testing.expect(meter.spent - before >= len);
}

test "attribute pattern overlap handles prefix and numeric qualifiers" {
    var pattern = try AttributePattern.init(std.testing.allocator, "a");
    defer pattern.deinit(std.testing.allocator);
    try pattern.qualString(std.testing.allocator, "b");
    try pattern.qualInt(std.testing.allocator, 1);

    var trail = try AttributeTrail.init(std.testing.allocator, "a");
    defer trail.deinit(std.testing.allocator);
    var field: Qualifier = .{ .string = try std.testing.allocator.dupe(u8, "b") };
    defer field.deinit(std.testing.allocator);
    try trail.append(std.testing.allocator, field);
    try trail.append(std.testing.allocator, .{ .double = 1.0 });

    try std.testing.expectEqual(@as(?usize, 2), pattern.overlapMatch(&trail));
}

test "UnknownSet creation and basic operations" {
    var set = try singletonUnknown(std.testing.allocator, 1, "x", &.{});
    defer set.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), set.causes.items.len);
    try std.testing.expectEqual(@as(i64, 1), set.causes.items[0].expr_id);
    try std.testing.expectEqualStrings("x", set.causes.items[0].trail.variable);
}

test "UnknownSet merge combines distinct causes" {
    var set_a = try singletonUnknown(std.testing.allocator, 1, "x", &.{});
    defer set_a.deinit(std.testing.allocator);

    var set_b = try singletonUnknown(std.testing.allocator, 2, "y", &.{});
    defer set_b.deinit(std.testing.allocator);

    try set_a.merge(std.testing.allocator, &set_b);
    try std.testing.expectEqual(@as(usize, 2), set_a.causes.items.len);
}

test "UnknownSet eql checks content equality" {
    var set_a = try singletonUnknown(std.testing.allocator, 1, "x", &.{});
    defer set_a.deinit(std.testing.allocator);

    var set_b = try singletonUnknown(std.testing.allocator, 1, "x", &.{});
    defer set_b.deinit(std.testing.allocator);

    try std.testing.expect(set_a.eql(&set_b));

    var set_c = try singletonUnknown(std.testing.allocator, 2, "y", &.{});
    defer set_c.deinit(std.testing.allocator);

    try std.testing.expect(!set_a.eql(&set_c));
}

test "UnknownSet clone produces independent copy" {
    var original = try singletonUnknown(std.testing.allocator, 1, "x", &.{});
    defer original.deinit(std.testing.allocator);

    var cloned = try original.clone(std.testing.allocator);
    defer cloned.deinit(std.testing.allocator);

    try std.testing.expect(original.eql(&cloned));
    try std.testing.expectEqual(@as(usize, 1), cloned.causes.items.len);
}

test "AttributePattern with qualifiers matches trail" {
    var pattern = try AttributePattern.init(std.testing.allocator, "req");
    defer pattern.deinit(std.testing.allocator);
    try pattern.qualString(std.testing.allocator, "auth");
    try pattern.wildcard(std.testing.allocator);

    // Trail that matches the pattern
    var trail = try AttributeTrail.init(std.testing.allocator, "req");
    defer trail.deinit(std.testing.allocator);
    var q1: Qualifier = .{ .string = try std.testing.allocator.dupe(u8, "auth") };
    defer q1.deinit(std.testing.allocator);
    try trail.append(std.testing.allocator, q1);
    try trail.append(std.testing.allocator, .{ .int = 42 });

    try std.testing.expectEqual(@as(?usize, 2), pattern.overlapMatch(&trail));
}

test "AttributePattern no match on different variable" {
    var pattern = try AttributePattern.init(std.testing.allocator, "req");
    defer pattern.deinit(std.testing.allocator);

    var trail = try AttributeTrail.init(std.testing.allocator, "other");
    defer trail.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(?usize, null), pattern.overlapMatch(&trail));
}

test "AttributeTrail eql and clone" {
    var trail_a = try AttributeTrail.init(std.testing.allocator, "x");
    defer trail_a.deinit(std.testing.allocator);
    try trail_a.append(std.testing.allocator, .{ .int = 1 });

    var trail_b = try trail_a.clone(std.testing.allocator);
    defer trail_b.deinit(std.testing.allocator);

    try std.testing.expect(trail_a.eql(&trail_b));

    // Different trail
    var trail_c = try AttributeTrail.init(std.testing.allocator, "x");
    defer trail_c.deinit(std.testing.allocator);
    try trail_c.append(std.testing.allocator, .{ .int = 2 });

    try std.testing.expect(!trail_a.eql(&trail_c));
}

test "Qualifier matchesPattern" {
    const cases = [_]struct {
        qualifier: Qualifier,
        pattern: Qualifier,
        expected: bool,
    }{
        // wildcard matches everything
        .{ .qualifier = .{ .int = 42 }, .pattern = .wildcard, .expected = true },
        .{ .qualifier = .{ .uint = 10 }, .pattern = .wildcard, .expected = true },
        .{ .qualifier = .{ .double = 3.14 }, .pattern = .wildcard, .expected = true },
        // cross-numeric: int matches uint
        .{ .qualifier = .{ .int = 5 }, .pattern = .{ .uint = 5 }, .expected = true },
        // cross-numeric: uint matches int
        .{ .qualifier = .{ .uint = 5 }, .pattern = .{ .int = 5 }, .expected = true },
        // cross-numeric: int matches double
        .{ .qualifier = .{ .int = 5 }, .pattern = .{ .double = 5.0 }, .expected = true },
        // negative int does not match uint
        .{ .qualifier = .{ .int = -1 }, .pattern = .{ .uint = 1 }, .expected = false },
        // exact int match
        .{ .qualifier = .{ .int = 7 }, .pattern = .{ .int = 7 }, .expected = true },
        // int mismatch
        .{ .qualifier = .{ .int = 7 }, .pattern = .{ .int = 8 }, .expected = false },
        // no integer is rounded to a double
        .{ .qualifier = .{ .int = (1 << 53) + 1 }, .pattern = .{ .double = 0x1p53 }, .expected = false },
        .{ .qualifier = .{ .double = 0x1p53 }, .pattern = .{ .int = (1 << 53) + 1 }, .expected = false },
        .{ .qualifier = .{ .uint = std.math.maxInt(u64) }, .pattern = .{ .double = 0x1p64 }, .expected = false },
        // no NaN and no infinity matches
        .{ .qualifier = .{ .double = std.math.inf(f64) }, .pattern = .{ .double = std.math.inf(f64) }, .expected = false },
        .{ .qualifier = .{ .double = std.math.nan(f64) }, .pattern = .{ .double = std.math.nan(f64) }, .expected = false },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, case.qualifier.matchesPattern(case.pattern));
    }
}

test "singletonUnknown with qualifiers" {
    var set = try singletonUnknown(std.testing.allocator, 3, "request", &.{.{ .string = @constCast("auth") }});
    defer set.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), set.causes.items.len);
    try std.testing.expectEqual(@as(usize, 1), set.causes.items[0].trail.qualifiers.items.len);
    try std.testing.expectEqualStrings("auth", set.causes.items[0].trail.qualifiers.items[0].string);
}
