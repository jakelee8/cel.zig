const std = @import("std");
const schema = @import("schema.zig");
const PrefixIndex = @import("../util/prefix_index.zig").PrefixIndex;

pub const TypeRef = enum(u32) { _ };

pub const TypeSpec = union(enum) {
    dyn,
    null_type,
    bool,
    int,
    uint,
    double,
    string,
    bytes,
    type_type,
    list: TypeRef,
    map: struct {
        key: TypeRef,
        value: TypeRef,
    },
    abstract: struct {
        name: []const u8,
        params: []TypeRef,
    },
    wrapper: TypeRef,
    enum_type: []const u8,
    message: []const u8,
    host_scalar: []const u8,
    type_param: []const u8,
};

/// What the values of a well-known message are, as cel-go has them
/// (common/types/types.go). A wrapper message holds its scalar or null.
pub const WellKnownValues = enum { dyn, null_type, map, list, bool, bytes, double, int, uint, string, timestamp, duration };

const well_known = std.StaticStringMap(WellKnownValues).initComptime(.{
    .{ "Any", .dyn },
    .{ "Value", .dyn },
    .{ "NullValue", .null_type },
    .{ "Struct", .map },
    .{ "ListValue", .list },
    .{ "BoolValue", .bool },
    .{ "BytesValue", .bytes },
    .{ "DoubleValue", .double },
    .{ "FloatValue", .double },
    .{ "Int32Value", .int },
    .{ "Int64Value", .int },
    .{ "UInt32Value", .uint },
    .{ "UInt64Value", .uint },
    .{ "StringValue", .string },
    .{ "Timestamp", .timestamp },
    .{ "Duration", .duration },
});

/// What the values of the message `name` are, when it is a well-known one.
pub fn wellKnownValues(name: []const u8) ?WellKnownValues {
    const prefix = "google.protobuf.";
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    return well_known.get(name[prefix.len..]);
}

pub const Builtins = struct {
    dyn_type: TypeRef,
    null_type: TypeRef,
    bool_type: TypeRef,
    int_type: TypeRef,
    uint_type: TypeRef,
    double_type: TypeRef,
    string_type: TypeRef,
    bytes_type: TypeRef,
    type_type: TypeRef,
    timestamp_type: TypeRef,
    duration_type: TypeRef,
};

pub const EnumDecl = struct {
    allocator: std.mem.Allocator,
    name: []u8,
    ty: TypeRef,
    values: std.ArrayListUnmanaged(EnumValueDecl) = .empty,
    value_names: std.StringHashMapUnmanaged(u32) = .empty,
    value_numbers: std.AutoHashMapUnmanaged(i32, u32) = .empty,

    pub fn deinit(self: *EnumDecl) void {
        for (self.values.items) |entry| {
            self.allocator.free(entry.name);
            self.allocator.free(entry.full_name);
        }
        self.values.deinit(self.allocator);
        self.value_names.deinit(self.allocator);
        self.value_numbers.deinit(self.allocator);
        self.allocator.free(self.name);
    }

    pub fn addValue(self: *EnumDecl, name: []const u8, raw_value: i32) !void {
        if (self.value_names.contains(name)) return;

        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        const full_name = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ self.name, name });
        errdefer self.allocator.free(full_name);

        const idx: u32 = @intCast(self.values.items.len);
        try self.values.append(self.allocator, .{
            .name = owned_name,
            .full_name = full_name,
            .value = raw_value,
        });
        errdefer _ = self.values.pop();

        try self.value_names.put(self.allocator, owned_name, idx);
        errdefer _ = self.value_names.remove(owned_name);
        try self.value_numbers.put(self.allocator, raw_value, idx);
    }

    pub fn lookupValueName(self: *const EnumDecl, name: []const u8) ?*const EnumValueDecl {
        const idx = self.value_names.get(name) orelse return null;
        return &self.values.items[idx];
    }

    pub fn lookupValueNumber(self: *const EnumDecl, raw_value: i32) ?*const EnumValueDecl {
        const idx = self.value_numbers.get(raw_value) orelse return null;
        return &self.values.items[idx];
    }
};

pub const EnumValueDecl = struct {
    name: []u8,
    full_name: []u8,
    value: i32,
};

/// The deepest and the largest type that a compile derives: a list, map,
/// abstract or wrapper type that would be deeper, or would hold more types, is
/// `dyn` instead. The size counts a type once per place that it takes, which is
/// what a walk over the type and its printed name cost. Expression text can
/// otherwise nest a type tens of thousands deep, or double its size at each
/// level with a map whose key and value are one type parameter. Below a `dyn`
/// the static check is lost and `Program.outputType` shows `dyn`; the
/// expression still compiles and evaluates.
pub const max_derived_type_depth: u32 = 256;
pub const max_derived_type_size: u32 = 1024;

// -------------------------------------------------------------------------
// High-level type descriptor (resolved lazily against a TypeProvider)
// -------------------------------------------------------------------------

pub const ObjectField = struct {
    name: []const u8,
    type: Type,
};

pub const Type = union(enum) {
    // Primitives
    string,
    int,
    uint,
    double,
    boolean,
    bytes,
    null_type,
    dyn,
    timestamp,
    duration,
    // Named
    message: []const u8,
    // Composites
    list: *const Type,
    map: struct { key: *const Type, value: *const Type },
    optional: *const Type,
    // Escape hatch: pre-resolved TypeRef
    ref: TypeRef,

    pub fn resolve(self: Type, provider: *TypeProvider) !TypeRef {
        return switch (self) {
            .string => provider.builtins.string_type,
            .int => provider.builtins.int_type,
            .uint => provider.builtins.uint_type,
            .double => provider.builtins.double_type,
            .boolean => provider.builtins.bool_type,
            .bytes => provider.builtins.bytes_type,
            .null_type => provider.builtins.null_type,
            .dyn => provider.builtins.dyn_type,
            .timestamp => provider.builtins.timestamp_type,
            .duration => provider.builtins.duration_type,
            .message => |name| provider.messageOf(name),
            .list => |elem| provider.listOf(try elem.resolve(provider)),
            .map => |m| provider.mapOf(try m.key.resolve(provider), try m.value.resolve(provider)),
            .optional => |inner| provider.optionalOf(try inner.resolve(provider)),
            .ref => |r| r,
        };
    }

    pub fn listOf(comptime elem: Type) Type {
        return .{ .list = &struct {
            const t = elem;
        }.t };
    }

    pub fn mapOf(comptime key: Type, comptime val: Type) Type {
        const S = struct {
            const k = key;
            const v = val;
        };
        return .{ .map = .{ .key = &S.k, .value = &S.v } };
    }

    pub fn optionalOf(comptime inner: Type) Type {
        return .{ .optional = &struct {
            const t = inner;
        }.t };
    }
};

