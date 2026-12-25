const std = @import("std");
const cel_time = @import("cel_time.zig");
const env = @import("../env/env.zig");
const limits = @import("../eval/limits.zig");
const mergeSort = @import("../util/sort.zig").mergeSort;
const schema = @import("../env/schema.zig");
const types = @import("../env/types.zig");
const value = @import("../env/value.zig");

pub const MessageFieldInit = struct {
    field: *const schema.FieldDecl,
    value: value.Value,
};

pub const DecodeError = std.mem.Allocator.Error || value.RuntimeError || limits.Error || error{
    InvalidValue,
};

/// A type of a field with the table that holds it.
const FieldType = types.Declared(types.TypeRef);
const Field = types.Declared(*const schema.FieldDecl);

/// Deepest chain of nested messages that the decoder accepts.
const max_decode_depth = 100;

pub fn buildMessageLiteral(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    desc: *const schema.MessageDecl,
    inits: []const MessageFieldInit,
) env.EvalError!value.Value {
    return switch (desc.kind) {
        .plain => buildPlainMessageLiteral(allocator, desc, inits),
        .timestamp => timestampValue(try secondsNanos(inits)),
        .duration => durationValue(try secondsNanos(inits)),
        .list_value => buildListValueLiteral(allocator, inits),
        .struct_value => buildStructLiteral(allocator, inits),
        .value => buildValueLiteral(allocator, inits),
        .any => buildAnyLiteral(allocator, environment, inits),
        else => buildWrapperLiteral(allocator, environment, desc.kind, inits),
    };
}

/// `field` is one of a message of `environment` or of a parent, or one that the
/// host made, whose type is a type of `environment`.
pub fn defaultFieldValue(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    field: *const schema.FieldDecl,
) env.EvalError!value.Value {
    return declaredDefaultFieldValue(allocator, environment, declaredField(environment, field));
}

/// `defaultFieldValue` for a field whose table the caller has.
pub fn declaredDefaultFieldValue(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    declared: Field,
) env.EvalError!value.Value {
    const field = declared.decl;
    const ty: FieldType = .{ .types = declared.types, .decl = field.ty };
    if (field.default_value) |default_value| {
        return cloneFieldDefaultValue(allocator, ty, default_value);
    }
    return switch (field.encoding) {
        .repeated => .{ .list = .empty },
        .map => .{ .map = .empty },
        .singular => |raw| defaultProtoValue(allocator, environment, ty, raw, true),
    };
}

/// `field` is as in `defaultFieldValue`.
pub fn coerceFieldValue(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    field: *const schema.FieldDecl,
    input: value.Value,
) env.EvalError!?value.Value {
    return coerceDeclaredFieldValue(allocator, environment, declaredField(environment, field), input);
}

/// `coerceFieldValue` for a field whose table the caller has.
pub fn coerceDeclaredFieldValue(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    declared: Field,
    input: value.Value,
) env.EvalError!?value.Value {
    const field = declared.decl;
    const ty: FieldType = .{ .types = declared.types, .decl = field.ty };
    return switch (field.encoding) {
        .singular => |raw| switch (raw) {
            .scalar => |scalar| coerceScalarValue(allocator, ty, scalar, input, false),
            .message => coerceSingular(allocator, environment, ty, raw, input, true),
        },
        .repeated => |repeated| coerceRepeated(allocator, environment, ty, repeated, input),
        .map => |map| coerceMap(allocator, environment, ty, map, input),
    };
}

/// `field` with the table of the provider that holds it, which is found by the
/// address of the field. A field that no provider of the chain holds is one
/// that the host made.
fn declaredField(environment: *const env.Env, field: *const schema.FieldDecl) Field {
    var provider: ?*const types.TypeProvider = environment.types;
    while (provider) |current| : (provider = current.parent) {
        for (current.messages.items) |*message| {
            for (message.fields.items) |*held| {
                if (held == field) return .{ .types = current, .decl = field };
            }
        }
    }
    return .{ .types = environment.types, .decl = field };
}

pub fn decodeMessage(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    message_name: []const u8,
    data: []const u8,
) DecodeError!value.Value {
    return decodeMessageAt(allocator, environment, message_name, &.{data}, 1);
}

/// A message that lies in `chunks`, one for each time that it occurs on the
/// wire, which protobuf merges. `depth` counts this message and every message
/// around it.
fn decodeMessageAt(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    message_name: []const u8,
    chunks: []const []const u8,
    depth: u32,
) DecodeError!value.Value {
    if (depth > max_decode_depth) return error.InvalidValue;
    const found = environment.findMessage(message_name) orelse return value.RuntimeError.NoSuchField;
    const desc = found.decl;
    var fields: WireFields = .{ .chunks = chunks };
    return switch (desc.kind) {
        .plain => decodePlainMessage(allocator, environment, found, &fields, depth),
        .timestamp => timestampValue(try decodeSecondsNanos(&fields)),
        .duration => durationValue(try decodeSecondsNanos(&fields)),
        .list_value => decodeListValue(allocator, environment, &fields, depth),
        .struct_value => decodeStruct(allocator, environment, &fields, depth),
        .value => decodeValueMessage(allocator, environment, &fields, depth),
        .any => decodeAnyMessage(allocator, environment, &fields, depth),
        else => decodeWrapperMessage(allocator, desc.kind, &fields),
    };
}

/// The value of a field as the wire holds it.
const Wire = union(enum) {
    varint: u64,
    fixed64: u64,
    bytes: []const u8,
    /// Which no declared field has.
    group,
    fixed32: u32,
};

/// The one loop over the fields of a message. It reads each field to its end,
/// and each chunk to its end, so a decoder that does not know a field or finds
/// another wire type on it has skipped it.
const WireFields = struct {
    chunks: []const []const u8,
    cursor: usize = 0,

    fn next(self: *WireFields) DecodeError!?WireField {
        while (self.chunks.len != 0 and self.cursor == self.chunks[0].len) {
            self.chunks = self.chunks[1..];
            self.cursor = 0;
        }
        if (self.chunks.len == 0) return null;
        const data = self.chunks[0];
        const tag = try decodeTag(data, &self.cursor);
        const start = self.cursor;
        const read = try readWire(data, &self.cursor, tag, 0);
        return .{ .number = tag.field_number, .wire_type = tag.wire_type, .value = read, .payload = data[start..self.cursor] };
    }
};

const WireField = struct {
    number: u29,
    wire_type: u3,
    value: Wire,
    /// What follows the tag, as it stands.
    payload: []const u8,
};

/// A field that a message keeps without reading it.
const UnknownField = struct {
    /// The number and the wire type, as a tag holds them.
    key: u32,
    payload: []const u8,

    fn lessThan(allocator: std.mem.Allocator, a: UnknownField, b: UnknownField) limits.Error!bool {
        try limits.charge(allocator, 1);
        return a.key >> 3 < b.key >> 3;
    }
};

// These two are not inline, and do not recurse, so that they add nothing to the
// frame of each level of the decoder.
noinline fn keepUnknown(
    allocator: std.mem.Allocator,
    unknown: *std.ArrayListUnmanaged(UnknownField),
    field: WireField,
) std.mem.Allocator.Error!void {
    try unknown.append(allocator, .{ .key = @as(u32, field.number) << 3 | field.wire_type, .payload = field.payload });
}

/// Appends the entry `value.unknown_fields_name` in the one form in which
/// equality compares it: each tag in its shortest form, each payload as it
/// stands, and the fields in the order of their numbers, those of one number as
/// they came.
noinline fn appendUnknownFields(
    allocator: std.mem.Allocator,
    msg: *value.DynamicMessage,
    unknown: []UnknownField,
) (std.mem.Allocator.Error || limits.Error)!void {
    try mergeSort(UnknownField, limits.Error, allocator, unknown, allocator, UnknownField.lessThan);
    var data: std.ArrayListUnmanaged(u8) = .empty;
    defer data.deinit(allocator);
    // A shortest tag has at most five bytes.
    var bound: usize = 0;
    for (unknown) |field| bound += 5 + field.payload.len;
    try data.ensureTotalCapacity(allocator, bound);
    for (unknown) |field| {
        var rest = field.key;
        while (rest >= 0x80) : (rest >>= 7) data.appendAssumeCapacity(@as(u8, @truncate(rest)) | 0x80);
        data.appendAssumeCapacity(@intCast(rest));
        data.appendSliceAssumeCapacity(field.payload);
    }
    const bytes = try data.toOwnedSlice(allocator);
    try appendField(allocator, msg, value.unknown_fields_name, false, .{ .bytes = bytes });
}

fn readWire(data: []const u8, cursor: *usize, tag: Tag, groups: u32) DecodeError!Wire {
    return switch (tag.wire_type) {
        0 => .{ .varint = try decodeVarint(data, cursor) },
        1 => .{ .fixed64 = std.mem.readInt(u64, (try takeBytes(data, cursor, 8))[0..8], .little) },
        2 => .{ .bytes = try takeBytes(data, cursor, try decodeVarint(data, cursor)) },
        // A group ends with the end tag of its own number.
        3 => blk: {
            if (groups == max_decode_depth) return error.InvalidValue;
            while (true) {
                const inner = try decodeTag(data, cursor);
                if (inner.wire_type == 4) {
                    if (inner.field_number != tag.field_number) return error.InvalidValue;
                    break :blk .group;
                }
                _ = try readWire(data, cursor, inner, groups + 1);
            }
        },
        5 => .{ .fixed32 = std.mem.readInt(u32, (try takeBytes(data, cursor, 4))[0..4], .little) },
        else => error.InvalidValue,
    };
}

/// The value of a scalar field, or null when the wire type is not that of
/// `scalar`.
fn decodeScalar(
    allocator: std.mem.Allocator,
    scalar: schema.ProtoScalarKind,
    wire: Wire,
) DecodeError!?value.Value {
    return switch (scalar) {
        .bool => if (wire == .varint) .{ .bool = wire.varint != 0 } else null,
        // A 32-bit number keeps the low bits of its varint.
        .int32, .enum_value => if (wire == .varint) .{ .int = @as(i32, @bitCast(@as(u32, @truncate(wire.varint)))) } else null,
        .int64 => if (wire == .varint) .{ .int = @bitCast(wire.varint) } else null,
        .sint32 => if (wire == .varint) .{ .int = zigZagDecode(@as(u32, @truncate(wire.varint))) } else null,
        .sint64 => if (wire == .varint) .{ .int = zigZagDecode(wire.varint) } else null,
        .uint32 => if (wire == .varint) .{ .uint = @as(u32, @truncate(wire.varint)) } else null,
        .uint64 => if (wire == .varint) .{ .uint = wire.varint } else null,
        .fixed32 => if (wire == .fixed32) .{ .uint = wire.fixed32 } else null,
        .fixed64 => if (wire == .fixed64) .{ .uint = wire.fixed64 } else null,
        .sfixed32 => if (wire == .fixed32) .{ .int = @as(i32, @bitCast(wire.fixed32)) } else null,
        .sfixed64 => if (wire == .fixed64) .{ .int = @bitCast(wire.fixed64) } else null,
        .float => if (wire == .fixed32) .{ .double = @as(f32, @bitCast(wire.fixed32)) } else null,
        .double => if (wire == .fixed64) .{ .double = @bitCast(wire.fixed64) } else null,
        .string => if (wire == .bytes) blk: {
            if (!std.unicode.utf8ValidateSlice(wire.bytes)) return error.InvalidValue;
            break :blk try value.string(allocator, wire.bytes);
        } else null,
        .bytes => if (wire == .bytes) try value.bytesValue(allocator, wire.bytes) else null,
    };
}

