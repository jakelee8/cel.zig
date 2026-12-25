const std = @import("std");
const span = @import("span.zig");
const strings = @import("string_table.zig");

pub const Index = enum(u32) { _ };

pub const UnaryOp = enum {
    logical_not,
    negate,
};

pub const BinaryOp = enum {
    logical_or,
    logical_and,
    less,
    less_equal,
    greater,
    greater_equal,
    equal,
    not_equal,
    in_set,
    add,
    subtract,
    multiply,
    divide,
    remainder,
};

pub const Range = struct {
    start: u32,
    len: u32,
};

/// The name of an identifier or of a function. A dotted name of either is a
/// select or a receiver call.
pub const Name = struct {
    /// Whether a leading dot names it from the root.
    absolute: bool,
    id: strings.StringTable.NameId,
};

/// The name of a message, whose segments are joined by dots.
pub const MessageName = struct {
    /// Whether a leading dot names it from the root.
    absolute: bool,
    first: strings.StringTable.NameId,
    /// The other segments, in `Ast.name_segments`.
    rest: Range,
};

pub const Unary = struct {
    op: UnaryOp,
    expr: Index,
};

pub const Binary = struct {
    op: BinaryOp,
    left: Index,
    right: Index,
};

pub const Conditional = struct {
    condition: Index,
    then_expr: Index,
    else_expr: Index,
};

pub const Call = struct {
    name: Name,
    args: Range,
};

pub const ReceiverCall = struct {
    target: Index,
    name: strings.StringTable.NameId,
    args: Range,
};

pub const Select = struct {
    target: Index,
    field: strings.StringTable.NameId,
    optional: bool,
};

pub const IndexAccess = struct {
    target: Index,
    index: Index,
    optional: bool,
};

pub const ListItem = struct {
    optional: bool,
    value: Index,
};

pub const MapEntry = struct {
    optional: bool,
    key: Index,
    value: Index,
};

pub const FieldInit = struct {
    optional: bool,
    name: strings.StringTable.NameId,
    value: Index,
};

pub const MessageInit = struct {
    name: MessageName,
    fields: Range,
};

/// Each double but NaN, which no literal spells. An infinity is `1e999`.
pub const Double = enum(u64) {
    _,

    /// Null for NaN.
    pub fn of(number: f64) ?Double {
        return if (std.math.isNan(number)) null else @fromBackingInt(@as(u64, @bitCast(number)));
    }

    pub fn value(self: Double) f64 {
        return @bitCast(@backingInt(self));
    }
};

pub const Data = union(enum) {
    ident: Name,
    literal_int: i64,
    literal_uint: u64,
    literal_double: Double,
    literal_string: strings.StringTable.TextId,
    literal_bytes: strings.StringTable.Id,
    literal_bool: bool,
    literal_null: void,
    unary: Unary,
    binary: Binary,
    conditional: Conditional,
    list: Range,
    map: Range,
    message: MessageInit,
    call: Call,
    receiver_call: ReceiverCall,
    select: Select,
    index: IndexAccess,
};

pub const Tag = std.meta.Tag(Data);

pub const Node = struct {
    where: span.Span,
    data: Data,

    pub fn tag(self: Node) Tag {
        return std.meta.activeTag(self.data);
    }
};

