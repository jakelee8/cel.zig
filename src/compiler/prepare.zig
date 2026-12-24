const std = @import("std");
const env = @import("../env/env.zig");
const stdlib = @import("../library/stdlib.zig");

pub const PrepareError = std.mem.Allocator.Error;

pub fn prepareEnvironment(environment: *env.Env) PrepareError!void {
    try ensureStandardLibrary(environment);
}

fn ensureStandardLibrary(environment: *env.Env) std.mem.Allocator.Error!void {
    // A host's library under this name takes its place.
    if (environment.hasLibrary(stdlib.standard_library.name)) return;
    environment.addLibrary(stdlib.standard_library) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "prepareEnvironment installs the standard library once" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    try prepareEnvironment(&environment);
    try std.testing.expect(environment.hasLibrary("cel.lib.std"));
    const overloads = environment.overloads.items.len;
    try prepareEnvironment(&environment);
    try std.testing.expectEqual(overloads, environment.overloads.items.len);
}
