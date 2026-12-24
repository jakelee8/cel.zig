const std = @import("std");
const schema = @import("../env/schema.zig");
const types = @import("../env/types.zig");

pub const TypeMapping = struct {
    param: types.TypeRef,
    replacement: types.TypeRef,
};

/// The type that each type parameter stands for, with a log of the changes so
/// that a failed match can be undone.
pub const TypeMappings = struct {
    /// A null value is a parameter whose mapping was rolled back.
    replacements: std.AutoHashMapUnmanaged(types.TypeRef, ?types.TypeRef) = .empty,
    log: std.ArrayListUnmanaged(Change) = .empty,
    /// Counts the changes of what a parameter stands for. A substitution holds
    /// while it stays.
    version: u64 = 0,
    /// The substitutions of types that hold a type parameter, and of their
    /// parts.
    substituted: std.AutoHashMapUnmanaged(Substitution, struct { version: u64, result: types.TypeRef }) = .empty,
    /// The parts that an occurs check has passed.
    seen: std.AutoHashMapUnmanaged(types.TypeRef, void) = .empty,

    const Substitution = struct { type: types.TypeRef, to_dyn: bool };

    const Change = struct {
        param: types.TypeRef,
        previous: ?types.TypeRef,
    };

    pub fn deinit(self: *TypeMappings, allocator: std.mem.Allocator) void {
        self.replacements.deinit(allocator);
        self.log.deinit(allocator);
        self.substituted.deinit(allocator);
        self.seen.deinit(allocator);
    }

    pub fn mark(self: *const TypeMappings) usize {
        return self.log.items.len;
    }

    /// Restores the mappings that held when `mark` returned `to`.
    pub fn rollback(self: *TypeMappings, to: usize) void {
        if (self.log.items.len > to) self.version += 1;
        while (self.log.items.len > to) {
            const change = self.log.pop().?;
            self.replacements.getPtr(change.param).?.* = change.previous;
        }
    }

    pub fn get(self: *const TypeMappings, param: types.TypeRef) ?types.TypeRef {
        return self.replacements.get(param) orelse null;
    }

    pub fn set(self: *TypeMappings, allocator: std.mem.Allocator, param: types.TypeRef, replacement: types.TypeRef) std.mem.Allocator.Error!void {
        try self.link(allocator, param, replacement);
        self.version += 1;
    }

    /// `set` for a change that no substitution can see.
    fn link(self: *TypeMappings, allocator: std.mem.Allocator, param: types.TypeRef, replacement: types.TypeRef) std.mem.Allocator.Error!void {
        try self.log.ensureUnusedCapacity(allocator, 1);
        const entry = try self.replacements.getOrPut(allocator, param);
        self.log.appendAssumeCapacity(.{
            .param = param,
            .previous = if (entry.found_existing) entry.value_ptr.* else null,
        });
        entry.value_ptr.* = replacement;
    }

    /// The end of the chain of mappings that starts at `ty`.
    pub fn chainEnd(self: *const TypeMappings, ty: types.TypeRef) types.TypeRef {
        var end = ty;
        while (self.get(end)) |next| end = next;
        return end;
    }

    /// `chainEnd`, which also points each link of the chain at it, so that the
    /// next walk takes one step.
    pub fn resolve(self: *TypeMappings, allocator: std.mem.Allocator, ty: types.TypeRef) std.mem.Allocator.Error!types.TypeRef {
        const end = self.chainEnd(ty);
        var at = ty;
        while (at != end) {
            const next = self.get(at).?;
            if (next != end) try self.link(allocator, at, end);
            at = next;
        }
        return end;
    }
};

pub fn optionalInnerType(self: anytype, ty: types.TypeRef) ?types.TypeRef {
    return self.env.types.optionalInner(ty);
}

