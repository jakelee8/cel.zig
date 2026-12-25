const std = @import("std");
const cel_time = @import("../library/cel_time.zig");
const mergeSort = @import("../util/sort.zig").mergeSort;
const limits = @import("../eval/limits.zig");
const partial = @import("../eval/partial.zig");

pub const RuntimeError = error{
    NoMatchingOverload,
    NoSuchField,
    DuplicateMapKey,
    DuplicateMessageField,
    Overflow,
    DivisionByZero,
    InvalidIndex,
    TypeMismatch,
};

pub const MapEntry = struct {
    key: Value,
    value: Value,
};

/// The name of the entry of a message's fields that holds, as bytes, the
/// fields of the wire that its declaration does not read. No declared field has
/// it, so `has` and a select cannot name it.
pub const unknown_fields_name = "";

pub const MessageField = struct {
    name: []u8,
    value: Value,
    /// Whether the declaration gives the field no presence, as for a proto3
    /// number, a list and a map. Equality then takes the default value of the
    /// field for its absence. A field that a host builds without it is equal
    /// to one that holds the same value only.
    implicit: bool = false,

    /// Whether this is the entry of `unknown_fields_name`.
    pub fn isUnknownFields(self: MessageField) bool {
        return self.name.len == unknown_fields_name.len;
    }

    /// Whether a message without this field equals one with it.
    fn standsForAbsent(self: MessageField) bool {
        return self.implicit and self.value.isProto3Default();
    }
};

pub const DynamicMessage = struct {
    name: []u8,
    /// Each name once.
    fields: std.ArrayListUnmanaged(MessageField) = .empty,
};

pub const HostValueVTable = struct {
    type_name: []const u8,
    clone: *const fn (allocator: std.mem.Allocator, ptr: *const anyopaque) std.mem.Allocator.Error!*anyopaque,
    deinit: *const fn (allocator: std.mem.Allocator, ptr: *anyopaque) void,
    eql: *const fn (lhs: *const anyopaque, rhs: *const anyopaque) bool,
    /// A getter that cannot allocate returns `OutOfMemory`, which the
    /// evaluator passes on. Every `RuntimeError` reads as `NoSuchField`.
    getField: ?*const fn (
        allocator: std.mem.Allocator,
        ptr: *const anyopaque,
        field: []const u8,
    ) (RuntimeError || std.mem.Allocator.Error)!?Value = null,
    /// The bytes that a value holds and that `eql` can read. A comparison is
    /// charged by it, and so is a capture of the value. A type without it is
    /// charged as its handle.
    size: ?*const fn (ptr: *const anyopaque) usize = null,
};

pub const HostValue = struct {
    ptr: *anyopaque,
    vtable: *const HostValueVTable,
};

pub const OptionalValue = struct {
    value: ?*Value,
};

pub const EnumValue = struct {
    type_name: []u8,
    value: i32,
};

