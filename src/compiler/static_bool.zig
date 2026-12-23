//! What a rewrite of a program may assume without running it. A `Program`
//! keeps no node types, so the facts come from the tree and its resolutions.
//! The optimizer and the residual writer share them.

const std = @import("std");
const ast = @import("../parse/ast.zig");
const program_mod = @import("program.zig");
const strings = @import("../parse/string_table.zig");
const types = @import("../env/types.zig");
const value = @import("../env/value.zig");

const Program = program_mod.Program;

/// How the enclosing comprehension macros and `cel.bind` affect each node.
pub const Bindings = struct {
    /// Identifiers that an enclosing macro binds, and the arguments that
    /// name a binding.
    bound: std.DynamicBitSetUnmanaged = .{},
    /// Nodes that read a name from outside their own subtree: a binding of
    /// an enclosing macro or, with `variables`, a declared variable.
    open: std.DynamicBitSetUnmanaged = .{},

    /// `variables` also marks the reads of variables in `open`, which costs a
    /// lookup per name.
    pub fn init(allocator: std.mem.Allocator, program: *const Program, variables: bool) std.mem.Allocator.Error!Bindings {
        var self: Bindings = .{};
        errdefer self.deinit(allocator);
        self.bound = try .initEmpty(allocator, program.ast.nodes.items.len);
        self.open = try .initEmpty(allocator, program.ast.nodes.items.len);
        var walk: Walk = .{ .allocator = allocator, .program = program, .out = &self, .variables = variables };
        defer walk.names.deinit(allocator);
        defer walk.qualified.deinit(allocator);
        if (program.ast.root) |root| _ = try walk.node(root);
        return self;
    }

    pub fn deinit(self: *Bindings, allocator: std.mem.Allocator) void {
        self.bound.deinit(allocator);
        self.open.deinit(allocator);
    }

    pub fn binds(self: *const Bindings, index: ast.Index) bool {
        return self.bound.isSet(@backingInt(index));
    }

    /// Whether the subtree can be evaluated on its own.
    pub fn isClosed(self: *const Bindings, index: ast.Index) bool {
        return !self.open.isSet(@backingInt(index));
    }

    /// Records that the node at `source` now also stands at `index`.
    pub fn copy(self: *Bindings, index: ast.Index, source: ast.Index) void {
        self.bound.setValue(@backingInt(index), self.binds(source));
        self.open.setValue(@backingInt(index), !self.isClosed(source));
    }
};

/// The lowest scope position that a subtree reads: 0 for a variable, i + 1
/// for the binding at position i, `none` for neither.
const none = std.math.maxInt(usize);