pub fn isBoolish(self: anytype, ref: types.TypeRef) bool {
    return switch (self.env.types.spec(ref)) {
        .bool, .dyn, .type_param => true,
        .wrapper => |inner| isBoolish(self, inner),
        else => false,
    };
}

pub fn unwrapWrapperType(self: anytype, ref: types.TypeRef) ?types.TypeRef {
    return switch (self.env.types.spec(ref)) {
        .wrapper => |inner| inner,
        else => null,
    };
}

pub fn joinTypes(comptime ErrorType: type, self: anytype, previous: types.TypeRef, current: types.TypeRef) ErrorType!types.TypeRef {
    if (previous == current) return substituteType(ErrorType, self, previous, false);
    const mark = self.type_mappings.mark();
    if (try isAssignableType(ErrorType, self, previous, current)) {
        return mostGeneral(ErrorType, self, previous, current);
    }

    self.type_mappings.rollback(mark);
    if (try isAssignableType(ErrorType, self, current, previous)) {
        return mostGeneral(ErrorType, self, current, previous);
    }

    self.type_mappings.rollback(mark);
    return self.env.types.builtins.dyn_type;
}

pub fn newTypeVar(comptime ErrorType: type, self: anytype) ErrorType!types.TypeRef {
    var buffer: [32]u8 = undefined;
    const name = std.fmt.bufPrint(buffer[0..], "_var{d}", .{self.free_type_var_counter}) catch unreachable;
    self.free_type_var_counter += 1;
    return self.env.types.typeParamOf(name);
}

/// What `ty` stands for. A type that nothing has fixed, such as that of the
/// element of `[]`, is bound to `dyn`: for where the checker must know what a
/// type is and cannot bind it by assignment.
pub fn boundType(comptime ErrorType: type, self: anytype, ty: types.TypeRef) ErrorType!types.TypeRef {
    const end = try self.type_mappings.resolve(self.allocator, ty);
    if (self.env.types.spec(end) != .type_param) return end;
    const dyn = self.env.types.builtins.dyn_type;
    try self.type_mappings.set(self.allocator, end, dyn);
    return dyn;
}

pub fn substituteType(comptime ErrorType: type, self: anytype, ty: types.TypeRef, type_param_to_dyn: bool) ErrorType!types.TypeRef {
    var walk: Walk = .{ .to_dyn = type_param_to_dyn };
    return substituteWithin(ErrorType, self, ty, &walk, types.max_derived_type_depth - 1);
}

const Walk = struct {
    to_dyn: bool,
    /// The number of types with children that the walk may still enter.
    budget: u32 = types.max_derived_type_size,
    /// Set when a limit cut a type off, so that a later result can depend on
    /// where its type stood in this walk.
    cut: bool = false,
};

