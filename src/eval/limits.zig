//! The cost budget, the deadline and the cancel flag of an evaluation.
//!
//! A library function gets only an allocator and its arguments, so the
//! allocator carries the limits: `Meter.allocator` charges each allocation, and
//! `charge` finds the meter behind it for work that allocates nothing.

const builtin = @import("builtin");
const std = @import("std");

pub const Error = error{ CostBudgetExceeded, DeadlineExceeded, Cancelled };

// The meter counts in bytes. In ReleaseFast on x86-64, under the "cost
// calibration" of `zig build perf -Doptimize=ReleaseFast`, an evaluated node
// takes about 30 ns and each unit of other work takes:
// - 1 KiB allocated and filled: under 10 ns.
// - 1 KiB compared: 200 to 700 ns. Large comparisons end later than the node
//   count suggests, by this factor.
// - 16 element comparisons: about 60 ns.
// - 16 steps of a regular expression search: about 45 ns on the small engine
//   and 45 to 75 ns on `cel.re2`, the most in its backtracker.
// A read of a named time zone takes about 3 us.

/// One unit of the budget.
pub const unit = 1024;
/// One element comparison or one step of a regular expression search.
pub const step = unit / 16;

/// How much may be spent between two reads of the clock and of the cancel
/// flag.
const clock_interval = 64 * unit;

/// What an evaluation measures and what stops it.
pub const Limits = struct {
    /// The units that may be spent.
    budget: ?u64 = null,
    /// A time from the start. A freestanding target has no clock and no
    /// deadline.
    deadline_ns: ?u64 = null,
    /// Another thread stores true to end the evaluation.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Receives the units that were spent, rounded up.
    cost: ?*u64 = null,
};