/// What a type value is known to denote: `type` when `depth` is 1. With a
/// depth of 2 the value is `type(type)`, a type of a type.
pub const Denoted = struct {
    type: TypeRef,
    depth: u32 = 1,
};

/// A declaration with the table that holds it. The numbers of its types have a
/// meaning only there, and in a provider that extends that table, up to the
/// point of `extend`: read them with `types.spec`, or take them into another
/// provider with `TypeProvider.import`.
pub fn Declared(comptime Decl: type) type {
    return struct {
        types: *const TypeProvider,
        decl: Decl,
    };
}

/// The entries of a `TypeProvider`, in blocks that never move, so that reading
/// an entry does not meet a thread that adds one. Block `k` holds 64 << k
/// entries.
const Entries = struct {
    /// Enough for each number of a `TypeRef`.
    blocks: [26]?[*]Entry = @splat(null),
    len: u32 = 0,

    const first_block = 64;

    const Entry = struct { spec: TypeSpec, extent: Extent };

    fn blockOf(index: u32) struct { block: u5, offset: u32 } {
        const block = std.math.log2_int(u32, index / first_block + 1);
        return .{ .block = block, .offset = index - ((@as(u32, first_block) << block) - first_block) };
    }

    /// Reads no length, which `append` writes.
    fn at(self: *const Entries, index: u32) Entry {
        // The types of most environments are all here.
        if (index < first_block) return self.blocks[0].?[index];
        const place = blockOf(index);
        return self.blocks[place.block].?[place.offset];
    }

    fn append(self: *Entries, allocator: std.mem.Allocator, item: Entry) std.mem.Allocator.Error!void {
        const place = blockOf(self.len);
        if (self.blocks[place.block] == null) {
            self.blocks[place.block] = (try allocator.alloc(Entry, @as(usize, first_block) << place.block)).ptr;
        }
        self.blocks[place.block].?[place.offset] = item;
        self.len += 1;
    }

    fn deinit(self: *Entries, allocator: std.mem.Allocator) void {
        for (self.blocks, 0..) |block, k| {
            if (block) |held| allocator.free(held[0 .. @as(usize, first_block) << @intCast(k)]);
        }
    }
};

