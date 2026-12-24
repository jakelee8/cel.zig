const std = @import("std");
const cel_env = @import("../env/env.zig");
const value = @import("../env/value.zig");
const limits = @import("../eval/limits.zig");
const go_number = @import("../util/go_number.zig");

pub const semver_library = cel_env.Library{
    .name = "cel.lib.ext.semver",
    .install = installSemverLibrary,
};

const semver_vtable = value.HostValueVTable{
    .type_name = "cel.Semver",
    .clone = cloneSemverValue,
    .deinit = deinitSemverValue,
    .eql = eqlSemverValue,
    .size = sizeSemverValue,
};

/// A prerelease identifier. One of digits alone is a number.
const Identifier = union(enum) {
    number: u64,
    text: []const u8,

    fn order(a: Identifier, b: Identifier) std.math.Order {
        // A number sorts before text.
        return switch (a) {
            .number => |x| if (b == .number) std.math.order(x, b.number) else .lt,
            .text => |x| if (b == .text) std.mem.order(u8, x, b.text) else .gt,
        };
    }
};

/// A version, parsed once. Its build metadata decides nothing.
const SemverValue = struct {
    /// The text, which the identifiers of `pre` point into.
    source: []u8,
    major: u64,
    minor: u64,
    patch: u64,
    pre: []Identifier,
    /// The bytes at the end of `source` that follow the three numbers: the
    /// prerelease and the build metadata, each with its `-` or `+`.
    suffix_len: usize,

    fn deinit(self: SemverValue, allocator: std.mem.Allocator) void {
        allocator.free(self.pre);
        allocator.free(self.source);
    }

    /// The bytes that a comparison can read.
    fn size(self: SemverValue) usize {
        return self.source.len + self.pre.len * @sizeOf(Identifier);
    }

    fn order(a: SemverValue, b: SemverValue) std.math.Order {
        for ([_][2]u64{ .{ a.major, b.major }, .{ a.minor, b.minor }, .{ a.patch, b.patch } }) |pair| {
            const found = std.math.order(pair[0], pair[1]);
            if (found != .eq) return found;
        }
        // A version without a prerelease follows each of its prereleases.
        if (a.pre.len == 0 or b.pre.len == 0) return std.math.order(b.pre.len, a.pre.len);
        for (a.pre[0..@min(a.pre.len, b.pre.len)], b.pre[0..@min(a.pre.len, b.pre.len)]) |x, y| {
            const found = x.order(y);
            if (found != .eq) return found;
        }
        return std.math.order(a.pre.len, b.pre.len);
    }
};

fn installSemverLibrary(environment: *cel_env.Env) !void {
    const t = environment.types.builtins;
    const semver_ty = try environment.addHostTypeFromVTable(&semver_vtable);
    _ = try environment.addFunction("semver", false, &.{t.string_type}, semver_ty, evalSemver);
    _ = try environment.addFunction("semver", false, &.{ t.string_type, t.bool_type }, semver_ty, evalSemverNormalized);
    _ = try environment.addFunction("isSemver", false, &.{t.string_type}, t.bool_type, evalIsSemver);
    _ = try environment.addFunction("isSemver", false, &.{ t.string_type, t.bool_type }, t.bool_type, evalIsSemverNormalized);
    _ = try environment.addFunction("major", true, &.{semver_ty}, t.int_type, evalSemverMajor);
    _ = try environment.addFunction("minor", true, &.{semver_ty}, t.int_type, evalSemverMinor);
    _ = try environment.addFunction("patch", true, &.{semver_ty}, t.int_type, evalSemverPatch);
    _ = try environment.addFunction("isGreaterThan", true, &.{ semver_ty, semver_ty }, t.bool_type, evalSemverGreaterThan);
    _ = try environment.addFunction("isLessThan", true, &.{ semver_ty, semver_ty }, t.bool_type, evalSemverLessThan);
    _ = try environment.addFunction("compareTo", true, &.{ semver_ty, semver_ty }, t.int_type, evalSemverCompareTo);
    _ = try environment.addFunction("string", false, &.{semver_ty}, t.string_type, evalStringSemver);
}

/// The version as `String` of blang/semver writes it.
fn evalStringSemver(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    const semver = try extractSemver(args);
    const suffix = semver.source[semver.source.len - semver.suffix_len ..];
    return .{ .string = try std.fmt.allocPrint(allocator, "{d}.{d}.{d}{s}", .{ semver.major, semver.minor, semver.patch, suffix }) };
}