pub const Value = union(enum) {
    int: i64,
    uint: u64,
    double: f64,
    bool: bool,
    string: []u8,
    bytes: []u8,
    timestamp: cel_time.Timestamp,
    duration: cel_time.Duration,
    enum_value: EnumValue,
    host: HostValue,
    null,
    unknown: partial.UnknownSet,
    optional: OptionalValue,
    type_name: []u8,
    list: std.ArrayListUnmanaged(Value),
    map: std.ArrayListUnmanaged(MapEntry),
    message: DynamicMessage,

    /// Extract bool value, or null if not a bool.
    pub fn toBool(self: Value) ?bool {
        return if (self == .bool) self.bool else null;
    }

    /// Extract int value, or null if not an int.
    pub fn toInt(self: Value) ?i64 {
        return if (self == .int) self.int else null;
    }

    /// Extract uint value, or null if not a uint.
    pub fn toUint(self: Value) ?u64 {
        return if (self == .uint) self.uint else null;
    }

    /// Extract double value, or null if not a double.
    pub fn toDouble(self: Value) ?f64 {
        return if (self == .double) self.double else null;
    }

    /// Extract string value, or null if not a string.
    /// The returned slice is owned by the Value — do not free it.
    pub fn toString(self: Value) ?[]const u8 {
        return if (self == .string) self.string else null;
    }

    /// Extract bytes value, or null if not bytes.
    pub fn toBytes(self: Value) ?[]const u8 {
        return if (self == .bytes) self.bytes else null;
    }

    /// Whether the value is what proto3 gives a field of its kind that is not
    /// set. A message has no such value.
    pub fn isProto3Default(self: Value) bool {
        return switch (self) {
            .bool => |v| !v,
            .int => |v| v == 0,
            .uint => |v| v == 0,
            // -0.0 is not the default 0.0, as in protobuf.
            .double => |v| @as(u64, @bitCast(v)) == 0,
            .string => |text| text.len == 0,
            .bytes => |data| data.len == 0,
            .enum_value => |enum_value| enum_value.value == 0,
            .list => |items| items.items.len == 0,
            .map => |entries| entries.items.len == 0,
            else => false,
        };
    }

    /// Returns true if this value is null.
    pub fn isNull(self: Value) bool {
        return self == .null;
    }

    pub fn deinit(self: *Value, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .string => |text| allocator.free(text),
            .bytes => |data| allocator.free(data),
            .enum_value => |enum_value| allocator.free(enum_value.type_name),
            .type_name => |name| allocator.free(name),
            .host => |host| host.vtable.deinit(allocator, host.ptr),
            .unknown => |*unknown| unknown.deinit(allocator),
            .optional => |opt| {
                if (opt.value) |ptr| {
                    ptr.deinit(allocator);
                    allocator.destroy(ptr);
                }
            },
            .list => |*items| {
                if (!valuesAreSelfContained(items.items)) {
                    for (items.items) |*item| item.deinit(allocator);
                }
                items.deinit(allocator);
            },
            .map => |*entries| {
                if (!mapEntriesAreSelfContained(entries.items)) {
                    for (entries.items) |*entry| {
                        entry.key.deinit(allocator);
                        entry.value.deinit(allocator);
                    }
                }
                entries.deinit(allocator);
            },
            .message => |*msg| {
                allocator.free(msg.name);
                for (msg.fields.items) |*field| {
                    allocator.free(field.name);
                    field.value.deinit(allocator);
                }
                msg.fields.deinit(allocator);
            },
            else => {},
        }
    }

    pub fn clone(self: Value, allocator: std.mem.Allocator) !Value {
        return self.cloneBody(false, allocator, {});
    }

    /// `clone` that returns `Overflow` for a value with more than `max_depth`
    /// nested lists, maps, messages and optionals.
    pub fn cloneBounded(
        self: Value,
        allocator: std.mem.Allocator,
        max_depth: u32,
    ) (std.mem.Allocator.Error || error{Overflow})!Value {
        return self.cloneBody(true, allocator, max_depth);
    }

    // A value nests as deep as `eval.max_value_depth` below the deepest node
    // of an expression, so what recurses over one keeps its frames small: a
    // list, a map, a message and an optional recurse through a function each,
    // and what does not recurse is a function of its own.

    fn cloneBody(
        self: Value,
        comptime bounded: bool,
        allocator: std.mem.Allocator,
        remaining: if (bounded) u32 else void,
    ) CloneError(bounded)!Value {
        const inside = if (bounded) switch (self) {
            .optional, .list, .map, .message => if (remaining == 0) return error.Overflow else remaining - 1,
            else => remaining,
        } else {};
        return switch (self) {
            // Here, not in `cloneLeaf`: most values that are copied are these.
            .int, .uint, .double, .bool, .timestamp, .duration, .null => self,
            .string => |text| .{ .string = try allocator.dupe(u8, text) },
            .optional => |opt| cloneOptional(bounded, opt, allocator, inside),
            .list => |items| cloneList(bounded, items.items, allocator, inside),
            .map => |entries| cloneMap(bounded, entries.items, allocator, inside),
            .message => |msg| cloneMessage(bounded, msg, allocator, inside),
            else => self.cloneLeaf(allocator),
        };
    }

    fn CloneError(comptime bounded: bool) type {
        return if (bounded) std.mem.Allocator.Error || error{Overflow} else std.mem.Allocator.Error;
    }

    /// The clone of a value that holds no value.
    fn cloneLeaf(self: Value, allocator: std.mem.Allocator) std.mem.Allocator.Error!Value {
        return switch (self) {
            .bytes => |data| .{ .bytes = try allocator.dupe(u8, data) },
            .enum_value => |enum_value| .{ .enum_value = .{
                .type_name = try allocator.dupe(u8, enum_value.type_name),
                .value = enum_value.value,
            } },
            .host => |host| .{ .host = .{
                .ptr = try host.vtable.clone(allocator, host.ptr),
                .vtable = host.vtable,
            } },
            .unknown => |unknown| .{ .unknown = try unknown.clone(allocator) },
            .type_name => |name| .{ .type_name = try allocator.dupe(u8, name) },
            .int, .uint, .double, .bool, .timestamp, .duration, .null, .string, .optional, .list, .map, .message => unreachable,
        };
    }

    fn cloneOptional(
        comptime bounded: bool,
        opt: OptionalValue,
        allocator: std.mem.Allocator,
        inside: if (bounded) u32 else void,
    ) CloneError(bounded)!Value {
        const held = opt.value orelse return optionalNone();
        const inner = try allocator.create(Value);
        errdefer allocator.destroy(inner);
        inner.* = try held.cloneBody(bounded, allocator, inside);
        return .{ .optional = .{ .value = inner } };
    }

    fn cloneList(
        comptime bounded: bool,
        items: []const Value,
        allocator: std.mem.Allocator,
        inside: if (bounded) u32 else void,
    ) CloneError(bounded)!Value {
        var out: Value = .{ .list = try .initCapacity(allocator, items.len) };
        errdefer out.deinit(allocator);
        if (valuesAreSelfContained(items)) {
            out.list.appendSliceAssumeCapacity(items);
        } else {
            for (items) |item| out.list.appendAssumeCapacity(try item.cloneBody(bounded, allocator, inside));
        }
        return out;
    }

    fn cloneMap(
        comptime bounded: bool,
        entries: []const MapEntry,
        allocator: std.mem.Allocator,
        inside: if (bounded) u32 else void,
    ) CloneError(bounded)!Value {
        var out: Value = .{ .map = try .initCapacity(allocator, entries.len) };
        errdefer out.deinit(allocator);
        if (mapEntriesAreSelfContained(entries)) {
            out.map.appendSliceAssumeCapacity(entries);
        } else {
            for (entries) |entry| {
                var key = try entry.key.cloneBody(bounded, allocator, inside);
                errdefer key.deinit(allocator);
                out.map.appendAssumeCapacity(.{
                    .key = key,
                    .value = try entry.value.cloneBody(bounded, allocator, inside),
                });
            }
        }
        return out;
    }

    fn cloneMessage(
        comptime bounded: bool,
        msg: DynamicMessage,
        allocator: std.mem.Allocator,
        inside: if (bounded) u32 else void,
    ) CloneError(bounded)!Value {
        var out: Value = .{ .message = .{ .name = try allocator.dupe(u8, msg.name) } };
        errdefer out.deinit(allocator);
        try out.message.fields.ensureTotalCapacity(allocator, msg.fields.items.len);
        for (msg.fields.items) |field| {
            const name = try allocator.dupe(u8, field.name);
            errdefer allocator.free(name);
            out.message.fields.appendAssumeCapacity(.{
                .name = name,
                .value = try field.value.cloneBody(bounded, allocator, inside),
                .implicit = field.implicit,
            });
        }
        return out;
    }

    /// CEL-semantic equality. Matches `==` in expressions:
    ///   - int, uint and double equal when they are one number, with no rounding
    ///   - NaN never equals anything (IEEE-754)
    ///   - maps and messages compared by content, order-independent
    ///   - lists compared positionally
    ///
    /// It charges no limit: a function of a host that compares large values
    /// calls `equal`.
    pub fn eql(a: Value, b: Value) bool {
        // Only a meter can fail.
        return a.equalMetered(null, b) catch unreachable;
    }

    /// The one comparison of two values. It charges the meter of `allocator`
    /// for each value and each byte that it compares.
    pub fn equal(allocator: std.mem.Allocator, a: Value, b: Value) limits.Error!bool {
        return a.equalMetered(limits.Meter.of(allocator), b);
    }

    fn equalMetered(a: Value, meter: ?*limits.Meter, b: Value) limits.Error!bool {
        if (meter) |m| try m.spend(limits.step);
        if (isNumeric(a) and isNumeric(b)) return numericEql(a, b);

        const tag_a = std.meta.activeTag(a);
        const tag_b = std.meta.activeTag(b);
        if (tag_a != tag_b) return false;

        return switch (a) {
            .optional => |opt| optionalEql(meter, opt, b.optional),
            .list => |items| listEql(meter, items.items, b.list.items),
            .map => |entries| mapEql(meter, entries.items, b.map.items),
            .message => |msg| messageEql(meter, msg, b.message),
            .bool => |v| v == b.bool,
            .string => |v| bytesEql(meter, v, b.string),
            else => leafEql(meter, a, b),
        };
    }

    /// Whether two values of one tag that hold no value are equal.
    fn leafEql(meter: ?*limits.Meter, a: Value, b: Value) limits.Error!bool {
        return switch (a) {
            .int, .uint, .double, .bool, .string, .optional, .list, .map, .message => unreachable,
            .bytes => |v| bytesEql(meter, v, b.bytes),
            .timestamp => |v| v.seconds == b.timestamp.seconds and v.nanos == b.timestamp.nanos,
            .duration => |v| v.seconds == b.duration.seconds and v.nanos == b.duration.nanos,
            .enum_value => |enum_value| enum_value.value == b.enum_value.value and
                try bytesEql(meter, enum_value.type_name, b.enum_value.type_name),
            .host => |host| blk: {
                if (host.vtable != b.host.vtable) break :blk false;
                if (meter) |m| {
                    if (host.vtable.size) |size| try m.spend(@max(size(host.ptr), size(b.host.ptr)));
                }
                break :blk host.vtable.eql(host.ptr, b.host.ptr);
            },
            .null => true,
            .unknown => |unknown| unknown.eql(&b.unknown),
            .type_name => |v| bytesEql(meter, v, b.type_name),
        };
    }

    fn optionalEql(meter: ?*limits.Meter, a: OptionalValue, b: OptionalValue) limits.Error!bool {
        const lhs = a.value orelse return b.value == null;
        const rhs = b.value orelse return false;
        return lhs.equalMetered(meter, rhs.*);
    }

    fn listEql(meter: ?*limits.Meter, a: []const Value, b: []const Value) limits.Error!bool {
        if (a.len != b.len) return false;
        for (a, b) |lhs, rhs| {
            if (!try lhs.equalMetered(meter, rhs)) return false;
        }
        return true;
    }

    fn mapEql(meter: ?*limits.Meter, a: []const MapEntry, b: []const MapEntry) limits.Error!bool {
        if (a.len != b.len) return false;
        for (a) |left| {
            for (b) |right| {
                if (!try left.key.equalMetered(meter, right.key)) continue;
                if (!try left.value.equalMetered(meter, right.value)) return false;
                break;
            } else return false;
        }
        return true;
    }

    /// A field that one message holds and the other does not makes no
    /// difference when it has no presence and holds its default. Such a
    /// default is not on the wire, so it differs from every other value of the
    /// field, also from one that equals it, such as -0.0 and 0.0.
    fn messageEql(meter: ?*limits.Meter, a: DynamicMessage, b: DynamicMessage) limits.Error!bool {
        if (!try bytesEql(meter, a.name, b.name)) return false;
        var shared: usize = 0;
        for (a.fields.items) |field| {
            if (try fieldNamed(meter, b.fields.items, field.name)) |other| {
                if (field.implicit and other.implicit and field.value.isProto3Default() != other.value.isProto3Default()) return false;
                if (!try field.value.equalMetered(meter, other.value)) return false;
                shared += 1;
            } else if (!field.standsForAbsent()) return false;
        }
        // Each name occurs once, so then `b` holds no field of its own.
        if (shared == b.fields.items.len) return true;
        for (b.fields.items) |field| {
            if (try fieldNamed(meter, a.fields.items, field.name) == null and !field.standsForAbsent()) return false;
        }
        return true;
    }

    /// The field `name`, charged for each field that it looks at.
    fn fieldNamed(meter: ?*limits.Meter, fields: []const MessageField, name: []const u8) limits.Error!?*const MessageField {
        for (fields) |*field| {
            if (meter) |m| try m.spend(limits.step);
            if (try bytesEql(meter, field.name, name)) return field;
        }
        return null;
    }

    fn bytesEql(meter: ?*limits.Meter, a: []const u8, b: []const u8) limits.Error!bool {
        if (a.len != b.len) return false;
        if (meter) |m| try m.spend(a.len);
        return std.mem.eql(u8, a, b);
    }

    pub fn isNumeric(v: Value) bool {
        return switch (v) {
            .int, .uint, .double => true,
            else => false,
        };
    }

    /// Whether two numbers are one number. An integer is never rounded.
    fn numericEql(a: Value, b: Value) bool {
        return switch (a) {
            .int => |lhs| switch (b) {
                .int => lhs == b.int,
                .uint => lhs >= 0 and @as(u64, @intCast(lhs)) == b.uint,
                .double => intEqlDouble(i64, lhs, b.double),
                else => unreachable,
            },
            .uint => |lhs| switch (b) {
                .int => b.int >= 0 and lhs == @as(u64, @intCast(b.int)),
                .uint => lhs == b.uint,
                .double => intEqlDouble(u64, lhs, b.double),
                else => unreachable,
            },
            .double => |lhs| switch (b) {
                .int => intEqlDouble(i64, b.int, lhs),
                .uint => intEqlDouble(u64, b.uint, lhs),
                .double => lhs == b.double,
                else => unreachable,
            },
            else => unreachable,
        };
    }

    fn intEqlDouble(comptime Int: type, int: Int, double: f64) bool {
        // The double has no fraction and is in the range of the integer type.
        // NaN fails each comparison.
        const low: f64 = @floatFromInt(std.math.minInt(Int));
        const high: f64 = if (Int == i64) 0x1p63 else 0x1p64;
        if (!(double >= low and double < high) or @trunc(double) != double) return false;
        return int == @as(Int, @intFromFloat(double));
    }

    /// The one order of two numbers, each an int, a uint or a double. Two
    /// integers order exactly. An integer orders against a double as the double
    /// that is nearest to it, as the conformance suite requires, so an order
    /// can be `eq` for two numbers that are not equal. Null when one is NaN.
    pub fn orderNumbers(a: Value, b: Value) ?std.math.Order {
        return switch (a) {
            inline .int, .uint => |lhs| switch (b) {
                inline .int, .uint => |rhs| std.math.order(lhs, rhs),
                .double => |rhs| orderDoubles(@floatFromInt(lhs), rhs),
                else => unreachable,
            },
            .double => |lhs| switch (b) {
                inline .int, .uint => |rhs| orderDoubles(lhs, @floatFromInt(rhs)),
                .double => |rhs| orderDoubles(lhs, rhs),
                else => unreachable,
            },
            else => unreachable,
        };
    }

    fn orderDoubles(a: f64, b: f64) ?std.math.Order {
        return if (std.math.isNan(a) or std.math.isNan(b)) null else std.math.order(a, b);
    }

    /// The order that `<` and the like use: two numbers as `orderNumbers` does,
    /// or two bools, strings, bytes, timestamps or durations. Null when one of
    /// two numbers is NaN, and TypeMismatch for a pair that has no order.
    pub fn order(a: Value, b: Value) RuntimeError!?std.math.Order {
        if (isNumeric(a) and isNumeric(b)) return orderNumbers(a, b);
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return RuntimeError.TypeMismatch;
        return switch (a) {
            .bool => |v| std.math.order(@intFromBool(v), @intFromBool(b.bool)),
            .string => |v| std.mem.order(u8, v, b.string),
            .bytes => |v| std.mem.order(u8, v, b.bytes),
            .timestamp => |v| orderSecondsNanos(v, b.timestamp),
            .duration => |v| orderSecondsNanos(v, b.duration),
            else => RuntimeError.TypeMismatch,
        };
    }

    fn orderSecondsNanos(a: anytype, b: @TypeOf(a)) std.math.Order {
        const seconds = std.math.order(a.seconds, b.seconds);
        return if (seconds != .eq) seconds else std.math.order(a.nanos, b.nanos);
    }

    /// Whether `sortsBefore` orders this value against `first`: both are of one
    /// type that has an order, and neither is NaN.
    pub fn sortsWith(self: Value, first: Value) bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(first)) return false;
        return switch (self) {
            .int, .uint, .bool, .string, .bytes, .timestamp, .duration => true,
            .double => |v| !std.math.isNan(v),
            else => false,
        };
    }

    /// The order of two values for which `sortsWith` holds. It charges the
    /// meter of `allocator` as `equal` does.
    pub fn sortsBefore(allocator: std.mem.Allocator, a: Value, b: Value) limits.Error!bool {
        if (a == .string) return try orderBytes(allocator, a.string, b.string) == .lt;
        if (a == .bytes) return try orderBytes(allocator, a.bytes, b.bytes) == .lt;
        try limits.charge(allocator, 1);
        return switch (a) {
            .int => |v| v < b.int,
            .uint => |v| v < b.uint,
            .double => |v| v < b.double,
            .bool => |v| @intFromBool(v) < @intFromBool(b.bool),
            .timestamp => |v| orderSecondsNanos(v, b.timestamp) == .lt,
            .duration => |v| orderSecondsNanos(v, b.duration) == .lt,
            else => unreachable,
        };
    }

    /// The bytes that a clone of this value holds. A host value counts as its
    /// handle and what its vtable says it holds.
    pub fn heapSize(self: Value) u64 {
        return switch (self) {
            .int, .uint, .double, .bool, .timestamp, .duration, .null, .unknown => 0,
            .string, .bytes, .type_name => |text| text.len,
            .enum_value => |enum_value| enum_value.type_name.len,
            .host => |host| @sizeOf(HostValue) +| if (host.vtable.size) |size| size(host.ptr) else 0,
            .optional => |opt| if (opt.value) |inner| @sizeOf(Value) + inner.heapSize() else 0,
            .list => |items| blk: {
                var size: u64 = items.items.len * @sizeOf(Value);
                for (items.items) |item| size +|= item.heapSize();
                break :blk size;
            },
            .map => |entries| blk: {
                var size: u64 = entries.items.len * @sizeOf(MapEntry);
                for (entries.items) |entry| size +|= entry.key.heapSize() +| entry.value.heapSize();
                break :blk size;
            },
            .message => |msg| blk: {
                var size: u64 = msg.name.len + msg.fields.items.len * @sizeOf(MessageField);
                for (msg.fields.items) |field| size +|= field.name.len +| field.value.heapSize();
                break :blk size;
            },
        };
    }

    pub fn typeName(self: Value) []const u8 {
        return switch (self) {
            .int => "int",
            .uint => "uint",
            .double => "double",
            .bool => "bool",
            .string => "string",
            .bytes => "bytes",
            .timestamp => "google.protobuf.Timestamp",
            .duration => "google.protobuf.Duration",
            .enum_value => |enum_value| enum_value.type_name,
            .host => |host| host.vtable.type_name,
            .null => "null_type",
            .unknown => "unknown",
            .optional => "optional_type",
            .type_name => "type",
            .list => "list",
            .map => "map",
            .message => |msg| msg.name,
        };
    }
};