/// A type without a type parameter is its own substitution. The walk of
/// another takes it as a tree, which can be much larger than the number of its
/// types, so what each gave is kept while no mapping changes.
///
/// `room` is the number of types that may still nest in one another above a
/// leaf. The overlay limits the types that it holds, but the walk goes through
/// the mappings before it builds one: a chain of them is as long as the
/// expression makes it, and a parameter in two places doubles the walk at each
/// level. No type within the limits runs out of `room` or of the budget.
fn substituteWithin(comptime ErrorType: type, self: anytype, ty: types.TypeRef, walk: *Walk, room: u32) ErrorType!types.TypeRef {
    if (!self.env.types.holdsTypeParam(ty)) return ty;
    const target = try self.type_mappings.resolve(self.allocator, ty);
    const spec = self.env.types.spec(target);
    switch (spec) {
        .list, .map, .abstract, .wrapper => {},
        .type_param => return if (walk.to_dyn) self.env.types.builtins.dyn_type else target,
        else => return target,
    }
    if (self.type_mappings.substituted.get(.{ .type = target, .to_dyn = walk.to_dyn })) |kept| {
        if (kept.version == self.type_mappings.version) return kept.result;
    }
    if (room == 0 or walk.budget == 0) {
        walk.cut = true;
        // A declared type holds no type parameter of this compile.
        return if (self.env.types.isDeclared(target)) target else self.env.types.builtins.dyn_type;
    }
    walk.budget -= 1;

    const result = switch (spec) {
        .list => |elem| try self.env.types.listOf(try substituteWithin(ErrorType, self, elem, walk, room - 1)),
        .map => |pair| try self.env.types.mapOf(
            try substituteWithin(ErrorType, self, pair.key, walk, room - 1),
            try substituteWithin(ErrorType, self, pair.value, walk, room - 1),
        ),
        .abstract => |abstract_ty| blk: {
            var params: std.ArrayListUnmanaged(types.TypeRef) = .empty;
            defer params.deinit(self.allocator);
            try params.ensureTotalCapacity(self.allocator, abstract_ty.params.len);
            for (abstract_ty.params) |param| {
                params.appendAssumeCapacity(try substituteWithin(ErrorType, self, param, walk, room - 1));
            }
            break :blk try self.env.types.abstractOfParams(abstract_ty.name, params.items);
        },
        .wrapper => |inner| try self.env.types.wrapperOf(try substituteWithin(ErrorType, self, inner, walk, room - 1)),
        else => unreachable,
    };
    if (!walk.cut) {
        try self.type_mappings.substituted.put(self.allocator, .{ .type = target, .to_dyn = walk.to_dyn }, .{ .version = self.type_mappings.version, .result = result });
    }
    return result;
}

pub fn mostGeneral(comptime ErrorType: type, self: anytype, a: types.TypeRef, b: types.TypeRef) ErrorType!types.TypeRef {
    const sub_a = try substituteType(ErrorType, self, a, false);
    const sub_b = try substituteType(ErrorType, self, b, false);
    return if (isEqualOrLessSpecific(self, sub_a, sub_b)) sub_a else sub_b;
}

pub fn isEqualOrLessSpecific(self: anytype, a: types.TypeRef, b: types.TypeRef) bool {
    if (a == b) return true;

    const a_spec = self.env.types.spec(a);
    const b_spec = self.env.types.spec(b);
    if (a_spec == .dyn or a_spec == .type_param) return true;
    if (b_spec == .dyn or b_spec == .type_param) return false;
    if (b_spec == .null_type and isNullableType(self, a)) return true;
    if (a_spec == .null_type) return false;

    return switch (a_spec) {
        .list => |a_elem| switch (b_spec) {
            .list => |b_elem| isEqualOrLessSpecific(self, a_elem, b_elem),
            else => false,
        },
        .map => |a_map| switch (b_spec) {
            .map => |b_map| isEqualOrLessSpecific(self, a_map.key, b_map.key) and
                isEqualOrLessSpecific(self, a_map.value, b_map.value),
            else => false,
        },
        .abstract => |a_opaque| switch (b_spec) {
            .abstract => |b_opaque| blk: {
                if (!std.mem.eql(u8, a_opaque.name, b_opaque.name)) break :blk false;
                if (a_opaque.params.len != b_opaque.params.len) break :blk false;
                for (a_opaque.params, b_opaque.params) |a_param, b_param| {
                    if (!isEqualOrLessSpecific(self, a_param, b_param)) break :blk false;
                }
                break :blk true;
            },
            else => false,
        },
        .wrapper => |a_inner| switch (b_spec) {
            .wrapper => |b_inner| isEqualOrLessSpecific(self, a_inner, b_inner),
            else => isEqualOrLessSpecific(self, a_inner, b),
        },
        else => false,
    };
}

pub fn isNullableType(self: anytype, ty: types.TypeRef) bool {
    return switch (self.env.types.spec(ty)) {
        .wrapper, .abstract, .message => true,
        .null_type, .dyn => true,
        else => ty == self.env.types.builtins.timestamp_type or ty == self.env.types.builtins.duration_type,
    };
}