pub const TypeProvider = struct {
    allocator: std.mem.Allocator,
    parent: ?*const TypeProvider = null,
    parent_len: u32 = 0,
    items: Entries = .{},
    /// Finds the type of each entry of `items`, by its `TypeKey`. Expression
    /// text chooses the types that a compile derives.
    index: PrefixIndex = .{},
    /// Whether a type above `max_derived_type_depth` or `max_derived_type_size`
    /// is not added, so that its constructor returns `dyn`. A compile sets it
    /// on the overlay that it derives types in. Types that a host declares have
    /// no limit.
    bounded: bool = false,
    /// Set when an allocation for a type fails. A `DynamicMatcher` returns
    /// `?TypeRef`, so it can only turn that failure into "no such overload".
    /// The checker reads this field to report OutOfMemory instead.
    alloc_failed: bool = false,
    builtins: Builtins = undefined,
    messages: std.ArrayListUnmanaged(schema.MessageDecl) = .empty,
    message_index: std.StringHashMapUnmanaged(u32) = .empty,
    enums: std.ArrayListUnmanaged(EnumDecl) = .empty,
    enum_index: std.StringHashMapUnmanaged(u32) = .empty,
    /// Guards `index` and the length of `items` of a table that several
    /// threads use: a compile adds its result type to the table of its
    /// environment, because a host reads `Program.result_type` there, while
    /// the compiles of the children search that table. An entry
    /// never moves, so reading the type of a number needs no lock. An overlay
    /// belongs to one thread, which adds to it without the lock.
    lock: std.atomic.Mutex = .unlocked,

    pub fn init(allocator: std.mem.Allocator) !TypeProvider {
        var arena = TypeProvider{ .allocator = allocator };
        errdefer arena.deinit();
        arena.builtins = .{
            .dyn_type = try arena.intern(.dyn),
            .null_type = try arena.intern(.null_type),
            .bool_type = try arena.intern(.bool),
            .int_type = try arena.intern(.int),
            .uint_type = try arena.intern(.uint),
            .double_type = try arena.intern(.double),
            .string_type = try arena.intern(.string),
            .bytes_type = try arena.intern(.bytes),
            .type_type = try arena.intern(.type_type),
            .timestamp_type = try arena.messageOf("google.protobuf.Timestamp"),
            .duration_type = try arena.messageOf("google.protobuf.Duration"),
        };
        return arena;
    }

    fn acquire(self: *const TypeProvider) void {
        while (!@constCast(&self.lock).tryLock()) std.atomic.spinLoopHint();
    }

    fn release(self: *const TypeProvider) void {
        @constCast(&self.lock).unlock();
    }

    pub fn extend(self: *const TypeProvider, allocator: std.mem.Allocator) TypeProvider {
        self.acquire();
        defer self.release();
        return .{
            .allocator = allocator,
            .parent = self,
            .parent_len = self.len(),
            .builtins = self.builtins,
        };
    }

    pub fn deinit(self: *TypeProvider) void {
        for (0..self.items.len) |i| freeSpec(self.allocator, self.items.at(@intCast(i)).spec);
        self.items.deinit(self.allocator);
        self.index.deinit(self.allocator);
        for (self.messages.items) |*msg| msg.deinit();
        self.messages.deinit(self.allocator);
        self.message_index.deinit(self.allocator);
        for (self.enums.items) |*enum_decl| enum_decl.deinit();
        self.enums.deinit(self.allocator);
        self.enum_index.deinit(self.allocator);
    }

    pub fn spec(self: *const TypeProvider, ref: TypeRef) TypeSpec {
        const idx = @backingInt(ref);
        if (self.parent) |parent| {
            if (idx < self.parent_len) return parent.spec(ref);
            return self.items.at(idx - self.parent_len).spec;
        }
        return self.items.at(idx).spec;
    }

    /// Whether `ref` holds no `dyn` and no type parameter.
    pub fn isExact(self: *const TypeProvider, ref: TypeRef) bool {
        const extent = self.extentOf(ref);
        return !extent.holds_dyn and !extent.holds_param;
    }

    /// Whether `ref` holds a type parameter.
    pub fn holdsTypeParam(self: *const TypeProvider, ref: TypeRef) bool {
        return self.extentOf(ref).holds_param;
    }

    /// Whether `ref` holds a well-known message whose values have another
    /// type: each but Timestamp and Duration. Only a declaration names such a
    /// type, `compiledType` gives the type that a compile has for it.
    pub fn holdsReplaced(self: *const TypeProvider, ref: TypeRef) bool {
        return self.extentOf(ref).holds_replaced;
    }

    /// Whether `ref` is a type of a declaration: one of the provider that this
    /// one extends, or an imported one.
    pub fn isDeclared(self: *const TypeProvider, ref: TypeRef) bool {
        if (self.parent == null) return false;
        const idx = @backingInt(ref);
        return idx < self.parent_len or self.items.at(idx - self.parent_len).extent.declared;
    }

    /// Below this number a type of `owner`, this provider or one that it
    /// extends, has the same number here.
    fn sharedWith(self: *const TypeProvider, owner: *const TypeProvider) u32 {
        var shared: u32 = std.math.maxInt(u32);
        var current = self;
        while (current != owner) {
            shared = @min(shared, current.parent_len);
            current = current.parent.?;
        }
        return shared;
    }

    /// Whether `ref` of this provider is the type `owned` of `owner`, this
    /// provider or one that it extends. It adds nothing.
    pub fn sameType(self: *const TypeProvider, ref: TypeRef, owner: *const TypeProvider, owned: TypeRef) bool {
        return self.sameFrom(self.sharedWith(owner), ref, owner, owned);
    }

    fn sameFrom(self: *const TypeProvider, shared: u32, ref: TypeRef, owner: *const TypeProvider, owned: TypeRef) bool {
        // Each type has one number below `shared`.
        if (@backingInt(ref) < shared and @backingInt(owned) < shared) return ref == owned;
        const a = self.spec(ref);
        const b = owner.spec(owned);
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .dyn, .null_type, .bool, .int, .uint, .double, .string, .bytes, .type_type => true,
            .list => |child| self.sameFrom(shared, child, owner, b.list),
            .wrapper => |inner| self.sameFrom(shared, inner, owner, b.wrapper),
            .map => |m| self.sameFrom(shared, m.key, owner, b.map.key) and self.sameFrom(shared, m.value, owner, b.map.value),
            .abstract => |abstract_ty| std.mem.eql(u8, abstract_ty.name, b.abstract.name) and
                abstract_ty.params.len == b.abstract.params.len and
                for (abstract_ty.params, b.abstract.params) |param, other| {
                    if (!self.sameFrom(shared, param, owner, other)) break false;
                } else true,
            inline .enum_type, .message, .host_scalar, .type_param => |text, tag| std.mem.eql(u8, text, @field(b, @tagName(tag))),
        };
    }

    /// What a rule that asks what `ref` is reads: a wrapper is its scalar, and
    /// each other type is itself. The rule passes on `ref` as it was.
    pub fn readType(self: *const TypeProvider, ref: TypeRef) TypeRef {
        return switch (self.spec(ref)) {
            .wrapper => |inner| inner,
            else => ref,
        };
    }

    pub fn dynType(self: *const TypeProvider) TypeRef {
        return self.builtins.dyn_type;
    }

    pub fn listOf(self: *TypeProvider, child: TypeRef) !TypeRef {
        return self.intern(.{ .list = child });
    }

    pub fn mapOf(self: *TypeProvider, key: TypeRef, value: TypeRef) !TypeRef {
        return self.intern(.{ .map = .{
            .key = key,
            .value = value,
        } });
    }

    pub fn messageOf(self: *TypeProvider, text: []const u8) !TypeRef {
        return self.intern(.{ .message = text });
    }

    pub fn enumOf(self: *TypeProvider, text: []const u8) !TypeRef {
        return self.intern(.{ .enum_type = text });
    }

    pub fn abstractOf(self: *TypeProvider, text: []const u8) !TypeRef {
        return self.abstractOfParams(text, &.{});
    }

    pub fn abstractOfParams(self: *TypeProvider, text: []const u8, params: []const TypeRef) !TypeRef {
        // `intern` copies the slices and does not write through them.
        return self.intern(.{ .abstract = .{ .name = text, .params = @constCast(params) } });
    }

    pub fn hostScalarOf(self: *TypeProvider, text: []const u8) !TypeRef {
        return self.intern(.{ .host_scalar = text });
    }

    pub fn typeParamOf(self: *TypeProvider, text: []const u8) !TypeRef {
        return self.intern(.{ .type_param = text });
    }

    pub fn wrapperOf(self: *TypeProvider, inner: TypeRef) !TypeRef {
        return self.intern(.{ .wrapper = inner });
    }

    pub fn optionalOf(self: *TypeProvider, inner: TypeRef) !TypeRef {
        return self.abstractOfParams("optional_type", &.{inner});
    }

    pub fn optionalInner(self: *const TypeProvider, ref: TypeRef) ?TypeRef {
        return switch (self.spec(ref)) {
            .abstract => |abstract_ty| blk: {
                if (!std.mem.eql(u8, abstract_ty.name, "optional_type")) break :blk null;
                if (abstract_ty.params.len != 1) break :blk null;
                break :blk abstract_ty.params[0];
            },
            else => null,
        };
    }

    pub fn eql(self: *const TypeProvider, a: TypeRef, b: TypeRef) bool {
        _ = self;
        return a == b;
    }

    pub fn isNumeric(self: *const TypeProvider, ref: TypeRef) bool {
        return switch (self.spec(ref)) {
            .int, .uint, .double => true,
            else => false,
        };
    }

    pub fn isSimpleComparable(self: *const TypeProvider, ref: TypeRef) bool {
        return switch (self.spec(ref)) {
            .bool, .int, .uint, .double, .string, .bytes => true,
            .message => |name| std.mem.eql(u8, name, "google.protobuf.Timestamp") or
                std.mem.eql(u8, name, "google.protobuf.Duration"),
            else => false,
        };
    }

    pub fn isTimestampType(self: *const TypeProvider, ref: TypeRef) bool {
        return switch (self.spec(ref)) {
            .message => |name| std.mem.eql(u8, name, "google.protobuf.Timestamp"),
            else => false,
        };
    }

    pub fn isDurationType(self: *const TypeProvider, ref: TypeRef) bool {
        return switch (self.spec(ref)) {
            .message => |name| std.mem.eql(u8, name, "google.protobuf.Duration"),
            else => false,
        };
    }

    pub fn isHostScalarType(self: *const TypeProvider, ref: TypeRef) bool {
        return switch (self.spec(ref)) {
            .host_scalar => true,
            else => false,
        };
    }

    pub fn isEnumType(self: *const TypeProvider, ref: TypeRef) bool {
        return switch (self.spec(ref)) {
            .enum_type => true,
            else => false,
        };
    }

    pub fn displayName(self: *const TypeProvider, ref: TypeRef) []const u8 {
        return switch (self.spec(ref)) {
            .dyn => "dyn",
            .null_type => "null_type",
            .bool => "bool",
            .int => "int",
            .uint => "uint",
            .double => "double",
            .string => "string",
            .bytes => "bytes",
            .type_type => "type",
            .list => "list",
            .map => "map",
            .abstract => |abstract_ty| abstract_ty.name,
            .wrapper => "wrapper",
            .enum_type => |n| n,
            .message => |n| n,
            .host_scalar => |n| n,
            .type_param => |n| n,
        };
    }

    /// Returns the type that `candidate` describes, and adds it when neither
    /// this provider nor a parent holds it. The slices of `candidate` are
    /// borrowed for the call.
    fn intern(self: *TypeProvider, candidate: TypeSpec) !TypeRef {
        return self.internAs(candidate, false);
    }

    /// `intern`. A `declared` type is one of a declaration, to which the limit
    /// on derived types does not apply.
    fn internAs(self: *TypeProvider, candidate: TypeSpec, declared: bool) !TypeRef {
        const key = TypeKey.of(candidate);
        const missing = switch (self.index.find(TypeKeys{ .provider = self }, key)) {
            .item => |existing| return @fromBackingInt(@intCast(existing)),
            .missing => |position| position,
        };
        if (self.parent) |parent| {
            // A parent may have grown after `extend`. Those entries are not ours.
            if (parent.findBelow(key, self.parent_len)) |existing| return existing;
        }

        var extent = self.extentOfNew(candidate);
        if (self.bounded and !declared and (extent.depth > max_derived_type_depth or extent.size > max_derived_type_size)) {
            return self.builtins.dyn_type;
        }
        extent.declared = declared;

        errdefer self.alloc_failed = true;
        const owned = try dupeSpec(self.allocator, candidate);
        errdefer freeSpec(self.allocator, owned);
        const idx: u31 = @intCast(self.len());
        try self.items.append(self.allocator, .{ .spec = owned, .extent = extent });
        errdefer self.items.len -= 1;
        // `key` borrows the slices of `candidate`, which equal those of `owned`.
        try self.index.insert(self.allocator, key, missing, idx);
        return @fromBackingInt(@intCast(idx));
    }

    fn extentOfNew(self: *const TypeProvider, candidate: TypeSpec) Extent {
        var extent: Extent = .{ .depth = 1, .size = 1 };
        switch (candidate) {
            .list, .wrapper => |child| extent.add(self.extentOf(child)),
            .map => |m| {
                extent.add(self.extentOf(m.key));
                extent.add(self.extentOf(m.value));
            },
            .abstract => |abstract_ty| for (abstract_ty.params) |param| extent.add(self.extentOf(param)),
            .dyn => extent.holds_dyn = true,
            .type_param => extent.holds_param = true,
            .message => |name| if (wellKnownValues(name)) |values| {
                extent.holds_replaced = values != .timestamp and values != .duration;
            },
            else => {},
        }
        return extent;
    }

    fn extentOf(self: *const TypeProvider, ref: TypeRef) Extent {
        const idx = @backingInt(ref);
        if (self.parent) |parent| {
            if (idx < self.parent_len) return parent.extentOf(ref);
            return self.items.at(idx - self.parent_len).extent;
        }
        return self.items.at(idx).extent;
    }

    /// The type of `key` among the first `limit` types of this provider and its
    /// parents.
    fn findBelow(self: *const TypeProvider, key: TypeKey, limit: u32) ?TypeRef {
        {
            self.acquire();
            defer self.release();
            switch (self.index.find(TypeKeys{ .provider = self }, key)) {
                .item => |idx| if (idx < limit) return @fromBackingInt(@intCast(idx)),
                .missing => {},
            }
        }
        const parent = self.parent orelse return null;
        return parent.findBelow(key, @min(limit, self.parent_len));
    }

    /// Returns the type of this provider that equals `ref` of `overlay`, a
    /// provider that `extend` made from this one.
    pub fn adopt(self: *TypeProvider, overlay: *const TypeProvider, ref: TypeRef) !TypeRef {
        std.debug.assert(overlay.parent == self);
        self.acquire();
        defer self.release();
        return self.copyType(overlay, overlay.parent_len, ref);
    }

    /// Returns the type of this provider that equals `ref` of `owner`, this
    /// provider or one that it extends.
    pub fn import(self: *TypeProvider, owner: *const TypeProvider, ref: TypeRef) error{OutOfMemory}!TypeRef {
        errdefer self.alloc_failed = true;
        return self.copyType(owner, self.sharedWith(owner), ref);
    }

    /// The type that a compile has for the declared type `ref` of `owner`,
    /// this provider or one that it extends: each well-known message in it is
    /// the type of its values. A declaration keeps the message, whose name
    /// says how a field is encoded.
    pub fn compiledType(self: *TypeProvider, owner: *const TypeProvider, ref: TypeRef) error{OutOfMemory}!TypeRef {
        return self.valuesOf(try self.import(owner, ref));
    }

    fn valuesOf(self: *TypeProvider, ref: TypeRef) error{OutOfMemory}!TypeRef {
        if (!self.holdsReplaced(ref)) return ref;
        const b = self.builtins;
        const out: TypeSpec = switch (self.spec(ref)) {
            .message => |name| switch (wellKnownValues(name).?) {
                .dyn => return b.dyn_type,
                .null_type => return b.null_type,
                .map => .{ .map = .{ .key = b.string_type, .value = b.dyn_type } },
                .list => .{ .list = b.dyn_type },
                .bool => .{ .wrapper = b.bool_type },
                .bytes => .{ .wrapper = b.bytes_type },
                .double => .{ .wrapper = b.double_type },
                .int => .{ .wrapper = b.int_type },
                .uint => .{ .wrapper = b.uint_type },
                .string => .{ .wrapper = b.string_type },
                .timestamp, .duration => unreachable,
            },
            .list => |child| .{ .list = try self.valuesOf(child) },
            .wrapper => |inner| .{ .wrapper = try self.valuesOf(inner) },
            .map => |m| .{ .map = .{ .key = try self.valuesOf(m.key), .value = try self.valuesOf(m.value) } },
            .abstract => |abstract_ty| {
                const params = try self.allocator.alloc(TypeRef, abstract_ty.params.len);
                defer self.allocator.free(params);
                for (params, abstract_ty.params) |*out, param| out.* = try self.valuesOf(param);
                return self.internAs(.{ .abstract = .{ .name = abstract_ty.name, .params = params } }, true);
            },
            else => unreachable,
        };
        return self.internAs(out, true);
    }

    /// The type of this provider that equals `ref` of `source`. A number below
    /// `shared` is the same type in both.
    fn copyType(self: *TypeProvider, source: *const TypeProvider, shared: u32, ref: TypeRef) error{OutOfMemory}!TypeRef {
        if (@backingInt(ref) < shared) return ref;
        const copied: TypeSpec = switch (source.spec(ref)) {
            .list => |child| .{ .list = try self.copyType(source, shared, child) },
            .wrapper => |inner| .{ .wrapper = try self.copyType(source, shared, inner) },
            .map => |m| .{ .map = .{
                .key = try self.copyType(source, shared, m.key),
                .value = try self.copyType(source, shared, m.value),
            } },
            .abstract => |abstract_ty| {
                const params = try self.allocator.alloc(TypeRef, abstract_ty.params.len);
                defer self.allocator.free(params);
                for (params, abstract_ty.params) |*out, param| out.* = try self.copyType(source, shared, param);
                return self.internAs(.{ .abstract = .{ .name = abstract_ty.name, .params = params } }, true);
            },
            else => |leaf| leaf,
        };
        return self.internAs(copied, true);
    }

    fn len(self: *const TypeProvider) u32 {
        return self.parent_len + self.items.len;
    }

    // ---- Message management ------------------------------------------------

    pub fn defineMessage(self: *TypeProvider, name: []const u8, fields: []const ObjectField) !TypeRef {
        const ty = try self.addMessage(name);
        for (fields) |f| {
            const field_ty = try f.type.resolve(self);
            try self.addMessageField(name, f.name, field_ty);
        }
        return ty;
    }

    pub fn addMessage(self: *TypeProvider, name: []const u8) !TypeRef {
        return self.addMessageWithKind(name, .plain);
    }

    pub fn addMessageWithKind(self: *TypeProvider, name: []const u8, kind: schema.MessageKind) !TypeRef {
        if (self.message_index.contains(name)) {
            return self.messageOf(name);
        }
        if (self.parent) |parent| {
            if (parent.findMessage(name)) |found| {
                try self.cloneMessageDecl(found);
                return self.messageOf(name);
            }
        }
        const ty = try self.messageOf(name);
        var decl = try schema.MessageDecl.init(self.allocator, name, kind, ty);
        errdefer decl.deinit();
        try self.insertDecl(&self.messages, &self.message_index, decl);
        return ty;
    }

    /// Adds `decl`, a message or an enum whose name `index` does not hold, and
    /// takes ownership of it when it succeeds. Nothing can fail after the index
    /// holds the name.
    fn insertDecl(
        self: *TypeProvider,
        list: anytype,
        index: *std.StringHashMapUnmanaged(u32),
        decl: anytype,
    ) !void {
        try list.ensureUnusedCapacity(self.allocator, 1);
        try index.put(self.allocator, decl.name, @intCast(list.items.len));
        list.appendAssumeCapacity(decl);
    }

    pub fn addMessageField(self: *TypeProvider, message_name: []const u8, field_name: []const u8, ty: TypeRef) !void {
        return self.addProtobufFieldWithOptions(
            message_name,
            field_name,
            0,
            ty,
            try self.defaultFieldEncoding(ty),
            .explicit,
            null,
        );
    }

    pub fn addProtobufField(
        self: *TypeProvider,
        message_name: []const u8,
        field_name: []const u8,
        number: u32,
        ty: TypeRef,
        encoding: schema.FieldEncoding,
    ) !void {
        return self.addProtobufFieldWithOptions(
            message_name,
            field_name,
            number,
            ty,
            encoding,
            inferDefaultProtobufPresence(encoding),
            null,
        );
    }

    pub fn addProtobufFieldWithPresence(
        self: *TypeProvider,
        message_name: []const u8,
        field_name: []const u8,
        number: u32,
        ty: TypeRef,
        encoding: schema.FieldEncoding,
        presence: schema.FieldPresence,
    ) !void {
        return self.addProtobufFieldWithOptions(
            message_name,
            field_name,
            number,
            ty,
            encoding,
            presence,
            null,
        );
    }

    pub fn addProtobufFieldWithOptions(
        self: *TypeProvider,
        message_name: []const u8,
        field_name: []const u8,
        number: u32,
        ty: TypeRef,
        encoding: schema.FieldEncoding,
        presence: schema.FieldPresence,
        default_value: ?schema.FieldDefault,
    ) !void {
        const idx = self.message_index.get(message_name) orelse {
            _ = try self.addMessage(message_name);
            return self.addProtobufFieldWithOptions(message_name, field_name, number, ty, encoding, presence, default_value);
        };
        try self.messages.items[idx].addFieldWithDefault(field_name, number, ty, encoding, presence, default_value);
    }

    /// The types of the fields are numbers of the provider that holds the
    /// message, which is this one or one that it extends.
    pub fn lookupMessage(self: *const TypeProvider, name: []const u8) ?*const schema.MessageDecl {
        return if (self.findMessage(name)) |found| found.decl else null;
    }

    pub fn findMessage(self: *const TypeProvider, name: []const u8) ?Declared(*const schema.MessageDecl) {
        if (self.message_index.get(name)) |idx| return .{ .types = self, .decl = &self.messages.items[idx] };
        return if (self.parent) |parent| parent.findMessage(name) else null;
    }

    fn cloneMessageDecl(self: *TypeProvider, found: Declared(*const schema.MessageDecl)) !void {
        const source = found.decl;
        const ty = try self.messageOf(source.name);
        var decl = try schema.MessageDecl.init(self.allocator, source.name, source.kind, ty);
        errdefer decl.deinit();
        for (source.fields.items) |field| {
            try decl.addFieldWithDefault(
                field.name,
                field.number,
                try self.import(found.types, field.ty),
                field.encoding,
                field.presence,
                field.default_value,
            );
        }
        try self.insertDecl(&self.messages, &self.message_index, decl);
    }

    // ---- Enum management ---------------------------------------------------

    pub fn addEnum(self: *TypeProvider, name: []const u8) !TypeRef {
        if (self.enum_index.contains(name)) {
            return self.enumOf(name);
        }
        if (self.parent) |parent| {
            if (parent.lookupEnum(name)) |enum_decl| {
                try self.cloneEnumDecl(enum_decl);
                return self.enumOf(name);
            }
        }

        var decl = try self.initEnum(name);
        errdefer decl.deinit();
        try self.insertDecl(&self.enums, &self.enum_index, decl);
        return decl.ty;
    }

    fn initEnum(self: *TypeProvider, name: []const u8) !EnumDecl {
        const ty = try self.enumOf(name);
        return .{
            .allocator = self.allocator,
            .name = try self.allocator.dupe(u8, name),
            .ty = ty,
        };
    }

    /// The type of the enum is a number of the provider that holds it.
    pub fn lookupEnum(self: *const TypeProvider, name: []const u8) ?*const EnumDecl {
        return if (self.findEnum(name)) |found| found.decl else null;
    }

    pub fn findEnum(self: *const TypeProvider, name: []const u8) ?Declared(*const EnumDecl) {
        if (self.enum_index.get(name)) |idx| return .{ .types = self, .decl = &self.enums.items[idx] };
        return if (self.parent) |parent| parent.findEnum(name) else null;
    }

    fn cloneEnumDecl(self: *TypeProvider, source: *const EnumDecl) !void {
        var decl = try self.initEnum(source.name);
        errdefer decl.deinit();
        for (source.values.items) |value_decl| {
            try decl.addValue(value_decl.name, value_decl.value);
        }
        try self.insertDecl(&self.enums, &self.enum_index, decl);
    }

    // ---- TypeBuilder -------------------------------------------------------

    pub const TypeBuilder = struct {
        provider: *TypeProvider,
        message_name: []const u8,

        pub fn field(self_builder: *TypeBuilder, name: []const u8, ty: TypeRef) !void {
            try self_builder.provider.addMessageField(self_builder.message_name, name, ty);
        }

        pub fn ref(self_builder: *const TypeBuilder) TypeRef {
            return self_builder.provider.messageOf(self_builder.message_name) catch unreachable;
        }
    };

    pub fn define(self: *TypeProvider, name: []const u8) !TypeBuilder {
        _ = try self.addMessage(name);
        return .{ .provider = self, .message_name = name };
    }

    // ---- remove ------------------------------------------------------------

    pub fn remove(self: *TypeProvider, name: []const u8) void {
        _ = self.message_index.remove(name);
    }

    // ---- helpers -----------------------------------------------------------

    fn defaultFieldEncoding(self: *const TypeProvider, ty: TypeRef) error{UnsupportedSchemaType}!schema.FieldEncoding {
        return switch (self.spec(ty)) {
            .bool => .{ .singular = .{ .scalar = .bool } },
            .int => .{ .singular = .{ .scalar = .int64 } },
            .uint => .{ .singular = .{ .scalar = .uint64 } },
            .double => .{ .singular = .{ .scalar = .double } },
            .string => .{ .singular = .{ .scalar = .string } },
            .bytes => .{ .singular = .{ .scalar = .bytes } },
            .message => |name_str| .{ .singular = .{ .message = name_str } },
            .list => |elem| .{ .repeated = .{ .element = try self.defaultElementEncoding(elem) } },
            .map => |pair| .{ .map = .{
                .key = switch (self.spec(pair.key)) {
                    .bool => .bool,
                    .int => .int64,
                    .uint => .uint64,
                    .string => .string,
                    else => return error.UnsupportedSchemaType,
                },
                .value = try self.defaultElementEncoding(pair.value),
            } },
            else => error.UnsupportedSchemaType,
        };
    }

    /// The encoding of an element of a list or map field, which is no list or
    /// map itself.
    fn defaultElementEncoding(self: *const TypeProvider, ty: TypeRef) error{UnsupportedSchemaType}!schema.ProtoValueType {
        return switch (self.spec(ty)) {
            .list, .map => error.UnsupportedSchemaType,
            else => (try self.defaultFieldEncoding(ty)).singular,
        };
    }
};

