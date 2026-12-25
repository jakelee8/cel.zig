//! What the enclosing macros bind at a node, as the checker, the unchecked
//! compiler, the evaluator and the static walk track it.

const std = @import("std");
const ast = @import("../parse/ast.zig");
const program = @import("program.zig");

const BindingRef = program.BindingRef;
const IterVar = program.IterVar;

/// The bindings in scope, each with a `T`. A name is bound by one macro and
/// found by a scan. A slot of `cel.block` is found by its place, so that a
/// block of many slots does not slow the lookup of any name or slot.
pub fn Scope(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const Name = struct { ref: BindingRef, val: T };

        /// Innermost last. Only an enclosing macro adds one, so the nesting
        /// limit of the parser bounds the length.
        names: std.ArrayListUnmanaged(Name) = .empty,
        /// The slots of every open `cel.block`, the innermost block's last.
        slots: std.ArrayListUnmanaged(T) = .empty,
        /// Where the slots of each open block start in `slots`.
        frames: std.ArrayListUnmanaged(usize) = .empty,

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.names.deinit(allocator);
            self.slots.deinit(allocator);
            self.frames.deinit(allocator);
        }

        pub fn clearRetainingCapacity(self: *Self) void {
            self.names.clearRetainingCapacity();
            self.slots.clearRetainingCapacity();
            self.frames.clearRetainingCapacity();
        }

        pub fn pushName(self: *Self, allocator: std.mem.Allocator, ref: BindingRef, val: T) std.mem.Allocator.Error!void {
            try self.names.append(allocator, .{ .ref = ref, .val = val });
        }

        pub fn popName(self: *Self) T {
            return self.names.pop().?.val;
        }

        /// What the innermost macro that binds `ref` bound to it.
        pub fn lookupName(self: *const Self, ref: BindingRef) ?T {
            var i = self.names.items.len;
            while (i > 0) {
                i -= 1;
                if (program.bindingRefEql(self.names.items[i].ref, ref)) return self.names.items[i].val;
            }
            return null;
        }

        /// Whether an enclosing macro binds the identifier.
        pub fn binds(self: *const Self, id: @FieldType(BindingRef, "ident")) bool {
            return self.lookupName(.{ .ident = id }) != null;
        }

        /// How many blocks are open.
        pub fn depth(self: *const Self) u32 {
            return @intCast(self.frames.items.len);
        }

        pub fn openFrame(self: *Self, allocator: std.mem.Allocator) std.mem.Allocator.Error!void {
            try self.frames.append(allocator, self.slots.items.len);
        }

        /// Adds the next slot of the innermost block. A slot is not in the
        /// scope while its value is computed, so it can only read earlier ones.
        pub fn appendSlot(self: *Self, allocator: std.mem.Allocator, val: T) std.mem.Allocator.Error!void {
            try self.slots.append(allocator, val);
        }

        /// The slots of the innermost block, for an owner that must free them
        /// before it closes the block.
        pub fn frameSlots(self: *Self) []T {
            return self.slots.items[self.frames.getLast()..];
        }

        pub fn closeFrame(self: *Self) void {
            self.slots.shrinkRetainingCapacity(self.frames.pop().?);
        }

        /// Slot `index` of the open block `frame`, counted from the outermost.
        pub fn slot(self: *const Self, frame: u32, index: u32) ?T {
            const frames = self.frames.items;
            if (frame >= frames.len) return null;
            const start = frames[frame];
            const end = if (frame + 1 < frames.len) frames[frame + 1] else self.slots.items.len;
            if (index >= end - start) return null;
            return self.slots.items[start + index];
        }
    };
}

/// The binding that the node names: an identifier of one segment, or
/// `cel.iterVar(depth, slot)`. Null when it names none.
pub fn bindingRefOf(tree: *const ast.Ast, index: ast.Index) ?BindingRef {
    return switch (tree.node(index).data) {
        .ident => if (simpleIdent(tree, index)) |id| .{ .ident = id } else null,
        .call => |call| {
            if (call.name.absolute or !spells(tree, call.name, "cel.iterVar")) return null;
            return .{ .iter_var = iterVarOf(tree, call.args) orelse return null };
        },
        .receiver_call => |call| {
            const target = simpleIdent(tree, call.target) orelse return null;
            if (!std.mem.eql(u8, tree.strings.getName(target), "cel")) return null;
            if (!std.mem.eql(u8, tree.strings.getName(call.name), "iterVar")) return null;
            return .{ .iter_var = iterVarOf(tree, call.args) orelse return null };
        },
        else => null,
    };
}

/// The name of a node that is a relative identifier of one segment.
pub fn simpleIdent(tree: *const ast.Ast, index: ast.Index) ?@FieldType(BindingRef, "ident") {
    return switch (tree.node(index).data) {
        .ident => |name_ref| if (name_ref.absolute or name_ref.segments.len != 1)
            null
        else
            tree.name_segments.items[name_ref.segments.start],
        else => null,
    };
}

/// Whether the segments of the name, joined by dots, are `text`.
fn spells(tree: *const ast.Ast, name_ref: ast.NameRef, text: []const u8) bool {
    var rest = text;
    for (tree.name_segments.items[name_ref.segments.start..][0..name_ref.segments.len], 0..) |id, i| {
        if (i != 0) {
            if (!std.mem.startsWith(u8, rest, ".")) return false;
            rest = rest[1..];
        }
        const segment = tree.strings.getName(id);
        if (!std.mem.startsWith(u8, rest, segment)) return false;
        rest = rest[segment.len..];
    }
    return rest.len == 0;
}

/// The arguments of `cel.iterVar`, two literals.
pub fn iterVarOf(tree: *const ast.Ast, args: ast.Range) ?IterVar {
    if (args.len != 2) return null;
    return .{
        .depth = u32Literal(tree, tree.expr_ranges.items[args.start]) orelse return null,
        .slot = u32Literal(tree, tree.expr_ranges.items[args.start + 1]) orelse return null,
    };
}

/// The value of an int literal that fits in a `u32`.
pub fn u32Literal(tree: *const ast.Ast, index: ast.Index) ?u32 {
    return switch (tree.node(index).data) {
        .literal_int => |v| std.math.cast(u32, v),
        else => null,
    };
}

test "a slot is found by its block and its place" {
    const allocator = std.testing.allocator;
    var scope: Scope(u8) = .{};
    defer scope.deinit(allocator);

    try std.testing.expectEqual(null, scope.slot(0, 0));
    try scope.openFrame(allocator);
    try scope.appendSlot(allocator, 1);
    try scope.appendSlot(allocator, 2);
    try scope.openFrame(allocator);
    try std.testing.expectEqual(null, scope.slot(1, 0));
    try scope.appendSlot(allocator, 3);

    try std.testing.expectEqual(2, scope.slot(0, 1));
    // The outer block ends where the inner one starts.
    try std.testing.expectEqual(null, scope.slot(0, 2));
    try std.testing.expectEqual(3, scope.slot(1, 0));
    try std.testing.expectEqual(null, scope.slot(2, 0));
    scope.closeFrame();
    try std.testing.expectEqual(null, scope.slot(1, 0));
    try std.testing.expectEqual(2, scope.slot(0, 1));
}
