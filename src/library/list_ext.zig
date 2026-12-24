const std = @import("std");
const cel_time = @import("cel_time.zig");
const cel_env = @import("../env/env.zig");
const types = @import("../env/types.zig");
const value = @import("../env/value.zig");
const limits = @import("../eval/limits.zig");
const mergeSort = @import("../util/sort.zig").mergeSort;
const set_ext = @import("set_ext.zig");
const optionalClone = @import("stdlib.zig").optionalClone;

pub const list_library = cel_env.Library{
    .name = "cel.lib.ext.lists",
    .pure = true,
    .install = &struct {
        fn install(environment: *cel_env.Env) !void {
            try installListLibrary(environment, evalRange(std.math.maxInt(i64)));
        }
    }.install,
};

pub const Options = struct {
    /// The longest list that `lists.range` makes.
    max_range: u63,
};

/// The list library with a cap for `lists.range`, under the same name. An
/// environment that holds one of the two refuses the other.
pub fn listLibraryWith(comptime options: Options) cel_env.Library {
    return .{
        .name = list_library.name,
        .pure = true,
        .install = &struct {
            fn install(environment: *cel_env.Env) !void {
                try installListLibrary(environment, evalRange(options.max_range));
            }
        }.install,
    };
}

fn installListLibrary(environment: *cel_env.Env, range: cel_env.FunctionImpl) !void {
    const t = environment.types.builtins;
    const list_int = try environment.types.listOf(t.int_type);

    // Receiver-style: first param is the receiver
    _ = try environment.addDynamicFunction("sort", true, matchSort, evalSort);
    _ = try environment.addDynamicFunction("flatten", true, matchFlatten, evalFlatten);
    const list_param = try environment.types.listOf(try environment.types.typeParamOf("slice_T"));
    _ = try environment.addFunction("slice", true, &.{ list_param, t.int_type, t.int_type }, list_param, evalSlice);
    _ = try environment.addDynamicFunction("distinct", true, matchDistinct, evalDistinct);
    _ = try environment.addDynamicFunction("reverse", true, matchReverse, evalReverse);
    _ = try environment.addDynamicFunction("first", true, matchFirstLast, evalFirst);
    _ = try environment.addDynamicFunction("last", true, matchFirstLast, evalLast);
    _ = try environment.addDynamicFunction("isSorted", true, matchIsSorted, evalListIsSorted);
    _ = try environment.addDynamicFunction("sum", true, matchListSumUnary, evalListSum);
    _ = try environment.addDynamicFunction("min", true, matchComparableElement, evalListMin);
    _ = try environment.addDynamicFunction("max", true, matchComparableElement, evalListMax);
    _ = try environment.addDynamicFunction("indexOf", true, matchListIndexOf, evalListIndexOf);
    _ = try environment.addDynamicFunction("lastIndexOf", true, matchListIndexOf, evalListLastIndexOf);
    _ = try environment.addDynamicFunction("lists.setAtIndex", false, matchListSetAtIndex, evalListSetAtIndex);
    _ = try environment.addDynamicFunction("lists.insertAtIndex", false, matchListSetAtIndex, evalListInsertAtIndex);
    _ = try environment.addDynamicFunction("lists.removeAtIndex", false, matchListRemoveAtIndex, evalListRemoveAtIndex);

    _ = try environment.addDynamicFunction("zip", true, matchZip, evalZip);

    // The comparisons of the set library, on the receiver and the argument.
    _ = try environment.addDynamicFunction("hasAll", true, set_ext.matchTwoLists, set_ext.evalSetsContains);
    _ = try environment.addDynamicFunction("hasOnly", true, set_ext.matchTwoLists, evalHasOnly);
    _ = try environment.addDynamicFunction("hasAny", true, set_ext.matchTwoLists, set_ext.evalSetsIntersects);
    _ = try environment.addDynamicFunction("hasExactly", true, set_ext.matchTwoLists, set_ext.evalSetsEquivalent);

    // Keep the historical alias for compatibility, but prefer lists.range().
    _ = try environment.addFunction("list.range", false, &.{t.int_type}, list_int, range);
    _ = try environment.addFunction("lists.range", false, &.{t.int_type}, list_int, range);
}

/// Whether the argument has every element of the receiver.
fn evalHasOnly(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 2) return value.RuntimeError.TypeMismatch;
    return set_ext.evalSetsContains(allocator, &.{ args[1], args[0] });
}

