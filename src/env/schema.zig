const std = @import("std");
const types = @import("types.zig");

pub const MessageKind = enum {
    plain,
    timestamp,
    duration,
    any,
    value,
    struct_value,
    list_value,
    bool_wrapper,
    bytes_wrapper,
    double_wrapper,
    float_wrapper,
    int32_wrapper,
    int64_wrapper,
    string_wrapper,
    uint32_wrapper,
    uint64_wrapper,
};

pub const ProtoScalarKind = enum {
    bool,
    int32,
    int64,
    sint32,
    sint64,
    uint32,
    uint64,
    fixed32,
    fixed64,
    sfixed32,
    sfixed64,
    float,
    double,
    string,
    bytes,
    enum_value,
};

pub const ProtoValueType = union(enum) {
    scalar: ProtoScalarKind,
    message: []const u8,
};

pub const RepeatedDecl = struct {
    element: ProtoValueType,
    @"packed": bool = false,
};

pub const MapDecl = struct {
    key: ProtoScalarKind,
    value: ProtoValueType,
};

pub const FieldEncoding = union(enum) {
    singular: ProtoValueType,
    repeated: RepeatedDecl,
    map: MapDecl,
};

pub const FieldPresence = enum {
    explicit,
    implicit,
};

pub const FieldDefault = union(enum) {
    bool: bool,
    int: i64,
    uint: u64,
    double: f64,
    string: []u8,
    bytes: []u8,

    pub fn clone(self: FieldDefault, allocator: std.mem.Allocator) !FieldDefault {
        return switch (self) {
            .bool, .int, .uint, .double => self,
            .string => |text| .{ .string = try allocator.dupe(u8, text) },
            .bytes => |data| .{ .bytes = try allocator.dupe(u8, data) },
        };
    }

    pub fn deinit(self: *FieldDefault, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .string => |text| allocator.free(text),
            .bytes => |data| allocator.free(data),
            else => {},
        }
    }
};

pub const FieldDecl = struct {
    name: []u8,
    number: u32,
    ty: types.TypeRef,
    encoding: FieldEncoding,
    presence: FieldPresence,
    default_value: ?FieldDefault = null,

    pub fn supportsPresence(self: *const FieldDecl) bool {
        _ = self;
        return true;
    }
};

pub const MessageDecl = struct {
    allocator: std.mem.Allocator,
    name: []u8,
    kind: MessageKind = .plain,
    result_ty: types.TypeRef,
    fields: std.ArrayListUnmanaged(FieldDecl) = .empty,
    field_names: std.StringHashMapUnmanaged(u32) = .empty,
    field_numbers: std.AutoHashMapUnmanaged(u32, u32) = .empty,

    pub fn init(
        allocator: std.mem.Allocator,
        name: []const u8,
        kind: MessageKind,
        result_ty: types.TypeRef,
    ) !MessageDecl {
        return .{
            .allocator = allocator,
            .name = try allocator.dupe(u8, name),
            .kind = kind,
            .result_ty = result_ty,
        };
    }

    pub fn deinit(self: *MessageDecl) void {
        for (self.fields.items) |*field| {
            self.allocator.free(field.name);
            if (field.default_value) |*default_value| default_value.deinit(self.allocator);
            deinitFieldEncoding(self.allocator, &field.encoding);
        }
        self.fields.deinit(self.allocator);
        self.field_names.deinit(self.allocator);
        self.field_numbers.deinit(self.allocator);
        self.allocator.free(self.name);
    }

    pub fn addField(
        self: *MessageDecl,
        name: []const u8,
        number: u32,
        ty: types.TypeRef,
        encoding: FieldEncoding,
        presence: FieldPresence,
    ) !void {
        return self.addFieldWithDefault(name, number, ty, encoding, presence, null);
    }

    pub fn addFieldWithDefault(
        self: *MessageDecl,
        name: []const u8,
        number: u32,
        ty: types.TypeRef,
        encoding: FieldEncoding,
        presence: FieldPresence,
        default_value: ?FieldDefault,
    ) !void {
        // The empty name is that of `value.unknown_fields_name`.
        if (name.len == 0) return error.EmptyFieldName;
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        var owned_encoding = try cloneFieldEncoding(self.allocator, encoding);
        errdefer deinitFieldEncoding(self.allocator, &owned_encoding);
        var owned_default = if (default_value) |value| try value.clone(self.allocator) else null;
        errdefer if (owned_default) |*value| value.deinit(self.allocator);

        const idx: u32 = @intCast(self.fields.items.len);
        try self.fields.append(self.allocator, .{
            .name = owned_name,
            .number = number,
            .ty = ty,
            .encoding = owned_encoding,
            .presence = presence,
            .default_value = owned_default,
        });
        errdefer _ = self.fields.pop();

        try self.field_names.put(self.allocator, owned_name, idx);
        errdefer _ = self.field_names.remove(owned_name);
        try self.field_numbers.put(self.allocator, number, idx);
    }

    pub fn lookupField(self: *const MessageDecl, name: []const u8) ?*const FieldDecl {
        const idx = self.field_names.get(name) orelse return null;
        return &self.fields.items[idx];
    }

    pub fn lookupFieldNumber(self: *const MessageDecl, number: u32) ?*const FieldDecl {
        const idx = self.field_numbers.get(number) orelse return null;
        return &self.fields.items[idx];
    }
};