fn evalSemver(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 1 or args[0] != .string) return value.RuntimeError.TypeMismatch;
    return wrapSemver(allocator, try parseSemver(allocator, args[0].string, false));
}

fn evalSemverNormalized(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 2 or args[0] != .string or args[1] != .bool) return value.RuntimeError.TypeMismatch;
    return wrapSemver(allocator, try parseSemver(allocator, args[0].string, args[1].bool));
}

fn evalIsSemver(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 1 or args[0] != .string) return value.RuntimeError.TypeMismatch;
    return isValidSemver(allocator, args[0].string, false);
}

fn evalIsSemverNormalized(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 2 or args[0] != .string or args[1] != .bool) return value.RuntimeError.TypeMismatch;
    return isValidSemver(allocator, args[0].string, args[1].bool);
}

fn isValidSemver(allocator: std.mem.Allocator, text: []const u8, normalize: bool) std.mem.Allocator.Error!value.Value {
    const parsed = parseSemver(allocator, text, normalize) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .bool = false },
    };
    parsed.deinit(allocator);
    return .{ .bool = true };
}

fn evalSemverMajor(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    _ = allocator;
    const semver = try extractSemver(args);
    return componentValue(semver.major);
}

fn evalSemverMinor(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    _ = allocator;
    const semver = try extractSemver(args);
    return componentValue(semver.minor);
}

fn evalSemverPatch(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    _ = allocator;
    const semver = try extractSemver(args);
    return componentValue(semver.patch);
}

fn componentValue(component: u64) value.RuntimeError!value.Value {
    return .{ .int = std.math.cast(i64, component) orelse return value.RuntimeError.Overflow };
}

fn evalSemverGreaterThan(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    return .{ .bool = try orderArguments(allocator, args) == .gt };
}

fn evalSemverLessThan(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    return .{ .bool = try orderArguments(allocator, args) == .lt };
}

fn evalSemverCompareTo(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    return .{ .int = switch (try orderArguments(allocator, args)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    } };
}

/// The order of two versions, charged by their size.
fn orderArguments(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!std.math.Order {
    const lhs = try extractSemver(args[0..1]);
    const rhs = try extractSemver(args[1..2]);
    if (limits.Meter.of(allocator)) |meter| try meter.spend(@max(lhs.size(), rhs.size()));
    return lhs.order(rhs.*);
}

/// A version as `Parse` of blang/semver reads it, which cel-go uses. With
/// `normalize` a `v` before it, zeros before a part and a missing minor or
/// patch are allowed, as in cel-go.
fn parseSemver(allocator: std.mem.Allocator, text: []const u8, normalize: bool) cel_env.EvalError!SemverValue {
    const source = try allocator.dupe(u8, text);
    errdefer allocator.free(source);

    var parts: [3][]const u8 = undefined;
    var count: usize = 0;
    var rest: []const u8 = if (normalize and std.mem.startsWith(u8, source, "v")) source[1..] else source;
    while (count < 2) : (count += 1) {
        const dot = std.mem.indexOfScalar(u8, rest, '.') orelse break;
        parts[count] = rest[0..dot];
        rest = rest[dot + 1 ..];
    }
    parts[count] = rest;
    count += 1;

    // cel-go writes a zero before a longer part that has no digit after its
    // zeros, so a patch may then start with `-` or `+`.
    var implied_patch = false;
    if (normalize) {
        for (parts[0..count], 0..) |*part, i| {
            if (part.len <= 1) continue;
            const trimmed = std.mem.trimStart(u8, part.*, "0");
            const has_digit = trimmed.len != 0 and std.ascii.isDigit(trimmed[0]);
            if (i == 2) implied_patch = !has_digit;
            part.* = if (trimmed.len == 0) "0" else trimmed;
        }
        if (count < 3 and std.mem.indexOfAny(u8, parts[count - 1], "+-") != null) return value.RuntimeError.TypeMismatch;
        while (count < 3) : (count += 1) parts[count] = "0";
    }
    if (count != 3) return value.RuntimeError.TypeMismatch;

    var patch = parts[2];
    const suffix_len = patch.len - (std.mem.indexOfAny(u8, patch, "-+") orelse patch.len);
    if (std.mem.indexOfScalar(u8, patch, '+')) |plus| {
        var build = std.mem.splitScalar(u8, patch[plus + 1 ..], '.');
        while (build.next()) |identifier| {
            if (!isIdentifier(identifier)) return value.RuntimeError.TypeMismatch;
        }
        patch = patch[0..plus];
    }
    var prerelease: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, patch, '-')) |dash| {
        prerelease = patch[dash + 1 ..];
        patch = patch[0..dash];
    }

    const major = try parseComponent(parts[0]);
    const minor = try parseComponent(parts[1]);
    const patch_number = if (implied_patch and patch.len == 0) 0 else try parseComponent(patch);

    const pre: []Identifier = if (prerelease) |list|
        try allocator.alloc(Identifier, std.mem.count(u8, list, ".") + 1)
    else
        &.{};
    errdefer allocator.free(pre);
    if (prerelease) |list| {
        var identifiers = std.mem.splitScalar(u8, list, '.');
        for (pre) |*slot| {
            const identifier = identifiers.next().?;
            if (!isIdentifier(identifier)) return value.RuntimeError.TypeMismatch;
            slot.* = for (identifier) |byte| {
                if (!std.ascii.isDigit(byte)) break .{ .text = identifier };
            } else .{ .number = try parseComponent(identifier) };
        }
    }
    return .{ .source = source, .major = major, .minor = minor, .patch = patch_number, .pre = pre, .suffix_len = suffix_len };
}