pub fn string(allocator: std.mem.Allocator, text: []const u8) !Value {
    return .{ .string = try allocator.dupe(u8, text) };
}

pub fn bytesValue(allocator: std.mem.Allocator, data: []const u8) !Value {
    return .{ .bytes = try allocator.dupe(u8, data) };
}

pub fn typeNameValue(allocator: std.mem.Allocator, text: []const u8) !Value {
    return .{ .type_name = try allocator.dupe(u8, text) };
}

pub fn hostValue(ptr: *anyopaque, vtable: *const HostValueVTable) Value {
    return .{ .host = .{
        .ptr = ptr,
        .vtable = vtable,
    } };
}

pub fn enumValue(allocator: std.mem.Allocator, type_name: []const u8, raw_value: i32) !Value {
    return .{ .enum_value = .{
        .type_name = try allocator.dupe(u8, type_name),
        .value = raw_value,
    } };
}

pub fn optionalNone() Value {
    return .{ .optional = .{ .value = null } };
}

pub fn optionalSome(allocator: std.mem.Allocator, inner: Value) !Value {
    const ptr = try allocator.create(Value);
    errdefer allocator.destroy(ptr);
    ptr.* = inner;
    return .{ .optional = .{ .value = ptr } };
}

/// `optionalSome` that also frees `owned` when it fails.
pub fn optionalSomeOwned(allocator: std.mem.Allocator, owned: Value) std.mem.Allocator.Error!Value {
    var inner = owned;
    errdefer inner.deinit(allocator);
    return optionalSome(allocator, inner);
}