fn inferDefaultProtobufPresence(encoding: schema.FieldEncoding) schema.FieldPresence {
    return switch (encoding) {
        .singular => |value_ty| switch (value_ty) {
            .message => .explicit,
            .scalar => .implicit,
        },
        .repeated, .map => .implicit,
    };
}

/// The names that stand for a type without a declaration.
pub const BuiltinTypeName = enum { bool, bytes, double, int, list, map, null_type, string, type, uint };

pub fn isBuiltinTypeDenotation(name: []const u8) bool {
    return std.meta.stringToEnum(BuiltinTypeName, name) != null;
}

fn dupeSpec(allocator: std.mem.Allocator, source: TypeSpec) !TypeSpec {
    return switch (source) {
        .abstract => |abstract_ty| blk: {
            const name = try allocator.dupe(u8, abstract_ty.name);
            errdefer allocator.free(name);
            break :blk .{ .abstract = .{ .name = name, .params = try allocator.dupe(TypeRef, abstract_ty.params) } };
        },
        .enum_type => |text| .{ .enum_type = try allocator.dupe(u8, text) },
        .message => |text| .{ .message = try allocator.dupe(u8, text) },
        .host_scalar => |text| .{ .host_scalar = try allocator.dupe(u8, text) },
        .type_param => |text| .{ .type_param = try allocator.dupe(u8, text) },
        else => source,
    };
}