const Walk = struct {
    allocator: std.mem.Allocator,
    program: *const Program,
    out: *Bindings,
    variables: bool,
    names: std.ArrayListUnmanaged(strings.StringTable.Id) = .empty,
    qualified: std.ArrayListUnmanaged(u8) = .empty,

    fn node(self: *Walk, index: ast.Index) std.mem.Allocator.Error!usize {
        const tree = &self.program.ast;
        const depth = self.names.items.len;
        const lowest: usize = switch (tree.node(index).data) {
            .literal_int,
            .literal_uint,
            .literal_double,
            .literal_string,
            .literal_bytes,
            .literal_bool,
            .literal_null,
            => none,
            .ident => |name_ref| try self.ident(index, name_ref),
            .unary => |u| try self.node(u.expr),
            .binary => |b| @min(try self.node(b.left), try self.node(b.right)),
            .conditional => |c| @min(
                try self.node(c.condition),
                @min(try self.node(c.then_expr), try self.node(c.else_expr)),
            ),
            .list => |range| blk: {
                var low: usize = none;
                for (tree.list_items.items[range.start..][0..range.len]) |item| low = @min(low, try self.node(item.value));
                break :blk low;
            },
            .map => |range| blk: {
                var low: usize = none;
                for (tree.map_entries.items[range.start..][0..range.len]) |entry| {
                    low = @min(low, @min(try self.node(entry.key), try self.node(entry.value)));
                }
                break :blk low;
            },
            .message => |msg| blk: {
                var low: usize = none;
                for (tree.field_inits.items[msg.fields.start..][0..msg.fields.len]) |field| {
                    low = @min(low, try self.node(field.value));
                }
                break :blk low;
            },
            .call => |call| try self.invocation(index, null, call.args),
            .receiver_call => |call| try self.invocation(index, call.target, call.args),
            .select => |select| @min(try self.qualifiedName(index), try self.node(select.target)),
            .index => |access| @min(try self.node(access.target), try self.node(access.index)),
        };
        if (lowest <= depth) self.out.open.set(@backingInt(index));
        return lowest;
    }

    fn ident(self: *Walk, index: ast.Index, name_ref: ast.NameRef) std.mem.Allocator.Error!usize {
        const tree = &self.program.ast;
        if (name_ref.segments.len != 1) return none;
        const id = tree.name_segments.items[name_ref.segments.start];
        if (!name_ref.absolute) {
            var i = self.names.items.len;
            while (i > 0) {
                i -= 1;
                if (self.names.items[i] == id) {
                    self.out.bound.set(@backingInt(index));
                    return i + 1;
                }
            }
        }
        if (self.variables and try self.program.env.lookupVarScoped(self.allocator, tree.strings.get(id), name_ref.absolute) != null) return 0;
        return none;
    }

    /// A chain of selects can name one variable, such as `a.b`.
    fn qualifiedName(self: *Walk, index: ast.Index) std.mem.Allocator.Error!usize {
        if (!self.variables) return none;
        self.qualified.clearRetainingCapacity();
        var absolute = false;
        if (!try appendQualifiedName(self.allocator, &self.program.ast, index, &self.qualified, &absolute)) return none;
        if (try self.program.env.lookupVarScoped(self.allocator, self.qualified.items, absolute) != null) return 0;
        return none;
    }

    fn invocation(self: *Walk, index: ast.Index, target: ?ast.Index, range: ast.Range) std.mem.Allocator.Error!usize {
        const tree = &self.program.ast;
        const args = tree.expr_ranges.items[range.start..][0..range.len];
        var low: usize = if (target) |t| try self.node(t) else none;
        // The leading arguments of a macro that binds names, and the
        // position of the first argument that sees them.
        var names: usize = 0;
        var body: usize = 0;
        if (macroOf(self.program, index)) |macro| switch (macro) {
            .has, .block => {},
            .bind => {
                names = 1;
                body = 2;
            },
            .all, .exists, .exists_one, .transform_list, .transform_list_filter, .transform_map, .transform_map_filter, .transform_map_entry, .transform_map_entry_filter => {
                names = if (args.len >= 3) 2 else 1;
                body = names;
            },
            .opt_map, .opt_flat_map, .map, .map_filter, .sort_by, .filter => {
                names = 1;
                body = 1;
            },
        };

        const mark = self.names.items.len;
        defer self.names.shrinkRetainingCapacity(mark);
        // `cel.bind` evaluates its value outside the binding.
        for (args[names..body]) |arg| low = @min(low, try self.node(arg));
        for (args[0..names]) |arg| {
            self.out.bound.set(@backingInt(arg));
            switch (tree.node(arg).data) {
                .ident => |name_ref| if (name_ref.segments.len == 1) {
                    try self.names.append(self.allocator, tree.name_segments.items[name_ref.segments.start]);
                },
                else => {},
            }
        }
        for (args[body..]) |arg| low = @min(low, try self.node(arg));
        return low;
    }
};

/// Whether the expression at `index` is a name that a select around it could
/// complete to a declared one. A rewrite that moves such an expression under
/// a select would change what the select reads: `(true ? a : b).c` selects
/// from `a`, and `a.c` names the variable `a.c`.
pub fn startsDeclaredName(
    allocator: std.mem.Allocator,
    program: *const Program,
    bindings: *const Bindings,
    index: ast.Index,
) std.mem.Allocator.Error!bool {
    var root = index;
    while (program.ast.node(root).data == .select) root = program.ast.node(root).data.select.target;
    if (bindings.binds(root)) return false;

    var buffer: std.ArrayListUnmanaged(u8) = .empty;
    defer buffer.deinit(allocator);
    var absolute = false;
    if (!try appendQualifiedName(allocator, &program.ast, index, &buffer, &absolute)) return false;
    return program.env.declaresMember(buffer.items);
}

/// Appends the dotted name that a chain of plain selects spells. False when
/// `index` is no such chain.
pub fn appendQualifiedName(
    allocator: std.mem.Allocator,
    tree: *const ast.Ast,
    index: ast.Index,
    buffer: *std.ArrayListUnmanaged(u8),
    absolute: *bool,
) std.mem.Allocator.Error!bool {
    switch (tree.node(index).data) {
        .ident => |name_ref| {
            absolute.* = name_ref.absolute;
            for (0..name_ref.segments.len) |i| {
                if (buffer.items.len > 0) try buffer.append(allocator, '.');
                const id = tree.name_segments.items[name_ref.segments.start + i];
                try buffer.appendSlice(allocator, tree.strings.get(id));
            }
            return true;
        },
        .select => |select| {
            if (select.optional) return false;
            if (!try appendQualifiedName(allocator, tree, select.target, buffer, absolute)) return false;
            try buffer.append(allocator, '.');
            try buffer.appendSlice(allocator, tree.strings.get(select.field));
            return true;
        },
        else => return false,
    }
}