/// Takes ownership of `next`: the last scalar wins.
fn replaceValue(allocator: std.mem.Allocator, slot: *value.Value, next: value.Value) void {
    slot.deinit(allocator);
    slot.* = next;
}

fn buildPlainMessageLiteral(
    allocator: std.mem.Allocator,
    desc: *const schema.MessageDecl,
    inits: []const MessageFieldInit,
) env.EvalError!value.Value {
    var out = try emptyMessageValue(allocator, desc.name);
    errdefer out.deinit(allocator);

    try out.message.fields.ensureTotalCapacity(allocator, inits.len);
    for (inits) |init| {
        if (findFieldIndex(out.message.fields.items, init.field.name) != null) return value.RuntimeError.DuplicateMessageField;
        try appendField(allocator, &out.message, init.field.name, isImplicit(init.field), try init.value.clone(allocator));
    }
    return out;
}

const SecondsNanos = struct { seconds: i64 = 0, nanos: i64 = 0 };

/// The fields of a Timestamp or Duration literal, as they stand: `nanos`
/// outside its range is an error and is not carried into the seconds.
fn secondsNanos(inits: []const MessageFieldInit) env.EvalError!SecondsNanos {
    var out: SecondsNanos = .{};
    for (inits) |init| {
        const field = if (std.mem.eql(u8, init.field.name, "seconds"))
            &out.seconds
        else if (std.mem.eql(u8, init.field.name, "nanos"))
            &out.nanos
        else
            continue;
        field.* = switch (init.value) {
            .int => |v| v,
            else => return value.RuntimeError.TypeMismatch,
        };
    }
    return out;
}

/// The Timestamp of a literal or of the wire: `nanos` outside its range is an
/// error.
fn timestampValue(fields: SecondsNanos) value.RuntimeError!value.Value {
    if (fields.nanos < 0 or fields.nanos >= cel_time.nanos_per_second) return value.RuntimeError.Overflow;
    return .{ .timestamp = cel_time.Timestamp.fromComponents(fields.seconds, fields.nanos) catch return value.RuntimeError.Overflow };
}

/// The Duration of a literal or of the wire, whose two fields are in range and
/// of one sign.
fn durationValue(fields: SecondsNanos) value.RuntimeError!value.Value {
    if (!cel_time.isValidDuration(fields.seconds, fields.nanos)) return value.RuntimeError.Overflow;
    return .{ .duration = .{ .seconds = fields.seconds, .nanos = @intCast(fields.nanos) } };
}

fn buildWrapperLiteral(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    kind: schema.MessageKind,
    inits: []const MessageFieldInit,
) env.EvalError!value.Value {
    const scalar = schema.wrapperScalar(kind) orelse return value.RuntimeError.TypeMismatch;
    if (inits.len == 0) return defaultScalarValue(allocator, null, scalar);
    if (inits.len != 1 or !std.mem.eql(u8, inits[0].field.name, "value")) return value.RuntimeError.TypeMismatch;
    return (try coerceSingular(allocator, environment, null, .{ .scalar = scalar }, inits[0].value, false)) orelse
        value.RuntimeError.TypeMismatch;
}

fn buildListValueLiteral(
    allocator: std.mem.Allocator,
    inits: []const MessageFieldInit,
) env.EvalError!value.Value {
    if (inits.len == 0) return .{ .list = .empty };
    if (inits.len != 1 or !std.mem.eql(u8, inits[0].field.name, "values")) return value.RuntimeError.TypeMismatch;
    return inits[0].value.clone(allocator);
}

fn buildStructLiteral(
    allocator: std.mem.Allocator,
    inits: []const MessageFieldInit,
) env.EvalError!value.Value {
    if (inits.len == 0) return .{ .map = .empty };
    if (inits.len != 1 or !std.mem.eql(u8, inits[0].field.name, "fields")) return value.RuntimeError.TypeMismatch;
    return inits[0].value.clone(allocator);
}

fn buildValueLiteral(
    allocator: std.mem.Allocator,
    inits: []const MessageFieldInit,
) env.EvalError!value.Value {
    if (inits.len == 0) return .null;
    if (inits.len != 1) return value.RuntimeError.TypeMismatch;
    if (std.mem.eql(u8, inits[0].field.name, "null_value")) return .null;
    return switch (inits[0].value) {
        .null => .null,
        else => inits[0].value.clone(allocator),
    };
}

fn buildAnyLiteral(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    inits: []const MessageFieldInit,
) env.EvalError!value.Value {
    if (inits.len == 0) return value.RuntimeError.TypeMismatch;
    if (inits.len == 1 and std.mem.eql(u8, inits[0].field.name, "value")) {
        return inits[0].value.clone(allocator);
    }
    if (inits.len == 2) {
        var type_url: ?[]const u8 = null;
        var payload: ?[]const u8 = null;
        for (inits) |init| {
            if (std.mem.eql(u8, init.field.name, "type_url")) {
                type_url = switch (init.value) {
                    .string => |text| text,
                    else => return value.RuntimeError.TypeMismatch,
                };
                continue;
            }
            if (std.mem.eql(u8, init.field.name, "value")) {
                payload = switch (init.value) {
                    .bytes => |bytes| bytes,
                    else => return value.RuntimeError.TypeMismatch,
                };
            }
        }
        const url = type_url orelse return value.RuntimeError.TypeMismatch;
        const bytes = payload orelse return value.RuntimeError.TypeMismatch;
        const prefix = "type.googleapis.com/";
        // A type that the environment does not have stays raw. A payload that
        // protobuf refuses is an error.
        if (!std.mem.startsWith(u8, url, prefix) or environment.findMessage(url[prefix.len..]) == null) {
            return rawAnyMessage(allocator, type_url, payload);
        }
        return decodeMessage(allocator, environment, url[prefix.len..], bytes) catch |err| switch (err) {
            error.InvalidValue => value.RuntimeError.TypeMismatch,
            else => |other| other,
        };
    }
    return value.RuntimeError.TypeMismatch;
}

fn rawAnyMessage(
    allocator: std.mem.Allocator,
    type_url: ?[]const u8,
    payload: ?[]const u8,
) std.mem.Allocator.Error!value.Value {
    var out = try emptyMessageValue(allocator, "google.protobuf.Any");
    errdefer out.deinit(allocator);

    if (type_url) |url| try appendField(allocator, &out.message, "type_url", true, try value.string(allocator, url));
    if (payload) |bytes| try appendField(allocator, &out.message, "value", true, try value.bytesValue(allocator, bytes));
    return out;
}

/// Whether the declaration gives the field no presence, which is what
/// `value.MessageField.implicit` states. A list or a map has none and a message
/// has one, whatever the declaration says. A field with a declared default
/// counts as one with presence: equality sees only the value, and only the zero
/// of its kind can stand for its absence.
pub fn isImplicit(field: *const schema.FieldDecl) bool {
    if (field.default_value != null) return false;
    return switch (field.encoding) {
        .repeated, .map => true,
        .singular => |raw| raw == .scalar and field.presence == .implicit,
    };
}

/// Appends a field and takes ownership of `field_value`, also when it fails.
fn appendField(
    allocator: std.mem.Allocator,
    msg: *value.DynamicMessage,
    name: []const u8,
    implicit: bool,
    field_value: value.Value,
) std.mem.Allocator.Error!void {
    var owned = field_value;
    errdefer owned.deinit(allocator);
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    try msg.fields.append(allocator, .{ .name = owned_name, .value = owned, .implicit = implicit });
}

fn coerceRepeated(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    field_ty: FieldType,
    repeated: schema.RepeatedDecl,
    input: value.Value,
) env.EvalError!?value.Value {
    const items = switch (input) {
        .list => |list| list.items,
        else => return value.RuntimeError.TypeMismatch,
    };

    var out: value.Value = .{ .list = .empty };
    errdefer out.deinit(allocator);
    try out.list.ensureTotalCapacity(allocator, items.len);
    const elem_ty: ?FieldType = switch (field_ty.types.spec(field_ty.decl)) {
        .list => |inner| .{ .types = field_ty.types, .decl = inner },
        else => null,
    };
    for (items) |item| {
        const coerced = try coerceSingular(allocator, environment, elem_ty, repeated.element, item, false) orelse continue;
        out.list.appendAssumeCapacity(coerced);
    }
    return out;
}

fn coerceMap(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    field_ty: FieldType,
    map_decl: schema.MapDecl,
    input: value.Value,
) env.EvalError!?value.Value {
    const entries = switch (input) {
        .map => |map| map.items,
        else => return value.RuntimeError.TypeMismatch,
    };

    var out: value.Value = .{ .map = .empty };
    errdefer out.deinit(allocator);
    try out.map.ensureTotalCapacity(allocator, entries.len);
    const value_ty: ?FieldType = switch (field_ty.types.spec(field_ty.decl)) {
        .map => |pair| .{ .types = field_ty.types, .decl = pair.value },
        else => null,
    };
    for (entries) |entry| {
        var key = try coerceMapKey(allocator, map_decl.key, entry.key);
        errdefer key.deinit(allocator);
        const coerced_value = try coerceSingular(allocator, environment, value_ty, map_decl.value, entry.value, false) orelse {
            key.deinit(allocator);
            continue;
        };
        out.map.appendAssumeCapacity(.{
            .key = key,
            .value = coerced_value,
        });
    }
    return out;
}

fn coerceMapKey(
    allocator: std.mem.Allocator,
    scalar: schema.ProtoScalarKind,
    input: value.Value,
) env.EvalError!value.Value {
    return (try coerceScalarValue(allocator, null, scalar, input, false)) orelse value.RuntimeError.TypeMismatch;
}

fn coerceSingular(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    expected_ty: ?FieldType,
    raw: schema.ProtoValueType,
    input: value.Value,
    unset_on_null: bool,
) env.EvalError!?value.Value {
    return switch (raw) {
        .scalar => |scalar| coerceScalarValue(allocator, expected_ty, scalar, input, unset_on_null),
        .message => |name| coerceMessageValue(allocator, environment, name, input, unset_on_null),
    };
}

