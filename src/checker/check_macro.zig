const std = @import("std");
const ast = @import("../parse/ast.zig");
const scope_mod = @import("../compiler/scope.zig");
const types = @import("../env/types.zig");

pub fn checkHasMacro(comptime ErrorType: type, self: anytype, index: ast.Index, call: ast.Call) ErrorType!types.TypeRef {
    if (call.args.len != 1) return ErrorType.InvalidMacro;
    const arg_index = self.ast.expr_ranges.items[call.args.start];
    switch (self.ast.node(arg_index).data) {
        .select => |select| {
            const target_ty = try self.check(select.target);
            const base_ty = self.optionalInnerType(target_ty) orelse target_ty;
            switch (self.env.types.spec(base_ty)) {
                .message => |name| {
                    const desc = self.env.lookupMessage(name) orelse return ErrorType.UnknownMessageType;
                    if (desc.kind != .plain) return ErrorType.InvalidMacro;
                    const field_name = self.ast.strings.getName(select.field);
                    _ = desc.lookupField(field_name) orelse return ErrorType.UnknownMessageField;
                },
                .map, .dyn, .type_param => {},
                else => return ErrorType.InvalidMacro,
            }
            // The argument's own type rules, without a second check of its
            // target: that doubles the work at each level of nested has().
            // Nothing is recorded: `has` asks about a field, not about a name.
            if (try self.lookupSelect(arg_index, select) == null) {
                _ = try self.selectType(target_ty, select);
            }
        },
        .index => |access| {
            const target_ty = try self.check(access.target);
            const base_ty = self.optionalInnerType(target_ty) orelse target_ty;
            switch (self.env.types.spec(base_ty)) {
                .list, .map, .dyn, .type_param => {},
                else => return ErrorType.InvalidMacro,
            }
            _ = try self.indexType(target_ty, try self.check(access.index), access.optional);
        },
        else => return ErrorType.InvalidMacro,
    }

    self.resolutions[@backingInt(index)] = .{ .macro = .has };
    return self.env.types.builtins.bool_type;
}

pub fn checkBindMacro(comptime ErrorType: type, self: anytype, index: ast.Index, call: ast.Call) ErrorType!types.TypeRef {
    if (call.args.len != 3) return ErrorType.InvalidMacro;
    const binding_name = scope_mod.simpleIdent(self.ast, self.ast.expr_ranges.items[call.args.start]) orelse return ErrorType.InvalidMacro;
    const binding_ty = try self.check(self.ast.expr_ranges.items[call.args.start + 1]);
    try self.bindName(.{ .ident = binding_name }, binding_ty);
    defer _ = self.scope.popName();

    const body_ty = try self.check(self.ast.expr_ranges.items[call.args.start + 2]);
    self.resolutions[@backingInt(index)] = .{ .macro = .bind };
    return body_ty;
}

pub fn checkBlockMacro(comptime ErrorType: type, self: anytype, index: ast.Index, call: ast.Call) ErrorType!types.TypeRef {
    if (call.args.len != 2) return ErrorType.InvalidMacro;
    const bindings_index = self.ast.expr_ranges.items[call.args.start];
    const body_index = self.ast.expr_ranges.items[call.args.start + 1];
    const bindings_range = switch (self.ast.node(bindings_index).data) {
        .list => |range| range,
        else => return ErrorType.InvalidMacro,
    };

    try self.scope.openFrame(self.allocator);
    defer self.scope.closeFrame();

    for (0..bindings_range.len) |i| {
        const item = self.ast.list_items.items[bindings_range.start + i];
        const slot_ty = try self.check(item.value);
        try self.noteOpen(slot_ty, null);
        try self.scope.appendSlot(self.allocator, slot_ty);
    }

    const body_ty = try self.check(body_index);
    self.resolutions[@backingInt(index)] = .{ .macro = .block };
    return body_ty;
}

