const std = @import("std");
const ast = @import("../parse/ast.zig");
const strings = @import("../parse/string_table.zig");
const types = @import("../env/types.zig");

pub const QualifiedName = struct {
    absolute: bool,
    text: []u8,
};

/// What a name stands for.
pub const Named = struct {
    type: types.TypeRef,
    /// What the value of a type name or of a message name denotes. A variable
    /// or constant of type `type` says nothing of its value.
    denotes: ?types.Denoted = null,
};

pub fn lookupQualifiedExpr(comptime ErrorType: type, self: anytype, index: ast.Index) ErrorType!?Named {
    const qualified = try joinQualifiedExpr(ErrorType, self, index);
    defer if (qualified) |name| self.allocator.free(name.text);
    const name = qualified orelse return null;
    return lookupName(ErrorType, self, name.text, name.absolute);
}

/// A name that no macro binds: a variable, a constant, a type or a message.
pub fn lookupName(comptime ErrorType: type, self: anytype, name: []const u8, absolute: bool) ErrorType!?Named {
    const provider = self.env.types;
    if (try self.env.findVarScoped(self.allocator, name, absolute)) |found| {
        return .{ .type = try provider.import(found.types, found.decl) };
    }
    if (try self.env.findConstScoped(self.allocator, name, absolute)) |found| {
        return .{ .type = try provider.import(found.types, found.decl.ty) };
    }
    const denoted = if (types.isBuiltinTypeDenotation(name) and self.env.standsForItself(name, absolute))
        try builtinType(provider, name)
    else if (try self.env.findMessageScoped(self.allocator, name, absolute)) |found|
        try provider.messageOf(found.decl.name)
    else
        return null;
    return .{ .type = provider.builtins.type_type, .denotes = .{ .type = denoted } };
}

/// The type that a name of `isBuiltinTypeDenotation` stands for.
fn builtinType(provider: *types.TypeProvider, name: []const u8) std.mem.Allocator.Error!types.TypeRef {
    const builtins = &provider.builtins;
    const dyn = builtins.dyn_type;
    if (std.mem.eql(u8, name, "bool")) return builtins.bool_type;
    if (std.mem.eql(u8, name, "bytes")) return builtins.bytes_type;
    if (std.mem.eql(u8, name, "double")) return builtins.double_type;
    if (std.mem.eql(u8, name, "int")) return builtins.int_type;
    if (std.mem.eql(u8, name, "uint")) return builtins.uint_type;
    if (std.mem.eql(u8, name, "string")) return builtins.string_type;
    if (std.mem.eql(u8, name, "null_type")) return builtins.null_type;
    if (std.mem.eql(u8, name, "list")) return provider.listOf(dyn);
    if (std.mem.eql(u8, name, "map")) return provider.mapOf(dyn, dyn);
    return builtins.type_type;
}

pub fn joinQualifiedExpr(comptime ErrorType: type, self: anytype, index: ast.Index) ErrorType!?QualifiedName {
    var buffer: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buffer.deinit(self.allocator);
    var absolute = false;
    if (!try appendQualifiedExpr(ErrorType, self, index, &buffer, &absolute)) return null;
    return .{
        .absolute = absolute,
        .text = try buffer.toOwnedSlice(self.allocator),
    };
}

fn appendQualifiedExpr(
    comptime ErrorType: type,
    self: anytype,
    index: ast.Index,
    buffer: *std.ArrayListUnmanaged(u8),
    absolute: *bool,
) ErrorType!bool {
    switch (self.ast.node(index).data) {
        .ident => |name_ref| {
            absolute.* = name_ref.absolute;
            for (0..name_ref.segments.len) |i| {
                if (buffer.items.len > 0) try buffer.append(self.allocator, '.');
                const id = self.ast.name_segments.items[name_ref.segments.start + i];
                try buffer.appendSlice(self.allocator, self.ast.strings.get(id));
            }
            return true;
        },
        .select => |select| {
            if (select.optional) return false;
            if (!try appendQualifiedExpr(ErrorType, self, select.target, buffer, absolute)) return false;
            try buffer.append(self.allocator, '.');
            try buffer.appendSlice(self.allocator, self.ast.strings.get(select.field));
            return true;
        },
        else => return false,
    }
}

pub fn joinQualifiedCallName(comptime ErrorType: type, self: anytype, target: ast.Index, field: strings.StringTable.Id) ErrorType!?QualifiedName {
    const prefix = try joinQualifiedExpr(ErrorType, self, target) orelse return null;
    defer self.allocator.free(prefix.text);
    return .{
        .absolute = prefix.absolute,
        .text = try std.mem.concat(self.allocator, u8, &.{ prefix.text, ".", self.ast.strings.get(field) }),
    };
}