fn coerceScalarValue(
    allocator: std.mem.Allocator,
    expected_ty: ?FieldType,
    scalar: schema.ProtoScalarKind,
    input: value.Value,
    unset_on_null: bool,
) env.EvalError!?value.Value {
    if (unset_on_null and input == .null and scalar != .enum_value) return null;

    return switch (scalar) {
        .bool => switch (input) {
            .bool => |v| .{ .bool = v },
            else => value.RuntimeError.TypeMismatch,
        },
        .int32, .sint32, .sfixed32 => switch (input) {
            .int => |v| blk: {
                if (v < std.math.minInt(i32) or v > std.math.maxInt(i32)) return value.RuntimeError.Overflow;
                break :blk .{ .int = v };
            },
            else => value.RuntimeError.TypeMismatch,
        },
        .int64, .sint64, .sfixed64 => switch (input) {
            .int => |v| .{ .int = v },
            else => value.RuntimeError.TypeMismatch,
        },
        .uint32, .fixed32 => switch (input) {
            .uint => |v| blk: {
                if (v > std.math.maxInt(u32)) return value.RuntimeError.Overflow;
                break :blk .{ .uint = v };
            },
            else => value.RuntimeError.TypeMismatch,
        },
        .uint64, .fixed64 => switch (input) {
            .uint => |v| .{ .uint = v },
            else => value.RuntimeError.TypeMismatch,
        },
        .float => switch (input) {
            .double => |v| .{ .double = @as(f64, @floatCast(@as(f32, @floatCast(v)))) },
            else => value.RuntimeError.TypeMismatch,
        },
        .double => switch (input) {
            .double => |v| .{ .double = v },
            else => value.RuntimeError.TypeMismatch,
        },
        .string => switch (input) {
            .string => |text| try value.string(allocator, text),
            else => value.RuntimeError.TypeMismatch,
        },
        .bytes => switch (input) {
            .bytes => |data| try value.bytesValue(allocator, data),
            else => value.RuntimeError.TypeMismatch,
        },
        .enum_value => blk: {
            const maybe_enum_name = if (expected_ty) |ty| switch (ty.types.spec(ty.decl)) {
                .enum_type => |name| name,
                else => null,
            } else null;
            if (maybe_enum_name) |enum_name| {
                switch (input) {
                    .enum_value => |enum_value| {
                        if (!std.mem.eql(u8, enum_value.type_name, enum_name)) return value.RuntimeError.TypeMismatch;
                        break :blk try value.enumValue(allocator, enum_name, enum_value.value);
                    },
                    else => return value.RuntimeError.TypeMismatch,
                }
            }
            switch (input) {
                .int => |v| {
                    if (v < std.math.minInt(i32) or v > std.math.maxInt(i32)) return value.RuntimeError.Overflow;
                    break :blk .{ .int = v };
                },
                else => return value.RuntimeError.TypeMismatch,
            }
        },
    };
}

fn coerceMessageValue(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    message_name: []const u8,
    input: value.Value,
    unset_on_null: bool,
) env.EvalError!?value.Value {
    const desc = environment.lookupMessage(message_name) orelse return value.RuntimeError.NoSuchField;
    return switch (desc.kind) {
        .timestamp => switch (input) {
            .timestamp => |v| .{ .timestamp = v },
            .null => null,
            else => value.RuntimeError.TypeMismatch,
        },
        .duration => switch (input) {
            .duration => |v| .{ .duration = v },
            .null => null,
            else => value.RuntimeError.TypeMismatch,
        },
        .list_value => if (input == .null)
            value.RuntimeError.TypeMismatch
        else
            try coerceJsonList(allocator, input),
        .struct_value => if (input == .null)
            value.RuntimeError.TypeMismatch
        else
            try coerceJsonMap(allocator, input),
        .value => try coerceJsonValue(allocator, input),
        .any => if (input == .null and unset_on_null)
            .null
        else
            try input.clone(allocator),
        else => if (schema.isWrapperKind(desc.kind))
            coerceScalarValue(allocator, null, schema.wrapperScalar(desc.kind).?, input, true)
        else switch (input) {
            .message => |msg| if (std.mem.eql(u8, msg.name, message_name))
                try input.clone(allocator)
            else
                value.RuntimeError.TypeMismatch,
            .null => null,
            else => value.RuntimeError.TypeMismatch,
        },
    };
}

/// What a value is as a `google.protobuf.Value`. It recurses as deep as the
/// value nests, so what does not recurse is a function of its own, for the
/// frame.
fn coerceJsonValue(allocator: std.mem.Allocator, input: value.Value) env.EvalError!value.Value {
    return switch (input) {
        .list => coerceJsonList(allocator, input),
        .map => coerceJsonMap(allocator, input),
        else => coerceJsonLeaf(allocator, input),
    };
}

fn coerceJsonLeaf(allocator: std.mem.Allocator, input: value.Value) env.EvalError!value.Value {
    return switch (input) {
        .null => .null,
        .bool => |v| .{ .bool = v },
        .double => |v| .{ .double = v },
        .timestamp => |ts| blk: {
            const rendered = try cel_time.formatTimestamp(allocator, ts);
            defer allocator.free(rendered);
            break :blk try value.string(allocator, rendered);
        },
        .duration => |d| blk: {
            const rendered = try cel_time.formatDuration(allocator, d);
            defer allocator.free(rendered);
            break :blk try value.string(allocator, rendered);
        },
        .string => |text| try value.string(allocator, text),
        .bytes => |data| blk: {
            const encoded_len = std.base64.standard.Encoder.calcSize(data.len);
            const encoded = try allocator.alloc(u8, encoded_len);
            defer allocator.free(encoded);
            _ = std.base64.standard.Encoder.encode(encoded, data);
            break :blk try value.string(allocator, encoded);
        },
        .int => |v| if (isJsonSafeInteger(v))
            .{ .double = @as(f64, @floatFromInt(v)) }
        else blk: {
            var buf: [32]u8 = undefined;
            const text = std.fmt.bufPrint(buf[0..], "{d}", .{v}) catch unreachable;
            break :blk try value.string(allocator, text);
        },
        .uint => |v| if (v <= 9_007_199_254_740_991)
            .{ .double = @as(f64, @floatFromInt(v)) }
        else blk: {
            var buf: [32]u8 = undefined;
            const text = std.fmt.bufPrint(buf[0..], "{d}", .{v}) catch unreachable;
            break :blk try value.string(allocator, text);
        },
        .message => |msg| {
            if (std.mem.eql(u8, msg.name, "google.protobuf.Empty")) return .{ .map = .empty };
            if (std.mem.eql(u8, msg.name, "google.protobuf.FieldMask")) return coerceFieldMaskJson(allocator, input);
            return value.RuntimeError.TypeMismatch;
        },
        else => value.RuntimeError.TypeMismatch,
    };
}

fn coerceFieldMaskJson(
    allocator: std.mem.Allocator,
    input: value.Value,
) env.EvalError!value.Value {
    const msg = switch (input) {
        .message => |message| message,
        else => return value.RuntimeError.TypeMismatch,
    };
    const field_index = findFieldIndex(msg.fields.items, "paths") orelse return try value.string(allocator, "");
    const paths = switch (msg.fields.items[field_index].value) {
        .list => |list| list.items,
        else => return value.RuntimeError.TypeMismatch,
    };

    var builder: std.ArrayListUnmanaged(u8) = .empty;
    defer builder.deinit(allocator);
    for (paths, 0..) |entry, i| {
        const segment = switch (entry) {
            .string => |text| text,
            else => return value.RuntimeError.TypeMismatch,
        };
        if (i != 0) try builder.append(allocator, ',');
        try builder.appendSlice(allocator, segment);
    }
    return value.string(allocator, builder.items);
}

fn coerceJsonList(allocator: std.mem.Allocator, input: value.Value) env.EvalError!value.Value {
    const items = switch (input) {
        .list => |list| list.items,
        else => return value.RuntimeError.TypeMismatch,
    };
    var out: value.Value = .{ .list = .empty };
    errdefer out.deinit(allocator);
    try out.list.ensureTotalCapacity(allocator, items.len);
    for (items) |item| out.list.appendAssumeCapacity(try coerceJsonValue(allocator, item));
    return out;
}

fn coerceJsonMap(allocator: std.mem.Allocator, input: value.Value) env.EvalError!value.Value {
    const entries = switch (input) {
        .map => |map| map.items,
        else => return value.RuntimeError.TypeMismatch,
    };
    var out: value.Value = .{ .map = .empty };
    errdefer out.deinit(allocator);
    try out.map.ensureTotalCapacity(allocator, entries.len);
    for (entries) |entry| {
        var key = switch (entry.key) {
            .string => |text| try value.string(allocator, text),
            else => return value.RuntimeError.TypeMismatch,
        };
        errdefer key.deinit(allocator);
        out.map.appendAssumeCapacity(.{
            .key = key,
            .value = try coerceJsonValue(allocator, entry.value),
        });
    }
    return out;
}

fn defaultProtoValue(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    expected_ty: FieldType,
    raw: schema.ProtoValueType,
    missing_field: bool,
) (std.mem.Allocator.Error || value.RuntimeError)!value.Value {
    return switch (raw) {
        .scalar => |scalar| defaultScalarValue(allocator, expected_ty, scalar),
        .message => |name| defaultMessageValue(allocator, environment, name, missing_field),
    };
}

fn defaultScalarValue(
    allocator: std.mem.Allocator,
    expected_ty: ?FieldType,
    scalar: schema.ProtoScalarKind,
) std.mem.Allocator.Error!value.Value {
    return switch (scalar) {
        .bool => .{ .bool = false },
        .int32, .int64, .sint32, .sint64, .sfixed32, .sfixed64 => .{ .int = 0 },
        .enum_value => blk: {
            const maybe_enum_name = if (expected_ty) |ty| switch (ty.types.spec(ty.decl)) {
                .enum_type => |name| name,
                else => null,
            } else null;
            if (maybe_enum_name) |enum_name| break :blk try value.enumValue(allocator, enum_name, 0);
            break :blk .{ .int = 0 };
        },
        .uint32, .uint64, .fixed32, .fixed64 => .{ .uint = 0 },
        .float, .double => .{ .double = 0 },
        .string => try value.string(allocator, ""),
        .bytes => try value.bytesValue(allocator, ""),
    };
}

fn cloneFieldDefaultValue(
    allocator: std.mem.Allocator,
    field_ty: FieldType,
    default_value: schema.FieldDefault,
) std.mem.Allocator.Error!value.Value {
    return switch (default_value) {
        .bool => |v| .{ .bool = v },
        .int => |v| blk: {
            switch (field_ty.types.spec(field_ty.decl)) {
                .enum_type => |enum_name| {
                    const raw_value: i32 = @intCast(v);
                    break :blk try value.enumValue(allocator, enum_name, raw_value);
                },
                else => break :blk .{ .int = v },
            }
        },
        .uint => |v| .{ .uint = v },
        .double => |v| .{ .double = v },
        .string => |text| try value.string(allocator, text),
        .bytes => |data| try value.bytesValue(allocator, data),
    };
}

fn defaultMessageValue(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    message_name: []const u8,
    missing_field: bool,
) (std.mem.Allocator.Error || value.RuntimeError)!value.Value {
    const desc = environment.lookupMessage(message_name) orelse return value.RuntimeError.NoSuchField;
    return switch (desc.kind) {
        .timestamp => .{ .timestamp = .{ .seconds = 0, .nanos = 0 } },
        .duration => .{ .duration = .{ .seconds = 0, .nanos = 0 } },
        .any, .value => .null,
        .list_value => .{ .list = .empty },
        .struct_value => .{ .map = .empty },
        else => if (schema.isWrapperKind(desc.kind) and missing_field)
            .null
        else if (schema.isWrapperKind(desc.kind))
            try defaultScalarValue(allocator, null, schema.wrapperScalar(desc.kind).?)
        else
            emptyMessageValue(allocator, desc.name),
    };
}

