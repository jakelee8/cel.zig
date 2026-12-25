//! What a rewrite of a program may assume without running it. A static type
//! does not bound the values of a node at run time, so the facts come from the
//! tree and its resolutions. The optimizer and the residual writer share them.

const std = @import("std");
const ast = @import("../parse/ast.zig");
const program_mod = @import("program.zig");
const scope_mod = @import("scope.zig");
const types = @import("../env/types.zig");
const value = @import("../env/value.zig");

const Program = program_mod.Program;

/// How the enclosing comprehension macros and `cel.bind` affect each node.
pub const Bindings = struct {
    /// Identifiers that an enclosing macro binds, and the arguments that
    /// name a binding.
    bound: std.DynamicBitSetUnmanaged = .{},
    /// Identifiers that a comprehension binds: it gives them values only,
    /// where `cel.bind` can give an error.
    values: std.DynamicBitSetUnmanaged = .{},
    /// Nodes that cannot be evaluated on their own: the subtree reads a
    /// binding of an enclosing macro or, with `folding`, reads the activation
    /// or calls a function or operator that is not declared pure.
    open: std.DynamicBitSetUnmanaged = .{},

    /// `folding` marks in `open` what a compile cannot evaluate, which costs a
    /// lookup per name and per call.
    pub fn init(allocator: std.mem.Allocator, program: *const Program, folding: bool) std.mem.Allocator.Error!Bindings {
        var self: Bindings = .{};
        errdefer self.deinit(allocator);
        self.bound = try .initEmpty(allocator, program.ast.nodes.items.len);
        self.open = try .initEmpty(allocator, program.ast.nodes.items.len);
        self.values = try .initEmpty(allocator, program.ast.nodes.items.len);
        var walk: Walk = .{ .allocator = allocator, .program = program, .out = &self, .folding = folding };
        defer walk.scope.deinit(allocator);
        if (program.ast.root) |root| _ = try walk.node(root);
        return self;
    }

    pub fn deinit(self: *Bindings, allocator: std.mem.Allocator) void {
        self.bound.deinit(allocator);
        self.open.deinit(allocator);
        self.values.deinit(allocator);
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
        self.values.setValue(@backingInt(index), self.values.isSet(@backingInt(source)));
    }
};

/// The lowest scope position that a subtree reads: 0 for a variable or for what
/// a function that is not pure may read, i + 1 for the binding at position i,
/// `none` for neither. The position of a name or of a block is the number of
/// both that were open when it was added.
const none = std.math.maxInt(usize);

const Walk = struct {
    allocator: std.mem.Allocator,
    program: *const Program,
    out: *Bindings,
    folding: bool,
    /// Each binding.
    scope: scope_mod.Scope(Binding) = .{},

    const Binding = struct { at: usize, value: bool };

    fn position(self: *const Walk) usize {
        return self.scope.names.items.len + self.scope.frames.items.len;
    }

    fn node(self: *Walk, index: ast.Index) std.mem.Allocator.Error!usize {
        const tree = &self.program.ast;
        const depth = self.position();
        var lowest: usize = switch (tree.node(index).data) {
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
            .select => |select| @min(self.variable(index), try self.node(select.target)),
            .index => |access| @min(try self.node(access.target), try self.node(access.index)),
        };
        if (self.folding and !isPure(self.program, index)) lowest = 0;
        if (lowest <= depth) self.out.open.set(@backingInt(index));
        return lowest;
    }

    fn ident(self: *Walk, index: ast.Index, name_ref: ast.NameRef) std.mem.Allocator.Error!usize {
        const tree = &self.program.ast;
        if (name_ref.segments.len == 1 and !name_ref.absolute) {
            const id = tree.name_segments.items[name_ref.segments.start];
            if (self.scope.lookupName(.{ .ident = id })) |binding| {
                self.out.bound.set(@backingInt(index));
                if (binding.value) self.out.values.set(@backingInt(index));
                return binding.at + 1;
            }
        }
        return self.variable(index);
    }

    /// 0 when the node is a name that asks the activation, such as `a.b`: all
    /// but a constant or a type that no full name comes before.
    fn variable(self: *const Walk, index: ast.Index) usize {
        if (!self.folding) return none;
        const name = self.program.nameAt(index) orelse return none;
        return switch (name.found) {
            .constant, .type_name => if (name.tries == 0) none else 0,
            .none, .variable => 0,
        };
    }

    fn invocation(self: *Walk, index: ast.Index, target: ?ast.Index, range: ast.Range) std.mem.Allocator.Error!usize {
        const tree = &self.program.ast;
        const args = tree.expr_ranges.items[range.start..][0..range.len];
        var low: usize = if (target) |t| try self.node(t) else none;
        const macro = switch (self.program.call_resolution.items[@backingInt(index)]) {
            .macro => |macro| macro,
            // `cel.iterVar` and `cel.index` read a binding, as a name does.
            .iter_var => |ref| return @min(low, readAt(self.scope.lookupName(.{ .iter_var = ref })), try self.each(args)),
            .block_index => |ref| return @min(low, readAt(self.scope.slot(ref.depth, ref.index)), try self.each(args)),
            else => return @min(low, try self.each(args)),
        };
        if (macro == .block) return @min(low, try self.block(args));

        const shape = program_mod.macroArguments(macro, args.len);
        // `cel.bind` evaluates its value outside the binding.
        low = @min(low, try self.each(args[shape.binders..shape.body]));

        var bound: usize = 0;
        defer for (0..bound) |_| {
            _ = self.scope.popName();
        };
        for (args[0..shape.binders]) |arg| {
            self.out.bound.set(@backingInt(arg));
            const ref = scope_mod.bindingRefOf(tree, arg) orelse continue;
            try self.scope.pushName(self.allocator, ref, .{ .at = self.position(), .value = macro != .bind });
            bound += 1;
        }
        return @min(low, try self.each(args[shape.body..]));
    }

    /// The lowest position that a read of a binding at `at` reaches. A read
    /// that finds nothing fails wherever it is evaluated.
    fn readAt(binding: ?Binding) usize {
        return if (binding) |found| found.at + 1 else none;
    }

    fn each(self: *Walk, args: []const ast.Index) std.mem.Allocator.Error!usize {
        var low: usize = none;
        for (args) |arg| low = @min(low, try self.node(arg));
        return low;
    }

    /// `cel.block`: the items of its list are its slots, each in the scope of
    /// those before it.
    fn block(self: *Walk, args: []const ast.Index) std.mem.Allocator.Error!usize {
        const tree = &self.program.ast;
        const slots = switch (tree.node(args[0]).data) {
            .list => |list| list,
            else => return self.each(args),
        };
        const at = self.position();
        try self.scope.openFrame(self.allocator);
        defer self.scope.closeFrame();
        var low: usize = none;
        for (tree.list_items.items[slots.start..][0..slots.len]) |item| {
            low = @min(low, try self.node(item.value));
            try self.scope.appendSlot(self.allocator, .{ .at = at, .value = false });
        }
        return @min(low, try self.node(args[1]));
    }
};

