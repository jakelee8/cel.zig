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
    /// Receives the units that were spent, rounded down. So it is never above
    /// a budget that the evaluation kept, and is enough as a budget.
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
        if (self.cost) |out| out.* = self.spent / unit;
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

    /// `vtable` for `arenaChild`.
    const block_vtable: std.mem.Allocator.VTable = .{
        .alloc = allocBlock,
        .resize = resize,
        .remap = remap,
        .free = freeBlock,
    };

    const block_alignment: std.mem.Alignment = .@"16";

    fn allocBlock(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        return alloc(ctx, len, alignment.max(block_alignment), ret_addr);
    }

    fn freeBlock(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        free(ctx, memory, alignment.max(block_alignment), ret_addr);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        self.spend(len) catch return null;
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    // Whether memory can change its size in place is the child's choice, so
    // the charge would depend on the child. Refusing both makes each change of
    // a size one new allocation, which `alloc` charges.
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

/// The allocator to build an arena on, for one that sits on `allocator`. An
/// arena pads by the address of its block, so what it asks a meter for would
/// depend on the meter's child. The blocks of this allocator come at one
/// alignment.
pub fn arenaChild(allocator: std.mem.Allocator) std.mem.Allocator {
    const meter = Meter.of(allocator) orelse return allocator;
    return .{ .ptr = meter, .vtable = &Meter.block_vtable };
}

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
    const bytes = try allocator.alloc(u8, 2 * unit);
    defer allocator.free(bytes);
    try charge(allocator, 15);
    try std.testing.expectEqual(@as(?Error, null), meter.err);

    try std.testing.expect(!allocator.resize(bytes, 4 * unit));
    try std.testing.expectError(error.OutOfMemory, allocator.realloc(bytes, 4 * unit));
    try std.testing.expectEqual(@as(?Error, error.CostBudgetExceeded), meter.err);
    try std.testing.expectError(error.CostBudgetExceeded, charge(allocator, 0));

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
    try std.testing.expectEqual(64, cost);
}

test "a growth costs the new size, whatever the child could do in place" {
    var buffer: [8 * unit]u8 = undefined;
    // This child extends its last allocation in place.
    var child = std.heap.FixedBufferAllocator.init(&buffer);
    var cost: u64 = 0;
    var meter = Meter.init(child.allocator(), .{ .cost = &cost }).?;
    const allocator = meter.allocator();
    var bytes = try allocator.alloc(u8, unit);
    bytes = try allocator.realloc(bytes, 2 * unit);
    allocator.free(bytes);
    meter.report();
    try std.testing.expectEqual(3, cost);
}