pub fn checkBlockIndexCall(comptime ErrorType: type, self: anytype, index: ast.Index, call: ast.Call) ErrorType!types.TypeRef {
    if (call.args.len != 1) return ErrorType.InvalidCall;
    if (self.scope.depth() == 0) return ErrorType.InvalidCall;
    const depth = self.scope.depth() - 1;
    const slot = try self.parseU32LiteralArg(self.ast.expr_ranges.items[call.args.start]);
    const binding_ty = self.scope.slot(depth, slot) orelse return ErrorType.InvalidCall;
    self.resolutions[@backingInt(index)] = .{ .block_index = .{ .depth = depth, .index = slot } };
    return binding_ty;
}

pub fn checkIterVarCall(comptime ErrorType: type, self: anytype, index: ast.Index, call: ast.Call) ErrorType!types.TypeRef {
    const ref = scope_mod.iterVarOf(self.ast, call.args) orelse return ErrorType.InvalidCall;
    const binding_ty = self.scope.lookupName(.{ .iter_var = ref }) orelse return ErrorType.InvalidCall;
    self.resolutions[@backingInt(index)] = .{ .iter_var = ref };
    return binding_ty;
}

pub fn checkReceiverMacro(comptime ErrorType: type, self: anytype, index: ast.Index, call: ast.ReceiverCall) ErrorType!?types.TypeRef {
    const BindingPair = struct {
        first: types.TypeRef,
        second: types.TypeRef,
    };
    const macro_name = self.ast.strings.getName(call.name);
    const has_list_library = self.env.hasLibrary("cel.lib.ext.lists");
    const has_two_var_library = self.env.hasLibrary("cel.lib.ext.comprev2");
    const is_optional_macro = self.env.optional_types and
        (std.mem.eql(u8, macro_name, "optMap") or std.mem.eql(u8, macro_name, "optFlatMap"));
    if (!std.mem.eql(u8, macro_name, "all") and
        !std.mem.eql(u8, macro_name, "exists") and
        !std.mem.eql(u8, macro_name, "exists_one") and
        !std.mem.eql(u8, macro_name, "existsOne") and
        !is_optional_macro and
        !std.mem.eql(u8, macro_name, "filter") and
        !std.mem.eql(u8, macro_name, "map") and
        !(has_list_library and std.mem.eql(u8, macro_name, "sortBy")) and
        !(has_two_var_library and std.mem.eql(u8, macro_name, "transformList")) and
        !(has_two_var_library and std.mem.eql(u8, macro_name, "transformMap")) and
        !(has_two_var_library and std.mem.eql(u8, macro_name, "transformMapEntry")))
    {
        return null;
    }

    const target_ty = try self.boundType(try self.check(call.target));
    const target_optional_inner = self.optionalInnerType(target_ty);
    const target_spec = self.env.types.spec(target_ty);

    if (is_optional_macro) {
        if (call.args.len != 2) return ErrorType.InvalidMacro;
        const binding_name = scope_mod.bindingRefOf(self.ast, self.ast.expr_ranges.items[call.args.start]) orelse return ErrorType.InvalidMacro;
        const binding_ty = target_optional_inner orelse switch (target_spec) {
            .dyn => self.env.types.builtins.dyn_type,
            else => return ErrorType.InvalidMacro,
        };

        try self.bindName(binding_name, binding_ty);
        defer _ = self.scope.popName();

        const body_ty = try self.check(self.ast.expr_ranges.items[call.args.start + 1]);
        if (std.mem.eql(u8, macro_name, "optMap")) {
            self.resolutions[@backingInt(index)] = .{ .macro = .opt_map };
            return try self.env.types.optionalOf(body_ty);
        }

        self.resolutions[@backingInt(index)] = .{ .macro = .opt_flat_map };
        const result_ty = try self.boundType(body_ty);
        if (self.optionalInnerType(result_ty) != null or self.env.types.spec(result_ty) == .dyn) {
            return result_ty;
        }
        return ErrorType.InvalidMacro;
    }

    if (has_list_library and std.mem.eql(u8, macro_name, "sortBy")) {
        if (call.args.len != 2) return ErrorType.InvalidMacro;
        const iter_name = scope_mod.bindingRefOf(self.ast, self.ast.expr_ranges.items[call.args.start]) orelse return ErrorType.InvalidMacro;
        const element_ty = switch (target_spec) {
            .list => |elem_ty| elem_ty,
            .dyn => self.env.types.builtins.dyn_type,
            else => return ErrorType.InvalidMacro,
        };

        try self.bindName(iter_name, element_ty);
        defer _ = self.scope.popName();

        const key_ty = self.env.types.readType(try self.type_mappings.resolve(self.allocator, try self.check(self.ast.expr_ranges.items[call.args.start + 1])));
        switch (self.env.types.spec(key_ty)) {
            .dyn, .type_param => {},
            else => if (!self.env.types.isSimpleComparable(key_ty)) return ErrorType.InvalidMacro,
        }

        self.resolutions[@backingInt(index)] = .{ .macro = .sort_by };
        return target_ty;
    }

    if (std.mem.eql(u8, macro_name, "all") or
        std.mem.eql(u8, macro_name, "exists") or
        std.mem.eql(u8, macro_name, "exists_one") or
        std.mem.eql(u8, macro_name, "existsOne"))
    {
        if (call.args.len == 2) {
            const iter_name = scope_mod.bindingRefOf(self.ast, self.ast.expr_ranges.items[call.args.start]) orelse return ErrorType.InvalidMacro;
            const element_ty = switch (target_spec) {
                .list => |elem_ty| elem_ty,
                .map => |m| m.key,
                .dyn => self.env.types.builtins.dyn_type,
                else => return ErrorType.InvalidMacro,
            };

            try self.bindName(iter_name, element_ty);
            defer _ = self.scope.popName();

            const pred_ty = try self.check(self.ast.expr_ranges.items[call.args.start + 1]);
            if (!self.isBoolish(pred_ty)) return ErrorType.InvalidMacro;

            self.resolutions[@backingInt(index)] = .{ .macro = if (std.mem.eql(u8, macro_name, "all"))
                .all
            else if (std.mem.eql(u8, macro_name, "exists"))
                .exists
            else
                .exists_one };
            return self.env.types.builtins.bool_type;
        }

        if (call.args.len != 3) return ErrorType.InvalidMacro;
        const first_name = scope_mod.bindingRefOf(self.ast, self.ast.expr_ranges.items[call.args.start]) orelse return ErrorType.InvalidMacro;
        const second_name = scope_mod.bindingRefOf(self.ast, self.ast.expr_ranges.items[call.args.start + 1]) orelse return ErrorType.InvalidMacro;
        const bindings = switch (target_spec) {
            .list => |elem_ty| BindingPair{
                .first = self.env.types.builtins.int_type,
                .second = elem_ty,
            },
            .map => |m| BindingPair{
                .first = m.key,
                .second = m.value,
            },
            .dyn => BindingPair{
                .first = self.env.types.builtins.dyn_type,
                .second = self.env.types.builtins.dyn_type,
            },
            else => return ErrorType.InvalidMacro,
        };

        try self.bindName(first_name, bindings.first);
        defer _ = self.scope.popName();
        try self.bindName(second_name, bindings.second);
        defer _ = self.scope.popName();

        const pred_ty = try self.check(self.ast.expr_ranges.items[call.args.start + 2]);
        if (!self.isBoolish(pred_ty)) return ErrorType.InvalidMacro;

        self.resolutions[@backingInt(index)] = .{ .macro = if (std.mem.eql(u8, macro_name, "all"))
            .all
        else if (std.mem.eql(u8, macro_name, "exists"))
            .exists
        else
            .exists_one };
        return self.env.types.builtins.bool_type;
    }

    if (std.mem.eql(u8, macro_name, "filter")) {
        if (call.args.len != 2) return ErrorType.InvalidMacro;
        const iter_name = scope_mod.bindingRefOf(self.ast, self.ast.expr_ranges.items[call.args.start]) orelse return ErrorType.InvalidMacro;
        const element_ty = switch (target_spec) {
            .list => |elem_ty| elem_ty,
            .map => |m| m.key,
            .dyn => self.env.types.builtins.dyn_type,
            else => return ErrorType.InvalidMacro,
        };

        try self.bindName(iter_name, element_ty);
        defer _ = self.scope.popName();

        const pred_ty = try self.check(self.ast.expr_ranges.items[call.args.start + 1]);
        if (!self.isBoolish(pred_ty)) return ErrorType.InvalidMacro;

        self.resolutions[@backingInt(index)] = .{ .macro = .filter };
        const result_ty = switch (target_spec) {
            .list => target_ty,
            .map, .dyn => try self.env.types.listOf(element_ty),
            else => unreachable,
        };
        return result_ty;
    }

    if (std.mem.eql(u8, macro_name, "map")) {
        if (call.args.len < 2 or call.args.len > 3) return ErrorType.InvalidMacro;
        const iter_name = scope_mod.bindingRefOf(self.ast, self.ast.expr_ranges.items[call.args.start]) orelse return ErrorType.InvalidMacro;
        const element_ty = switch (target_spec) {
            .list => |elem_ty| elem_ty,
            .map => |m| m.key,
            .dyn => self.env.types.builtins.dyn_type,
            else => return ErrorType.InvalidMacro,
        };

        try self.bindName(iter_name, element_ty);
        defer _ = self.scope.popName();

        const result_ty = if (call.args.len == 2) blk: {
            break :blk try self.check(self.ast.expr_ranges.items[call.args.start + 1]);
        } else blk: {
            const pred_ty = try self.check(self.ast.expr_ranges.items[call.args.start + 1]);
            if (!self.isBoolish(pred_ty)) return ErrorType.InvalidMacro;
            break :blk try self.check(self.ast.expr_ranges.items[call.args.start + 2]);
        };

        self.resolutions[@backingInt(index)] = .{ .macro = if (call.args.len == 2) .map else .map_filter };
        return try self.env.types.listOf(result_ty);
    }

    if (has_two_var_library and (std.mem.eql(u8, macro_name, "transformList") or
        std.mem.eql(u8, macro_name, "transformMap") or
        std.mem.eql(u8, macro_name, "transformMapEntry")))
    {
        const expects_map = std.mem.eql(u8, macro_name, "transformMap") or std.mem.eql(u8, macro_name, "transformMapEntry");
        const entry_map = std.mem.eql(u8, macro_name, "transformMapEntry");
        if (call.args.len < 3 or call.args.len > 4) return ErrorType.InvalidMacro;
        const first_name = scope_mod.bindingRefOf(self.ast, self.ast.expr_ranges.items[call.args.start]) orelse return ErrorType.InvalidMacro;
        const second_name = scope_mod.bindingRefOf(self.ast, self.ast.expr_ranges.items[call.args.start + 1]) orelse return ErrorType.InvalidMacro;
        const bindings = switch (target_spec) {
            .list => |elem_ty| BindingPair{
                .first = self.env.types.builtins.int_type,
                .second = elem_ty,
            },
            .map => |m| BindingPair{
                .first = m.key,
                .second = m.value,
            },
            .dyn => BindingPair{
                .first = self.env.types.builtins.dyn_type,
                .second = self.env.types.builtins.dyn_type,
            },
            else => return ErrorType.InvalidMacro,
        };

        try self.bindName(first_name, bindings.first);
        defer _ = self.scope.popName();
        try self.bindName(second_name, bindings.second);
        defer _ = self.scope.popName();

        const transform_index: ast.Index = if (call.args.len == 3)
            self.ast.expr_ranges.items[call.args.start + 2]
        else
            self.ast.expr_ranges.items[call.args.start + 3];

        const result_ty = if (call.args.len == 3) blk: {
            break :blk try self.check(transform_index);
        } else blk: {
            const pred_ty = try self.check(self.ast.expr_ranges.items[call.args.start + 2]);
            if (!self.isBoolish(pred_ty)) return ErrorType.InvalidMacro;
            break :blk try self.check(transform_index);
        };

        self.resolutions[@backingInt(index)] = .{ .macro = if (entry_map)
            if (call.args.len == 3) .transform_map_entry else .transform_map_entry_filter
        else if (expects_map)
            if (call.args.len == 3) .transform_map else .transform_map_filter
        else if (call.args.len == 3)
            .transform_list
        else
            .transform_list_filter };
        if (entry_map) {
            return try checkSingleEntryMapTransform(ErrorType, self, transform_index, result_ty);
        }
        if (expects_map) {
            return try self.env.types.mapOf(bindings.first, result_ty);
        }
        return try self.env.types.listOf(result_ty);
    }

    return null;
}