/// Whether each function and operator that the node itself can run is declared
/// pure.
pub fn isPure(program: *const Program, index: ast.Index) bool {
    const environment = program.env;
    if (program.operator_resolution.items[@backingInt(index)]) |ref| {
        return environment.overloadAt(ref).pure orelse false;
    }
    return switch (program.call_resolution.items[@backingInt(index)]) {
        .custom => |resolved| environment.overloadAt(resolved.ref).pure orelse false,
        .dynamic => |resolved| environment.dynamicFunctionAt(resolved.ref).pure orelse false,
        .several => |several| for (program.candidates.items[several.start..][0..several.len]) |ref| {
            if (!(environment.overloadAt(ref).pure orelse false)) break false;
        } else if (several.dynamic) |ref| environment.dynamicFunctionAt(ref).pure orelse false else true,
        // The language's own, and what is no call.
        .none, .macro, .optional_or, .iter_var, .block_index, .enum_ctor => true,
    };
}

/// Whether the expression at `index` is a name or a chain of selects from one.
/// A select or a receiver call around such text reads as one dotted name, which
/// can be declared: `(true ? a : b).c` selects from `a`, and `a.c` names the
/// variable `a.c`. So a rewrite puts no name where one of them has another
/// expression as its target.
pub fn isName(tree: *const ast.Ast, index: ast.Index) bool {
    return switch (tree.node(index).data) {
        .ident => true,
        .select => |select| !select.optional and isName(tree, select.target),
        else => false,
    };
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
                try buffer.appendSlice(allocator, tree.strings.getName(id));
            }
            return true;
        },
        .select => |select| {
            if (select.optional) return false;
            if (!try appendQualifiedName(allocator, tree, select.target, buffer, absolute)) return false;
            try buffer.append(allocator, '.');
            try buffer.appendSlice(allocator, tree.strings.getName(select.field));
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
    program: *const Program,
    bindings: *const Bindings,
    index: ast.Index,
) bool {
    return switch (program.ast.node(index).data) {
        .literal_int,
        .literal_uint,
        .literal_double,
        .literal_string,
        .literal_bytes,
        .literal_bool,
        .literal_null,
        => true,
        .ident => bindings.values.isSet(@backingInt(index)),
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
pub fn isStaticBool(program: *const Program, index: ast.Index) bool {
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
        .conditional => |c| return isStaticBool(program, c.then_expr) and isStaticBool(program, c.else_expr),
        .call, .receiver_call => return switch (program.call_resolution.items[@backingInt(index)]) {
            .macro => |macro| switch (macro) {
                .has, .all, .exists, .exists_one => true,
                else => false,
            },
            .custom => |resolved| environment.overloadAt(resolved.ref).result == bool_type,
            .several => |several| several.dynamic == null and
                for (program.candidates.items[several.start..][0..several.len]) |ref| {
                    if (environment.overloadAt(ref).result != bool_type) break false;
                } else true,
            else => false,
        },
        .ident => {
            const name = program.nameAt(index) orelse return false;
            // An evaluation gives a declared bool nothing else.
            return name.tries == 0 and name.found == .variable and name.found.variable.bool;
        },
        else => return false,
    }
}