/// The first of `items` that equals `needle`.
pub fn indexOfEqual(allocator: std.mem.Allocator, items: []const Value, needle: Value) limits.Error!?usize {
    for (items, 0..) |item, i| {
        if (try Value.equal(allocator, item, needle)) return i;
    }
    return null;
}

/// The order of two byte strings, charged as `Value.equal` charges.
pub fn orderBytes(allocator: std.mem.Allocator, a: []const u8, b: []const u8) limits.Error!std.math.Order {
    if (limits.Meter.of(allocator)) |meter| try meter.spend(limits.step +| @min(a.len, b.len));
    return std.mem.order(u8, a, b);
}

/// For each item, the index of the first item with the same key. A sort finds
/// them: a hash map with a fixed seed lets data choose keys that all collide.
/// The caller frees the result.
pub fn firstOfEachKey(
    comptime T: type,
    allocator: std.mem.Allocator,
    items: []const T,
    comptime keyOf: fn (T) []const u8,
) (std.mem.Allocator.Error || limits.Error)![]u32 {
    const Keys = struct {
        items: []const T,
        allocator: std.mem.Allocator,

        fn order(self: @This(), a: u32, b: u32) limits.Error!std.math.Order {
            return orderBytes(self.allocator, keyOf(self.items[a]), keyOf(self.items[b]));
        }

        fn before(self: @This(), a: u32, b: u32) limits.Error!bool {
            return try self.order(a, b) == .lt;
        }
    };
    const keys: Keys = .{ .items = items, .allocator = allocator };
    const sorted = try allocator.alloc(u32, items.len);
    defer allocator.free(sorted);
    for (sorted, 0..) |*index, i| index.* = @intCast(i);
    try mergeSort(u32, limits.Error, allocator, sorted, keys, Keys.before);

    // The sort is stable, so the items of one key are next to each other with
    // the first one in front.
    const result = try allocator.alloc(u32, items.len);
    errdefer allocator.free(result);
    var first: u32 = 0;
    for (sorted, 0..) |index, i| {
        if (i == 0 or try keys.order(first, index) != .eq) first = index;
        result[index] = first;
    }
    return result;
}

