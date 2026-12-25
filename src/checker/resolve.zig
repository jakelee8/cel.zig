const std = @import("std");
const ast = @import("../parse/ast.zig");
const env = @import("../env/env.zig");
const schema = @import("../env/schema.zig");
const program = @import("../compiler/program.zig");
const static_bool = @import("../compiler/static_bool.zig");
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
                const ty = try provider.compiledType(found.types, found.type);
                entry.found = .{ .variable = .{
                    .name = found.name,
                    .bool = provider.spec(ty) == .bool,
                    .uint = provider.spec(provider.readType(ty)) == .uint,
                    .abbreviated = if (environment.standsForItself(name, absolute)) 0 else @intCast(name.len),
                } };
                return .{ .type = ty, .entry = entry };
            },
            .constant => |ref| {
                const constant = environment.findConst(full).?;
                entry.found = .{ .constant = ref };
                return .{ .type = try provider.compiledType(constant.types, constant.decl.ty), .entry = entry };
            },
            .builtin => |builtin_type| blk: {
                entry.found = .{ .type_name = @tagName(builtin_type) };
                break :blk try builtinType(provider, builtin_type);
            },
            .message => |decl| blk: {
                entry.found = .{ .type_name = decl.name };
                break :blk try provider.compiledType(provider, try provider.messageOf(decl.name));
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
    if (!try static_bool.appendQualifiedName(self.allocator, self.ast, index, &buffer, &absolute)) return null;
    return .{
        .absolute = absolute,
        .text = try buffer.toOwnedSlice(self.allocator),
    };
}

pub fn joinQualifiedCallName(comptime ErrorType: type, self: anytype, target: ast.Index, field: strings.StringTable.NameId) ErrorType!?QualifiedName {
    const prefix = try joinQualifiedExpr(ErrorType, self, target) orelse return null;
    defer self.allocator.free(prefix.text);
    return .{
        .absolute = prefix.absolute,
        .text = try std.mem.concat(self.allocator, u8, &.{ prefix.text, ".", self.ast.strings.getName(field) }),
    };
}

pub fn joinMessageNameInto(
    comptime ErrorType: type,
    self: anytype,
    name: ast.MessageName,
    dynamic: *std.ArrayListUnmanaged(u8),
    fixed: []u8,
) ErrorType![]const u8 {
    const needed = joinedMessageNameLen(self.ast, name);
    const out = if (needed <= fixed.len)
        fixed[0..needed]
    else blk: {
        try dynamic.resize(self.allocator, needed);
        break :blk dynamic.items[0..needed];
    };
    writeJoinedMessageName(self.ast, name, out);
    return out;
}

pub fn qualifiedExprShadowedByLocal(self: anytype, index: ast.Index) bool {
    return switch (self.ast.node(index).data) {
        .ident => |name| !name.absolute and self.scope.binds(name.id),
        .select => |select| qualifiedExprShadowedByLocal(self, select.target),
        else => false,
    };
}

fn joinedMessageNameLen(tree: *const ast.Ast, name: ast.MessageName) usize {
    var total = tree.strings.getName(name.first).len;
    for (tree.restOf(name)) |id| total += 1 + tree.strings.getName(id).len;
    return total;
}

fn writeJoinedMessageName(tree: *const ast.Ast, name: ast.MessageName, out: []u8) void {
    const first = tree.strings.getName(name.first);
    @memcpy(out[0..first.len], first);
    var cursor = first.len;
    for (tree.restOf(name)) |id| {
        const segment = tree.strings.getName(id);
        out[cursor] = '.';
        @memcpy(out[cursor + 1 ..][0..segment.len], segment);
        cursor += 1 + segment.len;
    }
    std.debug.assert(cursor == out.len);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "the segments of a message name are joined by dots" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    var ids: [3]strings.StringTable.NameId = undefined;
    for (&ids, [_][]const u8{ "foo", "b", "c" }) |*id, segment| {
        id.* = (try tree.strings.internName(std.testing.allocator, segment)).?;
    }
    for ([_][]const u8{ "foo", "foo.b", "foo.b.c" }, 1..) |joined, len| {
        const name = try tree.appendMessageName(false, ids[0], ids[1..len]);
        try std.testing.expectEqual(joined.len, joinedMessageNameLen(&tree, name));
        var buf: [7]u8 = undefined;
        writeJoinedMessageName(&tree, name, buf[0..joined.len]);
        try std.testing.expectEqualStrings(joined, buf[0..joined.len]);
    }
}
