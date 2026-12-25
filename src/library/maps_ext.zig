const std = @import("std");
const cel_env = @import("../env/env.zig");
const types = @import("../env/types.zig");
const typing = @import("../checker/typing.zig");
const value = @import("../env/value.zig");
const limits = @import("../eval/limits.zig");
const compile_mod = @import("../compiler/compile.zig");
const eval_impl = @import("../eval/eval.zig");
const Activation = @import("../eval/activation.zig").Activation;

pub const maps_library = cel_env.Library{
    .name = "cel.lib.ext.maps",
    .pure = true,
    .install = installMapsLibrary,
};

fn installMapsLibrary(environment: *cel_env.Env) !void {
    _ = try environment.addDynamicFunction("merge", true, matchMapMerge, evalMapMerge);
}

fn matchMapMerge(environment: *const cel_env.Env, params: []const types.TypeRef) ?types.TypeRef {
    if (params.len != 2) return null;
    if (!isMapLike(environment, params[0])) return null;
    if (!isMapLike(environment, params[1])) return null;
    const spec_a = environment.types.spec(params[0]);
    const spec_b = environment.types.spec(params[1]);
    if (spec_a == .dyn or spec_b == .dyn) return environment.types.builtins.dyn_type;
    return mergedType(environment, spec_a.map, spec_b.map) catch {
        environment.types.alloc_failed = true;
        return null;
    };
}

/// The map of the common key type and the common value type of `a` and `b`, by
/// the rules of the checker: null when the two types of one of them do not fit.
fn mergedType(environment: *const cel_env.Env, a: anytype, b: @TypeOf(a)) std.mem.Allocator.Error!?types.TypeRef {
    var match: struct {
        env: *const cel_env.Env,
        allocator: std.mem.Allocator,
        type_mappings: typing.TypeMappings = .{},
    } = .{ .env = environment, .allocator = environment.types.allocator };
    defer match.type_mappings.deinit(match.allocator);
    var parts: [2]types.TypeRef = undefined;
    for (&parts, [_]types.TypeRef{ a.key, a.value }, [_]types.TypeRef{ b.key, b.value }) |*part, left, right| {
        if (!try typing.isAssignableType(std.mem.Allocator.Error, &match, left, right)) return null;
        part.* = try typing.mostGeneral(std.mem.Allocator.Error, &match, left, right);
    }
    return try environment.types.mapOf(parts[0], parts[1]);
}

fn isMapLike(environment: *const cel_env.Env, actual: types.TypeRef) bool {
    return switch (environment.types.spec(actual)) {
        .map, .dyn => true,
        else => false,
    };
}

fn evalMapMerge(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 2 or args[0] != .map or args[1] != .map) return value.RuntimeError.TypeMismatch;

    var out: value.Value = .{ .map = .empty };
    errdefer out.deinit(allocator);

    try out.map.ensureTotalCapacity(allocator, args[0].map.items.len + args[1].map.items.len);
    for (args[0].map.items) |entry| {
        try appendEntry(allocator, &out.map, entry);
    }

    for (args[1].map.items) |entry| {
        var replaced = false;
        for (out.map.items) |*existing| {
            if (try sameKey(allocator, existing.key, entry.key)) {
                const next = try entry.value.clone(allocator);
                existing.value.deinit(allocator);
                existing.value = next;
                replaced = true;
                break;
            }
        }
        if (!replaced) try appendEntry(allocator, &out.map, entry);
    }

    return out;
}

/// `out` must have room for the entry.
fn appendEntry(
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(value.MapEntry),
    entry: value.MapEntry,
) cel_env.EvalError!void {
    var key = try entry.key.clone(allocator);
    errdefer key.deinit(allocator);
    out.appendAssumeCapacity(.{ .key = key, .value = try entry.value.clone(allocator) });
}

/// `==` that takes NaN as one key.
fn sameKey(allocator: std.mem.Allocator, lhs: value.Value, rhs: value.Value) limits.Error!bool {
    if (lhs == .double and rhs == .double and std.math.isNan(lhs.double) and std.math.isNan(rhs.double)) return true;
    return value.Value.equal(allocator, lhs, rhs);
}