pub const Meter = struct {
    child: std.mem.Allocator,
    spent: u64 = 0,
    limit: u64,
    deadline_ns: ?u64,
    cancel: ?*const std.atomic.Value(bool),
    cost: ?*u64,
    /// `spent` from which on `check` has something to do.
    check_at: u64 = 0,
    /// The first limit that was hit. Each later charge fails with it.
    err: ?Error = null,

    /// Null when `limits` asks for nothing: the evaluation then uses `child`
    /// itself.
    pub fn init(child: std.mem.Allocator, limits: Limits) ?Meter {
        const timeout = if (comptime builtin.os.tag == .freestanding) null else limits.deadline_ns;
        if (limits.budget == null and timeout == null and limits.cancel == null and limits.cost == null) return null;
        // An evaluation that ends before it runs spent nothing.
        if (limits.cost) |out| out.* = 0;
        return .{
            .child = child,
            // A part of a unit is free.
            .limit = if (limits.budget) |units| units *| unit +| (unit - 1) else std.math.maxInt(u64),
            .deadline_ns = if (timeout) |ns| monotonicNowNs() +| ns else null,
            .cancel = limits.cancel,
            .cost = limits.cost,
        };
    }

    /// Writes what was spent to `Limits.cost`.
    pub fn report(self: *const Meter) void {
        if (self.cost) |out| out.* = (self.spent +| (unit - 1)) / unit;
    }

    /// The meter behind `from`, when it is one of a meter.
    pub fn of(from: std.mem.Allocator) ?*Meter {
        if (from.vtable != &vtable) return null;
        return @ptrCast(@alignCast(from.ptr));
    }

    /// Forwards to `child`, so either can free what the other allocated.
    pub fn allocator(self: *Meter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn spend(self: *Meter, amount: u64) Error!void {
        self.spent +|= amount;
        if (self.spent >= self.check_at) return self.check();
    }

    fn check(self: *Meter) Error!void {
        if (self.err) |err| return err;
        if (self.spent > self.limit) return self.fail(error.CostBudgetExceeded);
        self.check_at = self.limit +| 1;
        if (self.cancel) |cancel| {
            if (cancel.load(.monotonic)) return self.fail(error.Cancelled);
            self.check_at = @min(self.check_at, self.spent +| clock_interval);
        }
        if (comptime builtin.os.tag != .freestanding) {
            if (self.deadline_ns) |deadline| {
                if (monotonicNowNs() >= deadline) return self.fail(error.DeadlineExceeded);
                self.check_at = @min(self.check_at, self.spent +| clock_interval);
            }
        }
    }

    fn fail(self: *Meter, err: Error) Error {
        self.err = err;
        self.check_at = 0;
        return err;
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        self.spend(len) catch return null;
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    /// Whether memory may grow from `old` to `new` bytes. When not, the caller
    /// allocates anew, and `alloc` records the error.
    fn mayGrow(self: *const Meter, old: usize, new: usize) bool {
        return new <= old or (self.err == null and self.spent +| (new - old) <= self.limit);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        if (!self.mayGrow(memory.len, new_len)) return false;
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        // The memory has grown: a passed deadline fails the next charge.
        self.spend(new_len -| memory.len) catch {};
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        if (!self.mayGrow(memory.len, new_len)) return null;
        const out = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.spend(new_len -| memory.len) catch {};
        return out;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

/// Charges `steps` of work that grows faster than the size of the arguments of
/// a function. A host function passes the allocator that it was given: an
/// allocator that wraps it hides the meter. Does nothing for an evaluation
/// without limits.
pub fn charge(allocator: std.mem.Allocator, steps: u64) Error!void {
    if (Meter.of(allocator)) |meter| try meter.spend(steps *| step);
}

pub fn monotonicNowNs() u64 {
    if (comptime builtin.os.tag == .freestanding) {
        return 0;
    } else {
        const clock_id: std.c.clockid_t = switch (builtin.os.tag) {
            .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => .UPTIME_RAW,
            else => .MONOTONIC,
        };
        var ts: std.c.timespec = undefined;
        const rc = std.c.clock_gettime(clock_id, &ts);
        std.debug.assert(rc == 0);
        return (@as(u64, @intCast(ts.sec)) * std.time.ns_per_s) + @as(u64, @intCast(ts.nsec));
    }
}

test "a meter charges allocations, growth and steps, and keeps the first limit" {
    try std.testing.expect(Meter.init(std.testing.allocator, .{}) == null);

    var meter = Meter.init(std.testing.allocator, .{ .budget = 2 }).?;
    const allocator = meter.allocator();
    // Under one unit more than the budget is free.
    var bytes = try allocator.alloc(u8, 2 * unit);
    defer std.testing.allocator.free(bytes);
    try charge(allocator, 15);
    try std.testing.expectEqual(@as(?Error, null), meter.err);

    try std.testing.expect(!allocator.resize(bytes, 4 * unit));
    try std.testing.expectError(error.OutOfMemory, allocator.realloc(bytes, 4 * unit));
    try std.testing.expectEqual(@as(?Error, error.CostBudgetExceeded), meter.err);
    try std.testing.expectError(error.CostBudgetExceeded, charge(allocator, 0));
    // Freeing and shrinking still work.
    bytes = try allocator.realloc(bytes, unit);

    try charge(std.testing.allocator, std.math.maxInt(u64));
}

test "a meter reads the clock" {
    var meter = Meter.init(std.testing.allocator, .{ .deadline_ns = 0 }).?;
    try std.testing.expectError(error.DeadlineExceeded, meter.spend(0));
}

test "a meter reads the cancel flag at each clock interval" {
    var cancel: std.atomic.Value(bool) = .init(false);
    var cost: u64 = 99;
    var meter = Meter.init(std.testing.allocator, .{ .cancel = &cancel, .cost = &cost }).?;
    try std.testing.expectEqual(0, cost);
    try meter.spend(1);
    cancel.store(true, .monotonic);
    try meter.spend(clock_interval - 1);
    try std.testing.expectError(error.Cancelled, meter.spend(1));
    meter.report();
    try std.testing.expectEqual(65, cost);
}
