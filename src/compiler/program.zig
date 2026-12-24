const std = @import("std");
const ast = @import("../parse/ast.zig");
const env = @import("../env/env.zig");
const eval_mod = @import("../eval/eval.zig");
const activation_mod = @import("../eval/activation.zig");
const strings = @import("../parse/string_table.zig");
const types = @import("../env/types.zig");
const value = @import("../env/value.zig");
const limits = @import("../eval/limits.zig");

pub const MacroCall = enum {
    has,
    bind,
    block,
    all,
    exists,
    exists_one,
    opt_map,
    opt_flat_map,
    map,
    map_filter,
    sort_by,
    filter,
    transform_list,
    transform_list_filter,
    transform_map,
    transform_map_filter,
    transform_map_entry,
    transform_map_entry_filter,
};

/// Which arguments of a macro name a binding: the first `binders`. The
/// arguments from `body` on see them, and those in between do not. `cel.block`
/// binds slots instead, one item of its list at a time, which each user does.
pub fn macroArguments(macro: MacroCall, args_len: usize) struct { binders: usize, body: usize } {
    return switch (macro) {
        .has => .{ .binders = 0, .body = 0 },
        .block => unreachable,
        .bind => .{ .binders = 1, .body = 2 },
        .all, .exists, .exists_one => if (args_len >= 3) .{ .binders = 2, .body = 2 } else .{ .binders = 1, .body = 1 },
        .transform_list, .transform_list_filter, .transform_map, .transform_map_filter, .transform_map_entry, .transform_map_entry_filter => .{ .binders = 2, .body = 2 },
        .opt_map, .opt_flat_map, .map, .map_filter, .sort_by, .filter => .{ .binders = 1, .body = 1 },
    };
}

/// The place of `cel.iterVar(depth, slot)`.
pub const IterVar = struct {
    depth: u32,
    slot: u32,
};

/// A name that a macro binds.
pub const BindingRef = union(enum) {
    ident: strings.StringTable.Id,
    iter_var: IterVar,
};

/// What the compile found that a name means: of an identifier, of a chain of
/// selects that spells a name, or of a message literal. Nothing looks a name up
/// again, so no later declaration changes it.
pub const Name = struct {
    /// How many full names the activation is asked for before `found`: each
    /// that comes before the declaration in the order of the prefixes, or each
    /// when nothing declares the name. A checked program asks for none.
    tries: u32 = 0,
    /// The prefixes of those names.
    open: env.Prefixes = .{ .at = null },
    found: union(enum) {
        none,
        variable: Variable,
        /// Read with `Env.constantAt`.
        constant: env.ResolutionRef,
        /// A built-in type or a message, by its full name.
        type_name: []const u8,
    },

    pub const Variable = struct {
        /// The full name, which the environment holds.
        name: []const u8,
        /// Declared `bool`: the activation must give it a bool.
        bool: bool,
        uint: bool,
        /// The length of the name as it is written when an abbreviation gave
        /// the rest, else 0.
        abbreviated: u32 = 0,
    };
};

pub const CallResolution = union(enum) {
    none,
    macro: MacroCall,
    /// `or`, or with `unwrap` `orValue`, of the standard library: it reads its
    /// argument only when the optional holds nothing.
    optional_or: struct { unwrap: bool },
    /// The name of the enum that the call converts its argument to.
    enum_ctor: []const u8,
    iter_var: IterVar,
    block_index: struct {
        depth: u32,
        index: u32,
    },
    /// One static overload, and no other function can run.
    custom: struct {
        ref: env.ResolutionRef,
        receiver_style: bool,
    },
    /// One dynamic function, and no other can run.
    dynamic: struct {
        ref: env.ResolutionRef,
        receiver_style: bool,
    },
    /// The values of the arguments say which runs: the first of the static
    /// overloads whose parameters fit them, and else the dynamic function.
    several: struct {
        /// The static overloads, in `Program.candidates`.
        start: u32,
        len: u32,
        dynamic: ?env.ResolutionRef,
        receiver_style: bool,
    },
};