pub fn joinNameRefInto(
    comptime ErrorType: type,
    self: anytype,
    name_ref: ast.NameRef,
    dynamic: *std.ArrayListUnmanaged(u8),
    fixed: []u8,
) ErrorType![]const u8 {
    const needed = joinedNameRefLen(self.ast, name_ref);
    const out = if (needed <= fixed.len)
        fixed[0..needed]
    else blk: {
        try dynamic.resize(self.allocator, needed);
        break :blk dynamic.items[0..needed];
    };
    writeJoinedNameRef(self.ast, name_ref, out);
    return out;
}

pub fn qualifiedExprShadowedByLocal(self: anytype, index: ast.Index) bool {
    return switch (self.ast.node(index).data) {
        .ident => |name_ref| blk: {
            if (name_ref.absolute or name_ref.segments.len != 1) break :blk false;
            break :blk self.scope.binds(self.ast.name_segments.items[name_ref.segments.start]);
        },
        .select => |select| qualifiedExprShadowedByLocal(self, select.target),
        else => false,
    };
}

pub fn joinedNameRefLen(tree: *const ast.Ast, name_ref: ast.NameRef) usize {
    var total: usize = 0;
    for (0..name_ref.segments.len) |i| {
        if (i > 0) total += 1;
        const id = tree.name_segments.items[name_ref.segments.start + i];
        total += tree.strings.get(id).len;
    }
    return total;
}

pub fn writeJoinedNameRef(tree: *const ast.Ast, name_ref: ast.NameRef, out: []u8) void {
    var cursor: usize = 0;
    for (0..name_ref.segments.len) |i| {
        if (i > 0) {
            out[cursor] = '.';
            cursor += 1;
        }
        const id = tree.name_segments.items[name_ref.segments.start + i];
        const segment = tree.strings.get(id);
        @memcpy(out[cursor .. cursor + segment.len], segment);
        cursor += segment.len;
    }
    std.debug.assert(cursor == out.len);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "joinedNameRefLen single segment" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();

    const id = try tree.strings.intern(std.testing.allocator, "hello");
    try tree.name_segments.append(std.testing.allocator, id);

    const name_ref = ast.NameRef{
        .absolute = false,
        .segments = .{ .start = 0, .len = 1 },
    };
    const len = joinedNameRefLen(&tree, name_ref);
    try std.testing.expectEqual(@as(usize, 5), len);
}

test "joinedNameRefLen multi segment" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();

    const id_a = try tree.strings.intern(std.testing.allocator, "a");
    const id_b = try tree.strings.intern(std.testing.allocator, "b");
    const id_c = try tree.strings.intern(std.testing.allocator, "c");
    try tree.name_segments.append(std.testing.allocator, id_a);
    try tree.name_segments.append(std.testing.allocator, id_b);
    try tree.name_segments.append(std.testing.allocator, id_c);

    const name_ref = ast.NameRef{
        .absolute = false,
        .segments = .{ .start = 0, .len = 3 },
    };
    // "a.b.c" = 5 chars
    const len = joinedNameRefLen(&tree, name_ref);
    try std.testing.expectEqual(@as(usize, 5), len);
}

test "writeJoinedNameRef single segment" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();

    const id = try tree.strings.intern(std.testing.allocator, "foo");
    try tree.name_segments.append(std.testing.allocator, id);

    const name_ref = ast.NameRef{
        .absolute = false,
        .segments = .{ .start = 0, .len = 1 },
    };
    var buf: [3]u8 = undefined;
    writeJoinedNameRef(&tree, name_ref, buf[0..]);
    try std.testing.expectEqualStrings("foo", buf[0..]);
}

test "writeJoinedNameRef multi segment" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();

    const id_x = try tree.strings.intern(std.testing.allocator, "x");
    const id_y = try tree.strings.intern(std.testing.allocator, "y");
    try tree.name_segments.append(std.testing.allocator, id_x);
    try tree.name_segments.append(std.testing.allocator, id_y);

    const name_ref = ast.NameRef{
        .absolute = false,
        .segments = .{ .start = 0, .len = 2 },
    };
    var buf: [3]u8 = undefined;
    writeJoinedNameRef(&tree, name_ref, buf[0..]);
    try std.testing.expectEqualStrings("x.y", buf[0..]);
}