fn valuesAreSelfContained(items: []const Value) bool {
    for (items) |item| {
        if (!valueIsSelfContained(item)) return false;
    }
    return true;
}

fn mapEntriesAreSelfContained(entries: []const MapEntry) bool {
    for (entries) |entry| {
        if (!valueIsSelfContained(entry.key) or !valueIsSelfContained(entry.value)) return false;
    }
    return true;
}

fn valueIsSelfContained(v: Value) bool {
    return switch (v) {
        .int, .uint, .double, .bool, .timestamp, .duration, .null => true,
        else => false,
    };
}

pub fn unknownFromSet(set: partial.UnknownSet) Value {
    return .{ .unknown = set };
}

test "a clone is equal, has the same type name and owns its memory" {
    const allocator = std.testing.allocator;
    var text = "text".*;
    var items = [_]Value{ .{ .int = 1 }, .{ .string = &text } };
    var entries = [_]MapEntry{.{ .key = .{ .string = &text }, .value = .{ .int = 1 } }};
    var fields = [_]MessageField{.{ .name = &text, .value = .{ .string = &text } }};
    var seven: Value = .{ .int = 7 };

    // What a clone shares with these is memory of the stack, which `deinit`
    // cannot free.
    for ([_]struct { Value, []const u8 }{
        .{ .{ .int = 42 }, "int" },
        .{ .{ .uint = 100 }, "uint" },
        .{ .{ .double = 3.14 }, "double" },
        .{ .{ .bool = true }, "bool" },
        .{ .null, "null_type" },
        .{ .{ .string = &text }, "string" },
        .{ .{ .bytes = &text }, "bytes" },
        .{ .{ .timestamp = .{ .seconds = 1000, .nanos = 500 } }, "google.protobuf.Timestamp" },
        .{ .{ .duration = .{ .seconds = 60, .nanos = 0 } }, "google.protobuf.Duration" },
        .{ .{ .enum_value = .{ .type_name = &text, .value = 1 } }, "text" },
        .{ optionalNone(), "optional_type" },
        .{ .{ .optional = .{ .value = &seven } }, "optional_type" },
        .{ .{ .type_name = &text }, "type" },
        .{ .{ .list = .fromOwnedSlice(&items) }, "list" },
        .{ .{ .map = .fromOwnedSlice(&entries) }, "map" },
        .{ .{ .message = .{ .name = &text, .fields = .fromOwnedSlice(&fields) } }, "text" },
    }) |case| {
        const original, const type_name = case;
        errdefer std.debug.print("{any}\n", .{original});
        var copy = try original.clone(allocator);
        defer copy.deinit(allocator);
        try std.testing.expect(original.eql(copy));
        try std.testing.expectEqualStrings(type_name, copy.typeName());
    }
}