fn freeSpec(allocator: std.mem.Allocator, owned: TypeSpec) void {
    switch (owned) {
        .abstract => |abstract_ty| {
            allocator.free(abstract_ty.name);
            allocator.free(abstract_ty.params);
        },
        .enum_type, .message, .host_scalar, .type_param => |text| allocator.free(text),
        else => {},
    }
}

/// How deep a type nests, and how many types it holds, itself included.
const Extent = struct {
    depth: u32,
    size: u32,
    /// Whether the type came from a declaration by `import`.
    declared: bool = false,
    holds_dyn: bool = false,
    holds_param: bool = false,
    holds_replaced: bool = false,

    fn add(self: *Extent, child: Extent) void {
        self.holds_dyn = self.holds_dyn or child.holds_dyn;
        self.holds_param = self.holds_param or child.holds_param;
        self.holds_replaced = self.holds_replaced or child.holds_replaced;
        self.depth = @max(self.depth, child.depth +| 1);
        self.size +|= child.size;
    }
};

/// The bytes of a type: its tag, then the references of its children as four
/// bytes each, then its name. An abstract type puts the count of its
/// parameters before them. Two types are equal when their bytes are.
const TypeKey = struct {
    head: [9]u8,
    head_len: u8 = 1,
    params: []const u8 = &.{},
    name: []const u8 = &.{},

    /// The key borrows the slices of `ty_spec`.
    fn of(ty_spec: TypeSpec) TypeKey {
        var key: TypeKey = .{ .head = undefined };
        key.head[0] = @backingInt(ty_spec);
        switch (ty_spec) {
            .dyn, .null_type, .bool, .int, .uint, .double, .string, .bytes, .type_type => {},
            .list, .wrapper => |child| key.append(@backingInt(child)),
            .map => |m| {
                key.append(@backingInt(m.key));
                key.append(@backingInt(m.value));
            },
            .abstract => |abstract_ty| {
                key.append(@intCast(abstract_ty.params.len));
                key.params = std.mem.sliceAsBytes(abstract_ty.params);
                key.name = abstract_ty.name;
            },
            .enum_type, .message, .host_scalar, .type_param => |text| key.name = text,
        }
        return key;
    }

    fn append(self: *TypeKey, number: u32) void {
        std.mem.writeInt(u32, self.head[self.head_len..][0..4], number, .little);
        self.head_len += 4;
    }

    pub fn byte(self: TypeKey, i: u32) ?u8 {
        if (i < self.head_len) return self.head[i];
        const in_params = i - self.head_len;
        if (in_params < self.params.len) return self.params[in_params];
        const in_name = in_params - self.params.len;
        return if (in_name < self.name.len) self.name[in_name] else null;
    }
};