fn emptyMessageValue(allocator: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!value.Value {
    return .{ .message = .{
        .name = try allocator.dupe(u8, name),
    } };
}

/// A message field that occurred, whose chunks are decoded together after
/// the last one.
const Pending = struct {
    /// The field in the message.
    at: usize,
    message: []const u8,
    ty: FieldType,
    chunks: std.ArrayListUnmanaged([]const u8) = .empty,
};

// The decoder recurses through `decodePlainMessage`, `decodeMapEntry` and
// `decodeMessageAt` below the deepest node of an expression, so what they do
// that does not recurse is in functions of its own, for the frames.

/// One value of a singular scalar field. False when the wire type is another.
fn decodeScalarField(
    allocator: std.mem.Allocator,
    out: *value.DynamicMessage,
    field: *const schema.FieldDecl,
    ty: FieldType,
    scalar: schema.ProtoScalarKind,
    wire: Wire,
) DecodeError!bool {
    const decoded = try decodeScalar(allocator, scalar, wire) orelse return false;
    const typed = try adaptDecodedValueToType(allocator, ty, decoded);
    if (findFieldIndex(out.fields.items, field.name)) |i| {
        replaceValue(allocator, &out.fields.items[i].value, typed);
    } else {
        try appendField(allocator, out, field.name, isImplicit(field), typed);
    }
    return true;
}

/// Notes an occurrence of the singular message field `name`.
fn addChunk(
    allocator: std.mem.Allocator,
    out: *value.DynamicMessage,
    pending: *std.ArrayListUnmanaged(Pending),
    name: []const u8,
    message_name: []const u8,
    ty: FieldType,
    chunk: []const u8,
) std.mem.Allocator.Error!void {
    const at = findFieldIndex(out.fields.items, name) orelse blk: {
        try pending.ensureUnusedCapacity(allocator, 1);
        try appendField(allocator, out, name, false, .null);
        const at = out.fields.items.len - 1;
        pending.appendAssumeCapacity(.{ .at = at, .message = message_name, .ty = ty });
        break :blk at;
    };
    for (pending.items) |*message| {
        if (message.at == at) try message.chunks.append(allocator, chunk);
    }
}

/// The elements that one field of a repeated scalar holds: numbers may stand
/// packed in one field or one by one, whatever the field declares. False when
/// the wire type is another.
fn decodeRepeatedScalar(
    allocator: std.mem.Allocator,
    out: *value.DynamicMessage,
    name: []const u8,
    ty: FieldType,
    scalar: schema.ProtoScalarKind,
    wire: WireField,
) DecodeError!bool {
    if (wire.value == .bytes and scalar != .string and scalar != .bytes) {
        var cursor: usize = 0;
        while (cursor < wire.value.bytes.len) {
            const element = try readWire(wire.value.bytes, &cursor, .{ .field_number = wire.number, .wire_type = wireType(scalar) }, 0);
            const decoded = (try decodeScalar(allocator, scalar, element)).?;
            try appendElement(allocator, out, name, ty, decoded);
        }
    } else {
        const decoded = try decodeScalar(allocator, scalar, wire.value) orelse return false;
        try appendElement(allocator, out, name, ty, decoded);
    }
    return true;
}

fn decodePlainMessage(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    found: types.Declared(*const schema.MessageDecl),
    fields: *WireFields,
    depth: u32,
) DecodeError!value.Value {
    const desc = found.decl;
    var out = try emptyMessageValue(allocator, desc.name);
    errdefer out.deinit(allocator);
    var pending: std.ArrayListUnmanaged(Pending) = .empty;
    defer {
        for (pending.items) |*message| message.chunks.deinit(allocator);
        pending.deinit(allocator);
    }

    var unknown: std.ArrayListUnmanaged(UnknownField) = .empty;
    defer unknown.deinit(allocator);

    while (try fields.next()) |wire| {
        // A `break` leaves a field that the declaration does not read: one of
        // a number that it does not have, or of another wire type.
        skipped: {
            const field = desc.lookupFieldNumber(wire.number) orelse break :skipped;
            const field_ty: FieldType = .{ .types = found.types, .decl = field.ty };
            switch (field.encoding) {
                .singular => |raw| switch (raw) {
                    .scalar => |scalar| {
                        if (!try decodeScalarField(allocator, &out.message, field, field_ty, scalar, wire.value)) break :skipped;
                    },
                    .message => |name| {
                        if (wire.value != .bytes) break :skipped;
                        try addChunk(allocator, &out.message, &pending, field.name, name, field_ty, wire.value.bytes);
                    },
                },
                .repeated => |repeated| {
                    const elem_ty: FieldType = .{ .types = field_ty.types, .decl = switch (field_ty.types.spec(field_ty.decl)) {
                        .list => |inner| inner,
                        else => environment.types.builtins.dyn_type,
                    } };
                    switch (repeated.element) {
                        .message => |name| {
                            if (wire.value != .bytes) break :skipped;
                            const decoded = try decodeMessageAt(allocator, environment, name, &.{wire.value.bytes}, depth + 1);
                            try appendElement(allocator, &out.message, field.name, elem_ty, decoded);
                        },
                        .scalar => |scalar| {
                            if (!try decodeRepeatedScalar(allocator, &out.message, field.name, elem_ty, scalar, wire)) break :skipped;
                        },
                    }
                },
                .map => |map_decl| {
                    if (wire.value != .bytes) break :skipped;
                    const value_ty: FieldType = .{ .types = field_ty.types, .decl = switch (field_ty.types.spec(field_ty.decl)) {
                        .map => |pair| pair.value,
                        else => environment.types.builtins.dyn_type,
                    } };
                    const idx = try ensureAggregateField(allocator, &out.message, field.name, .{ .map = .empty });
                    const target = &out.message.fields.items[idx].value.map;
                    try target.ensureUnusedCapacity(allocator, 1);
                    target.appendAssumeCapacity(try decodeMapEntry(allocator, environment, value_ty, map_decl, wire.value.bytes, depth));
                },
            }
            continue;
        }
        try keepUnknown(allocator, &unknown, wire);
    }

    for (pending.items) |message| {
        const decoded = try decodeMessageAt(allocator, environment, message.message, message.chunks.items, depth + 1);
        out.message.fields.items[message.at].value = try adaptDecodedValueToType(allocator, message.ty, decoded);
    }
    for (out.message.fields.items) |*field| {
        if (field.value == .map) try keepLastOfEachKey(allocator, &field.value.map);
    }
    if (unknown.items.len != 0) try appendUnknownFields(allocator, &out.message, unknown.items);
    return out;
}

/// The index of the field `name`, which is added as `empty` when it is new.
fn ensureAggregateField(
    allocator: std.mem.Allocator,
    out: *value.DynamicMessage,
    name: []const u8,
    empty: value.Value,
) std.mem.Allocator.Error!usize {
    if (findFieldIndex(out.fields.items, name)) |idx| return idx;
    try appendField(allocator, out, name, true, empty);
    return out.fields.items.len - 1;
}

/// Appends to the repeated field `name`, which its first element makes
/// present. Takes ownership of `element`, also when it fails.
fn appendElement(
    allocator: std.mem.Allocator,
    out: *value.DynamicMessage,
    name: []const u8,
    ty: FieldType,
    element: value.Value,
) DecodeError!void {
    var typed = try adaptDecodedValueToType(allocator, ty, element);
    errdefer typed.deinit(allocator);
    const at = try ensureAggregateField(allocator, out, name, .{ .list = .empty });
    try out.fields.items[at].value.list.append(allocator, typed);
}

/// The key and the value of a map entry as the wire holds them, the value of a
/// message as its chunks.
fn readMapEntry(
    allocator: std.mem.Allocator,
    map_decl: schema.MapDecl,
    data: []const u8,
    key: *value.Value,
    scalar_value: *value.Value,
    chunks: *std.ArrayListUnmanaged([]const u8),
) DecodeError!void {
    var fields: WireFields = .{ .chunks = &.{data} };
    while (try fields.next()) |wire| {
        switch (wire.number) {
            1 => if (try decodeScalar(allocator, map_decl.key, wire.value)) |decoded| replaceValue(allocator, key, decoded),
            2 => switch (map_decl.value) {
                .scalar => |scalar| if (try decodeScalar(allocator, scalar, wire.value)) |decoded| {
                    replaceValue(allocator, scalar_value, decoded);
                },
                .message => if (wire.value == .bytes) try chunks.append(allocator, wire.value.bytes),
            },
            else => {},
        }
    }
}

/// One entry of a map field, a message of a key and a value.
fn decodeMapEntry(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    value_ty: FieldType,
    map_decl: schema.MapDecl,
    data: []const u8,
    depth: u32,
) DecodeError!value.MapEntry {
    var key: value.Value = .null;
    errdefer key.deinit(allocator);
    var scalar_value: value.Value = .null;
    errdefer scalar_value.deinit(allocator);
    var chunks: std.ArrayListUnmanaged([]const u8) = .empty;
    defer chunks.deinit(allocator);

    try readMapEntry(allocator, map_decl, data, &key, &scalar_value, &chunks);

    if (key == .null) key = try defaultScalarValue(allocator, null, map_decl.key);
    if (chunks.items.len != 0) {
        scalar_value = try decodeMessageAt(allocator, environment, map_decl.value.message, chunks.items, depth + 1);
    } else if (scalar_value == .null) {
        scalar_value = try defaultProtoValue(allocator, environment, value_ty, map_decl.value, false);
    }
    const decoded = scalar_value;
    scalar_value = .null;
    return .{ .key = key, .value = try adaptDecodedValueToType(allocator, value_ty, decoded) };
}

/// A key that occurs again replaces its entry, which stays where the key first
/// appeared.
fn keepLastOfEachKey(
    allocator: std.mem.Allocator,
    entries: *std.ArrayListUnmanaged(value.MapEntry),
) (std.mem.Allocator.Error || limits.Error)!void {
    const keys = try allocator.alloc(*const value.Value, entries.items.len);
    defer allocator.free(keys);
    for (keys, entries.items) |*key, *entry| key.* = &entry.key;
    const group = try value.firstOfEachKey(*const value.Value, allocator, keys, keyBytes);
    defer allocator.free(group);

    // The first entry of a key comes before the others. Its `group` then holds
    // the place where it was kept.
    var kept: u32 = 0;
    for (entries.items, 0..) |entry, i| {
        if (group[i] == i) {
            group[i] = kept;
            entries.items[kept] = entry;
            kept += 1;
            continue;
        }
        const first = &entries.items[group[group[i]]];
        first.value.deinit(allocator);
        first.value = entry.value;
        var repeated = entry.key;
        repeated.deinit(allocator);
    }
    entries.shrinkRetainingCapacity(kept);
}

/// The bytes of a map key, all of one scalar kind.
fn keyBytes(key: *const value.Value) []const u8 {
    return switch (key.*) {
        .string, .bytes => |text| text,
        inline .int, .uint, .bool, .double => |*number| std.mem.asBytes(number),
        else => unreachable,
    };
}

fn adaptDecodedValueToType(
    allocator: std.mem.Allocator,
    expected_ty: FieldType,
    decoded: value.Value,
) DecodeError!value.Value {
    var owned = decoded;
    errdefer owned.deinit(allocator);
    switch (expected_ty.types.spec(expected_ty.decl)) {
        .enum_type => |enum_name| switch (decoded) {
            .int => |raw| {
                if (raw < std.math.minInt(i32) or raw > std.math.maxInt(i32)) return value.RuntimeError.Overflow;
                return value.enumValue(allocator, enum_name, @intCast(raw));
            },
            .enum_value => return decoded,
            else => return value.RuntimeError.TypeMismatch,
        },
        else => return decoded,
    }
}

fn decodeWrapperMessage(
    allocator: std.mem.Allocator,
    kind: schema.MessageKind,
    fields: *WireFields,
) DecodeError!value.Value {
    const scalar = schema.wrapperScalar(kind) orelse return value.RuntimeError.TypeMismatch;
    var out = try defaultScalarValue(allocator, null, scalar);
    errdefer out.deinit(allocator);
    while (try fields.next()) |wire| {
        if (wire.number != 1) continue;
        if (try decodeScalar(allocator, scalar, wire.value)) |decoded| replaceValue(allocator, &out, decoded);
    }
    return out;
}

fn decodeListValue(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    fields: *WireFields,
    depth: u32,
) DecodeError!value.Value {
    var out: value.Value = .{ .list = .empty };
    errdefer out.deinit(allocator);
    while (try fields.next()) |wire| {
        if (wire.number != 1 or wire.value != .bytes) continue;
        try out.list.ensureUnusedCapacity(allocator, 1);
        out.list.appendAssumeCapacity(try decodeMessageAt(allocator, environment, "google.protobuf.Value", &.{wire.value.bytes}, depth + 1));
    }
    return out;
}

/// A `Struct` is a map field of `Value`s.
fn decodeStruct(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    fields: *WireFields,
    depth: u32,
) DecodeError!value.Value {
    var out: value.Value = .{ .map = .empty };
    errdefer out.deinit(allocator);
    const entry: schema.MapDecl = .{ .key = .string, .value = .{ .message = "google.protobuf.Value" } };
    const value_ty: FieldType = .{ .types = environment.types, .decl = environment.types.builtins.dyn_type };
    while (try fields.next()) |wire| {
        if (wire.number != 1 or wire.value != .bytes) continue;
        try out.map.ensureUnusedCapacity(allocator, 1);
        out.map.appendAssumeCapacity(try decodeMapEntry(allocator, environment, value_ty, entry, wire.value.bytes, depth));
    }
    try keepLastOfEachKey(allocator, &out.map);
    return out;
}

/// The six fields of a `Value` are one member: setting one drops the other,
/// and a struct or a list merges only with the member that is set.
fn decodeValueMessage(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    fields: *WireFields,
    depth: u32,
) DecodeError!value.Value {
    var out: value.Value = .null;
    errdefer out.deinit(allocator);
    // The struct or the list that is set, and where it lies.
    var message: ?u29 = null;
    var chunks: std.ArrayListUnmanaged([]const u8) = .empty;
    defer chunks.deinit(allocator);

    while (try fields.next()) |wire| {
        const scalar: value.Value = switch (wire.number) {
            1 => if (wire.value == .varint) .null else continue,
            2 => try decodeScalar(allocator, .double, wire.value) orelse continue,
            3 => try decodeScalar(allocator, .string, wire.value) orelse continue,
            4 => try decodeScalar(allocator, .bool, wire.value) orelse continue,
            5, 6 => {
                if (wire.value != .bytes) continue;
                if (message != wire.number) {
                    try discardMember(allocator, environment, message, &chunks, depth);
                    replaceValue(allocator, &out, .null);
                    message = wire.number;
                }
                try chunks.append(allocator, wire.value.bytes);
                continue;
            },
            else => continue,
        };
        replaceValue(allocator, &out, scalar);
        try discardMember(allocator, environment, message, &chunks, depth);
        message = null;
    }
    if (message) |number| return decodeMember(allocator, environment, number, chunks.items, depth);
    return out;
}

fn decodeMember(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    number: u29,
    chunks: []const []const u8,
    depth: u32,
) DecodeError!value.Value {
    const name = if (number == 5) "google.protobuf.Struct" else "google.protobuf.ListValue";
    return decodeMessageAt(allocator, environment, name, chunks, depth + 1);
}

/// Decodes the member that another field replaces, so that a payload which
/// protobuf refuses is refused.
fn discardMember(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    number: ?u29,
    chunks: *std.ArrayListUnmanaged([]const u8),
    depth: u32,
) DecodeError!void {
    var dropped = try decodeMember(allocator, environment, number orelse return, chunks.items, depth);
    dropped.deinit(allocator);
    chunks.clearRetainingCapacity();
}

fn decodeAnyMessage(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    fields: *WireFields,
    depth: u32,
) DecodeError!value.Value {
    var type_url: ?[]const u8 = null;
    var payload: ?[]const u8 = null;
    while (try fields.next()) |wire| {
        if (wire.value != .bytes) continue;
        switch (wire.number) {
            1 => {
                if (!std.unicode.utf8ValidateSlice(wire.value.bytes)) return error.InvalidValue;
                type_url = wire.value.bytes;
            },
            2 => payload = wire.value.bytes,
            else => {},
        }
    }

    const url = type_url orelse return rawAnyMessage(allocator, null, payload);
    const prefix = "type.googleapis.com/";
    if (!std.mem.startsWith(u8, url, prefix) or environment.findMessage(url[prefix.len..]) == null) {
        return rawAnyMessage(allocator, type_url, payload);
    }
    return decodeMessageAt(allocator, environment, url[prefix.len..], &.{payload orelse ""}, depth + 1);
}

fn decodeSecondsNanos(fields: *WireFields) DecodeError!SecondsNanos {
    var out: SecondsNanos = .{};
    while (try fields.next()) |wire| {
        if (wire.value != .varint) continue;
        switch (wire.number) {
            1 => out.seconds = @bitCast(wire.value.varint),
            2 => out.nanos = @as(i32, @bitCast(@as(u32, @truncate(wire.value.varint)))),
            else => {},
        }
    }
    return out;
}

/// The wire type of a number that stands alone.
fn wireType(scalar: schema.ProtoScalarKind) u3 {
    return switch (scalar) {
        .float, .fixed32, .sfixed32 => 5,
        .double, .fixed64, .sfixed64 => 1,
        .string, .bytes => 2,
        else => 0,
    };
}

/// The bounds check of every read except a varint. `cursor` never passes `data.len`.
fn takeBytes(data: []const u8, cursor: *usize, len: u64) ![]const u8 {
    if (len > data.len - cursor.*) return error.InvalidValue;
    const slice = data[cursor.*..][0..@intCast(len)];
    cursor.* += slice.len;
    return slice;
}

fn zigZagDecode(raw: anytype) @Int(.signed, @bitSizeOf(@TypeOf(raw))) {
    return @bitCast((raw >> 1) ^ (0 -% (raw & 1)));
}

pub fn decodeVarint(data: []const u8, cursor: *usize) !u64 {
    var result: u64 = 0;
    for (0..10) |i| {
        if (cursor.* >= data.len) break;
        const byte = data[cursor.*];
        cursor.* += 1;
        // The tenth byte holds bit 63 only.
        if (i == 9 and byte > 1) break;
        result |= @as(u64, byte & 0x7f) << @intCast(7 * i);
        if ((byte & 0x80) == 0) return result;
    }
    return error.InvalidValue;
}

const Tag = struct { field_number: u29, wire_type: u3 };

/// Reads a field key. Field numbers run from 1 to 2^29 - 1.
fn decodeTag(data: []const u8, cursor: *usize) !Tag {
    const key = try decodeVarint(data, cursor);
    const field_number = std.math.cast(u29, key >> 3) orelse return error.InvalidValue;
    if (field_number == 0) return error.InvalidValue;
    return .{ .field_number = field_number, .wire_type = @truncate(key) };
}

fn findFieldIndex(fields: []const value.MessageField, name: []const u8) ?usize {
    for (fields, 0..) |field, i| {
        if (std.mem.eql(u8, field.name, name)) return i;
    }
    return null;
}

fn isJsonSafeInteger(v: i64) bool {
    return v >= -9_007_199_254_740_991 and v <= 9_007_199_254_740_991;
}

test "wrapper field defaults differ from wrapper literals" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    _ = try environment.addMessage("example.Container");
    try environment.addProtobufField("example.Container", "wrapped", 1, environment.types.builtins.int_type, .{
        .singular = .{ .message = "google.protobuf.Int32Value" },
    });

    const container = environment.lookupMessage("example.Container").?;
    const field = container.lookupField("wrapped").?;

    var default_field = try defaultFieldValue(std.testing.allocator, &environment, field);
    defer default_field.deinit(std.testing.allocator);
    try std.testing.expect(default_field == .null);

    const msg = environment.lookupMessage("google.protobuf.Int32Value").?;
    var literal = try buildMessageLiteral(std.testing.allocator, &environment, msg, &.{});
    defer literal.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(i64, 0), literal.int);
}