/// The macro that the call at `index` resolved to.
pub fn macroOf(program: *const Program, index: ast.Index) ?program_mod.MacroCall {
    return switch (program.call_resolution.items[@backingInt(index)]) {
        .macro => |macro| macro,
        else => null,
    };
}

/// Whether the checker gives a literal of `known` the type `spec`. False for a
/// list, a map and an optional, whose type their elements decide, and for
/// every type that no literal has, `dyn` among them.
pub fn literalHasType(spec: types.TypeSpec, known: value.Value) bool {
    return switch (spec) {
        .null_type => known == .null,
        .bool => known == .bool,
        .int => known == .int,
        .uint => known == .uint,
        .double => known == .double,
        .string => known == .string,
        .bytes => known == .bytes,
        .type_type => known == .type_name,
        .message => |name| switch (known) {
            .message => |message| std.mem.eql(u8, name, message.name),
            .timestamp => std.mem.eql(u8, name, "google.protobuf.Timestamp"),
            .duration => std.mem.eql(u8, name, "google.protobuf.Duration"),
            else => false,
        },
        .enum_type => |name| known == .enum_value and std.mem.eql(u8, name, known.enum_value.type_name),
        .dyn, .list, .map, .abstract, .wrapper, .host_scalar, .type_param => false,
    };
}

/// Whether evaluating the node gives no error, so that a rewrite may leave it
/// out. False when the tree does not show it.
pub fn cannotFail(
    allocator: std.mem.Allocator,
    program: *const Program,
    bindings: *const Bindings,
    index: ast.Index,
) std.mem.Allocator.Error!bool {
    return switch (program.ast.node(index).data) {
        .literal_int,
        .literal_uint,
        .literal_double,
        .literal_string,
        .literal_bytes,
        .literal_bool,
        .literal_null,
        => true,
        .ident => |name_ref| {
            if (bindings.binds(index)) return true;
            if (name_ref.segments.len != 1) return false;
            const id = program.ast.name_segments.items[name_ref.segments.start];
            return try program.env.lookupVarScoped(allocator, program.ast.strings.get(id), name_ref.absolute) != null;
        },
        else => false,
    };
}

/// Whether every value of the node is a bool or an error, so that dropping the
/// bool check of `&&` or `||` around it changes nothing. False when the tree
/// does not show it.
///
/// This is about values at run time. The node's static type does not answer
/// it: a generic result such as
/// `optional.ofNonZeroValue(false).orValue(claim)` has the type bool and can
/// give the string that a `dyn` claim holds.
pub fn isStaticBool(
    allocator: std.mem.Allocator,
    program: *const Program,
    bindings: *const Bindings,
    index: ast.Index,
) std.mem.Allocator.Error!bool {
    const environment = program.env;
    const bool_type = environment.types.builtins.bool_type;
    const node = program.ast.node(index);
    switch (node.data) {
        .literal_bool => return true,
        .unary => |u| {
            if (program.operator_resolution.items[@backingInt(index)]) |ref| return environment.overloadAt(ref).result == bool_type;
            return u.op == .logical_not;
        },
        .binary => |b| {
            if (program.operator_resolution.items[@backingInt(index)]) |ref| return environment.overloadAt(ref).result == bool_type;
            return switch (b.op) {
                .logical_or, .logical_and, .less, .less_equal, .greater, .greater_equal, .equal, .not_equal, .in_set => true,
                .add, .subtract, .multiply, .divide, .remainder => false,
            };
        },
        .conditional => |c| return try isStaticBool(allocator, program, bindings, c.then_expr) and
            try isStaticBool(allocator, program, bindings, c.else_expr),
        .call, .receiver_call => return switch (program.call_resolution.items[@backingInt(index)]) {
            .macro => |macro| switch (macro) {
                .has, .all, .exists, .exists_one => true,
                else => false,
            },
            .custom => |resolved| environment.overloadAt(resolved.ref).result == bool_type,
            else => false,
        },
        .ident => |name_ref| {
            if (name_ref.segments.len != 1 or bindings.binds(index)) return false;
            const id = program.ast.name_segments.items[name_ref.segments.start];
            const declared = try environment.lookupVarScoped(allocator, program.ast.strings.get(id), name_ref.absolute);
            return declared != null and declared.? == bool_type;
        },
        else => return false,
    }
}
