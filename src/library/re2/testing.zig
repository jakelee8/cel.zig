//! Searches that hold their own `Scratch` and return owned results, for the
//! tests of this directory.

const std = @import("std");
const regex = @import("regexp.zig");

const Allocator = std.mem.Allocator;

pub fn match(re: anytype, gpa: Allocator, input: []const u8) !bool {
    var scratch = regex.Scratch.init(gpa);
    defer scratch.deinit();
    return re.matchScratch(&scratch, input);
}

pub fn findIndex(re: anytype, gpa: Allocator, input: []const u8) !?regex.Match {
    var scratch = regex.Scratch.init(gpa);
    defer scratch.deinit();
    return re.findIndexScratch(&scratch, input);
}

pub fn find(re: anytype, gpa: Allocator, input: []const u8) !?[]const u8 {
    const m = (try findIndex(re, gpa, input)) orelse return null;
    return input[m.start..m.end];
}

pub fn findSubmatchIndex(re: anytype, gpa: Allocator, input: []const u8) !?[]i64 {
    var scratch = regex.Scratch.init(gpa);
    defer scratch.deinit();
    const caps = (try re.findSubmatchIndexScratch(&scratch, input)) orelse return null;
    return try gpa.dupe(i64, caps);
}

/// The texts of the groups of the first match, sub-slices of `input`.
pub fn findSubmatch(re: anytype, gpa: Allocator, input: []const u8) !?[]?[]const u8 {
    const caps = (try findSubmatchIndex(re, gpa, input)) orelse return null;
    defer gpa.free(caps);
    const out = try gpa.alloc(?[]const u8, caps.len / 2);
    for (out, 0..) |*o, k| {
        o.* = if (caps[2 * k] < 0) null else input[@intCast(caps[2 * k])..@intCast(caps[2 * k + 1])];
    }
    return out;
}

pub fn findAllSubmatchIndex(re: anytype, gpa: Allocator, input: []const u8, n: i64) !?[][]i64 {
    var scratch = regex.Scratch.init(gpa);
    defer scratch.deinit();
    var it = try re.matchesScratch(&scratch, input, n);
    defer it.deinit();
    var out: std.ArrayList([]i64) = .empty;
    errdefer {
        for (out.items) |c| gpa.free(c);
        out.deinit(gpa);
    }
    while (try it.next()) |m| {
        const copy = try gpa.dupe(i64, m);
        errdefer gpa.free(copy);
        try out.append(gpa, copy);
    }
    if (out.items.len == 0) return null;
    return try out.toOwnedSlice(gpa);
}

pub fn freeAllSubmatchIndex(gpa: Allocator, all: [][]i64) void {
    for (all) |c| gpa.free(c);
    gpa.free(all);
}

pub fn findAllIndex(re: anytype, gpa: Allocator, input: []const u8, n: i64) !?[]regex.Match {
    const all = (try findAllSubmatchIndex(re, gpa, input, n)) orelse return null;
    defer freeAllSubmatchIndex(gpa, all);
    const out = try gpa.alloc(regex.Match, all.len);
    for (out, all) |*m, c| m.* = .{ .start = @intCast(c[0]), .end = @intCast(c[1]) };
    return out;
}

/// The texts of all matches, sub-slices of `input`.
pub fn findAll(re: anytype, gpa: Allocator, input: []const u8, n: i64) !?[][]const u8 {
    const all = (try findAllIndex(re, gpa, input, n)) orelse return null;
    defer gpa.free(all);
    const out = try gpa.alloc([]const u8, all.len);
    for (out, all) |*o, m| o.* = input[m.start..m.end];
    return out;
}