test "a well-known type literal gives its value, and an empty wrapper its zero" {
    try @import("../util/eval_check.zig").expectAllTrue(@import("stdlib.zig").standard_library, &.{
        "google.protobuf.Timestamp{seconds: 1000000, nanos: 500} == timestamp(1000000) + duration('500ns')",
        "google.protobuf.Duration{seconds: 60} == duration('60s')",
        "google.protobuf.Int32Value{value: 42} == 42 && google.protobuf.Int64Value{value: 9999} == 9999",
        "google.protobuf.UInt64Value{value: 123u} == 123u && google.protobuf.DoubleValue{value: 3.14} == 3.14",
        "google.protobuf.BoolValue{value: true} == true && google.protobuf.StringValue{value: 'hello'} == 'hello'",
        "google.protobuf.BoolValue{} == false && google.protobuf.StringValue{} == '' && google.protobuf.BytesValue{} == b''",
        "type(google.protobuf.Int32Value{}) == int && google.protobuf.Int32Value{} == 0",
        "type(google.protobuf.Int64Value{}) == int && google.protobuf.Int64Value{} == 0",
        "type(google.protobuf.UInt32Value{}) == uint && google.protobuf.UInt32Value{} == 0u",
        "type(google.protobuf.UInt64Value{}) == uint && google.protobuf.UInt64Value{} == 0u",
        "type(google.protobuf.DoubleValue{}) == double && google.protobuf.DoubleValue{} == 0.0",
        "type(google.protobuf.FloatValue{}) == double && google.protobuf.FloatValue{} == 0.0",
    });
}

