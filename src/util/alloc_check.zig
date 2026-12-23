//! Test functions for `std.testing.checkAllAllocationFailures`: each one does a
//! single operation and frees its result.

const std = @import("std");
const env = @import("../env/env.zig");
const value = @import("../env/value.zig");

pub fn callAndFree(
    allocator: std.mem.Allocator,
    function: *const fn (std.mem.Allocator, []const value.Value) env.EvalError!value.Value,
    args: []const value.Value,
) !void {
    var result = try function(allocator, args);
    result.deinit(allocator);
}

pub fn cloneAndFree(allocator: std.mem.Allocator, source: value.Value) !void {
    var copy = try source.clone(allocator);
    copy.deinit(allocator);
}
