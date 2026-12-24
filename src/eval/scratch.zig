const std = @import("std");
const ast = @import("../parse/ast.zig");
const scope_mod = @import("../compiler/scope.zig");
const value = @import("../env/value.zig");

pub const EvalState = struct {
    allocator: std.mem.Allocator,
    values: []?value.Value,
    owns_memory: bool = true,

    pub fn init(allocator: std.mem.Allocator, node_count: usize) !EvalState {
        const values = try allocator.alloc(?value.Value, node_count);
        @memset(values, null);
        return .{
            .allocator = allocator,
            .values = values,
        };
    }

    pub fn initBorrowed(allocator: std.mem.Allocator, values: []?value.Value) EvalState {
        @memset(values, null);
        return .{
            .allocator = allocator,
            .values = values,
            .owns_memory = false,
        };
    }

    pub fn clear(self: *EvalState) void {
        for (self.values) |*maybe| {
            if (maybe.*) |*captured| {
                captured.deinit(self.allocator);
                maybe.* = null;
            }
        }
    }

    pub fn deinit(self: *EvalState) void {
        self.clear();
        if (!self.owns_memory) return;
        self.allocator.free(self.values);
    }

    pub fn get(self: *const EvalState, index: ast.Index) ?*const value.Value {
        return if (self.values[@backingInt(index)]) |*captured| captured else null;
    }

    /// Records the value of a node that is evaluated once. The evaluator does
    /// not call this inside a comprehension body.
    pub fn capture(self: *EvalState, index: ast.Index, result: value.Value) !void {
        if (result == .unknown) return;

        const captured = try result.clone(self.allocator);
        const slot = &self.values[@backingInt(index)];
        if (slot.*) |*existing| existing.deinit(self.allocator);
        slot.* = captured;
    }
};

pub const EvalScratch = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    /// What the macros bind. It keeps its storage from one evaluation to the
    /// next.
    scope: scope_mod.Scope(@import("eval.zig").Outcome) = .{},
    tracked_values: []?value.Value = &.{},
    bindings_use_transient: bool = false,

    pub fn init(allocator: std.mem.Allocator) EvalScratch {
        return .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *EvalScratch) void {
        self.clearScope();
        self.scope.deinit(self.allocator);
        self.clearTracked();
        if (self.tracked_values.len != 0) self.allocator.free(self.tracked_values);
        self.arena.deinit();
    }

    pub fn transientAllocator(self: *EvalScratch) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn prepareBindings(self: *EvalScratch, use_transient: bool) void {
        self.clearScope();
        if (self.bindings_use_transient) _ = self.arena.reset(.retain_capacity);
        self.bindings_use_transient = use_transient;
    }

    pub fn prepareTracked(self: *EvalScratch, node_count: usize) !EvalState {
        try self.ensureTrackedCapacity(node_count);
        return EvalState.initBorrowed(self.allocator, self.tracked_values[0..node_count]);
    }

    fn ensureTrackedCapacity(self: *EvalScratch, node_count: usize) !void {
        if (self.tracked_values.len >= node_count) return;

        const values = try self.allocator.alloc(?value.Value, node_count);
        self.clearTracked();
        if (self.tracked_values.len != 0) self.allocator.free(self.tracked_values);
        @memset(values, null);
        self.tracked_values = values;
    }

    fn clearScope(self: *EvalScratch) void {
        const value_allocator = if (self.bindings_use_transient) self.transientAllocator() else self.allocator;
        for (self.scope.names.items) |*binding| {
            if (binding.val) |*held| held.deinit(value_allocator) else |_| {}
        }
        for (self.scope.slots.items) |*slot| {
            if (slot.*) |*held| held.deinit(value_allocator) else |_| {}
        }
        self.scope.clearRetainingCapacity();
    }

    fn clearTracked(self: *EvalScratch) void {
        for (self.tracked_values) |*maybe| {
            if (maybe.*) |*captured| {
                captured.deinit(self.allocator);
                maybe.* = null;
            }
        }
    }
};