/// The keys of the types that an index of `provider` holds.
const TypeKeys = struct {
    provider: *const TypeProvider,

    pub fn key(self: TypeKeys, id: u32) TypeKey {
        return TypeKey.of(self.provider.spec(@fromBackingInt(@intCast(id))));
    }
};

test "a named or composite type is interned and keeps its parts" {
    var arena = try TypeProvider.init(std.testing.allocator);
    defer arena.deinit();
    const b = arena.builtins;

    const Made = struct { TypeRef, TypeRef, TypeRef };
    // Twice from the same parts, then once from other parts.
    for ([_]Made{
        .{ try arena.listOf(b.string_type), try arena.listOf(b.string_type), try arena.listOf(b.int_type) },
        .{ try arena.mapOf(b.string_type, b.int_type), try arena.mapOf(b.string_type, b.int_type), try arena.mapOf(b.string_type, b.bool_type) },
        .{ try arena.messageOf("foo.Bar"), try arena.messageOf("foo.Bar"), try arena.messageOf("foo.Baz") },
        .{ try arena.enumOf("my.Enum"), try arena.enumOf("my.Enum"), try arena.messageOf("my.Enum") },
        .{ try arena.abstractOf("vector"), try arena.abstractOf("vector"), try arena.abstractOfParams("vector", &.{b.int_type}) },
        .{ try arena.wrapperOf(b.bool_type), try arena.wrapperOf(b.bool_type), try arena.wrapperOf(b.int_type) },
        .{ try arena.hostScalarOf("MyHost"), try arena.hostScalarOf("MyHost"), try arena.hostScalarOf("Other") },
        .{ try arena.typeParamOf("T"), try arena.typeParamOf("T"), try arena.typeParamOf("U") },
    }) |made| {
        try std.testing.expectEqual(made[0], made[1]);
        try std.testing.expect(made[0] != made[2]);
    }

    try std.testing.expectEqualStrings("foo.Bar", arena.spec(try arena.messageOf("foo.Bar")).message);
    try std.testing.expectEqualStrings("my.Enum", arena.spec(try arena.enumOf("my.Enum")).enum_type);
    try std.testing.expect(arena.isEnumType(try arena.enumOf("my.Enum")));
    try std.testing.expect(!arena.isEnumType(b.int_type));
    try std.testing.expect(arena.isHostScalarType(try arena.hostScalarOf("MyHost")));
    try std.testing.expectEqualStrings("T", arena.spec(try arena.typeParamOf("T")).type_param);
    try std.testing.expectEqual(b.bool_type, arena.spec(try arena.wrapperOf(b.bool_type)).wrapper);
    try std.testing.expectEqualStrings("vector", arena.spec(try arena.abstractOf("vector")).abstract.name);
    try std.testing.expectEqual(0, arena.spec(try arena.abstractOf("vector")).abstract.params.len);
    try std.testing.expectEqual(1, arena.spec(try arena.abstractOfParams("vector", &.{b.int_type})).abstract.params.len);
    try std.testing.expectEqual(b.int_type, arena.optionalInner(try arena.optionalOf(b.int_type)).?);
    try std.testing.expectEqual(null, arena.optionalInner(b.int_type));
}