pub const Program = struct {
    env: *const env.Env,
    ast: ast.Ast,
    analysis_allocator: std.mem.Allocator,
    call_resolution: std.ArrayListUnmanaged(CallResolution) = .empty,
    operator_resolution: std.ArrayListUnmanaged(?env.ResolutionRef) = .empty,
    result_type: types.TypeRef,
    /// The static overloads of the calls that have several candidates.
    candidates: std.ArrayListUnmanaged(env.ResolutionRef) = .empty,
    /// The entries of `names`, one for each node that names something.
    names: std.ArrayListUnmanaged(Name) = .empty,
    /// For each node one more than its place in `names`, 0 for none. Empty
    /// when `names` is.
    name_of: []u32 = &.{},
    /// The container of the compile.
    container: []u8 = &.{},
    /// Read through `resultDenotes`.
    result_denotes: ?types.Denoted = null,
    /// The nodes whose denotation a match with a `type(T)` parameter read. No
    /// rewrite replaces one: a name in its place could denote another type
    /// than the expression did.
    type_arguments: std.AutoHashMapUnmanaged(ast.Index, void) = .empty,
    /// The branches of conditionals whose type the rest of the expression
    /// fixed, such as `[]` beside `[1]`. The text of one alone does not have
    /// the type of its conditional, so no rewrite puts it there.
    free_branches: std.AutoHashMapUnmanaged(ast.Index, void) = .empty,
    /// Whether a later part fixed the type of a binding, as `x + [1]` does for
    /// `cel.bind(x, [], ...)`. A rewrite could drop that part, so none is made.
    fixes_binding_type: bool = false,
    /// The static type of each node, read through `nodeType`. A rewrite of a
    /// node moves or keeps it with the node.
    node_types: []types.TypeRef = &.{},
    /// Holds the node types that the compile derived and `env` does not have.
    type_overlay: ?types.TypeProvider = null,
    /// Precompiled data for dynamic function calls, indexed by AST node.
    /// Populated by the precompileArguments optimizer pass. null means no
    /// precompiled data for that node.
    prepared: std.ArrayListUnmanaged(?env.PreparedContext) = .empty,
    /// Limits what `prepared` holds, and is the allocator that each of them
    /// was made with and is destroyed with: a prepared object can keep it.
    /// Null while nothing was prepared.
    prepare_meter: ?*limits.Meter = null,

    /// The static type of the node at `index`, `dyn` where the compile knows
    /// none. It may only exist for this program: read it with `typeSpec`, not
    /// with `env.types`.
    pub fn nodeType(self: *const Program, index: ast.Index) types.TypeRef {
        return self.node_types[@backingInt(index)];
    }

    pub fn typeSpec(self: *const Program, ref: types.TypeRef) types.TypeSpec {
        return if (self.type_overlay) |*overlay| overlay.spec(ref) else self.env.types.spec(ref);
    }

    /// What the result denotes, when it is a type value and a checked compile
    /// knows: `int` for `type(1)`. Its type is a type of `env.types`, which
    /// `typeSpec` and `formatType` of the program cannot read.
    pub fn resultDenotes(self: *const Program) ?types.Denoted {
        return self.result_denotes;
    }

    /// What the name at `index` means, when the node is one.
    pub fn nameAt(self: *const Program, index: ast.Index) ?*const Name {
        if (self.name_of.len == 0) return null;
        const at = self.name_of[@backingInt(index)];
        return if (at == 0) null else &self.names.items[at - 1];
    }

    /// The text of a type of a node, which the caller owns.
    pub fn formatType(self: *const Program, allocator: std.mem.Allocator, ref: types.TypeRef) std.mem.Allocator.Error![]u8 {
        return formatTypeRef(allocator, if (self.type_overlay) |*overlay| overlay else self.env.types, ref);
    }

    /// Drops the prepared argument of the node, when it has one.
    pub fn destroyPrepared(self: *Program, node: usize) void {
        if (node >= self.prepared.items.len) return;
        if (self.prepared.items[node]) |ctx| ctx.destroy(self.prepare_meter.?.allocator(), ctx.ptr);
        self.prepared.items[node] = null;
    }

    pub fn deinit(self: *Program) void {
        self.analysis_allocator.free(self.node_types);
        self.analysis_allocator.free(self.name_of);
        self.analysis_allocator.free(self.container);
        self.names.deinit(self.analysis_allocator);
        self.candidates.deinit(self.analysis_allocator);
        self.type_arguments.deinit(self.analysis_allocator);
        self.free_branches.deinit(self.analysis_allocator);
        if (self.type_overlay) |*overlay| overlay.deinit();
        for (0..self.prepared.items.len) |i| self.destroyPrepared(i);
        self.prepared.deinit(self.analysis_allocator);
        if (self.prepare_meter) |meter| self.analysis_allocator.destroy(meter);
        self.ast.deinit();
        self.call_resolution.deinit(self.analysis_allocator);
        self.operator_resolution.deinit(self.analysis_allocator);
    }

    pub fn outputType(self: *const Program, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        return formatTypeRef(allocator, self.env.types, self.result_type);
    }

    fn formatTypeRef(allocator: std.mem.Allocator, provider: *const types.TypeProvider, ref: types.TypeRef) std.mem.Allocator.Error![]u8 {
        const spec = provider.spec(ref);
        return switch (spec) {
            .dyn => allocator.dupe(u8, "dyn"),
            .null_type => allocator.dupe(u8, "null_type"),
            .bool => allocator.dupe(u8, "bool"),
            .int => allocator.dupe(u8, "int"),
            .uint => allocator.dupe(u8, "uint"),
            .double => allocator.dupe(u8, "double"),
            .string => allocator.dupe(u8, "string"),
            .bytes => allocator.dupe(u8, "bytes"),
            .type_type => allocator.dupe(u8, "type"),
            .list => |elem| {
                const inner = try formatTypeRef(allocator, provider, elem);
                defer allocator.free(inner);
                return std.fmt.allocPrint(allocator, "list({s})", .{inner});
            },
            .map => |m| {
                const key = try formatTypeRef(allocator, provider, m.key);
                defer allocator.free(key);
                const val = try formatTypeRef(allocator, provider, m.value);
                defer allocator.free(val);
                return std.fmt.allocPrint(allocator, "map({s}, {s})", .{ key, val });
            },
            .wrapper => |inner| {
                const wrapped = try formatTypeRef(allocator, provider, inner);
                defer allocator.free(wrapped);
                return std.fmt.allocPrint(allocator, "wrapper({s})", .{wrapped});
            },
            .message => |name| allocator.dupe(u8, name),
            .enum_type => |name| allocator.dupe(u8, name),
            .host_scalar => |name| allocator.dupe(u8, name),
            .abstract => |a| allocator.dupe(u8, a.name),
            .type_param => |name| allocator.dupe(u8, name),
        };
    }

    pub fn evaluate(
        self: *const Program,
        allocator: std.mem.Allocator,
        context: anytype,
        options: eval_mod.EvalOptions,
    ) env.EvalError!value.Value {
        const Context = @TypeOf(context);
        if (Context == *const activation_mod.Activation or Context == *activation_mod.Activation) {
            return eval_mod.evalWithOptions(allocator, self, context, options);
        } else {
            const struct_info = @typeInfo(Context).@"struct";
            var activation = activation_mod.Activation.init(allocator);
            defer activation.deinit();
            inline for (struct_info.field_names, struct_info.field_types) |name, FType| {
                try self.putField(&activation, name, FType, @field(context, name));
            }
            return eval_mod.evalWithOptions(allocator, self, &activation, options);
        }
    }

    /// Gives a field of a struct context to each variable that the program
    /// reads and that the name of the field can mean, under the prefixes of the
    /// compile, and to the name as it is written.
    fn putField(
        self: *const Program,
        activation: *activation_mod.Activation,
        field: []const u8,
        comptime T: type,
        val: T,
    ) !void {
        var as_written = false;
        for (self.names.items) |*name| {
            const variable = switch (name.found) {
                .variable => |variable| variable,
                else => continue,
            };
            if (!self.canMean(field, variable)) continue;
            try putFieldValue(activation, variable.name, variable.uint, T, val);
            as_written = as_written or variable.name.len == field.len;
        }
        if (as_written) return;
        // No variable that the program reads has the plain name: only an
        // unchecked program can ask for it, under a name that nothing
        // declares. So a value that does not fit an `int` is left out.
        putFieldValue(activation, field, false, T, val) catch |err| {
            if (err != error.Overflow) return err;
        };
    }

    /// Whether `name` stands for the variable: as it is, after an
    /// abbreviation, or under a prefix of the compile's container.
    fn canMean(self: *const Program, name: []const u8, variable: Name.Variable) bool {
        const full = variable.name;
        if (!std.mem.endsWith(u8, full, name)) return false;
        if (full.len == name.len or variable.abbreviated == name.len) return true;
        const head = full[0 .. full.len - name.len];
        if (head[head.len - 1] != '.') return false;
        const prefix = head[0 .. head.len - 1];
        return std.mem.startsWith(u8, self.container, prefix) and
            (self.container.len == prefix.len or self.container[prefix.len] == '.');
    }

    fn putFieldValue(
        activation: *activation_mod.Activation,
        name: []const u8,
        uint: bool,
        comptime T: type,
        val: T,
    ) !void {
        switch (@typeInfo(T)) {
            .int, .comptime_int => try activation.put(name, try integerValue(uint, val)),
            .float, .comptime_float => try activation.put(name, .{ .double = @floatCast(val) }),
            .bool => try activation.put(name, .{ .bool = val }),
            .pointer => |ptr_info| {
                if (ptr_info.size == .slice and ptr_info.child == u8) {
                    try activation.putString(name, val);
                } else if (ptr_info.size == .one and @typeInfo(ptr_info.child) == .array) {
                    const child_info = @typeInfo(ptr_info.child).array;
                    if (child_info.child == u8) {
                        try activation.putString(name, val);
                    } else {
                        @compileError("unsupported field type for CEL context: " ++ @typeName(T));
                    }
                } else {
                    @compileError("unsupported field type for CEL context: " ++ @typeName(T));
                }
            },
            .@"enum" => try activation.put(name, try integerValue(uint, @backingInt(val))),
            .optional => {
                if (val) |v| {
                    try putFieldValue(activation, name, uint, @TypeOf(v), v);
                } else {
                    try activation.put(name, .null);
                }
            },
            else => @compileError("unsupported field type for CEL context: " ++ @typeName(T)),
        }
    }

    /// An unsigned host integer is a `uint` when the variable is declared as
    /// one, and an `int` otherwise. A value that does not fit is an error.
    fn integerValue(uint: bool, val: anytype) value.RuntimeError!value.Value {
        const info = @typeInfo(@TypeOf(val));
        if (info == .int and info.int.signedness == .unsigned and uint) {
            return .{ .uint = std.math.cast(u64, val) orelse return value.RuntimeError.Overflow };
        }
        return .{ .int = std.math.cast(i64, val) orelse return value.RuntimeError.Overflow };
    }
};

