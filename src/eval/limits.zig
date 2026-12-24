//! The cost budget and the deadline of an evaluation.
//!
//! A library function gets only an allocator and its arguments, so the
//! allocator carries the limits: `Meter.allocator` charges each allocation, and
//! `charge` finds the meter behind it for work that allocates nothing.

const builtin = @import("builtin");
const std = @import("std");

pub const Error = error{ CostBudgetExceeded, DeadlineExceeded };

// The meter counts in bytes. In ReleaseFast on x86-64, under the "cost
// calibration" of `zig build perf -Doptimize=ReleaseFast`, an evaluated node
// takes about 30 ns and each unit of other work takes:
// - 1 KiB allocated and filled: under 10 ns.
// - 1 KiB compared: 200 to 700 ns. Large comparisons end later than the node
//   count suggests, by this factor.
// - 16 element comparisons: about 60 ns.
// - 16 steps of a regular expression search: about 35 ns.
// A read of a named time zone takes about 3 us.

/// One unit of the budget.
pub const unit = 1024;
/// One element comparison or one step of a regular expression search.
pub const step = unit / 16;

/// How much may be spent between two reads of the clock.
const clock_interval = 64 * unit;

pub const Meter = struct {
    child: std.mem.Allocator,
    spent: u64 = 0,
    limit: u64,
    deadline_ns: ?u64,
    /// `spent` from which on `check` has something to do.
    check_at: u64 = 0,
    /// The first limit that was hit. Each later charge fails with it.
    err: ?Error = null,

    /// Null when there is neither a budget nor a deadline: the evaluation then
    /// uses `child` itself.
    pub fn init(child: std.mem.Allocator, budget: ?u64, timeout_ns: ?u64) ?Meter {
        // Without an OS there is no monotonic clock, and no deadline.
        const timeout = if (comptime builtin.os.tag == .freestanding) null else timeout_ns;
        if (budget == null and timeout == null) return null;
        return .{
            .child = child,
            // A part of a unit is free.
            .limit = if (budget) |units| units *| unit +| (unit - 1) else std.math.maxInt(u64),
            .deadline_ns = if (timeout) |ns| monotonicNowNs() +| ns else null,
        };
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
    try std.testing.expect(Meter.init(std.testing.allocator, null, null) == null);

    var meter = Meter.init(std.testing.allocator, 2, null).?;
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
    var meter = Meter.init(std.testing.allocator, null, 0).?;
    try std.testing.expectError(error.DeadlineExceeded, meter.spend(0));
}