test "plain message duplicate field is rejected" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const t = environment.types.builtins;

    _ = try environment.addMessage("test.Dup");
    try environment.addMessageField("test.Dup", "x", t.int_type);

    const desc = environment.lookupMessage("test.Dup").?;
    const x_field = desc.lookupField("x").?;

    try std.testing.expectError(value.RuntimeError.DuplicateMessageField, buildMessageLiteral(
        std.testing.allocator,
        &environment,
        desc,
        &.{
            .{ .field = x_field, .value = .{ .int = 1 } },
            .{ .field = x_field, .value = .{ .int = 2 } },
        },
    ));
}

test "a timestamp or duration literal refuses nanos that do not fit its seconds" {
    const compile = @import("../compiler/compile.zig").compile;
    const eval = @import("../eval/eval.zig").eval;
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    var activation = @import("../eval/activation.zig").Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { source: []const u8, valid: bool }{
        .{ .source = "google.protobuf.Duration{seconds: 1, nanos: 999999999}", .valid = true },
        .{ .source = "google.protobuf.Duration{seconds: -1, nanos: -999999999}", .valid = true },
        .{ .source = "google.protobuf.Duration{nanos: -1}", .valid = true },
        .{ .source = "google.protobuf.Duration{nanos: 1000000000}", .valid = false },
        .{ .source = "google.protobuf.Duration{nanos: -1000000000}", .valid = false },
        .{ .source = "google.protobuf.Duration{seconds: 1, nanos: -1}", .valid = false },
        .{ .source = "google.protobuf.Duration{seconds: -1, nanos: 1}", .valid = false },
        .{ .source = "google.protobuf.Timestamp{seconds: -1, nanos: 999999999}", .valid = true },
        .{ .source = "google.protobuf.Timestamp{nanos: 1000000000}", .valid = false },
        .{ .source = "google.protobuf.Timestamp{seconds: -1, nanos: -1}", .valid = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("expression: {s}\n", .{case.source});
        var program = try compile(std.testing.allocator, &environment, case.source);
        defer program.deinit();
        if (eval(std.testing.allocator, &program, &activation)) |result| {
            var owned = result;
            owned.deinit(std.testing.allocator);
            try std.testing.expect(case.valid);
        } else |err| {
            try std.testing.expectEqual(value.RuntimeError.Overflow, err);
            try std.testing.expect(!case.valid);
        }
    }
}

test "the wire rejects the seconds and nanos that a literal rejects" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const cases = [_]struct { seconds: i64, nanos: i32, duration: bool, timestamp: bool }{
        .{ .seconds = 1, .nanos = 999_999_999, .duration = true, .timestamp = true },
        .{ .seconds = -1, .nanos = -999_999_999, .duration = true, .timestamp = false },
        .{ .seconds = -1, .nanos = 999_999_999, .duration = false, .timestamp = true },
        .{ .seconds = 1, .nanos = -1, .duration = false, .timestamp = false },
        .{ .seconds = 0, .nanos = 1_000_000_000, .duration = false, .timestamp = false },
        .{ .seconds = 0, .nanos = -1_000_000_000, .duration = false, .timestamp = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("seconds {d}, nanos {d}\n", .{ case.seconds, case.nanos });
        var data: std.ArrayListUnmanaged(u8) = .empty;
        defer data.deinit(std.testing.allocator);
        for ([_]u64{ @bitCast(case.seconds), @bitCast(@as(i64, case.nanos)) }, [_]u8{ 0x08, 0x10 }) |field, tag| {
            try data.append(std.testing.allocator, tag);
            var rest = field;
            while (rest >= 0x80) : (rest >>= 7) try data.append(std.testing.allocator, @as(u8, @truncate(rest)) | 0x80);
            try data.append(std.testing.allocator, @intCast(rest));
        }
        for ([_][]const u8{ "google.protobuf.Duration", "google.protobuf.Timestamp" }, [_]bool{ case.duration, case.timestamp }) |name, valid| {
            if (decodeMessage(std.testing.allocator, &environment, name, data.items)) |_| {
                try std.testing.expect(valid);
            } else |err| {
                try std.testing.expectEqual(value.RuntimeError.Overflow, err);
                try std.testing.expect(!valid);
            }
        }
    }
}

test "a field that is not set has the zero of its type" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const t = environment.types.builtins;
    const status = try environment.addEnum("test.Status");
    try environment.addEnumValue("test.Status", "UNKNOWN", 0);
    _ = try environment.addMessage("test.Defaults");
    const add = env.Env.addProtobufField;
    try add(&environment, "test.Defaults", "b", 1, t.bool_type, .{ .singular = .{ .scalar = .bool } });
    try add(&environment, "test.Defaults", "i", 2, t.int_type, .{ .singular = .{ .scalar = .int64 } });
    try add(&environment, "test.Defaults", "u", 3, t.uint_type, .{ .singular = .{ .scalar = .uint64 } });
    try add(&environment, "test.Defaults", "d", 4, t.double_type, .{ .singular = .{ .scalar = .double } });
    try add(&environment, "test.Defaults", "s", 5, t.string_type, .{ .singular = .{ .scalar = .string } });
    try add(&environment, "test.Defaults", "by", 6, t.bytes_type, .{ .singular = .{ .scalar = .bytes } });
    try add(&environment, "test.Defaults", "list", 7, try environment.types.listOf(t.int_type), .{ .repeated = .{ .element = .{ .scalar = .int64 } } });
    try add(&environment, "test.Defaults", "map", 8, try environment.types.mapOf(t.string_type, t.int_type), .{ .map = .{ .key = .string, .value = .{ .scalar = .int64 } } });
    try add(&environment, "test.Defaults", "e", 9, status, .{ .singular = .{ .scalar = .enum_value } });

    const desc = environment.lookupMessage("test.Defaults").?;
    var status_name = "test.Status".*;
    var empty = "".*;
    for ([_]struct { []const u8, value.Value }{
        .{ "b", .{ .bool = false } },
        .{ "i", .{ .int = 0 } },
        .{ "u", .{ .uint = 0 } },
        .{ "d", .{ .double = 0 } },
        .{ "s", .{ .string = &empty } },
        .{ "by", .{ .bytes = &empty } },
        .{ "list", .{ .list = .empty } },
        .{ "map", .{ .map = .empty } },
        .{ "e", .{ .enum_value = .{ .type_name = &status_name, .value = 0 } } },
    }) |case| {
        errdefer std.debug.print("field: {s}\n", .{case[0]});
        var result = try defaultFieldValue(std.testing.allocator, &environment, desc.lookupField(case[0]).?);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(std.meta.activeTag(case[1]), std.meta.activeTag(result));
        try std.testing.expect(case[1].eql(result));
    }
}

test "a field takes a value of its kind and no other" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const t = environment.types.builtins;
    const status = try environment.addEnum("test.Status");
    try environment.addEnumValue("test.Status", "ACTIVE", 1);
    _ = try environment.addMessage("test.Coerce");
    const add = env.Env.addProtobufField;
    try add(&environment, "test.Coerce", "flag", 1, t.bool_type, .{ .singular = .{ .scalar = .bool } });
    try add(&environment, "test.Coerce", "count", 2, t.int_type, .{ .singular = .{ .scalar = .int64 } });
    try add(&environment, "test.Coerce", "name", 3, t.string_type, .{ .singular = .{ .scalar = .string } });
    try add(&environment, "test.Coerce", "status", 4, status, .{ .singular = .{ .scalar = .enum_value } });

    const desc = environment.lookupMessage("test.Coerce").?;
    var hello = "hello".*;
    var status_name = "test.Status".*;
    for ([_]struct { []const u8, value.Value }{
        .{ "flag", .{ .bool = true } },
        .{ "count", .{ .int = 99 } },
        .{ "name", .{ .string = &hello } },
        .{ "status", .{ .enum_value = .{ .type_name = &status_name, .value = 1 } } },
    }) |case| {
        errdefer std.debug.print("field: {s}\n", .{case[0]});
        var result = (try coerceFieldValue(std.testing.allocator, &environment, desc.lookupField(case[0]).?, case[1])).?;
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(std.meta.activeTag(case[1]), std.meta.activeTag(result));
        try std.testing.expect(case[1].eql(result));
    }
    try std.testing.expectError(value.RuntimeError.TypeMismatch, coerceFieldValue(
        std.testing.allocator,
        &environment,
        desc.lookupField("flag").?,
        .{ .int = 1 },
    ));
}

test "the fields of a message value are read by the expression" {
    const gpa = std.testing.allocator;
    var environment = try env.Env.initDefault(gpa);
    defer environment.deinit();
    const t = environment.types.builtins;
    const item = try environment.addMessage("test.Item");
    try environment.addMessageField("test.Item", "name", t.string_type);
    try environment.addMessageField("test.Item", "count", t.int_type);
    try environment.addMessageField("test.Item", "absent", t.string_type);
    try environment.addVarTyped("item", item);

    const desc = environment.lookupMessage("test.Item").?;
    var widget = "widget".*;
    var message = try buildMessageLiteral(gpa, &environment, desc, &.{
        .{ .field = desc.lookupField("name").?, .value = .{ .string = &widget } },
        .{ .field = desc.lookupField("count").?, .value = .{ .int = 5 } },
    });
    defer message.deinit(gpa);
    var activation = @import("../eval/activation.zig").Activation.init(gpa);
    defer activation.deinit();
    try activation.put("item", message);

    var program = try @import("../compiler/compile.zig").compile(gpa, &environment, "item.name == 'widget' && item.count == 5 && has(item.name) && !has(item.absent)");
    defer program.deinit();
    const result = try program.evaluate(gpa, &activation, .{});
    try std.testing.expect(result.bool);
}

test "protobuf decode unknown message name" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    try std.testing.expectError(value.RuntimeError.NoSuchField, decodeMessage(
        std.testing.allocator,
        &environment,
        "nonexistent.Message",
        &.{},
    ));
}

fn expectInvalidPayload(environment: *const env.Env, message_name: []const u8, data: []const u8) !void {
    try std.testing.expectError(error.InvalidValue, decodeMessage(std.testing.allocator, environment, message_name, data));
}

test "protobuf-length-overflow: a length near 2^64 is rejected" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const huge = "\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01";
    // A string field, a repeated message field and a skipped unknown field.
    try expectInvalidPayload(&environment, "google.protobuf.Any", "\x0a" ++ huge);
    try expectInvalidPayload(&environment, "google.protobuf.Value", "\x1a" ++ huge);
    try expectInvalidPayload(&environment, "google.protobuf.ListValue", "\x0a" ++ huge);
    try expectInvalidPayload(&environment, "google.protobuf.Empty", "\x0a" ++ huge);
    try expectInvalidPayload(&environment, "google.protobuf.DoubleValue", "\x12" ++ huge ++ "\x09");
    try expectInvalidPayload(&environment, "google.protobuf.DoubleValue", "\x09\x00");

    // The payload of an `Any` literal that does not decode is an error.
    const any = environment.lookupMessage("google.protobuf.Any").?;
    var url = "type.googleapis.com/google.protobuf.DoubleValue".*;
    var payload = ("\x0a" ++ huge).*;
    try std.testing.expectError(value.RuntimeError.TypeMismatch, buildMessageLiteral(std.testing.allocator, &environment, any, &.{
        .{ .field = any.lookupField("type_url").?, .value = .{ .string = &url } },
        .{ .field = any.lookupField("value").?, .value = .{ .bytes = &payload } },
    }));
}

