pub const BindingRef = @import("../compiler/program.zig").BindingRef;
pub const bindingRefEql = @import("../compiler/program.zig").bindingRefEql;

const std = @import("std");

test "bindings facade re-exports binding helpers" {
    const same: BindingRef = .{ .ident = @fromBackingInt(@intCast(7)) };
    const other: BindingRef = .{ .iter_var = .{ .depth = 0, .slot = 1 } };

    try std.testing.expect(bindingRefEql(same, same));
    try std.testing.expect(!bindingRefEql(same, other));
}