fn matchSort(environment: *const cel_env.Env, params: []const types.TypeRef) ?types.TypeRef {
    if (params.len != 1) return null;
    const t = environment.types.builtins;
    return switch (environment.types.spec(params[0])) {
        .list => |elem_ty| if (elementsHaveOrder(environment, elem_ty)) params[0] else null,
        .dyn => t.dyn_type,
        else => null,
    };
}

/// A type parameter is the element type of `[]`.
fn elementsHaveOrder(environment: *const cel_env.Env, elem_ty: types.TypeRef) bool {
    return environment.types.isSimpleComparable(elem_ty) or switch (environment.types.spec(elem_ty)) {
        .dyn, .type_param => true,
        else => false,
    };
}

/// The result type of a function that returns an element of its list: dyn for
/// `[]`, which has no element type.
fn elementResult(environment: *const cel_env.Env, elem_ty: types.TypeRef) types.TypeRef {
    return if (environment.types.spec(elem_ty) == .type_param) environment.types.builtins.dyn_type else elem_ty;
}

fn matchFlatten(environment: *const cel_env.Env, params: []const types.TypeRef) ?types.TypeRef {
    if (params.len != 1 and params.len != 2) return null;
    if (!isListLike(environment, params[0])) return null;
    if (params.len == 2 and !isTypeOrDyn(environment, params[1], environment.types.builtins.int_type)) return null;
    // Flatten returns list(dyn) since inner type is unknown at type-check time.
    const t = environment.types.builtins;
    return environment.types.listOf(t.dyn_type) catch return null;
}

fn matchDistinct(environment: *const cel_env.Env, params: []const types.TypeRef) ?types.TypeRef {
    if (params.len != 1) return null;
    return if (isListLike(environment, params[0])) params[0] else null;
}

fn matchFirstLast(environment: *const cel_env.Env, params: []const types.TypeRef) ?types.TypeRef {
    if (params.len != 1) return null;
    const t = environment.types.builtins;
    return switch (environment.types.spec(params[0])) {
        .list => |elem_ty| environment.types.optionalOf(elem_ty) catch null,
        .dyn => environment.types.optionalOf(t.dyn_type) catch null,
        else => null,
    };
}

/// The result type of `min` and `max`: the element of the one list parameter
/// when its elements have an order, and dyn for a dyn parameter.
fn matchComparableElement(environment: *const cel_env.Env, params: []const types.TypeRef) ?types.TypeRef {
    if (params.len != 1) return null;
    const t = environment.types.builtins;
    return switch (environment.types.spec(params[0])) {
        .list => |elem_ty| if (elementsHaveOrder(environment, elem_ty)) elementResult(environment, elem_ty) else null,
        .dyn => t.dyn_type,
        else => null,
    };
}

fn matchIsSorted(environment: *const cel_env.Env, params: []const types.TypeRef) ?types.TypeRef {
    return if (matchComparableElement(environment, params) != null) environment.types.builtins.bool_type else null;
}

fn matchListSumUnary(environment: *const cel_env.Env, params: []const types.TypeRef) ?types.TypeRef {
    if (params.len != 1) return null;
    const t = environment.types.builtins;
    return switch (environment.types.spec(params[0])) {
        .list => |elem_ty| switch (environment.types.spec(elem_ty)) {
            .int, .uint, .double, .dyn, .type_param => elementResult(environment, elem_ty),
            else => if (environment.types.isDurationType(elem_ty)) elem_ty else null,
        },
        .dyn => t.dyn_type,
        else => null,
    };
}

fn matchListIndexOf(environment: *const cel_env.Env, params: []const types.TypeRef) ?types.TypeRef {
    if (params.len != 2) return null;
    const t = environment.types.builtins;
    return switch (environment.types.spec(params[0])) {
        .list => |elem_ty| if (elem_ty == params[1] or environment.types.spec(elem_ty) == .dyn or
            environment.types.spec(elem_ty) == .type_param or environment.types.spec(params[1]) == .dyn)
            t.int_type
        else
            null,
        .dyn => t.int_type,
        else => null,
    };
}

fn matchListSetAtIndex(environment: *const cel_env.Env, params: []const types.TypeRef) ?types.TypeRef {
    if (params.len != 3) return null;
    const t = environment.types.builtins;
    if (!isListLike(environment, params[0])) return null;
    if (!isTypeOrDyn(environment, params[1], t.int_type)) return null;
    return params[0];
}

