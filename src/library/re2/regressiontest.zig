// Changed for cel.zig, see CHANGES.md: searches go through `testing.zig`.
//! Regression tests for fixed defects: capture-name ownership and AST height
//! limits. Allocation-failure cleanup is covered in `oomtest.zig`.
const std = @import("std");
const regex = @import("regexp.zig");
const ta = std.testing.allocator;

test "regression: compiled capture names own their source" {
    const pattern = try ta.dupe(u8, "(?P<user>a)(?P<host>b)");
    defer ta.free(pattern);
    var re = try regex.compile(ta, pattern);
    defer re.deinit();
    @memset(pattern, 'x');
    try std.testing.expectEqualStrings("user", re.subexpNames()[1]);
    try std.testing.expectEqual(@as(?usize, 1), re.subexpIndex("user"));
    try std.testing.expectEqual(@as(?usize, 2), re.subexpIndex("host"));
    try std.testing.expectEqual(@as(?usize, null), re.subexpIndex("nope"));
}

test "regression: POSIX stacked repetitions enforce AST depth" {
    // 'a' and 250 stars make a tree of height 251.
    const pattern = "a" ++ @as([250]u8, @splat('*'));
    if (regex.compilePOSIX(ta, pattern)) |compiled| {
        var re = compiled;
        defer re.deinit();
        return error.ExpectedNestingDepth;
    } else |err| {
        try std.testing.expectEqual(error.NestingDepth, err);
    }
}