fn isIdentifier(text: []const u8) bool {
    for (text) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-') return false;
    }
    return text.len != 0;
}

/// A number with no zero before it, which fits a u64.
fn parseComponent(text: []const u8) value.RuntimeError!u64 {
    if (text.len > 1 and text[0] == '0') return value.RuntimeError.TypeMismatch;
    return go_number.parseInt(u64, text) catch value.RuntimeError.TypeMismatch;
}

/// Takes ownership of `semver`, also when it fails.
fn wrapSemver(allocator: std.mem.Allocator, semver: SemverValue) std.mem.Allocator.Error!value.Value {
    errdefer semver.deinit(allocator);
    const ptr = try allocator.create(SemverValue);
    ptr.* = semver;
    return value.hostValue(ptr, &semver_vtable);
}

fn extractSemver(args: []const value.Value) value.RuntimeError!*const SemverValue {
    if (args.len != 1 or args[0] != .host or args[0].host.vtable != &semver_vtable) return value.RuntimeError.TypeMismatch;
    return @ptrCast(@alignCast(args[0].host.ptr));
}

fn cloneSemverValue(allocator: std.mem.Allocator, ptr: *const anyopaque) std.mem.Allocator.Error!*anyopaque {
    const typed: *const SemverValue = @ptrCast(@alignCast(ptr));
    const out = try allocator.create(SemverValue);
    errdefer allocator.destroy(out);
    const source = try allocator.dupe(u8, typed.source);
    errdefer allocator.free(source);
    const pre = try allocator.dupe(Identifier, typed.pre);
    for (pre) |*identifier| switch (identifier.*) {
        .number => {},
        .text => |text| identifier.* = .{ .text = source[@intFromPtr(text.ptr) - @intFromPtr(typed.source.ptr) ..][0..text.len] },
    };
    out.* = typed.*;
    out.source = source;
    out.pre = pre;
    return out;
}

fn deinitSemverValue(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const typed: *SemverValue = @ptrCast(@alignCast(ptr));
    typed.deinit(allocator);
    allocator.destroy(typed);
}

fn eqlSemverValue(lhs: *const anyopaque, rhs: *const anyopaque) bool {
    const left: *const SemverValue = @ptrCast(@alignCast(lhs));
    const right: *const SemverValue = @ptrCast(@alignCast(rhs));
    return left.order(right.*) == .eq;
}

fn sizeSemverValue(ptr: *const anyopaque) usize {
    const typed: *const SemverValue = @ptrCast(@alignCast(ptr));
    return typed.size();
}

test "semver library supports validation and comparison" {
    try expectAllTrue(semver_library, &.{
        "isSemver('v1.0', true)",
        "semver('v01.01', true) == semver('1.1.0')",
        "semver('1.2.3').compareTo(semver('2.0.0')) == -1",
    });
}