fn matchListRemoveAtIndex(environment: *const cel_env.Env, params: []const types.TypeRef) ?types.TypeRef {
    if (params.len != 2) return null;
    const t = environment.types.builtins;
    if (!isListLike(environment, params[0])) return null;
    if (!isTypeOrDyn(environment, params[1], t.int_type)) return null;
    return params[0];
}

fn isListLike(environment: *const cel_env.Env, actual: types.TypeRef) bool {
    return switch (environment.types.spec(actual)) {
        .list, .dyn => true,
        else => false,
    };
}

fn isTypeOrDyn(environment: *const cel_env.Env, actual: types.TypeRef, expected: types.TypeRef) bool {
    return actual == expected or environment.types.spec(actual) == .dyn;
}

// ---------------------------------------------------------------------------
// first / last
// ---------------------------------------------------------------------------

fn evalFirst(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 1 or args[0] != .list) return value.RuntimeError.TypeMismatch;
    const items = args[0].list.items;
    if (items.len == 0) return value.optionalNone();
    return optionalClone(allocator, items[0]);
}

fn evalLast(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 1 or args[0] != .list) return value.RuntimeError.TypeMismatch;
    const items = args[0].list.items;
    if (items.len == 0) return value.optionalNone();
    return optionalClone(allocator, items[items.len - 1]);
}

fn appendClone(
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(value.Value),
    item: value.Value,
) cel_env.EvalError!void {
    try out.ensureUnusedCapacity(allocator, 1);
    out.appendAssumeCapacity(try item.clone(allocator));
}

// ---------------------------------------------------------------------------
// sort
// ---------------------------------------------------------------------------

fn evalSort(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 1 or args[0] != .list) return value.RuntimeError.TypeMismatch;

    var out = try args[0].clone(allocator);
    errdefer out.deinit(allocator);
    const items = out.list.items;

    for (items) |item| {
        if (!item.sortsWith(items[0])) return value.RuntimeError.TypeMismatch;
    }
    try mergeSort(value.Value, limits.Error, allocator, items, allocator, value.Value.sortsBefore);

    return out;
}

// ---------------------------------------------------------------------------
// flatten
// ---------------------------------------------------------------------------

fn evalFlatten(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if ((args.len != 1 and args.len != 2) or args[0] != .list) return value.RuntimeError.TypeMismatch;
    const src = args[0].list.items;
    const depth: usize = if (args.len == 2) blk: {
        if (args[1] != .int) return value.RuntimeError.TypeMismatch;
        if (args[1].int < 0) return value.RuntimeError.InvalidIndex;
        break :blk @intCast(args[1].int);
    } else 1;

    var out: value.Value = .{ .list = .empty };
    errdefer out.deinit(allocator);

    for (src) |item| {
        try appendFlattened(allocator, &out.list, item, depth);
    }

    return out;
}

fn appendFlattened(
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(value.Value),
    item: value.Value,
    depth: usize,
) cel_env.EvalError!void {
    if (item == .list and depth > 0) {
        for (item.list.items) |inner| {
            try appendFlattened(allocator, out, inner, depth - 1);
        }
        return;
    }
    try appendClone(allocator, out, item);
}

// ---------------------------------------------------------------------------
// slice
// ---------------------------------------------------------------------------

fn evalSlice(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 3 or args[0] != .list or args[1] != .int or args[2] != .int)
        return value.RuntimeError.TypeMismatch;
    const src = args[0].list.items;
    const start_raw = args[1].int;
    const end_raw = args[2].int;
    if (start_raw < 0 or end_raw < 0) return value.RuntimeError.InvalidIndex;
    const start: usize = @intCast(start_raw);
    const end: usize = @intCast(end_raw);
    if (start > src.len or end > src.len or start > end) return value.RuntimeError.InvalidIndex;

    var out: value.Value = .{ .list = .empty };
    errdefer out.deinit(allocator);
    try out.list.ensureTotalCapacity(allocator, end - start);
    for (src[start..end]) |item| {
        out.list.appendAssumeCapacity(try item.clone(allocator));
    }

    return out;
}

// ---------------------------------------------------------------------------
// distinct
// ---------------------------------------------------------------------------

fn evalDistinct(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 1 or args[0] != .list) return value.RuntimeError.TypeMismatch;
    const src = args[0].list.items;

    var out: value.Value = .{ .list = .empty };
    errdefer out.deinit(allocator);

    for (src) |item| {
        if (try value.indexOfEqual(allocator, out.list.items, item) == null) try appendClone(allocator, &out.list, item);
    }

    return out;
}