pub fn notReferencedIn(self: anytype, param: types.TypeRef, within: types.TypeRef) std.mem.Allocator.Error!bool {
    self.type_mappings.seen.clearRetainingCapacity();
    return notReferencedWithin(self, param, within, types.max_derived_type_depth);
}

/// A chain deeper than `room` counts as a reference: the binding is refused.
/// Each part is entered once: a part that referred to `param` ends the walk.
fn notReferencedWithin(self: anytype, param: types.TypeRef, within: types.TypeRef, room: u32) std.mem.Allocator.Error!bool {
    const end = self.type_mappings.chainEnd(within);
    if (param == end) return false;
    if (!self.env.types.holdsTypeParam(end)) return true;
    if (room == 0) return self.env.types.isDeclared(end);

    switch (self.env.types.spec(end)) {
        .list, .map, .abstract, .wrapper => if ((try self.type_mappings.seen.getOrPut(self.allocator, end)).found_existing) return true,
        else => return true,
    }
    return switch (self.env.types.spec(end)) {
        .list => |elem| notReferencedWithin(self, param, elem, room - 1),
        .map => |pair| try notReferencedWithin(self, param, pair.key, room - 1) and try notReferencedWithin(self, param, pair.value, room - 1),
        .abstract => |abstract_ty| blk: {
            for (abstract_ty.params) |item| {
                if (!try notReferencedWithin(self, param, item, room - 1)) break :blk false;
            }
            break :blk true;
        },
        .wrapper => |inner| notReferencedWithin(self, param, inner, room - 1),
        else => unreachable,
    };
}

/// Binds `param`, a type parameter with no mapping, to `candidate`.
pub fn bindTypeParam(comptime ErrorType: type, self: anytype, param: types.TypeRef, candidate: types.TypeRef) ErrorType!bool {
    if (param == candidate) return true;
    if (!try notReferencedIn(self, param, candidate)) return false;
    try self.type_mappings.set(self.allocator, param, candidate);
    return true;
}

pub fn isAssignableType(comptime ErrorType: type, self: anytype, expected: types.TypeRef, actual: types.TypeRef) ErrorType!bool {
    const resolved_expected = try substituteType(ErrorType, self, expected, false);
    const resolved_actual = try substituteType(ErrorType, self, actual, false);
    return isAssignableSubstituted(ErrorType, self, resolved_expected, resolved_actual, self.type_mappings.mark());
}

/// `isAssignableType` for two types that are parts of types substituted when
/// the log of mappings ended at `mark`. Only a later mapping can change them: a
/// substitution at each level would take time quadratic in their depth.
fn isAssignablePart(comptime ErrorType: type, self: anytype, expected: types.TypeRef, actual: types.TypeRef, mark: usize) ErrorType!bool {
    if (self.type_mappings.mark() != mark) return isAssignableType(ErrorType, self, expected, actual);
    return isAssignableSubstituted(ErrorType, self, expected, actual, mark);
}