pub const Ast = struct {
    allocator: std.mem.Allocator,
    strings: strings.StringTable = .{},
    nodes: std.ArrayListUnmanaged(Node) = .empty,
    expr_ranges: std.ArrayListUnmanaged(Index) = .empty,
    list_items: std.ArrayListUnmanaged(ListItem) = .empty,
    map_entries: std.ArrayListUnmanaged(MapEntry) = .empty,
    field_inits: std.ArrayListUnmanaged(FieldInit) = .empty,
    name_segments: std.ArrayListUnmanaged(strings.StringTable.NameId) = .empty,
    root: ?Index = null,

    pub fn init(allocator: std.mem.Allocator) Ast {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Ast) void {
        self.strings.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
        self.expr_ranges.deinit(self.allocator);
        self.list_items.deinit(self.allocator);
        self.map_entries.deinit(self.allocator);
        self.field_inits.deinit(self.allocator);
        self.name_segments.deinit(self.allocator);
    }

    pub fn addNode(self: *Ast, value: Node) !Index {
        const idx: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.allocator, value);
        return @fromBackingInt(@intCast(idx));
    }

    pub fn node(self: *const Ast, index: Index) Node {
        return self.nodes.items[@backingInt(index)];
    }

    /// The children of a node, in source order.
    pub fn children(self: *const Ast, index: Index) Children {
        return .{ .tree = self, .data = self.node(index).data };
    }

    pub const Children = struct {
        tree: *const Ast,
        data: Data,
        at: u32 = 0,

        pub fn next(self: *Children) ?Index {
            const tree = self.tree;
            const i = self.at;
            self.at += 1;
            return switch (self.data) {
                .ident, .literal_int, .literal_uint, .literal_double, .literal_string, .literal_bytes, .literal_bool, .literal_null => null,
                .unary => |unary| if (i == 0) unary.expr else null,
                .binary => |binary| switch (i) {
                    0 => binary.left,
                    1 => binary.right,
                    else => null,
                },
                .conditional => |c| switch (i) {
                    0 => c.condition,
                    1 => c.then_expr,
                    2 => c.else_expr,
                    else => null,
                },
                .list => |range| if (i < range.len) tree.list_items.items[range.start + i].value else null,
                // Each entry is two children.
                .map => |range| if (i / 2 < range.len) blk: {
                    const entry = tree.map_entries.items[range.start + i / 2];
                    break :blk if (i % 2 == 0) entry.key else entry.value;
                } else null,
                .message => |msg| if (i < msg.fields.len) tree.field_inits.items[msg.fields.start + i].value else null,
                .call => |call| if (i < call.args.len) tree.expr_ranges.items[call.args.start + i] else null,
                .receiver_call => |call| if (i == 0)
                    call.target
                else if (i <= call.args.len)
                    tree.expr_ranges.items[call.args.start + i - 1]
                else
                    null,
                .select => |select| if (i == 0) select.target else null,
                .index => |access| switch (i) {
                    0 => access.target,
                    1 => access.index,
                    else => null,
                },
            };
        }
    };

    pub fn appendExprRange(self: *Ast, values: []const Index) !Range {
        const start: u32 = @intCast(self.expr_ranges.items.len);
        try self.expr_ranges.appendSlice(self.allocator, values);
        return .{
            .start = start,
            .len = @intCast(values.len),
        };
    }

    pub fn appendListItems(self: *Ast, values: []const ListItem) !Range {
        const start: u32 = @intCast(self.list_items.items.len);
        try self.list_items.appendSlice(self.allocator, values);
        return .{
            .start = start,
            .len = @intCast(values.len),
        };
    }

    pub fn appendMapEntries(self: *Ast, values: []const MapEntry) !Range {
        const start: u32 = @intCast(self.map_entries.items.len);
        try self.map_entries.appendSlice(self.allocator, values);
        return .{
            .start = start,
            .len = @intCast(values.len),
        };
    }

    pub fn appendFieldInits(self: *Ast, values: []const FieldInit) !Range {
        const start: u32 = @intCast(self.field_inits.items.len);
        try self.field_inits.appendSlice(self.allocator, values);
        return .{
            .start = start,
            .len = @intCast(values.len),
        };
    }

    pub fn appendMessageName(
        self: *Ast,
        absolute: bool,
        first: strings.StringTable.NameId,
        rest: []const strings.StringTable.NameId,
    ) !MessageName {
        const start: u32 = @intCast(self.name_segments.items.len);
        try self.name_segments.appendSlice(self.allocator, rest);
        return .{
            .absolute = absolute,
            .first = first,
            .rest = .{
                .start = start,
                .len = @intCast(rest.len),
            },
        };
    }

    /// The segments of `name` after the first.
    pub fn restOf(self: *const Ast, name: MessageName) []const strings.StringTable.NameId {
        return self.name_segments.items[name.rest.start..][0..name.rest.len];
    }
};

test "a Double is each double but NaN" {
    for ([_]f64{ std.math.nan(f64), -std.math.nan(f64), std.math.snan(f64) }) |nan| {
        try std.testing.expectEqual(null, Double.of(nan));
    }
    for ([_]f64{ 0.0, -0.0, 1.5, std.math.floatTrueMin(f64), std.math.inf(f64), -std.math.inf(f64) }) |number| {
        const same: u64 = @bitCast(Double.of(number).?.value());
        try std.testing.expectEqual(@as(u64, @bitCast(number)), same);
    }
}