pub fn wrapperScalar(kind: MessageKind) ?ProtoScalarKind {
    return switch (kind) {
        .bool_wrapper => .bool,
        .bytes_wrapper => .bytes,
        .double_wrapper => .double,
        .float_wrapper => .float,
        .int32_wrapper => .int32,
        .int64_wrapper => .int64,
        .string_wrapper => .string,
        .uint32_wrapper => .uint32,
        .uint64_wrapper => .uint64,
        else => null,
    };
}

pub fn isWrapperKind(kind: MessageKind) bool {
    return wrapperScalar(kind) != null;
}

pub fn isDynamicWellKnownKind(kind: MessageKind) bool {
    return switch (kind) {
        .any, .value, .struct_value, .list_value => true,
        else => isWrapperKind(kind),
    };
}

fn cloneFieldEncoding(allocator: std.mem.Allocator, encoding: FieldEncoding) !FieldEncoding {
    return switch (encoding) {
        .singular => |value_ty| .{ .singular = try cloneProtoValueType(allocator, value_ty) },
        .repeated => |repeated| .{ .repeated = .{
            .element = try cloneProtoValueType(allocator, repeated.element),
            .@"packed" = repeated.@"packed",
        } },
        .map => |map| .{ .map = .{
            .key = map.key,
            .value = try cloneProtoValueType(allocator, map.value),
        } },
    };
}

fn deinitFieldEncoding(allocator: std.mem.Allocator, encoding: *FieldEncoding) void {
    switch (encoding.*) {
        .singular => |*value_ty| deinitProtoValueType(allocator, value_ty),
        .repeated => |*repeated| deinitProtoValueType(allocator, &repeated.element),
        .map => |*map| deinitProtoValueType(allocator, &map.value),
    }
}

fn cloneProtoValueType(allocator: std.mem.Allocator, value_ty: ProtoValueType) !ProtoValueType {
    return switch (value_ty) {
        .scalar => value_ty,
        .message => |name| .{ .message = try allocator.dupe(u8, name) },
    };
}

fn deinitProtoValueType(allocator: std.mem.Allocator, value_ty: *ProtoValueType) void {
    switch (value_ty.*) {
        .scalar => {},
        .message => |name| allocator.free(name),
    }
}

test "a message descriptor finds each field by name and by number" {
    var arena = try types.TypeProvider.init(std.testing.allocator);
    defer arena.deinit();
    const b = arena.builtins;

    var desc = try MessageDecl.init(std.testing.allocator, "example.Msg", .plain, try arena.messageOf("example.Msg"));
    defer desc.deinit();

    const list_ty = try arena.listOf(b.string_type);
    const map_ty = try arena.mapOf(b.string_type, b.int_type);
    const inner_ty = try arena.messageOf("example.Inner");
    try desc.addField("name", 1, b.string_type, .{ .singular = .{ .scalar = .string } }, .explicit);
    try desc.addField("age", 2, b.int_type, .{ .singular = .{ .scalar = .int32 } }, .implicit);
    try desc.addField("tags", 3, list_ty, .{ .repeated = .{ .element = .{ .scalar = .string } } }, .implicit);
    try desc.addField("counts", 4, map_ty, .{ .map = .{ .key = .string, .value = .{ .scalar = .int64 } } }, .implicit);
    try desc.addField("inner", 5, inner_ty, .{ .singular = .{ .message = "example.Inner" } }, .explicit);

    for ([_][]const u8{ "name", "age", "tags", "counts", "inner" }, 1..) |name, number| {
        try std.testing.expectEqualStrings(name, desc.lookupField(name).?.name);
        try std.testing.expectEqualStrings(name, desc.lookupFieldNumber(@intCast(number)).?.name);
    }
    try std.testing.expectError(error.EmptyFieldName, desc.addField("", 6, b.int_type, .{ .singular = .{ .scalar = .int64 } }, .explicit));
    try std.testing.expect(desc.lookupField("nonexistent") == null);
    try std.testing.expect(desc.lookupFieldNumber(99) == null);

    try std.testing.expect(desc.lookupField("name").?.supportsPresence());
    try std.testing.expectEqual(FieldPresence.implicit, desc.lookupField("age").?.presence);
    try std.testing.expectEqual(FieldEncoding.repeated, std.meta.activeTag(desc.lookupField("tags").?.encoding));
    try std.testing.expectEqual(FieldEncoding.map, std.meta.activeTag(desc.lookupField("counts").?.encoding));
    try std.testing.expectEqualStrings("example.Inner", desc.lookupField("inner").?.encoding.singular.message);
}

// The width of a wrapper is the range that its value may have.
test "each wrapper has the scalar of its width" {
    const wrappers = [_]struct { MessageKind, ProtoScalarKind }{
        .{ .bool_wrapper, .bool },     .{ .bytes_wrapper, .bytes },   .{ .double_wrapper, .double },
        .{ .float_wrapper, .float },   .{ .int32_wrapper, .int32 },   .{ .int64_wrapper, .int64 },
        .{ .string_wrapper, .string }, .{ .uint32_wrapper, .uint32 }, .{ .uint64_wrapper, .uint64 },
    };
    for (wrappers) |wrapper| try std.testing.expectEqual(wrapper[1], wrapperScalar(wrapper[0]).?);
    for ([_]MessageKind{ .plain, .timestamp }) |kind| {
        try std.testing.expect(!isWrapperKind(kind));
        try std.testing.expect(!isDynamicWellKnownKind(kind));
    }
    for ([_]MessageKind{ .bool_wrapper, .any, .value, .struct_value, .list_value }) |kind| {
        try std.testing.expect(isDynamicWellKnownKind(kind));
    }
}