fn isAssignableSubstituted(comptime ErrorType: type, self: anytype, resolved_expected: types.TypeRef, resolved_actual: types.TypeRef, mark: usize) ErrorType!bool {
    if (resolved_expected == resolved_actual) return true;

    const expected_spec = self.env.types.spec(resolved_expected);
    const actual_spec = self.env.types.spec(resolved_actual);
    if (expected_spec == .type_param) return bindTypeParam(ErrorType, self, resolved_expected, resolved_actual);
    if (actual_spec == .type_param) return bindTypeParam(ErrorType, self, resolved_actual, resolved_expected);
    if (expected_spec == .dyn or actual_spec == .dyn) return true;
    if (actual_spec == .null_type) return isNullableType(self, resolved_expected);
    if (expected_spec == .null_type) return isNullableType(self, resolved_actual);

    return switch (expected_spec) {
        .list => |expected_elem| switch (actual_spec) {
            .list => |actual_elem| try isAssignablePart(ErrorType, self, expected_elem, actual_elem, mark),
            else => false,
        },
        .map => |expected_map| switch (actual_spec) {
            .map => |actual_map| (try isAssignablePart(ErrorType, self, expected_map.key, actual_map.key, mark)) and
                (try isAssignablePart(ErrorType, self, expected_map.value, actual_map.value, mark)),
            else => false,
        },
        .abstract => |expected_opaque| switch (actual_spec) {
            .abstract => |actual_opaque| blk: {
                if (!std.mem.eql(u8, expected_opaque.name, actual_opaque.name)) break :blk false;
                if (expected_opaque.params.len != actual_opaque.params.len) break :blk false;
                for (expected_opaque.params, actual_opaque.params) |expected_param, actual_param| {
                    if (!(try isAssignablePart(ErrorType, self, expected_param, actual_param, mark))) break :blk false;
                }
                break :blk true;
            },
            else => false,
        },
        .wrapper => |expected_inner| switch (actual_spec) {
            .wrapper => |actual_inner| try isAssignablePart(ErrorType, self, expected_inner, actual_inner, mark),
            else => try isAssignablePart(ErrorType, self, expected_inner, resolved_actual, mark),
        },
        else => false,
    };
}

/// Whether a value of `expr_ty` can be the field of type `field_ty`, a type of
/// the compile.
pub fn isFieldAssignmentValid(comptime ErrorType: type, self: anytype, field_ty: types.TypeRef, encoding: schema.FieldEncoding, expr_ty: types.TypeRef) ErrorType!bool {
    const mark = self.type_mappings.mark();
    if (try isAssignableType(ErrorType, self, field_ty, expr_ty)) return true;
    self.type_mappings.rollback(mark);
    if (self.env.types.spec(expr_ty) == .null_type) {
        return switch (encoding) {
            .singular => |raw| switch (raw) {
                .message => |name| blk: {
                    const desc = self.env.lookupMessage(name) orelse break :blk false;
                    break :blk desc.kind == .any or desc.kind == .value or schema.isWrapperKind(desc.kind);
                },
                else => false,
            },
            else => false,
        };
    }
    return false;
}