test "values are equal by content, and numbers by one exact equality" {
    const nan = std.math.nan(f64);
    const inf = std.math.inf(f64);
    const max_int = std.math.maxInt(i64);
    const min_int = std.math.minInt(i64);
    const max_uint = std.math.maxInt(u64);
    var seven: Value = .{ .int = 7 };
    var ab = [_]MapEntry{
        .{ .key = .{ .string = @constCast("a") }, .value = .{ .int = 1 } },
        .{ .key = .{ .string = @constCast("b") }, .value = .{ .int = 2 } },
    };
    var ba = [_]MapEntry{ ab[1], ab[0] };
    const cases = [_]struct { Value, Value, bool }{
        .{ .{ .int = 1 }, .{ .uint = 1 }, true },
        .{ .{ .int = 1 }, .{ .double = 1.0 }, true },
        .{ .{ .uint = 1 }, .{ .double = 1.0 }, true },
        .{ .{ .int = -1 }, .{ .uint = 1 }, false },
        .{ .{ .int = 2 }, .{ .double = 1.0 }, false },
        .{ .{ .int = 1 }, .{ .bool = true }, false },
        .{ .{ .bool = true }, .{ .bool = false }, false },
        .{ optionalNone(), .{ .optional = .{ .value = &seven } }, false },
        // The order of a map's entries says nothing.
        .{ .{ .map = .fromOwnedSlice(&ab) }, .{ .map = .fromOwnedSlice(&ba) }, true },
        .{ .{ .double = nan }, .{ .double = 1.0 }, false },
        .{ .{ .int = (1 << 53) + 1 }, .{ .double = 0x1p53 }, false },
        .{ .{ .uint = (1 << 53) + 1 }, .{ .double = 0x1p53 }, false },
        .{ .{ .int = 1 << 53 }, .{ .double = 0x1p53 }, true },
        .{ .{ .int = -(1 << 53) - 1 }, .{ .double = -0x1p53 }, false },
        .{ .{ .int = max_int }, .{ .double = 0x1p63 }, false },
        .{ .{ .uint = max_int }, .{ .double = 0x1p63 }, false },
        .{ .{ .uint = 1 << 63 }, .{ .double = 0x1p63 }, true },
        .{ .{ .uint = (1 << 63) + 1 }, .{ .double = 0x1p63 }, false },
        .{ .{ .int = min_int }, .{ .double = -0x1p63 }, true },
        .{ .{ .int = min_int + 1 }, .{ .double = -0x1p63 }, false },
        .{ .{ .int = min_int }, .{ .double = -0x1.0000000000001p63 }, false },
        .{ .{ .uint = max_uint }, .{ .double = 0x1p64 }, false },
        .{ .{ .int = max_int }, .{ .uint = 1 << 63 }, false },
        .{ .{ .int = -1 }, .{ .uint = max_uint }, false },
        .{ .{ .int = 0 }, .{ .double = -0.0 }, true },
        .{ .{ .uint = 0 }, .{ .double = -0.5 }, false },
        .{ .{ .int = 1 }, .{ .double = 1.5 }, false },
        .{ .{ .int = max_int }, .{ .double = inf }, false },
        .{ .{ .int = min_int }, .{ .double = -inf }, false },
        .{ .{ .double = inf }, .{ .double = inf }, true },
        .{ .{ .int = 0 }, .{ .double = nan }, false },
        .{ .{ .uint = 0 }, .{ .double = nan }, false },
        .{ .{ .double = nan }, .{ .double = nan }, false },
    };
    for (cases) |case| {
        const a, const b, const expected = case;
        errdefer std.debug.print("{any} against {any}\n", .{ a, b });
        try std.testing.expectEqual(expected, a.eql(b));
        try std.testing.expectEqual(expected, b.eql(a));
    }
}