pub const TrackedResult = struct {
    value: value.Value,
    state: EvalState,

    pub fn deinit(self: *TrackedResult) void {
        self.value.deinit(self.state.allocator);
        self.state.deinit();
    }
};

test "EvalScratch init and deinit" {
    var scratch = EvalScratch.init(std.testing.allocator);
    defer scratch.deinit();

    // Verify transient allocator is usable
    const ptr = try scratch.transientAllocator().alloc(u8, 16);
    _ = ptr;
}

test "EvalScratch multiple eval cycles with reset between" {
    var scratch = EvalScratch.init(std.testing.allocator);
    defer scratch.deinit();

    // Cycle 1
    scratch.prepareBindings(false);
    try scratch.scope.pushName(scratch.allocator, .{ .iter_var = .{ .depth = 0, .slot = 0 } }, .{ .int = 10 });
    try std.testing.expectEqual(@as(usize, 1), scratch.scope.names.items.len);

    // Cycle 2 - prepareBindings clears previous bindings
    scratch.prepareBindings(false);
    try std.testing.expectEqual(@as(usize, 0), scratch.scope.names.items.len);

    // Add new binding in cycle 2
    try scratch.scope.pushName(scratch.allocator, .{ .iter_var = .{ .depth = 0, .slot = 0 } }, .{ .int = 20 });
    try std.testing.expectEqual(@as(usize, 1), scratch.scope.names.items.len);
}

test "EvalScratch transient allocator works across cycles" {
    var scratch = EvalScratch.init(std.testing.allocator);
    defer scratch.deinit();

    scratch.prepareBindings(true);
    const data1 = try scratch.transientAllocator().alloc(u8, 64);
    @memset(data1, 0xAA);

    // After prepareBindings with transient=true, arena gets reset
    scratch.prepareBindings(true);
    const data2 = try scratch.transientAllocator().alloc(u8, 32);
    @memset(data2, 0xBB);
}

test "EvalState init clear and deinit" {
    var state = try EvalState.init(std.testing.allocator, 10);
    defer state.deinit();

    // All values start as null
    for (state.values) |maybe| {
        try std.testing.expect(maybe == null);
    }

    // Capture a value
    try state.capture(@fromBackingInt(@intCast(0)), .{ .int = 42 });
    try std.testing.expect(state.get(@fromBackingInt(@intCast(0))) != null);
    try std.testing.expectEqual(@as(i64, 42), state.get(@fromBackingInt(@intCast(0))).?.int);

    // Clear resets everything
    state.clear();
    try std.testing.expect(state.get(@fromBackingInt(@intCast(0))) == null);
}

test "EvalState capture ignores unknowns" {
    var state = try EvalState.init(std.testing.allocator, 5);
    defer state.deinit();

    const partial_mod = @import("partial.zig");
    var unknown_set = try partial_mod.singletonUnknown(std.testing.allocator, 1, "x", &.{});
    defer unknown_set.deinit(std.testing.allocator);

    // Capture unknown value - should be ignored
    try state.capture(@fromBackingInt(@intCast(0)), .{ .unknown = unknown_set });
    try std.testing.expect(state.get(@fromBackingInt(@intCast(0))) == null);
}

test "EvalScratch prepareTracked returns borrowed state" {
    var scratch = EvalScratch.init(std.testing.allocator);
    defer scratch.deinit();

    var state = try scratch.prepareTracked(10);
    // State is borrowed, so don't call state.deinit() - scratch owns the memory
    // But we do need to clear any captured values
    state.clear();

    try std.testing.expect(!state.owns_memory);
    try std.testing.expectEqual(@as(usize, 10), state.values.len);

    // Can prepare again with larger size
    var state2 = try scratch.prepareTracked(20);
    state2.clear();
    try std.testing.expectEqual(@as(usize, 20), state2.values.len);
}