test "maps merge library works" {
    var environment = try cel_env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(maps_library);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const t = environment.types.builtins;
    try environment.addVarTyped("st", try environment.types.mapOf(t.string_type, t.dyn_type));
    var key = "a".*;
    var entries: [1]value.MapEntry = .{.{ .key = .{ .string = &key }, .value = .{ .int = 2 } }};
    try activation.put("st", .{ .map = .fromOwnedSlice(&entries) });

    for ([_][]const u8{
        "{'a': 1}.merge({'a': 2, 'b': 3}) == {'a': 2, 'b': 3}",
        // `dyn` beside another key or value type, as for `st`.
        "{'b': 1}.merge(st).size() == 2",
        "st.merge({'b': 1}).size() == 2",
        "{'b': 1}.merge({'a': dyn(2)}).a == 2",
    }) |source| {
        errdefer std.debug.print("expression: {s}\n", .{source});
        for ([_]bool{ false, true }) |unchecked| {
            var program = if (unchecked)
                try compile_mod.compileUnchecked(std.testing.allocator, &environment, source)
            else
                try compile_mod.compile(std.testing.allocator, &environment, source);
            defer program.deinit();
            var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
            defer result.deinit(std.testing.allocator);
            try std.testing.expect(result.bool);
        }
    }
    try std.testing.expectError(error.InvalidCall, compile_mod.compile(std.testing.allocator, &environment, "{'a': 1}.merge({1: 1})"));
}

test "maps merge treats numeric keys with CEL equality" {
    var lhs: value.Value = .{ .map = .empty };
    defer lhs.deinit(std.testing.allocator);
    try lhs.map.append(std.testing.allocator, .{
        .key = .{ .int = 1 },
        .value = try value.string(std.testing.allocator, "one"),
    });

    var rhs: value.Value = .{ .map = .empty };
    defer rhs.deinit(std.testing.allocator);
    try rhs.map.append(std.testing.allocator, .{
        .key = .{ .double = 1.0 },
        .value = try value.string(std.testing.allocator, "uno"),
    });

    var merged = try evalMapMerge(std.testing.allocator, &.{ lhs, rhs });
    defer merged.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), merged.map.items.len);
    try std.testing.expect(merged.map.items[0].key == .int);
    try std.testing.expectEqual(@as(i64, 1), merged.map.items[0].key.int);
    try std.testing.expect(merged.map.items[0].value == .string);
    try std.testing.expectEqualStrings("uno", merged.map.items[0].value.string);
}

test "maps merge takes numerically equal keys as one" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try sameKey(allocator, .{ .int = 1 }, .{ .uint = 1 }));
    try std.testing.expect(try sameKey(allocator, .{ .int = 1 }, .{ .double = 1.0 }));
    try std.testing.expect(!try sameKey(allocator, .{ .int = 1 }, .{ .double = 1.5 }));
    try std.testing.expect(!try sameKey(allocator, .{ .int = (1 << 53) + 1 }, .{ .double = 0x1p53 }));
    try std.testing.expect(!try sameKey(allocator, .{ .uint = 1 }, .{ .double = std.math.inf(f64) }));
    try std.testing.expect(try sameKey(allocator, .{ .double = std.math.nan(f64) }, .{ .double = std.math.nan(f64) }));
    try std.testing.expectError(value.RuntimeError.TypeMismatch, evalMapMerge(allocator, &.{ .{ .int = 1 }, .{ .map = .empty } }));
}

fn mergeAndFree(allocator: std.mem.Allocator, lhs: value.Value, rhs: value.Value) !void {
    var merged = try evalMapMerge(allocator, &.{ lhs, rhs });
    merged.deinit(allocator);
}

test "allocation-failure-double-free: map merge owns each entry once" {
    var k = "k".*;
    var l = "l".*;
    var v = "v".*;
    var left: std.ArrayListUnmanaged(value.MapEntry) = .empty;
    defer left.deinit(std.testing.allocator);
    try left.append(std.testing.allocator, .{ .key = .{ .string = &k }, .value = .{ .string = &v } });
    var right: std.ArrayListUnmanaged(value.MapEntry) = .empty;
    defer right.deinit(std.testing.allocator);
    try right.appendSlice(std.testing.allocator, &.{
        .{ .key = .{ .string = &k }, .value = .{ .string = &l } },
        .{ .key = .{ .string = &l }, .value = .{ .string = &v } },
    });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, mergeAndFree, .{
        value.Value{ .map = left }, value.Value{ .map = right },
    });
}