test "an integer orders against a double as the nearest double" {
    const nan = std.math.nan(f64);
    const inf = std.math.inf(f64);
    const max_int = std.math.maxInt(i64);
    const min_int = std.math.minInt(i64);
    const max_uint = std.math.maxInt(u64);
    const cases = [_]struct { Value, Value, ?std.math.Order }{
        .{ .{ .int = (1 << 53) + 1 }, .{ .double = 0x1p53 }, .eq },
        .{ .{ .uint = (1 << 53) + 1 }, .{ .double = 0x1p53 }, .eq },
        .{ .{ .int = max_int }, .{ .double = 0x1p63 }, .eq },
        .{ .{ .int = min_int + 1 }, .{ .double = -0x1p63 }, .eq },
        .{ .{ .uint = max_uint }, .{ .double = 0x1p64 }, .eq },
        .{ .{ .int = min_int }, .{ .double = -0x1.0000000000001p63 }, .gt },
        .{ .{ .int = max_int }, .{ .uint = 1 << 63 }, .lt },
        .{ .{ .int = -1 }, .{ .uint = max_uint }, .lt },
        .{ .{ .int = (1 << 53) + 1 }, .{ .int = 1 << 53 }, .gt },
        .{ .{ .int = 0 }, .{ .double = -0.0 }, .eq },
        .{ .{ .uint = 0 }, .{ .double = -0.5 }, .gt },
        .{ .{ .int = 1 }, .{ .double = 1.5 }, .lt },
        .{ .{ .int = max_int }, .{ .double = inf }, .lt },
        .{ .{ .uint = 0 }, .{ .double = -inf }, .gt },
        .{ .{ .double = -inf }, .{ .double = 1.0 }, .lt },
        .{ .{ .int = 0 }, .{ .double = nan }, null },
        .{ .{ .double = nan }, .{ .uint = 0 }, null },
        .{ .{ .double = nan }, .{ .double = nan }, null },
    };
    for (cases) |case| {
        const a, const b, const expected = case;
        errdefer std.debug.print("{any} against {any}\n", .{ a, b });
        try std.testing.expectEqual(expected, a.orderNumbers(b));
        try std.testing.expectEqual(if (expected) |o| o.invert() else null, b.orderNumbers(a));
    }
}