pub fn bindingRefEql(a: BindingRef, b: BindingRef) bool {
    const tag_a = std.meta.activeTag(a);
    const tag_b = std.meta.activeTag(b);
    if (tag_a != tag_b) return false;

    return switch (a) {
        .ident => a.ident == b.ident,
        .iter_var => a.iter_var.depth == b.iter_var.depth and a.iter_var.slot == b.iter_var.slot,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "bindingRefEql - same tag same values" {
    const cases = [_]struct { a: BindingRef, b: BindingRef, expected: bool }{
        .{ .a = .{ .ident = @fromBackingInt(@intCast(1)) }, .b = .{ .ident = @fromBackingInt(@intCast(1)) }, .expected = true },
        .{ .a = .{ .ident = @fromBackingInt(@intCast(1)) }, .b = .{ .ident = @fromBackingInt(@intCast(2)) }, .expected = false },
        .{ .a = .{ .iter_var = .{ .depth = 0, .slot = 0 } }, .b = .{ .iter_var = .{ .depth = 0, .slot = 0 } }, .expected = true },
        .{ .a = .{ .iter_var = .{ .depth = 0, .slot = 0 } }, .b = .{ .iter_var = .{ .depth = 1, .slot = 0 } }, .expected = false },
        .{ .a = .{ .iter_var = .{ .depth = 0, .slot = 0 } }, .b = .{ .iter_var = .{ .depth = 0, .slot = 1 } }, .expected = false },
    };

    for (cases) |c| {
        try std.testing.expectEqual(c.expected, bindingRefEql(c.a, c.b));
    }
}

test "bindingRefEql - different tags always false" {
    const cases = [_]struct { a: BindingRef, b: BindingRef }{
        .{ .a = .{ .ident = @fromBackingInt(@intCast(0)) }, .b = .{ .iter_var = .{ .depth = 0, .slot = 0 } } },
    };

    for (cases) |c| {
        try std.testing.expectEqual(false, bindingRefEql(c.a, c.b));
    }
}

test "CallResolution variants are distinct tags" {
    const variants = [_]CallResolution{
        .none,
        .{ .macro = .has },
        .{ .iter_var = .{ .depth = 0, .slot = 0 } },
        .{ .block_index = .{ .depth = 0, .index = 0 } },
    };

    for (variants, 0..) |a, i| {
        for (variants, 0..) |b, j| {
            const same = std.meta.activeTag(a) == std.meta.activeTag(b);
            try std.testing.expectEqual(i == j, same);
        }
    }
}

test "MacroCall enum has expected members" {
    // Verify the enum can be exhaustively switched over with all expected variants.
    const expected_names = [_][]const u8{
        "has",                 "bind",                       "block",         "all",
        "exists",              "exists_one",                 "opt_map",       "opt_flat_map",
        "map",                 "map_filter",                 "sort_by",       "filter",
        "transform_list",      "transform_list_filter",      "transform_map", "transform_map_filter",
        "transform_map_entry", "transform_map_entry_filter",
    };

    inline for (expected_names) |name| {
        _ = @field(MacroCall, name);
    }
    // Count: the enum should have exactly this many members.
    const info = @typeInfo(MacroCall);
    try std.testing.expectEqual(expected_names.len, info.@"enum".field_names.len);
}

test "Program.deinit does not leak on empty program" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();

    var prog = Program{
        .env = &environment,
        .ast = .{
            .allocator = allocator,
        },
        .analysis_allocator = allocator,
        .result_type = environment.types.builtins.dyn_type,
    };
    prog.deinit();
    // If we reach here without a leak, the test passes (testing.allocator checks leaks).
}

test "struct-context-unsigned-cast: unsigned fields follow the declared type" {
    const compile_mod = @import("compile.zig");
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const t = environment.types.builtins;
    try environment.addVarTyped("u", t.uint_type);
    try environment.addVarTyped("w", try environment.types.wrapperOf(t.uint_type));
    try environment.addVarTyped("i", t.int_type);
    try environment.addVarTyped("d", t.dyn_type);

    var unsigned = try compile_mod.compile(std.testing.allocator, &environment, "u + 1u > 9223372036854775807u && w + 0u == u");
    defer unsigned.deinit();
    const large: u64 = 1 << 63;
    const matched = try unsigned.evaluate(std.testing.allocator, .{ .u = large, .w = @as(?u64, large) }, .{});
    try std.testing.expect(matched.bool);

    var signed = try compile_mod.compile(std.testing.allocator, &environment, "i < 10 && d < 10");
    defer signed.deinit();
    const small = try signed.evaluate(std.testing.allocator, .{ .i = @as(u64, 5), .d = @as(u32, 5) }, .{});
    try std.testing.expect(small.bool);
    try std.testing.expectError(error.Overflow, signed.evaluate(std.testing.allocator, .{ .i = large, .d = @as(u64, 1) }, .{}));
    try std.testing.expectError(error.Overflow, signed.evaluate(std.testing.allocator, .{ .i = @as(u64, 1), .d = large }, .{}));
}