test "string of a version writes it as cel-go does" {
    try expectAllTrue(semver_library, &.{
        "string(semver('1.2.3')) == '1.2.3'",
        "string(semver('1.2.3-beta.1+build.007')) == '1.2.3-beta.1+build.007'",
        "string(semver('1.2.3+b')) == '1.2.3+b'",
        "string(semver('v01.02', true)) == '1.2.0'",
        "string(semver('v00.001.00-alpha.1+007', true)) == '0.1.0-alpha.1+007'",
        "string(semver('1.2.00-1', true)) == '1.2.0-1'",
    });
}

test "semver helpers reject invalid versions and compare prereleases" {
    try std.testing.expectError(value.RuntimeError.TypeMismatch, parseSemver(std.testing.allocator, "not-a-semver", false));

    var raw = try value.string(std.testing.allocator, "v1.0");
    defer raw.deinit(std.testing.allocator);
    const loose = try evalIsSemver(std.testing.allocator, &.{raw});
    try std.testing.expect(!loose.bool);
    const normalized = try evalIsSemverNormalized(std.testing.allocator, &.{ raw, .{ .bool = true } });
    try std.testing.expect(normalized.bool);

    var alpha = try wrapSemver(std.testing.allocator, try parseSemver(std.testing.allocator, "1.0.0-alpha", false));
    defer alpha.deinit(std.testing.allocator);
    var release = try wrapSemver(std.testing.allocator, try parseSemver(std.testing.allocator, "1.0.0", false));
    defer release.deinit(std.testing.allocator);
    const comparison = try evalSemverCompareTo(std.testing.allocator, &.{ alpha, release });
    try std.testing.expectEqual(@as(i64, -1), comparison.int);
}

test "semver-component-cast: a component above the int range is an overflow" {
    var large = try wrapSemver(std.testing.allocator, try parseSemver(std.testing.allocator, "9223372036854775808.9223372036854775808.9223372036854775808", false));
    defer large.deinit(std.testing.allocator);
    for ([_]*const fn (std.mem.Allocator, []const value.Value) cel_env.EvalError!value.Value{ evalSemverMajor, evalSemverMinor, evalSemverPatch }) |component| {
        try std.testing.expectError(value.RuntimeError.Overflow, component(std.testing.allocator, &.{large}));
    }
}

test "semver-normalize-truncation: normalization keeps the text after the third dot" {
    try expectAllTrue(semver_library, &.{
        "semver('1.2.3-rc.1', true) != semver('1.2.3-rc.9', true)",
        "semver('1.2.3-rc.1', true).isLessThan(semver('1.2.3-rc.9', true))",
        "semver('v01.2.3-rc.1', true) == semver('1.2.3-rc.1')",
        "!isSemver('1.2.3.anything', true)",
        "!isSemver('1.2.3.4', true)",
        "isSemver('1.2.3+build.4.5', true)",
    });
}

test "allocation-failure-double-free: semver values report OutOfMemory" {
    var text = "v1.2-rc".*;
    var strict = "1.2.3-rc.1".*;
    const args: []const value.Value = &.{ .{ .string = &text }, .{ .bool = true } };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, callAndFree, .{ evalSemver, @as([]const value.Value, &.{.{ .string = &strict }}) });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, callAndFree, .{ evalIsSemver, @as([]const value.Value, &.{.{ .string = &strict }}) });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, callAndFree, .{ evalIsSemverNormalized, args });

    var source = try evalSemver(std.testing.allocator, &.{.{ .string = &strict }});
    defer source.deinit(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, cloneAndFree, .{source});
}

test "versions are read and compared as Go reads and compares them" {
    try expectAllTrue(semver_library, &go_semver.trues);
    try expectAllFail(semver_library, &go_semver.errors);
}

test "host-equality-escapes-limits: a version is charged by its size" {
    var text = "1.0.0-a".* ++ @as([2048]u8, @splat('1'));
    var version = try evalSemver(std.testing.allocator, &.{.{ .string = &text }});
    defer version.deinit(std.testing.allocator);
    try std.testing.expect(version.heapSize() >= text.len);

    var meter = limits.Meter.init(std.testing.allocator, .{ .budget = 1 }).?;
    try std.testing.expectError(error.CostBudgetExceeded, evalSemverCompareTo(meter.allocator(), &.{ version, version }));
}

const go_semver = @import("go_semver.zig");
const expectAllTrue = @import("../util/eval_check.zig").expectAllTrue;
const expectAllFail = @import("../util/eval_check.zig").expectAllFail;
const callAndFree = @import("../util/alloc_check.zig").callAndFree;
const cloneAndFree = @import("../util/alloc_check.zig").cloneAndFree;