test "protobuf-varint-shift-overflow: a varint has at most ten bytes and 64 bits" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    try expectInvalidPayload(&environment, "google.protobuf.Empty", &@as([10]u8, @splat(0xff)));
    try expectInvalidPayload(&environment, "google.protobuf.Empty", "\x08" ++ @as([9]u8, @splat(0xff)) ++ "\x02");

    var cursor: usize = 0;
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), try decodeVarint(@as([9]u8, @splat(0xff)) ++ "\x01", &cursor));
}

test "protobuf-field-number-cast: field numbers outside 1..2^29-1 are rejected" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    // Key 2^35 is field 2^32.
    try expectInvalidPayload(&environment, "google.protobuf.Empty", "\x80\x80\x80\x80\x80\x01\x00");
    // Field 2^29 and field 0.
    try expectInvalidPayload(&environment, "google.protobuf.Empty", "\x80\x80\x80\x80\x10\x00");
    try expectInvalidPayload(&environment, "google.protobuf.Empty", "\x00\x00");

    // Field 2^29-1 is unknown to the message and skipped.
    var last = try decodeMessage(std.testing.allocator, &environment, "google.protobuf.Empty", "\xf8\xff\xff\xff\x0f\x00");
    last.deinit(std.testing.allocator);
}

fn appendLengthDelimited(out: *std.ArrayListUnmanaged(u8), key: u8, body: []const u8) !void {
    try out.append(std.testing.allocator, key);
    var len = body.len;
    while (len >= 0x80) : (len >>= 7) try out.append(std.testing.allocator, @intCast((len & 0x7f) | 0x80));
    try out.append(std.testing.allocator, @intCast(len));
    try out.appendSlice(std.testing.allocator, body);
}

/// A `google.protobuf.Value` that holds `levels` nested lists.
fn nestedListValue(levels: usize) !std.ArrayListUnmanaged(u8) {
    var current: std.ArrayListUnmanaged(u8) = .empty;
    errdefer current.deinit(std.testing.allocator);
    for (0..levels) |_| {
        var list: std.ArrayListUnmanaged(u8) = .empty;
        defer list.deinit(std.testing.allocator);
        try appendLengthDelimited(&list, 0x0a, current.items);
        current.clearRetainingCapacity();
        try appendLengthDelimited(&current, 0x32, list.items);
    }
    return current;
}

test "protobuf-decode-recursion: nesting above 100 messages is rejected" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    // Each list level is a `Value` and a `ListValue`.
    var deepest = try nestedListValue(49);
    defer deepest.deinit(std.testing.allocator);
    var decoded = try decodeMessage(std.testing.allocator, &environment, "google.protobuf.Value", deepest.items);
    decoded.deinit(std.testing.allocator);

    var too_deep = try nestedListValue(50);
    defer too_deep.deinit(std.testing.allocator);
    try expectInvalidPayload(&environment, "google.protobuf.Value", too_deep.items);
}

fn decodeAndFree(allocator: std.mem.Allocator, environment: *const env.Env, message_name: []const u8, data: []const u8) !void {
    var decoded = try decodeMessage(allocator, environment, message_name, data);
    decoded.deinit(allocator);
}

fn buildAndFree(
    allocator: std.mem.Allocator,
    environment: *const env.Env,
    desc: *const schema.MessageDecl,
    inits: []const MessageFieldInit,
) !void {
    var built = try buildMessageLiteral(allocator, environment, desc, inits);
    built.deinit(allocator);
}

test "allocation-failure-double-free: protobuf decoding and literals own each value once" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const t = environment.types.builtins;

    _ = try environment.addMessage("test.Owned");
    try environment.addProtobufField("test.Owned", "name", 1, t.string_type, .{ .singular = .{ .scalar = .string } });
    try environment.addProtobufField("test.Owned", "tags", 2, try environment.types.listOf(t.string_type), .{
        .repeated = .{ .element = .{ .scalar = .string } },
    });
    try environment.addProtobufField("test.Owned", "labels", 3, try environment.types.mapOf(t.string_type, t.string_type), .{
        .map = .{ .key = .string, .value = .{ .scalar = .string } },
    });

    // Every field occurs twice, and so do the key and the value of a map entry.
    const payload = "\x0a\x01a\x0a\x01b" ++ "\x12\x01c\x12\x01d" ++
        "\x1a\x0c\x0a\x01k\x0a\x01l\x12\x01v\x12\x01w" ++ "\x1a\x00";
    try std.testing.checkAllAllocationFailures(std.testing.allocator, decodeAndFree, .{ &environment, "test.Owned", payload });

    const entry = "\x0a\x01k\x0a\x01l\x12\x03\x1a\x01v\x12\x03\x1a\x01w";
    try std.testing.checkAllAllocationFailures(std.testing.allocator, decodeAndFree, .{ &environment, "google.protobuf.Struct", "\x0a\x10" ++ entry ++ "\x0a\x00" });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, decodeAndFree, .{ &environment, "google.protobuf.ListValue", "\x0a\x03\x1a\x01v\x0a\x03\x1a\x01w" });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, decodeAndFree, .{ &environment, "google.protobuf.Any", "\x0a\x01u\x0a\x01v\x12\x01a\x12\x01b" });

    const desc = environment.lookupMessage("test.Owned").?;
    var text = "text".*;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, buildAndFree, .{
        &environment,
        desc,
        @as([]const MessageFieldInit, &.{.{ .field = desc.lookupField("name").?, .value = .{ .string = &text } }}),
    });
}

/// Declares t.Inner and t.User as tools/parser_corpus does.
fn installCorpusTypes(environment: *env.Env) !void {
    const t = environment.types.builtins;
    _ = try environment.addMessage("t.Inner");
    try environment.addProtobufField("t.Inner", "a", 1, t.int_type, .{ .singular = .{ .scalar = .int64 } });
    try environment.addProtobufField("t.Inner", "b", 2, t.int_type, .{ .singular = .{ .scalar = .int64 } });
    _ = try environment.addMessage("t.User");
    const inner = try environment.types.messageOf("t.Inner");
    try environment.addProtobufField("t.User", "role", 1, t.string_type, .{ .singular = .{ .scalar = .string } });
    try environment.addProtobufField("t.User", "inner", 2, inner, .{ .singular = .{ .message = "t.Inner" } });
    try environment.addProtobufField("t.User", "labels", 3, try environment.types.mapOf(t.string_type, t.string_type), .{
        .map = .{ .key = .string, .value = .{ .scalar = .string } },
    });
    try environment.addProtobufField("t.User", "nums", 4, try environment.types.listOf(t.int_type), .{
        .repeated = .{ .element = .{ .scalar = .sint32 } },
    });
    try environment.addProtobufField("t.User", "kind", 5, t.int_type, .{ .singular = .{ .scalar = .enum_value } });
    try environment.addProtobufField("t.User", "inners", 6, try environment.types.listOf(inner), .{
        .repeated = .{ .element = .{ .message = "t.Inner" } },
    });
}

test "messages on the wire are read as protobuf reads them" {
    const corpus: env.Library = .{ .name = "test.corpus", .install = installCorpusTypes };
    try @import("../util/eval_check.zig").expectAllTrue(corpus, &go_protobuf.trues);
    // A repeated field without an element is absent. A fixed64 on a list of
    // numbers is no element of it but an unknown field.
    try @import("../util/eval_check.zig").expectAllTrue(corpus, &.{
        "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'\\x22\\x00'}) == t.User{}",
        "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'\\x21\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00'}) != t.User{}",
    });
    try @import("../util/eval_check.zig").expectAllFail(corpus, &go_protobuf.errors);
}

/// Declares t.M, with a field of each sort that equality tells apart.
fn installEqualityTypes(environment: *env.Env) !void {
    const t = environment.types.builtins;
    const m = try environment.addMessage("t.M");
    const wrapper = try environment.types.wrapperOf(t.int_type);
    const add = env.Env.addProtobufField;
    const any = try environment.types.messageOf("google.protobuf.Any");
    try add(environment, "t.M", "n", 1, t.int_type, .{ .singular = .{ .scalar = .int64 } });
    // A member of a oneof has presence, as this field does.
    try environment.addProtobufFieldWithPresence("t.M", "e", 2, t.int_type, .{ .singular = .{ .scalar = .int64 } }, .explicit);
    try add(environment, "t.M", "xs", 3, try environment.types.listOf(t.int_type), .{ .repeated = .{ .element = .{ .scalar = .int64 } } });
    try add(environment, "t.M", "m", 4, try environment.types.mapOf(t.string_type, t.int_type), .{ .map = .{ .key = .string, .value = .{ .scalar = .int64 } } });
    try add(environment, "t.M", "inner", 5, m, .{ .singular = .{ .message = "t.M" } });
    try add(environment, "t.M", "w", 6, wrapper, .{ .singular = .{ .message = "google.protobuf.Int64Value" } });
    try add(environment, "t.M", "d", 7, t.double_type, .{ .singular = .{ .scalar = .double } });
    try add(environment, "t.M", "s", 8, t.string_type, .{ .singular = .{ .scalar = .string } });
    try add(environment, "t.M", "any", 9, any, .{ .singular = .{ .message = "google.protobuf.Any" } });
    try add(environment, "t.M", "anys", 11, try environment.types.mapOf(t.string_type, any), .{ .map = .{ .key = .string, .value = .{ .message = "google.protobuf.Any" } } });
    try add(environment, "t.M", "v", 12, try environment.types.messageOf("google.protobuf.Value"), .{ .singular = .{ .message = "google.protobuf.Value" } });
    // A declared default, so the field is compared as it is held.
    try environment.addProtobufFieldWithOptions("t.M", "z", 10, t.int_type, .{ .singular = .{ .scalar = .int64 } }, .implicit, .{ .int = 0 });
    try environment.addVarTyped("m", t.dyn_type);
    try environment.addLibrary(@import("set_ext.zig").set_library);
    try environment.addLibrary(@import("json_ext.zig").json_library);
    try environment.addLibrary(@import("stdlib_ext.zig").proto_library);
}

test "a message option with a field of Any or Value takes every value" {
    const cel = @import("../cel.zig");
    const any = comptime cel.ObjectType("google.protobuf.Any");
    var environment = try cel.Env.init(std.testing.allocator, &.{cel.message("t.M", &.{
        cel.field("a", any),
        cel.field("l", comptime cel.ListType(any)),
        cel.field("v", cel.ObjectType("google.protobuf.Value")),
    })});
    defer environment.deinit();
    var program = try environment.compile("t.M{a: t.M{v: 1}}.a.v == 1.0 && t.M{l: [t.M{}, 2]}.l[1] == 2 && !has(t.M{}.a)");
    defer program.deinit();
    var result = try program.evaluate(std.testing.allocator, .{}, .{});
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.bool);
}

