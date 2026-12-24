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

test "prepareBindings drops the bindings of the last evaluation" {
    var scratch = EvalScratch.init(std.testing.allocator);
    defer scratch.deinit();

    for ([_]i64{ 10, 20 }) |number| {
        scratch.prepareBindings(false);
        try std.testing.expectEqual(0, scratch.scope.names.items.len);
        try scratch.scope.pushName(scratch.allocator, .{ .iter_var = .{ .depth = 0, .slot = 0 } }, .{ .int = number });
    }
}

test "an EvalState holds the values that are not unknown, until it is cleared" {
    var state = try EvalState.init(std.testing.allocator, 2);
    defer state.deinit();
    const first: ast.Index = @fromBackingInt(@intCast(0));
    const second: ast.Index = @fromBackingInt(@intCast(1));
    for (state.values) |maybe| try std.testing.expect(maybe == null);

    var unknown_set = try @import("partial.zig").singletonUnknown(std.testing.allocator, 1, "x", &.{});
    defer unknown_set.deinit(std.testing.allocator);
    try state.capture(first, .{ .int = 42 });
    try state.capture(second, .{ .unknown = unknown_set });
    try std.testing.expectEqual(42, state.get(first).?.int);
    try std.testing.expect(state.get(second) == null);

    state.clear();
    try std.testing.expect(state.get(first) == null);
}

test "EvalScratch prepareTracked returns borrowed state" {
    var scratch = EvalScratch.init(std.testing.allocator);
    defer scratch.deinit();

    // The scratch owns the memory: no `deinit` of the state.
    for ([_]usize{ 10, 20 }) |count| {
        var state = try scratch.prepareTracked(count);
        state.clear();
        try std.testing.expect(!state.owns_memory);
        try std.testing.expectEqual(count, state.values.len);
    }
}