// ---------------------------------------------------------------------------
// list.range
// ---------------------------------------------------------------------------

fn evalRange(comptime max: u63) cel_env.FunctionImpl {
    return &struct {
        fn range(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
            if (args.len != 1 or args[0] != .int) return value.RuntimeError.TypeMismatch;
            const n = args[0].int;
            if (n < 0 or n > max) return value.RuntimeError.InvalidIndex;
            // A list that the address space cannot count does not fit in it.
            const count = std.math.cast(usize, n) orelse return error.OutOfMemory;

            var out: std.ArrayListUnmanaged(value.Value) = .empty;
            errdefer out.deinit(allocator);
            try out.ensureTotalCapacity(allocator, count);
            for (0..count) |i| {
                out.appendAssumeCapacity(.{ .int = @intCast(i) });
            }

            return .{ .list = out };
        }
    }.range;
}

// ---------------------------------------------------------------------------
// reverse
// ---------------------------------------------------------------------------

fn matchReverse(environment: *const cel_env.Env, params: []const types.TypeRef) ?types.TypeRef {
    if (params.len != 1) return null;
    return if (isListLike(environment, params[0])) params[0] else null;
}

fn evalReverse(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 1 or args[0] != .list) return value.RuntimeError.TypeMismatch;
    const src = args[0].list.items;

    var out: value.Value = .{ .list = .empty };
    errdefer out.deinit(allocator);
    try out.list.ensureTotalCapacity(allocator, src.len);

    var i: usize = src.len;
    while (i > 0) {
        i -= 1;
        out.list.appendAssumeCapacity(try src[i].clone(allocator));
    }

    return out;
}

fn evalListIsSorted(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    _ = allocator;
    if (args.len != 1 or args[0] != .list) return value.RuntimeError.TypeMismatch;
    const items = args[0].list.items;
    if (items.len < 2) return .{ .bool = true };
    var prev = items[0];
    for (items[1..]) |item| {
        if ((try compareOrderedValues(prev, item)) == .gt) return .{ .bool = false };
        prev = item;
    }
    return .{ .bool = true };
}

fn evalListSum(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    _ = allocator;
    if (args.len != 1 or args[0] != .list) return value.RuntimeError.TypeMismatch;
    const items = args[0].list.items;
    if (items.len == 0) return .{ .int = 0 };

    var acc = items[0];
    for (items[1..]) |item| {
        acc = try addSummableValues(acc, item);
    }
    return switch (acc) {
        .int, .uint, .double, .duration => acc,
        else => value.RuntimeError.TypeMismatch,
    };
}

fn evalListMin(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 1 or args[0] != .list) return value.RuntimeError.TypeMismatch;
    const items = args[0].list.items;
    if (items.len == 0) return value.RuntimeError.TypeMismatch;
    var best = items[0];
    for (items[1..]) |item| {
        if ((try compareOrderedValues(item, best)) == .lt) best = item;
    }
    return best.clone(allocator);
}

fn evalListMax(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 1 or args[0] != .list) return value.RuntimeError.TypeMismatch;
    const items = args[0].list.items;
    if (items.len == 0) return value.RuntimeError.TypeMismatch;
    var best = items[0];
    for (items[1..]) |item| {
        if ((try compareOrderedValues(item, best)) == .gt) best = item;
    }
    return best.clone(allocator);
}

fn evalListIndexOf(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 2 or args[0] != .list) return value.RuntimeError.TypeMismatch;
    const found = try value.indexOfEqual(allocator, args[0].list.items, args[1]);
    return .{ .int = if (found) |i| @intCast(i) else -1 };
}

fn evalListLastIndexOf(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 2 or args[0] != .list) return value.RuntimeError.TypeMismatch;
    var i = args[0].list.items.len;
    while (i > 0) {
        i -= 1;
        if (try value.Value.equal(allocator, args[0].list.items[i], args[1])) return .{ .int = @intCast(i) };
    }
    return .{ .int = -1 };
}