test "messages are equal by the fields that are present" {
    const corpus: env.Library = .{ .name = "test.equality", .install = installEqualityTypes };
    const packed_m = "google.protobuf.Any{type_url: 'type.googleapis.com/t.M', value: ";
    try @import("../util/eval_check.zig").expectAllTrue(corpus, &.{
        // A scalar, repeated, map and string field without presence.
        "t.M{n: 0, xs: [], m: {}, s: '', d: 0.0} == t.M{}",
        "t.M{} == t.M{n: 0, xs: [], m: {}, s: '', d: 0.0}",
        "t.M{n: 1} != t.M{} && t.M{} != t.M{xs: [0]} && t.M{m: {'': 0}} != t.M{}",
        // -0.0 is not the default, as in protobuf.
        "t.M{d: -0.0} != t.M{} && has(t.M{d: -0.0}.d)",
        "t.M{d: -0.0} != t.M{d: 0.0} && t.M{d: 0.0} != t.M{d: -0.0} && t.M{d: -0.0} == t.M{d: -0.0}",
        // Fields with presence: a oneof member, a message and a wrapper.
        "t.M{e: 0} != t.M{} && t.M{} != t.M{e: 0} && t.M{e: 0} == t.M{e: 0}",
        "t.M{inner: t.M{}} != t.M{} && t.M{w: 0} != t.M{} && t.M{w: null} == t.M{}",
        "t.M{z: 0} != t.M{}",
        // A clone keeps what the declaration says of a field.
        "cel.bind(x, t.M{n: 0}, x == t.M{}) && [t.M{n: 0}][0] == t.M{}",
        // Nested, as an element and as a value.
        "t.M{inner: t.M{n: 0, xs: []}} == t.M{inner: t.M{}}",
        "[t.M{n: 0}] == [t.M{}] && {'k': t.M{n: 0}} == {'k': t.M{}}",
        "t.M{n: 0} in [t.M{}] && t.M{} in [t.M{s: ''}]",
        "sets.equivalent([t.M{}], [t.M{n: 0}]) && sets.contains([t.M{xs: []}], [t.M{}])",
        // Reading a field that is left out gives its default.
        "t.M{n: 0}.n == 0 && !has(t.M{n: 0}.n) && t.M{xs: []}.xs == [] && t.M{m: {}}.m == {}",
        // In an Any, from a literal and from the wire, where the last value wins.
        "t.M{any: t.M{n: 0}} == t.M{any: t.M{}}",
        "t.M{any: t.M{n: 1}}.any.n == 1 && t.M{any: 1}.any == 1 && t.M{anys: {'k': t.M{n: 1}}}.anys.k.n == 1",
        "t.M{v: [1]}.v[0] == 1 && t.M{?v: optional.of('a')}.v == 'a'",
        "dyn(" ++ packed_m ++ "b'\\x08\\x00'}) == t.M{}",
        "dyn(" ++ packed_m ++ "b'\\x08\\x05\\x08\\x00'}) == t.M{}",
        "dyn(" ++ packed_m ++ "b'\\x10\\x00'}) == t.M{e: 0}",
    });
    // An unknown field, here of number 15, is compared by its bytes. Each row
    // is two payloads and whether they are equal, beside the rows of
    // `go_protobuf`.
    const Row = struct { []const u8, []const u8, bool };
    inline for ([_]Row{
        .{ "\\x78\\x01", "\\x78\\x01", true },
        .{ "\\x78\\x01", "\\x78\\x02", false },
        // A field that occurs twice counts twice.
        .{ "\\x78\\x01\\x78\\x01", "\\x78\\x01", false },
        // A tag counts in its shortest form, a payload as it stands.
        .{ "\\xf8\\x00\\x01", "\\x78\\x01", true },
        .{ "\\x78\\x81\\x00", "\\x78\\x01", false },
        // A message field that occurs again holds the unknown fields of both.
        .{ "\\x2a\\x02\\x78\\x01\\x2a\\x02\\x70\\x02", "\\x2a\\x04\\x70\\x02\\x78\\x01", true },
        // Another wire type than declared: `n` as bytes.
        .{ "\\x0a\\x00", "\\x0a\\x00", true },
    }) |row| {
        const source = "dyn(" ++ packed_m ++ "b'" ++ row[0] ++ "'}) " ++ (if (row[2]) "==" else "!=") ++
            " dyn(" ++ packed_m ++ "b'" ++ row[1] ++ "'})";
        try @import("../util/eval_check.zig").expectAllTrue(corpus, &.{source});
    }
    try @import("../util/eval_check.zig").expectAllTrue(corpus, &.{
        "optional.ofNonZeroValue(dyn(" ++ packed_m ++ "b'\\x78\\x01'})).hasValue()",
        // JSON has no place for them.
        "json.marshal(dyn(" ++ packed_m ++ "b'\\x08\\x01\\x78\\x01'})) == '{\"n\":1}'",
        "json.encode(dyn(" ++ packed_m ++ "b'\\x08\\x01\\x78\\x01'})) == '{\"n\":1}'",
        "json.encode(dyn(" ++ packed_m ++ "b'\\x78\\x01'})) == '{}'",
    });
}

test "proto.hasExt and proto.getExt read a declared field as has and a select do" {
    const gpa = std.testing.allocator;
    var environment = try env.Env.initDefault(gpa);
    defer environment.deinit();
    try installEqualityTypes(&environment);
    const t = environment.types.builtins;
    // A host overload beside them, which makes a call one of several.
    const Host = struct {
        fn hasExt(_: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
            return .{ .bool = true };
        }
    };
    _ = try environment.addFunction("proto.hasExt", false, &.{ t.int_type, t.string_type }, t.bool_type, Host.hasExt);

    const compiler = @import("../compiler/compile.zig");
    var activation = @import("../eval/activation.zig").Activation.init(gpa);
    defer activation.deinit();
    const check = struct {
        fn all(in: *env.Env, with: *const @TypeOf(activation), source: []const u8) !void {
            errdefer std.debug.print("expression: {s}\n", .{source});
            for ([_]bool{ false, true }) |unchecked| {
                var program = if (unchecked) try compiler.compileUnchecked(gpa, in, source) else try compiler.compile(gpa, in, source);
                defer program.deinit();
                var result = try program.evaluate(gpa, with, .{});
                defer result.deinit(gpa);
                try std.testing.expect(result.bool);
            }
        }
    };
    // Each field kind, left out, set to its default and set to another value.
    inline for (.{ "n", "e", "xs", "m", "inner", "w", "d", "s", "any", "z" }) |name| {
        inline for (.{
            "t.M{}",
            "t.M{n: 0, e: 0, xs: [], m: {}, inner: t.M{}, w: 0, d: 0.0, s: '', z: 0}",
            "t.M{n: 1, e: 1, xs: [1], m: {'a': 1}, inner: t.M{n: 1}, w: 1, d: -0.0, s: 'a', any: t.M{}, z: 1}",
        }) |message| {
            try check.all(&environment, &activation, "proto.hasExt(" ++ message ++ ", '" ++ name ++ "') == has(" ++ message ++ "." ++ name ++ ")");
            try check.all(&environment, &activation, "proto.getExt(" ++ message ++ ", '" ++ name ++ "') == " ++ message ++ "." ++ name);
        }
    }
    for ([_][]const u8{
        "!proto.hasExt(t.M{n: 0}, 'n') && proto.getExt(t.M{}, 'n') == 0 && proto.hasExt(t.M{e: 0}, 'e')",
        // A field that no declaration has.
        "!proto.hasExt(t.M{}, 'nope') && !proto.hasExt(t.M{}, '')",
        "proto.hasExt(1, 'n') && !proto.hasExt(dyn(t.M{n: 0}), 'n')",
    }) |source| try check.all(&environment, &activation, source);

    // An extension that nothing declares, on a message that a host built.
    var held = [_]value.MessageField{.{ .name = @constCast("x.ext"), .value = .{ .int = 0 } }};
    try activation.put("m", .{ .message = .{ .name = @constCast("t.M"), .fields = .fromOwnedSlice(&held) } });
    try check.all(&environment, &activation, "proto.hasExt(m, 'x.ext') && proto.getExt(m, 'x.ext') == 0 && !proto.hasExt(m, 'n')");

    for ([_][]const u8{ "proto.getExt(t.M{}, '')", "proto.getExt(t.M{}, 'nope')" }) |source| {
        var program = try compiler.compile(gpa, &environment, source);
        defer program.deinit();
        try std.testing.expectError(value.RuntimeError.NoSuchField, program.evaluate(gpa, &activation, .{}));
    }
}

test "a message that a host builds is compared by the fields that it holds" {
    const gpa = std.testing.allocator;
    var environment = try env.Env.initDefault(gpa);
    defer environment.deinit();
    try installEqualityTypes(&environment);
    var activation = @import("../eval/activation.zig").Activation.init(gpa);
    defer activation.deinit();
    var held = [_]value.MessageField{
        .{ .name = @constCast("n"), .value = .{ .int = 0 } },
        .{ .name = @constCast("xs"), .value = .{ .list = .empty } },
    };
    try activation.put("m", .{ .message = .{ .name = @constCast("t.M"), .fields = .fromOwnedSlice(&held) } });
    for ([_][]const u8{
        "m == t.M{n: 0, xs: []}",
        "t.M{n: 0, xs: []} == m",
        "!(m != t.M{n: 0, xs: []})",
        "!(t.M{n: 0, xs: []} != m)",
        "m in [t.M{n: 0, xs: []}]",
        "t.M{n: 0, xs: []} in [m]",
        // Its fields have no mark, so their absence differs from them.
        "m != t.M{} && t.M{} != m",
    }) |source| {
        errdefer std.debug.print("expression: {s}\n", .{source});
        var program = try @import("../compiler/compile.zig").compile(gpa, &environment, source);
        defer program.deinit();
        const result = try program.evaluate(gpa, &activation, .{});
        try std.testing.expect(result.bool);
    }
    // Without a mark a value compares with the default as a number.
    var zero = [_]value.MessageField{.{ .name = @constCast("d"), .value = .{ .double = -0.0 } }};
    try activation.put("z", .{ .message = .{ .name = @constCast("t.M"), .fields = .fromOwnedSlice(&zero) } });
    try environment.addVarTyped("z", try environment.types.messageOf("t.M"));
    var unmarked = try @import("../compiler/compile.zig").compile(gpa, &environment, "z == t.M{d: 0.0} && t.M{d: 0.0} == z");
    defer unmarked.deinit();
    const same = try unmarked.evaluate(gpa, &activation, .{});
    try std.testing.expect(same.bool);
    // A message of an evaluation keeps the marks as the value of a variable.
    var made = try @import("../compiler/compile.zig").compile(gpa, &environment, "t.M{n: 0}");
    defer made.deinit();
    var message = try made.evaluate(gpa, &activation, .{});
    defer message.deinit(gpa);
    try activation.put("m", message);
    var program = try @import("../compiler/compile.zig").compile(gpa, &environment, "m == t.M{} && t.M{} == m && m.n == 0");
    defer program.deinit();
    const result = try program.evaluate(gpa, &activation, .{});
    try std.testing.expect(result.bool);
}

const go_protobuf = @import("go_protobuf.zig");