test "a failed clone of a map or message leaves nothing behind" {
    const cloneAndFree = @import("../util/alloc_check.zig").cloneAndFree;
    var entries = [_]MapEntry{.{ .key = .{ .string = @constCast("k") }, .value = .{ .string = @constCast("v") } }};
    try std.testing.checkAllAllocationFailures(std.testing.allocator, cloneAndFree, .{Value{ .map = .fromOwnedSlice(&entries) }});
    var fields = [_]MessageField{.{ .name = @constCast("f"), .value = .{ .string = @constCast("v") } }};
    try std.testing.checkAllAllocationFailures(std.testing.allocator, cloneAndFree, .{Value{ .message = .{
        .name = @constCast("M"),
        .fields = .fromOwnedSlice(&fields),
    } }});
}

test "cloneBounded counts nested containers and clone does not" {
    const allocator = std.testing.allocator;
    var items = [_]Value{.{ .int = 1 }};
    // An optional around a list: two containers.
    var inner: Value = .{ .list = .fromOwnedSlice(&items) };
    const nested: Value = .{ .optional = .{ .value = &inner } };

    try std.testing.expectError(error.Overflow, nested.cloneBounded(allocator, 1));
    var bounded = try nested.cloneBounded(allocator, 2);
    bounded.deinit(allocator);
    var unbounded = try nested.clone(allocator);
    unbounded.deinit(allocator);
}

test "host-equality-escapes-limits: a comparison of host values is charged by their size" {
    const Text = struct {
        fn clone(_: std.mem.Allocator, ptr: *const anyopaque) std.mem.Allocator.Error!*anyopaque {
            return @constCast(ptr);
        }
        fn deinit(_: std.mem.Allocator, _: *anyopaque) void {}
        fn eql(_: *const anyopaque, _: *const anyopaque) bool {
            return true;
        }
        fn size(_: *const anyopaque) usize {
            return 4096;
        }
    };
    const vtable: HostValueVTable = .{ .type_name = "test.Text", .clone = Text.clone, .deinit = Text.deinit, .eql = Text.eql, .size = Text.size };
    var anchor: u8 = 0;
    const held = hostValue(&anchor, &vtable);
    try std.testing.expect(held.heapSize() >= 4096);

    var meter = limits.Meter.init(std.testing.allocator, .{ .budget = 2 }).?;
    try std.testing.expectError(error.CostBudgetExceeded, Value.equal(meter.allocator(), held, held));
}