fn checkSingleEntryMapTransform(comptime ErrorType: type, self: anytype, transform_index: ast.Index, transform_ty: types.TypeRef) ErrorType!types.TypeRef {
    const entry_ty = try self.boundType(transform_ty);
    return switch (self.env.types.spec(entry_ty)) {
        .dyn => try self.env.types.mapOf(self.env.types.builtins.dyn_type, self.env.types.builtins.dyn_type),
        .map => switch (self.ast.node(transform_index).data) {
            .map => |range| blk: {
                if (range.len != 1) return ErrorType.InvalidMacro;
                const entry = self.ast.map_entries.items[range.start];
                if (entry.optional) return ErrorType.InvalidMacro;
                break :blk entry_ty;
            },
            else => return ErrorType.InvalidMacro,
        },
        else => ErrorType.InvalidMacro,
    };
}

pub fn receiverTargetIsNamespace(self: anytype, target: ast.Index, namespace: []const u8) bool {
    const ident_id = scope_mod.simpleIdent(self.ast, target) orelse return false;
    return std.mem.eql(u8, self.ast.strings.getName(ident_id), namespace);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const checker = @import("check.zig");
const env_mod = @import("../env/env.zig");
const comprehensions_ext = @import("../library/comprehensions_ext.zig");
const list_ext = @import("../library/list_ext.zig");
const set_ext = @import("../library/set_ext.zig");
const stdlib_ext = @import("../library/stdlib_ext.zig");

test "the result type of each macro" {
    var environment = try env_mod.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(list_ext.list_library);
    try environment.addLibrary(comprehensions_ext.two_var_comprehensions_library);
    const t = environment.types;
    const b = t.builtins;
    const list_int = try t.listOf(b.int_type);
    try environment.addVarTyped("xs", list_int);
    try environment.addVarTyped("m", try t.mapOf(b.string_type, b.int_type));
    try environment.addVarTyped("d", b.dyn_type);
    const msg_ty = try environment.addMessage("Msg");
    try environment.addMessageField("Msg", "name", b.string_type);
    try environment.addVarTyped("msg", msg_ty);

    const Case = struct { expr: []const u8, expected: ?types.TypeRef = null };
    const boolean = b.bool_type;
    const cases = [_]Case{
        .{ .expr = "xs.all(x, x > 0)", .expected = boolean },
        .{ .expr = "xs.exists(x, x > 0)", .expected = boolean },
        .{ .expr = "xs.exists_one(x, x == 1)", .expected = boolean },
        .{ .expr = "xs.all(i, v, v > 0)", .expected = boolean },
        .{ .expr = "xs.exists(i, v, v > 0)", .expected = boolean },
        .{ .expr = "xs.exists_one(i, v, v > 0)", .expected = boolean },
        .{ .expr = "xs.filter(x, x > 0)", .expected = list_int },
        .{ .expr = "xs.map(x, x > 0)", .expected = try t.listOf(b.bool_type) },
        .{ .expr = "xs.map(x, x > 0, x * 2)", .expected = list_int },
        .{ .expr = "xs.sortBy(x, -x)", .expected = list_int },
        .{ .expr = "xs.transformMapEntry(i, v, {v: i})", .expected = try t.mapOf(b.int_type, b.int_type) },
        .{ .expr = "has(msg.name)", .expected = boolean },
        .{ .expr = "has(m['key'])", .expected = boolean },
        // A map gives its keys, and a dyn target takes each macro.
        .{ .expr = "m.all(k, k == 'a')" },
        .{ .expr = "m.exists(k, k == 'a')" },
        .{ .expr = "m.exists_one(k, k == 'a')" },
        .{ .expr = "m.filter(k, k == 'a')" },
        .{ .expr = "d.all(x, x > 0)" },
        .{ .expr = "d.exists(x, true)" },
        .{ .expr = "d.filter(x, true)" },
        .{ .expr = "d.map(x, x)" },
    };
    for (cases) |case| {
        errdefer std.debug.print("expression: {s}\n", .{case.expr});
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        if (case.expected) |expected| try std.testing.expectEqual(expected, program.result_type);
    }
}

test "a macro on a target or an argument that it cannot take" {
    var environment = try env_mod.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(comprehensions_ext.two_var_comprehensions_library);
    try environment.addVarTyped("x", environment.types.builtins.int_type);
    try environment.addVarTyped("xs", try environment.types.listOf(environment.types.builtins.int_type));

    for ([_][]const u8{
        "1.all(x, true)",
        "1.exists(x, true)",
        "1.exists_one(x, true)",
        "'s'.all(x, true)",
        "'s'.filter(x, true)",
        "'s'.map(x, x)",
        "true.all(x, true)",
        // `has` takes a select or an index, of a message or a map.
        "has(1)",
        "has(true)",
        "has('s')",
        "has(x.field)",
        "xs.transformMapEntry(i, v, {v: i, i: v})",
    }) |expr| {
        errdefer std.debug.print("expression: {s}\n", .{expr});
        try std.testing.expectError(checker.Error.InvalidMacro, checker.compile(std.testing.allocator, &environment, expr));
    }
}

test "what nothing has typed, such as an element of [], is bound to dyn" {
    var environment = try env_mod.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    for ([_]env_mod.Library{
        list_ext.list_library,
        set_ext.set_library,
        stdlib_ext.string_library,
        stdlib_ext.math_library,
        comprehensions_ext.two_var_comprehensions_library,
    }) |library| try environment.addLibrary(library);
    for ([_][]const u8{
        // The range of a macro and the key of a sort.
        "[].map(x, x.map(y, y))",
        "{}.map(k, k.map(y, y))",
        "[].all(x, x.all(y, y == 1) && x == 1)",
        "[].map(x, x.filter(y, y > 1))",
        "[].map(x, x.sortBy(y, y))",
        "[].map(x, x.transformList(i, v, v))",
        "[].map(x, x.optMap(y, y))",
        "[].sortBy(e, e) == []",
        // The body of a macro that needs an optional or a map.
        "[].map(x, optional.of(1).optFlatMap(y, x))",
        "[].map(x, [1].transformMapEntry(i, v, x))",
        // An argument and a receiver of a function.
        "[].map(x, size(x))",
        "[].map(x, x.size())",
        "[].map(x, x.startsWith('a'))",
        "[].map(x, x.matches('a'))",
        "[].map(x, int(x))",
        "[].map(x, x.sort())",
        "[].map(x, math.greatest(x, 1))",
        "[].map(x, sets.contains(x, [1]))",
        "[].map(x, optional.of(x))",
        "[].map(x, x.orValue(1))",
        "[].map(x, optional.of(1).or(x))",
        // Either side of `in`.
        "[].map(x, 1 in x)",
        "[].map(x, x in [1])",
        "[].map(x, x in {1: 2})",
    }) |source| {
        errdefer std.debug.print("expression: {s}\n", .{source});
        var program = try checker.compile(std.testing.allocator, &environment, source);
        program.deinit();
    }
    try std.testing.expectError(checker.Error.InvalidBinaryOperand, checker.compile(std.testing.allocator, &environment, "[].map(x, x in x)"));

    const t = environment.types.builtins;
    var program = try checker.compile(std.testing.allocator, &environment, "[].map(x, [x, size(x)])");
    defer program.deinit();
    try std.testing.expectEqual(try environment.types.listOf(try environment.types.listOf(t.dyn_type)), program.result_type);
}