pub fn isValidMapKey(self: anytype, ref: types.TypeRef) bool {
    return switch (self.env.types.spec(ref)) {
        .int, .uint, .bool, .string, .dyn, .type_param => true,
        else => false,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const TestContext = struct {
    env: *TestEnv,
    allocator: std.mem.Allocator,
    type_mappings: TypeMappings = .{},
    free_type_var_counter: u32 = 0,

    fn init(allocator: std.mem.Allocator, test_env: *TestEnv) TestContext {
        return .{
            .env = test_env,
            .allocator = allocator,
        };
    }

    fn deinit(self: *TestContext) void {
        self.type_mappings.deinit(self.allocator);
    }
};

const TestEnv = struct {
    types: types.TypeProvider,

    fn init(allocator: std.mem.Allocator) !TestEnv {
        return .{ .types = try types.TypeProvider.init(allocator) };
    }

    fn deinit(self: *TestEnv) void {
        self.types.deinit();
    }
};

test "isBoolish" {
    var te = try TestEnv.init(std.testing.allocator);
    defer te.deinit();
    var ctx = TestContext.init(std.testing.allocator, &te);
    defer ctx.deinit();
    const b = te.types.builtins;
    const wrapped_bool = try te.types.wrapperOf(b.bool_type);

    const true_cases = [_]types.TypeRef{ b.bool_type, b.dyn_type, wrapped_bool };
    for (true_cases) |ty| try std.testing.expect(isBoolish(&ctx, ty));

    const false_cases = [_]types.TypeRef{ b.int_type, b.string_type, b.double_type, b.uint_type, b.bytes_type, b.null_type };
    for (false_cases) |ty| try std.testing.expect(!isBoolish(&ctx, ty));
}

test "unwrapWrapperType" {
    var te = try TestEnv.init(std.testing.allocator);
    defer te.deinit();
    var ctx = TestContext.init(std.testing.allocator, &te);
    defer ctx.deinit();
    const b = te.types.builtins;

    const wrapped = try te.types.wrapperOf(b.int_type);
    try std.testing.expectEqual(b.int_type, unwrapWrapperType(&ctx, wrapped).?);
    try std.testing.expectEqual(@as(?types.TypeRef, null), unwrapWrapperType(&ctx, b.int_type));
    try std.testing.expectEqual(@as(?types.TypeRef, null), unwrapWrapperType(&ctx, b.string_type));
}

test "optionalInnerType" {
    var te = try TestEnv.init(std.testing.allocator);
    defer te.deinit();
    var ctx = TestContext.init(std.testing.allocator, &te);
    defer ctx.deinit();
    const b = te.types.builtins;

    const opt = try te.types.optionalOf(b.string_type);
    try std.testing.expectEqual(b.string_type, optionalInnerType(&ctx, opt).?);
    try std.testing.expectEqual(@as(?types.TypeRef, null), optionalInnerType(&ctx, b.int_type));
    try std.testing.expectEqual(@as(?types.TypeRef, null), optionalInnerType(&ctx, b.string_type));
}

test "joinTypes" {
    var te = try TestEnv.init(std.testing.allocator);
    defer te.deinit();
    var ctx = TestContext.init(std.testing.allocator, &te);
    defer ctx.deinit();
    const b = te.types.builtins;

    // Same type → that type; different → dyn
    const cases = [_]struct { a: types.TypeRef, bb: types.TypeRef, expected: types.TypeRef }{
        .{ .a = b.int_type, .bb = b.int_type, .expected = b.int_type },
        .{ .a = b.string_type, .bb = b.string_type, .expected = b.string_type },
        .{ .a = b.int_type, .bb = b.string_type, .expected = b.dyn_type },
        .{ .a = b.bool_type, .bb = b.double_type, .expected = b.dyn_type },
    };
    for (cases) |case| {
        ctx.type_mappings.rollback(0);
        const result = try joinTypes(anyerror, &ctx, case.a, case.bb);
        try std.testing.expectEqual(case.expected, result);
    }
}

test "isAssignableType" {
    var te = try TestEnv.init(std.testing.allocator);
    defer te.deinit();
    var ctx = TestContext.init(std.testing.allocator, &te);
    defer ctx.deinit();
    const b = te.types.builtins;
    const list_int = try te.types.listOf(b.int_type);
    const list_str = try te.types.listOf(b.string_type);
    const map_si = try te.types.mapOf(b.string_type, b.int_type);
    const map_ss = try te.types.mapOf(b.string_type, b.string_type);
    const wrapped = try te.types.wrapperOf(b.int_type);

    const true_cases = [_]struct { expected: types.TypeRef, actual: types.TypeRef }{
        .{ .expected = b.int_type, .actual = b.int_type }, // same type
        .{ .expected = b.dyn_type, .actual = b.int_type }, // dyn accepts anything
        .{ .expected = b.int_type, .actual = b.dyn_type }, // anything assignable to dyn
        .{ .expected = list_int, .actual = list_int }, // structural list
        .{ .expected = map_si, .actual = map_si }, // structural map
        .{ .expected = b.dyn_type, .actual = b.null_type }, // null to nullable
        .{ .expected = wrapped, .actual = b.int_type }, // wrapper unwraps
    };
    for (true_cases) |case| {
        ctx.type_mappings.rollback(0);
        try std.testing.expect(try isAssignableType(anyerror, &ctx, case.expected, case.actual));
    }

    const false_cases = [_]struct { expected: types.TypeRef, actual: types.TypeRef }{
        .{ .expected = b.int_type, .actual = b.string_type },
        .{ .expected = list_int, .actual = list_str },
        .{ .expected = map_si, .actual = map_ss },
        .{ .expected = b.int_type, .actual = b.null_type },
    };
    for (false_cases) |case| {
        ctx.type_mappings.rollback(0);
        try std.testing.expect(!try isAssignableType(anyerror, &ctx, case.expected, case.actual));
    }
}

test "isValidMapKey" {
    var te = try TestEnv.init(std.testing.allocator);
    defer te.deinit();
    var ctx = TestContext.init(std.testing.allocator, &te);
    defer ctx.deinit();
    const b = te.types.builtins;

    const valid = [_]types.TypeRef{ b.int_type, b.uint_type, b.bool_type, b.string_type, b.dyn_type };
    for (valid) |ty| try std.testing.expect(isValidMapKey(&ctx, ty));

    const invalid = [_]types.TypeRef{ b.double_type, b.bytes_type, b.null_type };
    for (invalid) |ty| try std.testing.expect(!isValidMapKey(&ctx, ty));
}

test "isNullableType" {
    var te = try TestEnv.init(std.testing.allocator);
    defer te.deinit();
    var ctx = TestContext.init(std.testing.allocator, &te);
    defer ctx.deinit();
    const b = te.types.builtins;
    const wrapped = try te.types.wrapperOf(b.int_type);

    const nullable = [_]types.TypeRef{ b.dyn_type, b.null_type, b.timestamp_type, b.duration_type, wrapped };
    for (nullable) |ty| try std.testing.expect(isNullableType(&ctx, ty));

    const non_nullable = [_]types.TypeRef{ b.int_type, b.string_type, b.bool_type, b.uint_type, b.double_type };
    for (non_nullable) |ty| try std.testing.expect(!isNullableType(&ctx, ty));
}

test "isEqualOrLessSpecific" {
    var te = try TestEnv.init(std.testing.allocator);
    defer te.deinit();
    var ctx = TestContext.init(std.testing.allocator, &te);
    defer ctx.deinit();
    const b = te.types.builtins;
    const list_dyn = try te.types.listOf(b.dyn_type);
    const list_int = try te.types.listOf(b.int_type);

    // (a, b) → a is equal or less specific than b
    const true_cases = [_]struct { a: types.TypeRef, b: types.TypeRef }{
        .{ .a = b.int_type, .b = b.int_type },
        .{ .a = b.dyn_type, .b = b.int_type },
        .{ .a = list_dyn, .b = list_int },
    };
    for (true_cases) |case| try std.testing.expect(isEqualOrLessSpecific(&ctx, case.a, case.b));

    const false_cases = [_]struct { a: types.TypeRef, b: types.TypeRef }{
        .{ .a = b.int_type, .b = b.dyn_type },
        .{ .a = list_int, .b = list_dyn },
    };
    for (false_cases) |case| try std.testing.expect(!isEqualOrLessSpecific(&ctx, case.a, case.b));
}

test "type mapping rollback restores overwritten mappings" {
    var provider = try types.TypeProvider.init(std.testing.allocator);
    defer provider.deinit();
    const a = try provider.typeParamOf("A");
    const b = try provider.typeParamOf("B");
    const c = try provider.typeParamOf("C");
    var mappings: TypeMappings = .{};
    defer mappings.deinit(std.testing.allocator);

    try mappings.set(std.testing.allocator, a, b);
    try mappings.set(std.testing.allocator, b, c);
    const mark = mappings.mark();
    try mappings.set(std.testing.allocator, c, provider.builtins.int_type);
    // The walk from `a` points `a` and `b` at the end of the chain.
    try std.testing.expectEqual(provider.builtins.int_type, try mappings.resolve(std.testing.allocator, a));
    mappings.rollback(mark);

    try std.testing.expectEqual(b, mappings.get(a).?);
    try std.testing.expectEqual(c, mappings.get(b).?);
    try std.testing.expectEqual(null, mappings.get(c));
}