fn evalListSetAtIndex(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 3 or args[0] != .list or args[1] != .int) return value.RuntimeError.TypeMismatch;
    const src = args[0].list.items;
    const idx = args[1].int;
    if (idx < 0 or idx >= src.len) return value.RuntimeError.InvalidIndex;

    var out: value.Value = .{ .list = .empty };
    errdefer out.deinit(allocator);
    try out.list.ensureTotalCapacity(allocator, src.len);
    for (src, 0..) |item, i| {
        if (i == @as(usize, @intCast(idx))) {
            out.list.appendAssumeCapacity(try args[2].clone(allocator));
        } else {
            out.list.appendAssumeCapacity(try item.clone(allocator));
        }
    }
    return out;
}

fn evalListInsertAtIndex(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 3 or args[0] != .list or args[1] != .int) return value.RuntimeError.TypeMismatch;
    const src = args[0].list.items;
    const idx = args[1].int;
    if (idx < 0 or idx > src.len) return value.RuntimeError.InvalidIndex;
    const index: usize = @intCast(idx);

    var out: value.Value = .{ .list = .empty };
    errdefer out.deinit(allocator);
    try out.list.ensureTotalCapacity(allocator, src.len + 1);
    for (src, 0..) |item, i| {
        if (i == index) out.list.appendAssumeCapacity(try args[2].clone(allocator));
        out.list.appendAssumeCapacity(try item.clone(allocator));
    }
    if (index == src.len) out.list.appendAssumeCapacity(try args[2].clone(allocator));
    return out;
}

fn evalListRemoveAtIndex(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 2 or args[0] != .list or args[1] != .int) return value.RuntimeError.TypeMismatch;
    const src = args[0].list.items;
    const idx = args[1].int;
    if (idx < 0 or idx >= src.len) return value.RuntimeError.InvalidIndex;

    var out: value.Value = .{ .list = .empty };
    errdefer out.deinit(allocator);
    try out.list.ensureTotalCapacity(allocator, src.len - 1);
    for (src, 0..) |item, i| {
        if (i == @as(usize, @intCast(idx))) continue;
        out.list.appendAssumeCapacity(try item.clone(allocator));
    }
    return out;
}

/// The order for isSorted, min and max.
fn compareOrderedValues(lhs: value.Value, rhs: value.Value) value.RuntimeError!std.math.Order {
    // NaN has no order, so it is an error here and not false.
    return try value.Value.order(lhs, rhs) orelse value.RuntimeError.TypeMismatch;
}

fn addSummableValues(lhs: value.Value, rhs: value.Value) value.RuntimeError!value.Value {
    if (std.meta.activeTag(lhs) != std.meta.activeTag(rhs)) return value.RuntimeError.TypeMismatch;
    return switch (lhs) {
        .int => .{ .int = std.math.add(i64, lhs.int, rhs.int) catch return value.RuntimeError.Overflow },
        .uint => .{ .uint = std.math.add(u64, lhs.uint, rhs.uint) catch return value.RuntimeError.Overflow },
        .double => .{ .double = lhs.double + rhs.double },
        .duration => .{ .duration = cel_time.addDurations(lhs.duration, rhs.duration) catch return value.RuntimeError.Overflow },
        else => value.RuntimeError.TypeMismatch,
    };
}

fn matchZip(environment: *const cel_env.Env, params: []const types.TypeRef) ?types.TypeRef {
    if (params.len != 2) return null;
    const t = environment.types.builtins;
    const spec0 = environment.types.spec(params[0]);
    const spec1 = environment.types.spec(params[1]);
    if ((spec0 != .list and spec0 != .dyn) or (spec1 != .list and spec1 != .dyn)) return null;
    const inner = environment.types.listOf(t.dyn_type) catch return null;
    return environment.types.listOf(inner) catch null;
}

fn evalZip(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 2 or args[0] != .list or args[1] != .list)
        return value.RuntimeError.TypeMismatch;

    const list0 = args[0].list.items;
    const list1 = args[1].list.items;
    const len = @min(list0.len, list1.len);

    var out: value.Value = .{ .list = .empty };
    errdefer out.deinit(allocator);
    try out.list.ensureTotalCapacity(allocator, len);

    for (0..len) |i| {
        var pair: value.Value = .{ .list = .empty };
        errdefer pair.deinit(allocator);
        try pair.list.ensureTotalCapacity(allocator, 2);
        pair.list.appendAssumeCapacity(try list0[i].clone(allocator));
        pair.list.appendAssumeCapacity(try list1[i].clone(allocator));
        out.list.appendAssumeCapacity(pair);
    }

    return out;
}

// ===========================================================================
// Tests
// ===========================================================================