test "a type has a display name, and some names denote one without a declaration" {
    var arena = try TypeProvider.init(std.testing.allocator);
    defer arena.deinit();
    const b = arena.builtins;

    // A type's name stands for it without a declaration, except for these.
    try std.testing.expect(isBuiltinTypeDenotation("int"));
    try std.testing.expect(!isBuiltinTypeDenotation("dyn"));
    try std.testing.expect(!isBuiltinTypeDenotation("timestamp"));

    for ([_]struct { TypeRef, []const u8 }{
        .{ b.dyn_type, "dyn" },
        .{ b.null_type, "null_type" },
        .{ b.bool_type, "bool" },
        .{ b.int_type, "int" },
        .{ b.uint_type, "uint" },
        .{ b.double_type, "double" },
        .{ b.string_type, "string" },
        .{ b.bytes_type, "bytes" },
        .{ b.type_type, "type" },
        .{ b.timestamp_type, "google.protobuf.Timestamp" },
        .{ b.duration_type, "google.protobuf.Duration" },
        .{ try arena.listOf(b.int_type), "list" },
        .{ try arena.messageOf("example.Foo"), "example.Foo" },
        .{ try arena.hostScalarOf("MyHost"), "MyHost" },
    }) |case| try std.testing.expectEqualStrings(case[1], arena.displayName(case[0]));
}

