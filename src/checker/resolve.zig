const std = @import("std");
const ast = @import("../parse/ast.zig");
const env = @import("../env/env.zig");
const schema = @import("../env/schema.zig");
const program = @import("../compiler/program.zig");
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
    /// What the program keeps of the name.
    entry: program.Name,
};

pub fn lookupQualifiedExpr(comptime ErrorType: type, self: anytype, index: ast.Index) ErrorType!?Named {
    const qualified = try joinQualifiedExpr(ErrorType, self, index);
    defer if (qualified) |name| self.allocator.free(name.text);
    const name = qualified orelse return null;
    return lookupName(ErrorType, self, name.text, name.absolute);
}

/// What one full name is declared as.
pub const Declaration = union(enum) {
    variable: env.Env.VarEntry,
    constant: env.ResolutionRef,
    builtin: types.BuiltinTypeName,
    message: *const schema.MessageDecl,
};

/// The declaration that the full name stands for. A built-in type is only the
/// name `as_written`, without a prefix.
pub fn findDeclaration(environment: *const env.Env, full: []const u8, as_written: bool) ?Declaration {
    if (environment.findVarEntry(full)) |found| return .{ .variable = found };
    if (environment.findConstRef(full)) |ref| return .{ .constant = ref };
    if (as_written) {
        if (std.meta.stringToEnum(types.BuiltinTypeName, full)) |builtin_type| return .{ .builtin = builtin_type };
    }
    if (environment.findMessage(full)) |found| return .{ .message = found.decl };
    return null;
}

/// A name that no macro binds: a variable, a constant, a type or a message.
/// One walk over the prefixes asks at each for all four, so the nearest scope
/// wins.
pub fn lookupName(comptime ErrorType: type, self: anytype, name: []const u8, absolute: bool) ErrorType!?Named {
    const environment = self.env;
    const provider = environment.types;
    var names = environment.candidates(name, absolute);
    defer names.deinit(self.allocator);
    var entry: program.Name = .{ .open = names.prefixes, .found = .none };
    while (try names.next(self.allocator)) |full| : (entry.tries += 1) {
        const as_written = full.len == name.len and environment.standsForItself(name, absolute);
        const denoted = switch (findDeclaration(environment, full, as_written) orelse continue) {
            .variable => |found| {
                const spec = found.types.spec(found.type);
                const inner = if (spec == .wrapper) found.types.spec(spec.wrapper) else spec;
                entry.found = .{ .variable = .{
                    .name = found.name,
                    .bool = spec == .bool,
                    .uint = inner == .uint,
                    .abbreviated = if (environment.standsForItself(name, absolute)) 0 else @intCast(name.len),
                } };
                return .{ .type = try provider.import(found.types, found.type), .entry = entry };
            },
            .constant => |ref| {
                const constant = environment.findConst(full).?;
                entry.found = .{ .constant = ref };
                return .{ .type = try provider.import(constant.types, constant.decl.ty), .entry = entry };
            },
            .builtin => |builtin_type| blk: {
                entry.found = .{ .type_name = @tagName(builtin_type) };
                break :blk try builtinType(provider, builtin_type);
            },
            .message => |decl| blk: {
                entry.found = .{ .type_name = decl.name };
                break :blk try provider.messageOf(decl.name);
            },
        };
        return .{ .type = provider.builtins.type_type, .denotes = .{ .type = denoted }, .entry = entry };
    }
    return null;
}

/// The type that a built-in type name stands for.
fn builtinType(provider: *types.TypeProvider, name: types.BuiltinTypeName) std.mem.Allocator.Error!types.TypeRef {
    const builtins = &provider.builtins;
    const dyn = builtins.dyn_type;
    return switch (name) {
        .bool => builtins.bool_type,
        .bytes => builtins.bytes_type,
        .double => builtins.double_type,
        .int => builtins.int_type,
        .uint => builtins.uint_type,
        .string => builtins.string_type,
        .null_type => builtins.null_type,
        .type => builtins.type_type,
        .list => provider.listOf(dyn),
        .map => provider.mapOf(dyn, dyn),
    };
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