const compile_mod = @import("../compiler/compile.zig");
const eval_impl = @import("../eval/eval.zig");
const Activation = @import("../eval/activation.zig").Activation;

test "list.sort returns sorted list" {
    var environment = try cel_env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(list_library);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected_ints: []const i64 }{
        .{ .expr = "[3,1,2].sort()", .expected_ints = &.{ 1, 2, 3 } },
        .{ .expr = "[1].sort()", .expected_ints = &.{1} },
        .{ .expr = "[].sort()", .expected_ints = &.{} },
        .{ .expr = "[5,3,5,1].sort()", .expected_ints = &.{ 1, 3, 5, 5 } },
        .{ .expr = "[10,0,-5,7,-3].sort()", .expected_ints = &.{ -5, -3, 0, 7, 10 } },
        .{ .expr = "[1,1,1].sort()", .expected_ints = &.{ 1, 1, 1 } },
        .{ .expr = "[2,1].sort()", .expected_ints = &.{ 1, 2 } },
    };
    for (cases) |case| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected_ints.len, result.list.items.len);
        for (case.expected_ints, 0..) |exp, i| {
            try std.testing.expectEqual(exp, result.list.items[i].int);
        }
    }
}

test "list.sort with strings" {
    var environment = try cel_env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(list_library);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    var program = try compile_mod.compile(std.testing.allocator, &environment, "['c','a','b'].sort()");
    defer program.deinit();
    var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 3), result.list.items.len);
    try std.testing.expectEqualStrings("a", result.list.items[0].string);
    try std.testing.expectEqualStrings("b", result.list.items[1].string);
    try std.testing.expectEqualStrings("c", result.list.items[2].string);
}

test "list.flatten flattens one level" {
    var environment = try cel_env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(list_library);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected_ints: []const i64 }{
        .{ .expr = "[[1,2],[3,4]].flatten()", .expected_ints = &.{ 1, 2, 3, 4 } },
        .{ .expr = "[].flatten()", .expected_ints = &.{} },
        .{ .expr = "[[1],[],[2,3]].flatten()", .expected_ints = &.{ 1, 2, 3 } },
        .{ .expr = "[[1]].flatten()", .expected_ints = &.{1} },
        .{ .expr = "[[]].flatten()", .expected_ints = &.{} },
    };
    for (cases) |case| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected_ints.len, result.list.items.len);
        for (case.expected_ints, 0..) |exp, i| {
            try std.testing.expectEqual(exp, result.list.items[i].int);
        }
    }
}

test "list.flatten supports explicit depth" {
    var environment = try cel_env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(list_library);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_][]const u8{
        "[1,[2,[3,[4]]]].flatten(2) == [1,2,3,[4]]",
        "[1,[2,[3,[4]]]].flatten(0) == [1,[2,[3,[4]]]]",
    };
    for (cases) |expr| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.bool);
    }

    var bad_program = try compile_mod.compile(std.testing.allocator, &environment, "[1,[2]].flatten(-1)");
    defer bad_program.deinit();
    try std.testing.expectError(
        value.RuntimeError.InvalidIndex,
        eval_impl.evalWithOptions(std.testing.allocator, &bad_program, &activation, .{}),
    );
}

test "list.flatten with non-list elements passes through" {
    var environment = try cel_env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(list_library);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    var program = try compile_mod.compile(std.testing.allocator, &environment, "[1,[2,3],4].flatten()");
    defer program.deinit();
    var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 4), result.list.items.len);
    try std.testing.expectEqual(@as(i64, 1), result.list.items[0].int);
    try std.testing.expectEqual(@as(i64, 2), result.list.items[1].int);
    try std.testing.expectEqual(@as(i64, 3), result.list.items[2].int);
    try std.testing.expectEqual(@as(i64, 4), result.list.items[3].int);
}

test "list.slice returns sub-list" {
    var environment = try cel_env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(list_library);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected_ints: []const i64 }{
        .{ .expr = "[1,2,3,4].slice(1, 3)", .expected_ints = &.{ 2, 3 } },
        .{ .expr = "[1,2,3,4].slice(0, 4)", .expected_ints = &.{ 1, 2, 3, 4 } },
        .{ .expr = "[1,2,3,4].slice(0, 0)", .expected_ints = &.{} },
        .{ .expr = "[1,2,3,4].slice(2, 2)", .expected_ints = &.{} },
        .{ .expr = "[1,2,3].slice(0, 1)", .expected_ints = &.{1} },
        .{ .expr = "[1,2,3].slice(2, 3)", .expected_ints = &.{3} },
        .{ .expr = "[10,20,30,40,50].slice(1, 4)", .expected_ints = &.{ 20, 30, 40 } },
    };
    for (cases) |case| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected_ints.len, result.list.items.len);
        for (case.expected_ints, 0..) |exp, i| {
            try std.testing.expectEqual(exp, result.list.items[i].int);
        }
    }
}