test "type arena extend shares parent entries and appends local tail" {
    var base = try TypeProvider.init(std.testing.allocator);
    defer base.deinit();

    const base_list = try base.listOf(base.builtins.int_type);

    var child = base.extend(std.testing.allocator);
    defer child.deinit();

    try std.testing.expectEqual(@as(usize, 0), child.items.len);
    try std.testing.expectEqual(base_list, try child.listOf(child.builtins.int_type));
    try std.testing.expectEqual(@as(usize, 0), child.items.len);

    const child_list = try child.listOf(child.builtins.string_type);
    try std.testing.expect(child_list != base_list);
    try std.testing.expectEqual(child_list, try child.listOf(child.builtins.string_type));
    try std.testing.expectEqual(@as(usize, 1), child.items.len);
}

test "type classification predicates" {
    var arena = try TypeProvider.init(std.testing.allocator);
    defer arena.deinit();

    const b = arena.builtins;

    // isNumeric
    const numeric_yes = [_]TypeRef{ b.int_type, b.uint_type, b.double_type };
    const numeric_no = [_]TypeRef{ b.string_type, b.bool_type, b.bytes_type, b.null_type, b.dyn_type };
    for (numeric_yes) |ty| try std.testing.expect(arena.isNumeric(ty));
    for (numeric_no) |ty| try std.testing.expect(!arena.isNumeric(ty));

    // isSimpleComparable
    const comparable_yes = [_]TypeRef{
        b.bool_type,   b.int_type,   b.uint_type,      b.double_type,
        b.string_type, b.bytes_type, b.timestamp_type, b.duration_type,
    };
    const comparable_no = [_]TypeRef{ b.dyn_type, b.null_type };
    for (comparable_yes) |ty| try std.testing.expect(arena.isSimpleComparable(ty));
    for (comparable_no) |ty| try std.testing.expect(!arena.isSimpleComparable(ty));

    // isTimestampType / isDurationType
    try std.testing.expect(arena.isTimestampType(b.timestamp_type));
    try std.testing.expect(!arena.isTimestampType(b.duration_type));
    try std.testing.expect(arena.isDurationType(b.duration_type));
    try std.testing.expect(!arena.isDurationType(b.timestamp_type));
}

test "extended provider does not see entries that its parent adds later" {
    var base = try TypeProvider.init(std.testing.allocator);
    defer base.deinit();
    var child = base.extend(std.testing.allocator);
    defer child.deinit();

    const in_child = try child.listOf(child.builtins.string_type);
    const in_base = try base.listOf(base.builtins.int_type);
    // `in_base` took the index that `in_child` has in the child.
    try std.testing.expectEqual(in_child, in_base);
    const own = try child.listOf(child.builtins.int_type);
    try std.testing.expect(own != in_base);
    try std.testing.expectEqual(child.builtins.int_type, child.spec(own).list);
}

fn addEnumAndDeinit(allocator: std.mem.Allocator) !void {
    var provider = try TypeProvider.init(allocator);
    defer provider.deinit();
    _ = try provider.addEnum("test.Color");
}

fn cloneEnumAndDeinit(allocator: std.mem.Allocator, parent: *const TypeProvider) !void {
    var child = parent.extend(allocator);
    defer child.deinit();
    _ = try child.addEnum("test.Color");
}

fn addMessageAndDeinit(allocator: std.mem.Allocator) !void {
    var provider = try TypeProvider.init(allocator);
    defer provider.deinit();
    _ = try provider.addMessageWithKind("test.Account", .plain);
}

fn cloneMessageAndDeinit(allocator: std.mem.Allocator, parent: *const TypeProvider) !void {
    var child = parent.extend(allocator);
    defer child.deinit();
    _ = try child.addMessageWithKind("test.Account", .plain);
}

test "a new or cloned enum or message keeps one owner when an allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, addEnumAndDeinit, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, addMessageAndDeinit, .{});

    var parent = try TypeProvider.init(std.testing.allocator);
    defer parent.deinit();
    _ = try parent.addEnum("test.Color");
    try parent.enums.items[0].addValue("RED", 0);
    try parent.enums.items[0].addValue("GREEN", 1);
    try parent.addMessageField("test.Account", "name", parent.builtins.string_type);
    try parent.addProtobufFieldWithOptions("test.Account", "owner", 2, try parent.messageOf("test.User"), .{
        .singular = .{ .message = "test.User" },
    }, .explicit, null);

    try std.testing.checkAllAllocationFailures(std.testing.allocator, cloneEnumAndDeinit, .{&parent});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, cloneMessageAndDeinit, .{&parent});
}