test "list.distinct deduplicates" {
    var environment = try cel_env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(list_library);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected_ints: []const i64 }{
        .{ .expr = "[1,2,1,3,2].distinct()", .expected_ints = &.{ 1, 2, 3 } },
        .{ .expr = "[].distinct()", .expected_ints = &.{} },
        .{ .expr = "[1].distinct()", .expected_ints = &.{1} },
        .{ .expr = "[1,1,1].distinct()", .expected_ints = &.{1} },
        .{ .expr = "[3,2,1].distinct()", .expected_ints = &.{ 3, 2, 1 } },
        .{ .expr = "[1,2,3,1,2,3].distinct()", .expected_ints = &.{ 1, 2, 3 } },
    };
    for (cases) |case| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected_ints.len, result.list.items.len);
        for (case.expected_ints, 0..) |exp, i| {
            try std.testing.expectEqual(exp, result.list.items[i].int);
        }
    }
}

test "list.range generates sequence" {
    var environment = try cel_env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(list_library);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected_ints: []const i64 }{
        .{ .expr = "list.range(5)", .expected_ints = &.{ 0, 1, 2, 3, 4 } },
        .{ .expr = "lists.range(0)", .expected_ints = &.{} },
        .{ .expr = "lists.range(1)", .expected_ints = &.{0} },
        .{ .expr = "lists.range(3)", .expected_ints = &.{ 0, 1, 2 } },
    };
    for (cases) |case| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected_ints.len, result.list.items.len);
        for (case.expected_ints, 0..) |exp, i| {
            try std.testing.expectEqual(exp, result.list.items[i].int);
        }
    }
}

test "list.first and last return optionals" {
    var environment = try cel_env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(@import("stdlib.zig").standard_library);
    try environment.addLibrary(list_library);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_][]const u8{
        "[1, 2, 3].first().value() == 1",
        "[1, 2, 3].last().value() == 3",
        "[].first().hasValue() == false",
        "[].last().hasValue() == false",
    };
    for (cases) |expr| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.bool);
    }
}

test "list.sortBy orders by computed keys" {
    var environment = try cel_env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(list_library);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_][]const u8{
        "[3, 1, 2].sortBy(x, x) == [1, 2, 3]",
        "[3, 1, 2].sortBy(x, -x) == [3, 2, 1]",
    };
    for (cases) |expr| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.bool);
    }

    var bad_program = try compile_mod.compile(std.testing.allocator, &environment, "[1, 'a'].sortBy(x, x)");
    defer bad_program.deinit();
    try std.testing.expectError(
        value.RuntimeError.TypeMismatch,
        eval_impl.evalWithOptions(std.testing.allocator, &bad_program, &activation, .{}),
    );
}

test "list.reverse reverses list" {
    var environment = try cel_env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(list_library);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected_ints: []const i64 }{
        .{ .expr = "[3,1,2].reverse()", .expected_ints = &.{ 2, 1, 3 } },
        .{ .expr = "[].reverse()", .expected_ints = &.{} },
        .{ .expr = "[1].reverse()", .expected_ints = &.{1} },
        .{ .expr = "[5,4,3,2,1].reverse()", .expected_ints = &.{ 1, 2, 3, 4, 5 } },
        .{ .expr = "[1,1,1].reverse()", .expected_ints = &.{ 1, 1, 1 } },
        .{ .expr = "[10,20].reverse()", .expected_ints = &.{ 20, 10 } },
    };
    for (cases) |case| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected_ints.len, result.list.items.len);
        for (case.expected_ints, 0..) |exp, i| {
            try std.testing.expectEqual(exp, result.list.items[i].int);
        }
    }
}

test "isSorted is a bool, and min and max are an element" {
    try @import("../util/eval_check.zig").expectAllTrue(list_library, &.{
        "![2, 1].isSorted()",
        "[1, 3].min() + 1 == 2",
        "[1.5, 3.0].max() * 2.0 == 6.0",
    });
}

test "each list function takes the empty literal" {
    try @import("../util/eval_check.zig").expectAllTrue(list_library, &.{
        "[].isSorted()",
        "[].sort().isSorted()",
        "[].sum() == 0",
        "[].sum() + 1 == 1",
        "[].indexOf(1) == -1",
        "[].lastIndexOf('a') == -1",
        "true || [].min() + 1 == 0",
        "true || [].max() == 'a'",
    });
}

test "list functions compare numbers for equality as == does" {
    // 2^53 + 1 rounds to the double 2^53.
    try @import("../util/eval_check.zig").expectAllTrue(list_library, &.{
        "dyn(9007199254740993) != 9007199254740992.0",
        "!(dyn(9007199254740993) in [9007199254740992.0])",
        "[dyn(9007199254740992.0)].indexOf(9007199254740993) == -1",
        "[dyn(9007199254740992.0)].lastIndexOf(9007199254740993) == -1",
        "[dyn(9007199254740992.0), 9007199254740993].distinct().size() == 2",
    });
}

test "list ext covers sortedness aggregates and search" {
    var environment = try cel_env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(list_library);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_][]const u8{
        "[1, 2, 3].isSorted()",
        "[1, 3].sum() == 4",
        "[1, 3].min() == 1",
        "[1, 3].max() == 3",
        "[1, 2, 2, 3].indexOf(2) == 1",
        "['a', 'b', 'b', 'c'].lastIndexOf('b') == 2",
        // NaN never matches itself in CEL, so search yields -1 (not a panic).
        "[double('NaN')].indexOf(double('NaN')) == -1",
        "[double('NaN')].lastIndexOf(double('NaN')) == -1",
        // Map equality is order-independent in CEL `==` and must agree here.
        "[{'a': 1, 'b': 2}].indexOf({'b': 2, 'a': 1}) == 0",
    };
    for (cases) |expr| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.bool);
    }
}

test "list mutation helpers cover updates append and invalid indices" {
    var environment = try cel_env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(list_library);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const ok_cases = [_][]const u8{
        "lists.setAtIndex([1, 2, 3], 1, 99) == [1, 99, 3]",
        "lists.insertAtIndex([1, 2, 3], 1, 99) == [1, 99, 2, 3]",
        "lists.insertAtIndex([1, 2], 2, 3) == [1, 2, 3]",
        "lists.removeAtIndex([1, 2, 3], 1) == [1, 3]",
    };
    for (ok_cases) |expr| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.bool);
    }

    const invalid_cases = [_][]const u8{
        "lists.setAtIndex([1], -1, 0)",
        "lists.insertAtIndex([1, 2], 3, 0)",
        "lists.removeAtIndex([1], 1)",
    };
    for (invalid_cases) |expr| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        try std.testing.expectError(value.RuntimeError.InvalidIndex, eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{}));
    }
}

test "list.zip pairs elements from two lists" {
    var environment = try cel_env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(list_library);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_][]const u8{
        "[1, 2, 3].zip([4, 5, 6]) == [[1, 4], [2, 5], [3, 6]]",
        "[1, 2].zip([3, 4, 5]) == [[1, 3], [2, 4]]",
        "[1, 2, 3].zip([4]) == [[1, 4]]",
        "[].zip([1, 2]) == []",
        "[1].zip([]) == []",
        "[].zip([]) == []",
        "['a', 'b'].zip([1, 2]) == [['a', 1], ['b', 2]]",
    };
    for (cases) |expr| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.bool);
    }
}

test "allocation-failure-double-free: list functions own each item once" {
    var a = "a".*;
    var b = "b".*;
    var items: std.ArrayListUnmanaged(value.Value) = .empty;
    defer items.deinit(std.testing.allocator);
    try items.appendSlice(std.testing.allocator, &.{ .{ .string = &a }, .{ .string = &b } });
    const list: value.Value = .{ .list = items };

    try std.testing.checkAllAllocationFailures(std.testing.allocator, callAndFree, .{ evalZip, @as([]const value.Value, &.{ list, list }) });
    for ([_]*const fn (std.mem.Allocator, []const value.Value) cel_env.EvalError!value.Value{
        evalFirst, evalLast, evalDistinct, evalFlatten,
    }) |function| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, callAndFree, .{ function, @as([]const value.Value, &.{list}) });
    }
}

const callAndFree = @import("../util/alloc_check.zig").callAndFree;
