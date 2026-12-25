const std = @import("std");
const ast = @import("../parse/ast.zig");
const checker = @import("../checker/check.zig");
const macro_mod = @import("../parse/macro.zig");
const parser = @import("../parse/parser.zig");
const validate = @import("../checker/validate.zig");
const schema = @import("schema.zig");
const types = @import("types.zig");
const value = @import("value.zig");

pub const EvalError = std.mem.Allocator.Error || value.RuntimeError || error{
    UndefinedVariable,
    CostBudgetExceeded,
    DeadlineExceeded,
    Cancelled,
};

/// Whether `err` says that the host could not compute, not that the expression
/// is wrong. Such an error never becomes a value or a CEL error.
pub fn isResourceError(err: anyerror) bool {
    return switch (err) {
        error.OutOfMemory, error.CostBudgetExceeded, error.DeadlineExceeded, error.Cancelled => true,
        else => false,
    };
}

pub const FunctionImpl = *const fn (
    allocator: std.mem.Allocator,
    args: []const value.Value,
) EvalError!value.Value;

pub const Overload = struct {
    name: []const u8,
    receiver_style: bool,
    params: []types.TypeRef,
    result: types.TypeRef,
    implementation: FunctionImpl,
    /// For each parameter what the type value of a `type(T)` one denotes, null
    /// for a value. Empty when all are values.
    denoted_params: []const ?types.Denoted = &.{},
    /// What a result of type `type` denotes.
    result_denoted: ?types.Denoted = null,
    /// `Library.pure` of the library that added it, null for one that the host
    /// added itself.
    pure: ?bool = null,

    /// Whether a type value takes part in the declaration.
    pub fn hasTypeValues(self: *const Overload) bool {
        return self.denoted_params.len != 0 or self.result_denoted != null;
    }
};

/// A parameter or the result of a function declaration.
pub const Param = union(enum) {
    /// A value of the type.
    value: types.TypeRef,
    /// A type value that denotes the type: `type(T)`, or `type(type(T))` with
    /// a depth of 2.
    type_value: types.Denoted,
};

pub const DynamicMatcher = *const fn (
    environment: *const Env,
    params: []const types.TypeRef,
) ?types.TypeRef;

pub const Precompile = struct {
    /// Called at compile time with one entry per argument. Each entry
    /// is non-null if and only if that argument is a compile-time
    /// literal. The function returns an opaque handle if it can
    /// precompile, or `error.Skip` to fall through to the normal
    /// implementation. For receiver-style calls, args[0] is the
    /// receiver (typically runtime data, so often null). The allocator is
    /// for `prepare` and `destroy` only, and limits what one program holds of
    /// prepared objects.
    prepare: *const fn (std.mem.Allocator, []const ?value.Value) anyerror!*anyopaque,
    /// Called at eval time instead of `implementation` when a handle
    /// exists. Receives the full runtime argument list.
    eval: *const fn (std.mem.Allocator, *anyopaque, []const value.Value) EvalError!value.Value,
    /// Called once when the Program is deinit'd.
    destroy: *const fn (std.mem.Allocator, *anyopaque) void,
};

pub const PrecompileSkip = error{Skip};

pub const PreparedContext = struct {
    ptr: *anyopaque,
    destroy: *const fn (std.mem.Allocator, *anyopaque) void,
};

/// Which dynamic functions a lookup takes first. It goes through the whole
/// chain of environments once for each rank, so a function of one rank is in
/// front of every function of a later rank, in every order of declaration.
pub const Rank = enum {
    /// A function of the host or of a library.
    ordinary,
    /// A library that replaces a function of the standard library.
    engine,
    /// A function of the standard library that a library can replace.
    default,
};

pub const DynamicFunction = struct {
    name: []const u8,
    receiver_style: bool,
    match: DynamicMatcher,
    implementation: FunctionImpl,
    precompile: ?Precompile = null,
    rank: Rank = .ordinary,
    /// As `Overload.pure`.
    pure: ?bool = null,
};

pub const ResolutionRef = struct {
    depth: u32,
    index: u32,
};

pub const DynamicResolution = struct {
    ref: ResolutionRef,
    result: types.TypeRef,
};

pub const EnumMode = enum {
    legacy,
    strong,
};

pub const EnumValueDecl = types.EnumValueDecl;
pub const EnumDecl = types.EnumDecl;
pub const Declared = types.Declared;

pub const Constant = struct {
    ty: types.TypeRef,
    value: value.Value,
};

pub const LibraryInstaller = *const fn (environment: *Env) anyerror!void;

pub const Library = struct {
    name: []const u8,
    install: LibraryInstaller,
    /// Whether each function and operator that `install` adds gives the same
    /// result for the same arguments and has no effects. A library that
    /// `install` adds says it for its own.
    pure: bool = false,
};

pub const EnvOption = union(enum) {
    variable: struct {
        name: []const u8,
        type: types.Type,
    },
    constant: struct {
        name: []const u8,
        type: types.Type,
        value: value.Value,
    },
    library: Library,
    container: []const u8,
    enum_mode: EnumMode,
    object: struct {
        name: []const u8,
        fields: []const types.ObjectField,
    },
    custom_types: *types.TypeProvider,
    /// A qualified name whose last segment then stands for it.
    abbreviation: []const u8,
    validators: []const validate.Validator,
    parse_limits: parser.Limits,
    optional_types: bool,
    macro: macro_mod.Macro,
};

/// The prefixes to try for a name, most qualified first. The empty one stands
/// for the name as it is written.
pub const Prefixes = struct {
    at: ?[]const u8,
    /// Whether the parents of `at` follow it, down to the empty prefix.
    parents: bool = false,

    pub fn next(self: *Prefixes) ?[]const u8 {
        const prefix = self.at orelse return null;
        self.at = if (self.parents and prefix.len != 0)
            prefix[0 .. std.mem.lastIndexOfScalar(u8, prefix, '.') orelse 0]
        else
            null;
        return prefix;
    }
};

/// The full names to look up for a name: each prefix joined with it.
pub const Candidates = struct {
    prefixes: Prefixes,
    name: []const u8,
    short: [256]u8 = undefined,
    long: std.ArrayListUnmanaged(u8) = .empty,

    pub fn deinit(self: *Candidates, allocator: std.mem.Allocator) void {
        self.long.deinit(allocator);
    }

    /// The next full name, which is valid until the next call. Only a name
    /// above 256 bytes uses `allocator`.
    pub fn next(self: *Candidates, allocator: std.mem.Allocator) std.mem.Allocator.Error!?[]const u8 {
        const prefix = self.prefixes.next() orelse return null;
        if (prefix.len == 0) return self.name;
        const len = prefix.len + 1 + self.name.len;
        const out = if (len <= self.short.len) self.short[0..len] else blk: {
            try self.long.resize(allocator, len);
            break :blk self.long.items;
        };
        @memcpy(out[0..prefix.len], prefix);
        out[prefix.len] = '.';
        @memcpy(out[prefix.len + 1 ..], self.name);
        return out;
    }
};

pub const Env = struct {
    allocator: std.mem.Allocator,
    types: *types.TypeProvider,
    owns_types: bool = false,
    parent: ?*const Env = null,
    enum_mode: EnumMode = .legacy,
    container: ?[]u8 = null,
    variables: std.StringHashMapUnmanaged(types.TypeRef) = .empty,
    /// Every constant that `addConst` added, in order. A program refers to one
    /// by its place, so a constant that replaces another does not change it.
    constants: std.ArrayListUnmanaged(Constant) = .empty,
    /// The place in `constants` of the constant of each name.
    constant_names: std.StringHashMapUnmanaged(u32) = .empty,
    overloads: std.ArrayListUnmanaged(Overload) = .empty,
    dynamic_functions: std.ArrayListUnmanaged(DynamicFunction) = .empty,
    libraries: std.StringHashMapUnmanaged(LibraryInstaller) = .empty,
    /// The qualified name of each abbreviation, under its last segment.
    abbreviations: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Run by a checked compile after those of the parents.
    validators: std.ArrayListUnmanaged(validate.Validator) = .empty,
    parse_limits: parser.Limits = .{},
    optional_types: bool = true,
    /// The first that takes a call expands it: this environment's own, the
    /// first `own_macros`, and then those of its parent.
    macros: std.ArrayListUnmanaged(macro_mod.Macro) = .empty,
    own_macros: usize = 0,

    pub fn initDefault(allocator: std.mem.Allocator) !Env {
        return init(allocator, &.{});
    }

    /// Takes the value of each `constant` option, also when it fails. All
    /// other options are copied or borrowed as their declarations say.
    pub fn init(allocator: std.mem.Allocator, options: []const EnvOption) !Env {
        // Starts at the first option whose constant no `addConst` has taken.
        var pending = options;
        errdefer for (pending) |opt| switch (opt) {
            .constant => |c| {
                var unused = c.value;
                unused.deinit(allocator);
            },
            else => {},
        };

        // Check for a custom type provider
        var custom_provider: ?*types.TypeProvider = null;
        for (options) |opt| {
            switch (opt) {
                .custom_types => |tp| {
                    custom_provider = tp;
                    break;
                },
                else => {},
            }
        }

        var environment: Env = .{
            .allocator = allocator,
            .types = custom_provider orelse try createProvider(allocator),
            .owns_types = custom_provider == null,
        };
        errdefer environment.deinit();

        if (environment.owns_types) {
            try registerWellKnownTypes(&environment);
        }

        for (options, 1..) |opt, end| {
            switch (opt) {
                .object => |obj| _ = try environment.types.defineMessage(obj.name, obj.fields),
                .variable => |v| {
                    const resolved = try v.type.resolve(environment.types);
                    try environment.addVarTyped(v.name, resolved);
                },
                .constant => |c| {
                    const resolved = try c.type.resolve(environment.types);
                    pending = options[end..];
                    try environment.addConst(c.name, resolved, c.value);
                },
                .library => |lib| try environment.addLibrary(lib),
                .container => |scope| try environment.setContainer(scope),
                .enum_mode => |mode| environment.setEnumMode(mode),
                .custom_types => {},
                .abbreviation => |qualified| try environment.addAbbreviation(qualified),
                .validators => |validators| try environment.addValidators(validators),
                .parse_limits => |limits| environment.setParseLimits(limits),
                .optional_types => |enabled| environment.setOptionalTypes(enabled),
                .macro => |declared| try environment.addMacro(declared),
            }
        }

        return environment;
    }

    fn createProvider(allocator: std.mem.Allocator) !*types.TypeProvider {
        const provider = try allocator.create(types.TypeProvider);
        errdefer allocator.destroy(provider);
        provider.* = try types.TypeProvider.init(allocator);
        return provider;
    }

    pub fn initWithProvider(allocator: std.mem.Allocator, provider: *types.TypeProvider) Env {
        return .{
            .allocator = allocator,
            .types = provider,
            .owns_types = false,
        };
    }

    pub fn extend(self: *const Env, allocator: std.mem.Allocator) !Env {
        const container = if (self.container) |name| try allocator.dupe(u8, name) else null;
        errdefer if (container) |name| allocator.free(name);
        // The names stay the parent's.
        var macros = try self.macros.clone(allocator);
        errdefer macros.deinit(allocator);
        const child_types = try allocator.create(types.TypeProvider);
        child_types.* = self.types.extend(allocator);

        return .{
            .allocator = allocator,
            .types = child_types,
            .owns_types = true,
            .parent = self,
            .enum_mode = self.enum_mode,
            .container = container,
            .parse_limits = self.parse_limits,
            .optional_types = self.optional_types,
            .macros = macros,
        };
    }

    pub fn deinit(self: *Env) void {
        if (self.container) |container| {
            self.allocator.free(container);
        }
        var vars_it = self.variables.iterator();
        while (vars_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.variables.deinit(self.allocator);
        var const_names = self.constant_names.keyIterator();
        while (const_names.next()) |name| self.allocator.free(name.*);
        self.constant_names.deinit(self.allocator);
        for (self.constants.items) |*constant| constant.value.deinit(self.allocator);
        self.constants.deinit(self.allocator);

        for (self.overloads.items) |overload| {
            self.allocator.free(overload.name);
            self.allocator.free(overload.params);
            self.allocator.free(overload.denoted_params);
        }
        self.overloads.deinit(self.allocator);
        for (self.dynamic_functions.items) |fn_decl| {
            self.allocator.free(fn_decl.name);
        }
        self.dynamic_functions.deinit(self.allocator);
        var libs_it = self.libraries.iterator();
        while (libs_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.libraries.deinit(self.allocator);
        var abbreviations_it = self.abbreviations.valueIterator();
        while (abbreviations_it.next()) |qualified| self.allocator.free(qualified.*);
        self.abbreviations.deinit(self.allocator);
        self.validators.deinit(self.allocator);
        for (self.macros.items[0..self.own_macros]) |declared| self.allocator.free(declared.name);
        self.macros.deinit(self.allocator);
        if (self.owns_types) {
            self.types.deinit();
            self.allocator.destroy(self.types);
        }
    }

    pub fn setEnumMode(self: *Env, mode: EnumMode) void {
        self.enum_mode = mode;
    }

    pub fn setContainer(self: *Env, scope: ?[]const u8) !void {
        if (scope) |name| {
            if (self.expansionOf(name) != null) return error.InvalidAbbreviation;
        }
        // `scope` can be a part of the old container.
        const copy = if (scope) |name| try self.allocator.dupe(u8, name) else null;
        if (self.container) |existing| self.allocator.free(existing);
        self.container = copy;
    }

    /// Makes the last segment of `qualified` stand for it: a relative name
    /// that starts with that segment is looked up under the rest only.
    pub fn addAbbreviation(self: *Env, qualified: []const u8) !void {
        var segments = std.mem.splitScalar(u8, qualified, '.');
        var count: usize = 0;
        var short: []const u8 = "";
        while (segments.next()) |segment| : (count += 1) {
            if (segment.len == 0) return error.InvalidAbbreviation;
            short = segment;
        }
        if (count < 2) return error.InvalidAbbreviation;
        if (self.container) |scope| {
            if (std.mem.eql(u8, firstSegment(scope), short)) return error.InvalidAbbreviation;
        }
        if (self.abbreviations.get(short)) |existing| {
            if (std.mem.eql(u8, existing, qualified)) return;
            return error.AbbreviationExists;
        }
        const owned = try self.allocator.dupe(u8, qualified);
        errdefer self.allocator.free(owned);
        try self.abbreviations.put(self.allocator, owned[owned.len - short.len ..], owned);
    }

    /// The prefix that an abbreviation gives `name`, if its first segment is
    /// one. This environment's own come before its parent's.
    fn expansionOf(self: *const Env, name: []const u8) ?[]const u8 {
        var scope: ?*const Env = self;
        while (scope) |current| : (scope = current.parent) {
            if (current.abbreviations.count() == 0) continue;
            const first = firstSegment(name);
            if (current.abbreviations.get(first)) |qualified| return qualified[0 .. qualified.len - first.len - 1];
        }
        return null;
    }

    /// The prefixes that a lookup of `name` tries. A name with a leading dot
    /// is absolute and stands for itself.
    pub fn prefixes(self: *const Env, name: []const u8, absolute: bool) Prefixes {
        if (absolute) return .{ .at = "" };
        if (self.expansionOf(name)) |prefix| return .{ .at = prefix };
        return .{ .at = self.container orelse "", .parents = true };
    }

    pub fn candidates(self: *const Env, name: []const u8, absolute: bool) Candidates {
        return .{ .prefixes = self.prefixes(name, absolute), .name = name };
    }

    /// Whether a relative `name` stands for itself where nothing declares it:
    /// an abbreviated one never does.
    pub fn standsForItself(self: *const Env, name: []const u8, absolute: bool) bool {
        return absolute or self.expansionOf(name) == null;
    }

    pub fn addValidators(self: *Env, validators: []const validate.Validator) !void {
        try self.validators.appendSlice(self.allocator, validators);
    }

    pub fn setParseLimits(self: *Env, limits: parser.Limits) void {
        self.parse_limits = limits;
    }

    pub fn setOptionalTypes(self: *Env, enabled: bool) void {
        self.optional_types = enabled;
    }

    /// Declares a macro. It comes before those of the parents, and one for an
    /// exact argument count before one for any count.
    pub fn addMacro(self: *Env, declared: macro_mod.Macro) !void {
        if (macro_mod.isStandardName(declared.name)) return error.MacroExists;
        for (self.macros.items[0..self.own_macros]) |existing| {
            if (existing.receiver == declared.receiver and existing.args == declared.args and
                std.mem.eql(u8, existing.name, declared.name)) return error.MacroExists;
        }
        var owned = declared;
        owned.name = try self.allocator.dupe(u8, declared.name);
        errdefer self.allocator.free(owned.name);
        try self.macros.insert(self.allocator, if (declared.args == null) self.own_macros else 0, owned);
        self.own_macros += 1;
    }

    /// The options of a compile from source.
    pub fn parserOptions(self: *const Env) parser.Options {
        return .{ .limits = self.parse_limits, .optional_types = self.optional_types, .macros = self.macros.items };
    }

    /// Whether a lookup that starts here may find a function with these types
    /// of `owner`. Without optional types none that holds one is found.
    pub fn admits(self: *const Env, owner: *const types.TypeProvider, params: []const types.TypeRef, result: types.TypeRef) bool {
        if (self.optional_types) return true;
        for (params) |param| {
            if (holdsOptional(owner, param)) return false;
        }
        return !holdsOptional(owner, result);
    }

    /// `admits` for an overload of `owner`, with what its type values denote.
    pub fn admitsOverload(self: *const Env, owner: *const types.TypeProvider, overload: *const Overload) bool {
        if (!self.admits(owner, overload.params, overload.result)) return false;
        if (self.optional_types) return true;
        for (overload.denoted_params) |param| {
            if (param) |denoted| {
                if (holdsOptional(owner, denoted.type)) return false;
            }
        }
        return if (overload.result_denoted) |denoted| !holdsOptional(owner, denoted.type) else true;
    }

    pub fn addHostType(self: *Env, name: []const u8) !types.TypeRef {
        return self.types.hostScalarOf(name);
    }

    pub fn addHostTypeFromVTable(self: *Env, vtable: *const value.HostValueVTable) !types.TypeRef {
        return self.addHostType(vtable.type_name);
    }

    pub fn addEnum(self: *Env, name: []const u8) !types.TypeRef {
        const enum_ty = try self.types.addEnum(name);
        if (self.enum_mode == .strong) {
            // Only add the const if we haven't already (avoid double-add on idempotent calls)
            if (self.findConst(name) == null) {
                try self.addConst(name, self.types.builtins.type_type, try value.typeNameValue(self.allocator, name));
            }
        }
        return enum_ty;
    }

    pub fn addEnumValue(self: *Env, enum_name: []const u8, member_name: []const u8, raw_value: i32) !void {
        const enum_ty = try self.addEnum(enum_name);
        const idx = self.types.enum_index.get(enum_name) orelse unreachable;
        try self.types.enums.items[idx].addValue(member_name, raw_value);

        const full_name = self.types.enums.items[idx].lookupValueName(member_name).?.full_name;
        if (self.enum_mode == .strong) {
            try self.addConst(full_name, enum_ty, try value.enumValue(self.allocator, enum_name, raw_value));
        } else {
            try self.addConst(full_name, self.types.builtins.int_type, .{ .int = raw_value });
        }
    }

    pub fn addVar(self: *Env, name: []const u8, typ: types.Type) !void {
        const resolved = try typ.resolve(self.types);
        return self.addVarTyped(name, resolved);
    }

    pub fn addVarTyped(self: *Env, name: []const u8, ty: types.TypeRef) !void {
        const gop = try self.variables.getOrPut(self.allocator, name);
        if (!gop.found_existing) {
            // Until it has its own key, the entry borrows `name`.
            errdefer self.variables.removeByPtr(gop.key_ptr);
            gop.key_ptr.* = try self.allocator.dupe(u8, name);
        }
        gop.value_ptr.* = ty;
    }

    /// The type of the variable as a type of this environment, which the
    /// lookup adds when only a parent has it: for the time in which a host
    /// declares. Null, with `types.alloc_failed` set, when there is no memory
    /// to add it.
    pub fn lookupVar(self: *const Env, name: []const u8) ?types.TypeRef {
        const found = self.findVar(name) orelse return null;
        return self.types.import(found.types, found.decl) catch null;
    }

    pub fn findVar(self: *const Env, name: []const u8) ?Declared(types.TypeRef) {
        if (self.variables.get(name)) |ty| return .{ .types = self.types, .decl = ty };
        return if (self.parent) |parent| parent.findVar(name) else null;
    }

    /// Takes ownership of `constant`, also when it fails. It replaces what
    /// `name` means; a program that was compiled before keeps its value.
    pub fn addConst(self: *Env, name: []const u8, ty: types.TypeRef, constant: value.Value) !void {
        errdefer {
            var temp = constant;
            temp.deinit(self.allocator);
        }
        try self.constants.ensureUnusedCapacity(self.allocator, 1);
        const gop = try self.constant_names.getOrPut(self.allocator, name);
        if (!gop.found_existing) {
            // Until it has its own key, the entry borrows `name`.
            errdefer self.constant_names.removeByPtr(gop.key_ptr);
            gop.key_ptr.* = try self.allocator.dupe(u8, name);
        }
        gop.value_ptr.* = @intCast(self.constants.items.len);
        self.constants.appendAssumeCapacity(.{ .ty = ty, .value = constant });
    }

    /// The constant with its type as a type of this environment, as
    /// `lookupVar` gives it.
    pub fn lookupConst(self: *const Env, name: []const u8) ?Constant {
        const found = self.findConst(name) orelse return null;
        var constant = found.decl;
        constant.ty = self.types.import(found.types, constant.ty) catch return null;
        return constant;
    }

    pub fn findConst(self: *const Env, name: []const u8) ?Declared(Constant) {
        const ref = self.findConstRef(name) orelse return null;
        const scope = self.envAtDepth(ref.depth);
        return .{ .types = scope.types, .decl = scope.constants.items[ref.index] };
    }

    /// Where the constant of the name is, for `constantAt`.
    pub fn findConstRef(self: *const Env, name: []const u8) ?ResolutionRef {
        var scope: ?*const Env = self;
        var depth: u32 = 0;
        while (scope) |current| : ({
            scope = current.parent;
            depth += 1;
        }) {
            if (current.constant_names.get(name)) |index| return .{ .depth = depth, .index = index };
        }
        return null;
    }

    pub fn constantAt(self: *const Env, ref: ResolutionRef) Constant {
        return self.envAtDepth(ref.depth).constants.items[ref.index];
    }

    pub const VarEntry = struct { name: []const u8, types: *const types.TypeProvider, type: types.TypeRef };

    /// `findVar` with the name as the environment holds it, which lives as
    /// long as the environment.
    pub fn findVarEntry(self: *const Env, name: []const u8) ?VarEntry {
        if (self.variables.getEntry(name)) |entry| return .{ .name = entry.key_ptr.*, .types = self.types, .type = entry.value_ptr.* };
        return if (self.parent) |parent| parent.findVarEntry(name) else null;
    }

    /// The type of the enum is a number of the environment that holds it.
    pub fn lookupEnum(self: *const Env, name: []const u8) ?*const EnumDecl {
        return self.types.lookupEnum(name);
    }

    pub fn findEnum(self: *const Env, name: []const u8) ?Declared(*const EnumDecl) {
        return self.types.findEnum(name);
    }

    /// `lookupVar` under each prefix of `name`.
    pub fn lookupVarScoped(
        self: *const Env,
        allocator: std.mem.Allocator,
        name: []const u8,
        absolute: bool,
    ) !?types.TypeRef {
        const found = try self.findVarScoped(allocator, name, absolute) orelse return null;
        return self.types.import(found.types, found.decl) catch null;
    }

    pub fn findVarScoped(
        self: *const Env,
        allocator: std.mem.Allocator,
        name: []const u8,
        absolute: bool,
    ) !?Declared(types.TypeRef) {
        return self.findScoped(allocator, name, absolute, findVar);
    }

    /// The type of the constant is a number of the environment that holds it.
    pub fn lookupConstScoped(
        self: *const Env,
        allocator: std.mem.Allocator,
        name: []const u8,
        absolute: bool,
    ) !?Constant {
        const found = try self.findConstScoped(allocator, name, absolute) orelse return null;
        return found.decl;
    }

    pub fn findConstScoped(
        self: *const Env,
        allocator: std.mem.Allocator,
        name: []const u8,
        absolute: bool,
    ) !?Declared(Constant) {
        return self.findScoped(allocator, name, absolute, findConst);
    }

    /// The type of the enum is a number of the environment that holds it.
    pub fn lookupEnumScoped(
        self: *const Env,
        allocator: std.mem.Allocator,
        name: []const u8,
        absolute: bool,
    ) !?*const EnumDecl {
        const found = try self.findEnumScoped(allocator, name, absolute) orelse return null;
        return found.decl;
    }

    pub fn findEnumScoped(
        self: *const Env,
        allocator: std.mem.Allocator,
        name: []const u8,
        absolute: bool,
    ) !?Declared(*const EnumDecl) {
        return self.findScoped(allocator, name, absolute, findEnum);
    }

    /// The first of the full names of `name` that `find` knows. It asks for one
    /// kind of declaration. What a name in an expression means is
    /// `resolve.lookupName`, which asks for every kind at each prefix.
    fn findScoped(
        self: *const Env,
        allocator: std.mem.Allocator,
        name: []const u8,
        absolute: bool,
        comptime find: anytype,
    ) !@typeInfo(@TypeOf(find)).@"fn".return_type.? {
        var names = self.candidates(name, absolute);
        defer names.deinit(allocator);
        while (try names.next(allocator)) |candidate| {
            if (find(self, candidate)) |found| return found;
        }
        return null;
    }

    pub fn addFunction(
        self: *Env,
        name: []const u8,
        receiver_style: bool,
        params: []const types.TypeRef,
        result: types.TypeRef,
        implementation: FunctionImpl,
    ) !u32 {
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        const owned_params = try self.allocator.dupe(types.TypeRef, params);
        errdefer self.allocator.free(owned_params);

        const idx: u32 = @intCast(self.overloads.items.len);
        try self.overloads.append(self.allocator, .{
            .name = owned_name,
            .receiver_style = receiver_style,
            .params = owned_params,
            .result = result,
            .implementation = implementation,
        });
        return idx;
    }

    /// `addFunction` for a declaration that takes or returns a type value
    /// `type(T)`. A checked compile binds `T` to what the argument denotes. A
    /// depth of 0 is `error.InvalidTypeDepth`.
    pub fn addFunctionSignature(
        self: *Env,
        name: []const u8,
        receiver_style: bool,
        params: []const Param,
        result: Param,
        implementation: FunctionImpl,
    ) !u32 {
        var type_values = false;
        for (params) |param| switch (param) {
            .value => {},
            .type_value => |denoted| {
                if (denoted.depth == 0) return error.InvalidTypeDepth;
                type_values = true;
            },
        };
        const result_denoted: ?types.Denoted = switch (result) {
            .value => null,
            .type_value => |denoted| if (denoted.depth == 0) return error.InvalidTypeDepth else denoted,
        };
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        const value_types = try self.allocator.alloc(types.TypeRef, params.len);
        errdefer self.allocator.free(value_types);
        const denoted_params = try self.allocator.alloc(?types.Denoted, if (type_values) params.len else 0);
        errdefer self.allocator.free(denoted_params);
        for (params, value_types, 0..) |param, *ty, i| {
            ty.* = switch (param) {
                .value => |value_ty| value_ty,
                .type_value => self.types.builtins.type_type,
            };
            if (type_values) denoted_params[i] = switch (param) {
                .value => null,
                .type_value => |denoted| denoted,
            };
        }

        const idx: u32 = @intCast(self.overloads.items.len);
        try self.overloads.append(self.allocator, .{
            .name = owned_name,
            .receiver_style = receiver_style,
            .params = value_types,
            .result = switch (result) {
                .value => |value_ty| value_ty,
                .type_value => self.types.builtins.type_type,
            },
            .implementation = implementation,
            .denoted_params = denoted_params,
            .result_denoted = result_denoted,
        });
        return idx;
    }

    pub fn addDynamicFunction(
        self: *Env,
        name: []const u8,
        receiver_style: bool,
        matcher: DynamicMatcher,
        implementation: FunctionImpl,
    ) !u32 {
        return self.addDynamicFunctionEx(name, receiver_style, matcher, implementation, null);
    }

    pub fn addDynamicFunctionEx(
        self: *Env,
        name: []const u8,
        receiver_style: bool,
        matcher: DynamicMatcher,
        implementation: FunctionImpl,
        precompile: ?Precompile,
    ) !u32 {
        return self.addRankedFunction(name, receiver_style, matcher, implementation, precompile, .ordinary);
    }

    /// A dynamic function that a call reaches only when no function of an
    /// earlier rank fits, in this environment and its parents.
    pub fn addRankedFunction(
        self: *Env,
        name: []const u8,
        receiver_style: bool,
        matcher: DynamicMatcher,
        implementation: FunctionImpl,
        precompile: ?Precompile,
        rank: Rank,
    ) !u32 {
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        const idx: u32 = @intCast(self.dynamic_functions.items.len);
        try self.dynamic_functions.append(self.allocator, .{
            .name = owned_name,
            .receiver_style = receiver_style,
            .match = matcher,
            .implementation = implementation,
            .precompile = precompile,
            .rank = rank,
        });
        return idx;
    }

    /// Installs `library` unless this environment or a parent holds it. A name
    /// that is installed with another installer is `error.LibraryExists`, such
    /// as `cel.listsWith` beside `cel.lists`.
    pub fn addLibrary(self: *Env, library: Library) !void {
        if (self.installerOf(library.name)) |installer| {
            if (installer != library.install) return error.LibraryExists;
            return;
        }
        const owned_name = try self.allocator.dupe(u8, library.name);
        errdefer self.allocator.free(owned_name);
        try self.libraries.put(self.allocator, owned_name, library.install);
        errdefer _ = self.libraries.remove(owned_name);
        const overloads = self.overloads.items.len;
        const dynamic_functions = self.dynamic_functions.items.len;
        try library.install(self);
        // A library that `install` added has marked its own functions.
        for (self.overloads.items[overloads..]) |*added| added.pure = added.pure orelse library.pure;
        for (self.dynamic_functions.items[dynamic_functions..]) |*added| added.pure = added.pure orelse library.pure;
    }

    pub fn hasLibrary(self: *const Env, name: []const u8) bool {
        return self.installerOf(name) != null;
    }

    fn installerOf(self: *const Env, name: []const u8) ?LibraryInstaller {
        return self.libraries.get(name) orelse if (self.parent) |parent| parent.installerOf(name) else null;
    }

    pub fn addUnaryOperator(
        self: *Env,
        op: ast.UnaryOp,
        operand: types.TypeRef,
        result: types.TypeRef,
        implementation: FunctionImpl,
    ) !u32 {
        // An operator is found by the types of its operands, and no operand
        // has the type of a replaced message, so it would never run.
        if (self.types.holdsReplaced(operand)) return error.InvalidOperator;
        return self.addFunction(unaryOperatorName(op), false, &.{operand}, result, implementation);
    }

    pub fn addBinaryOperator(
        self: *Env,
        op: ast.BinaryOp,
        lhs: types.TypeRef,
        rhs: types.TypeRef,
        result: types.TypeRef,
        implementation: FunctionImpl,
    ) !u32 {
        // CEL defines `&&` and `||` itself: they absorb errors, and a long
        // chain of them is regrouped.
        if (op == .logical_and or op == .logical_or) return error.InvalidOperator;
        // As in `addUnaryOperator`.
        if (self.types.holdsReplaced(lhs) or self.types.holdsReplaced(rhs)) return error.InvalidOperator;
        return self.addFunction(binaryOperatorName(op), false, &.{ lhs, rhs }, result, implementation);
    }

    /// The types of the overload are numbers of the environment that holds it:
    /// read them through `declaredOverload`.
    pub fn findOverload(
        self: *const Env,
        name: []const u8,
        receiver_style: bool,
        params: []const types.TypeRef,
    ) ?ResolutionRef {
        return self.findOverloadIn(self, 0, name, receiver_style, params);
    }

    fn findOverloadIn(
        self: *const Env,
        query_env: *const Env,
        depth: u32,
        name: []const u8,
        receiver_style: bool,
        params: []const types.TypeRef,
    ) ?ResolutionRef {
        for (self.overloads.items, 0..) |*overload, i| {
            if (overload.receiver_style != receiver_style) continue;
            if (!std.mem.eql(u8, overload.name, name)) continue;
            if (overload.params.len != params.len) continue;
            const same = for (params, overload.params) |param, declared| {
                if (!query_env.types.sameType(param, self.types, declared)) break false;
            } else true;
            if (!same) continue;
            if (!query_env.admitsOverload(self.types, overload)) continue;
            return .{
                .depth = depth,
                .index = @intCast(i),
            };
        }
        const parent = self.parent orelse return null;
        return parent.findOverloadIn(query_env, depth + 1, name, receiver_style, params);
    }

    pub fn findDynamicFunction(
        self: *const Env,
        name: []const u8,
        receiver_style: bool,
        params: []const types.TypeRef,
    ) ?DynamicResolution {
        for (std.enums.values(Rank)) |rank| {
            if (self.findDynamicFunctionIn(self, 0, rank, name, receiver_style, params)) |resolved| return resolved;
        }
        return null;
    }

    fn findDynamicFunctionIn(
        self: *const Env,
        query_env: *const Env,
        depth: u32,
        rank: Rank,
        name: []const u8,
        receiver_style: bool,
        params: []const types.TypeRef,
    ) ?DynamicResolution {
        for (self.dynamic_functions.items, 0..) |fn_decl, i| {
            if (fn_decl.rank != rank) continue;
            if (fn_decl.receiver_style != receiver_style) continue;
            if (!std.mem.eql(u8, fn_decl.name, name)) continue;
            const result = fn_decl.match(query_env, params) orelse continue;
            if (!query_env.admits(query_env.types, params, result)) continue;
            return .{
                .ref = .{
                    .depth = depth,
                    .index = @intCast(i),
                },
                .result = result,
            };
        }
        const parent = self.parent orelse return null;
        return parent.findDynamicFunctionIn(query_env, depth + 1, rank, name, receiver_style, params);
    }

    /// `findOverload` under each prefix of `name`, with its note on types.
    pub fn findOverloadScoped(
        self: *const Env,
        allocator: std.mem.Allocator,
        name: []const u8,
        absolute: bool,
        receiver_style: bool,
        params: []const types.TypeRef,
    ) !?ResolutionRef {
        var names = self.candidates(name, absolute);
        defer names.deinit(allocator);
        while (try names.next(allocator)) |candidate| {
            if (self.findOverload(candidate, receiver_style, params)) |resolved| return resolved;
        }
        return null;
    }

    pub fn findDynamicFunctionScoped(
        self: *const Env,
        allocator: std.mem.Allocator,
        name: []const u8,
        absolute: bool,
        receiver_style: bool,
        params: []const types.TypeRef,
    ) !?DynamicResolution {
        // All prefixes of one rank come before the next rank.
        for (std.enums.values(Rank)) |rank| {
            var names = self.candidates(name, absolute);
            defer names.deinit(allocator);
            while (try names.next(allocator)) |candidate| {
                if (self.findDynamicFunctionIn(self, 0, rank, candidate, receiver_style, params)) |resolved| return resolved;
            }
        }
        return null;
    }

    pub fn addMessage(self: *Env, name: []const u8) !types.TypeRef {
        return self.types.addMessage(name);
    }

    pub fn addMessageWithKind(self: *Env, name: []const u8, kind: schema.MessageKind) !types.TypeRef {
        return self.types.addMessageWithKind(name, kind);
    }

    pub fn addMessageField(self: *Env, message_name: []const u8, field_name: []const u8, ty: types.TypeRef) !void {
        return self.types.addMessageField(message_name, field_name, ty);
    }

    pub fn addProtobufField(
        self: *Env,
        message_name: []const u8,
        field_name: []const u8,
        number: u32,
        ty: types.TypeRef,
        encoding: schema.FieldEncoding,
    ) !void {
        return self.types.addProtobufField(message_name, field_name, number, ty, encoding);
    }

    pub fn addProtobufFieldWithPresence(
        self: *Env,
        message_name: []const u8,
        field_name: []const u8,
        number: u32,
        ty: types.TypeRef,
        encoding: schema.FieldEncoding,
        presence: schema.FieldPresence,
    ) !void {
        return self.types.addProtobufFieldWithPresence(message_name, field_name, number, ty, encoding, presence);
    }

    pub fn addProtobufFieldWithOptions(
        self: *Env,
        message_name: []const u8,
        field_name: []const u8,
        number: u32,
        ty: types.TypeRef,
        encoding: schema.FieldEncoding,
        presence: schema.FieldPresence,
        default_value: ?schema.FieldDefault,
    ) !void {
        return self.types.addProtobufFieldWithOptions(message_name, field_name, number, ty, encoding, presence, default_value);
    }

    /// The types of the fields are numbers of the environment that holds the
    /// message.
    pub fn lookupMessage(self: *const Env, name: []const u8) ?*const schema.MessageDecl {
        return self.types.lookupMessage(name);
    }

    pub fn findMessage(self: *const Env, name: []const u8) ?Declared(*const schema.MessageDecl) {
        return self.types.findMessage(name);
    }

    /// `lookupMessage` under each prefix of `name`.
    pub fn lookupMessageScoped(
        self: *const Env,
        allocator: std.mem.Allocator,
        name: []const u8,
        absolute: bool,
    ) !?*const schema.MessageDecl {
        const found = try self.findMessageScoped(allocator, name, absolute) orelse return null;
        return found.decl;
    }

    pub fn findMessageScoped(
        self: *const Env,
        allocator: std.mem.Allocator,
        name: []const u8,
        absolute: bool,
    ) !?Declared(*const schema.MessageDecl) {
        return self.findScoped(allocator, name, absolute, findMessage);
    }

    /// The types of the overload are numbers of the environment that holds it.
    pub fn overloadAt(self: *const Env, ref: ResolutionRef) *const Overload {
        return self.declaredOverload(ref).decl;
    }

    pub fn declaredOverload(self: *const Env, ref: ResolutionRef) Declared(*const Overload) {
        const scope = self.envAtDepth(ref.depth);
        return .{ .types = scope.types, .decl = &scope.overloads.items[ref.index] };
    }

    pub fn dynamicFunctionAt(self: *const Env, ref: ResolutionRef) *const DynamicFunction {
        return &self.envAtDepth(ref.depth).dynamic_functions.items[ref.index];
    }

    fn envAtDepth(self: *const Env, depth: u32) *const Env {
        var current = self;
        var remaining = depth;
        while (remaining != 0) : (remaining -= 1) {
            current = current.parent orelse unreachable;
        }
        return current;
    }

    pub fn compile(self: *Env, source: []const u8) checker.Error!checker.Program {
        return checker.compile(self.allocator, self, source);
    }
};

pub fn unaryOperatorName(op: ast.UnaryOp) []const u8 {
    return switch (op) {
        .logical_not => "@op_not",
        .negate => "@op_negate",
    };
}

pub fn binaryOperatorName(op: ast.BinaryOp) []const u8 {
    return switch (op) {
        .logical_or => "@op_logical_or",
        .logical_and => "@op_logical_and",
        .less => "@op_less",
        .less_equal => "@op_less_equal",
        .greater => "@op_greater",
        .greater_equal => "@op_greater_equal",
        .equal => "@op_equal",
        .not_equal => "@op_not_equal",
        .in_set => "@op_in",
        .add => "@op_add",
        .subtract => "@op_subtract",
        .multiply => "@op_multiply",
        .divide => "@op_divide",
        .remainder => "@op_remainder",
    };
}

fn firstSegment(name: []const u8) []const u8 {
    return name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
}

fn holdsOptional(provider: *const types.TypeProvider, ref: types.TypeRef) bool {
    return switch (provider.spec(ref)) {
        .list => |elem| holdsOptional(provider, elem),
        .map => |pair| holdsOptional(provider, pair.key) or holdsOptional(provider, pair.value),
        .wrapper => |inner| holdsOptional(provider, inner),
        .abstract => |abstract_ty| std.mem.eql(u8, abstract_ty.name, "optional_type") or
            for (abstract_ty.params) |param| {
                if (holdsOptional(provider, param)) break true;
            } else false,
        else => false,
    };
}

fn registerWellKnownTypes(environment: *Env) !void {
    const t = environment.types.builtins;

    _ = try environment.addMessageWithKind("google.protobuf.Timestamp", .timestamp);
    try environment.addProtobufField("google.protobuf.Timestamp", "seconds", 1, t.int_type, .{
        .singular = .{ .scalar = .int64 },
    });
    try environment.addProtobufField("google.protobuf.Timestamp", "nanos", 2, t.int_type, .{
        .singular = .{ .scalar = .int32 },
    });

    _ = try environment.addMessageWithKind("google.protobuf.Duration", .duration);
    try environment.addProtobufField("google.protobuf.Duration", "seconds", 1, t.int_type, .{
        .singular = .{ .scalar = .int64 },
    });
    try environment.addProtobufField("google.protobuf.Duration", "nanos", 2, t.int_type, .{
        .singular = .{ .scalar = .int32 },
    });

    try registerWrapperType(environment, "google.protobuf.BoolValue", .bool_wrapper, t.bool_type, .bool);
    try registerWrapperType(environment, "google.protobuf.BytesValue", .bytes_wrapper, t.bytes_type, .bytes);
    try registerWrapperType(environment, "google.protobuf.DoubleValue", .double_wrapper, t.double_type, .double);
    try registerWrapperType(environment, "google.protobuf.FloatValue", .float_wrapper, t.double_type, .float);
    try registerWrapperType(environment, "google.protobuf.Int32Value", .int32_wrapper, t.int_type, .int32);
    try registerWrapperType(environment, "google.protobuf.Int64Value", .int64_wrapper, t.int_type, .int64);
    try registerWrapperType(environment, "google.protobuf.StringValue", .string_wrapper, t.string_type, .string);
    try registerWrapperType(environment, "google.protobuf.UInt32Value", .uint32_wrapper, t.uint_type, .uint32);
    try registerWrapperType(environment, "google.protobuf.UInt64Value", .uint64_wrapper, t.uint_type, .uint64);

    _ = try environment.addMessageWithKind("google.protobuf.Any", .any);
    try environment.addProtobufField("google.protobuf.Any", "type_url", 1, t.string_type, .{
        .singular = .{ .scalar = .string },
    });
    try environment.addProtobufField("google.protobuf.Any", "value", 2, t.bytes_type, .{
        .singular = .{ .scalar = .bytes },
    });

    const dyn_list = try environment.types.listOf(t.dyn_type);
    const dyn_map = try environment.types.mapOf(t.string_type, t.dyn_type);
    const string_list = try environment.types.listOf(t.string_type);

    _ = try environment.addMessageWithKind("google.protobuf.ListValue", .list_value);
    try environment.addProtobufField("google.protobuf.ListValue", "values", 1, dyn_list, .{
        .repeated = .{
            .element = .{ .message = "google.protobuf.Value" },
        },
    });

    _ = try environment.addMessageWithKind("google.protobuf.Struct", .struct_value);
    try environment.addProtobufField("google.protobuf.Struct", "fields", 1, dyn_map, .{
        .map = .{
            .key = .string,
            .value = .{ .message = "google.protobuf.Value" },
        },
    });

    _ = try environment.addMessageWithKind("google.protobuf.Value", .value);
    try environment.addProtobufField("google.protobuf.Value", "null_value", 1, t.int_type, .{
        .singular = .{ .scalar = .enum_value },
    });
    try environment.addProtobufField("google.protobuf.Value", "number_value", 2, t.double_type, .{
        .singular = .{ .scalar = .double },
    });
    try environment.addProtobufField("google.protobuf.Value", "string_value", 3, t.string_type, .{
        .singular = .{ .scalar = .string },
    });
    try environment.addProtobufField("google.protobuf.Value", "bool_value", 4, t.bool_type, .{
        .singular = .{ .scalar = .bool },
    });
    try environment.addProtobufField("google.protobuf.Value", "struct_value", 5, dyn_map, .{
        .singular = .{ .message = "google.protobuf.Struct" },
    });
    try environment.addProtobufField("google.protobuf.Value", "list_value", 6, dyn_list, .{
        .singular = .{ .message = "google.protobuf.ListValue" },
    });

    _ = try environment.addMessageWithKind("google.protobuf.Empty", .plain);

    _ = try environment.addMessageWithKind("google.protobuf.FieldMask", .plain);
    try environment.addProtobufField("google.protobuf.FieldMask", "paths", 1, string_list, .{
        .repeated = .{
            .element = .{ .scalar = .string },
        },
    });

    try environment.addConst("google.protobuf.NullValue.NULL_VALUE", t.int_type, .{ .int = 0 });
}

fn registerWrapperType(
    environment: *Env,
    name: []const u8,
    kind: schema.MessageKind,
    ty: types.TypeRef,
    scalar: schema.ProtoScalarKind,
) !void {
    _ = try environment.addMessageWithKind(name, kind);
    try environment.addProtobufField(name, "value", 1, ty, .{
        .singular = .{ .scalar = scalar },
    });
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn stubImpl(_: std.mem.Allocator, _: []const value.Value) EvalError!value.Value {
    return .{ .int = 0 };
}

fn stubDynamicMatcher(_: *const Env, params: []const types.TypeRef) ?types.TypeRef {
    _ = params;
    return null;
}

fn matchingDynamicMatcher(environment: *const Env, _: []const types.TypeRef) ?types.TypeRef {
    return environment.types.builtins.bool_type;
}

test "a variable, a constant, a message and an enum are found by name" {
    var env = try Env.initDefault(std.testing.allocator);
    defer env.deinit();
    const b = env.types.builtins;

    try std.testing.expect(env.lookupVar("x") == null);
    try env.addVarTyped("x", b.int_type);
    try std.testing.expectEqual(b.int_type, env.lookupVar("x").?);
    // A second declaration replaces the first.
    try env.addVarTyped("x", b.string_type);
    try std.testing.expectEqual(b.string_type, env.lookupVar("x").?);

    try std.testing.expect(env.lookupConst("PI") == null);
    try env.addConst("PI", b.double_type, .{ .double = 3.14 });
    const pi = env.lookupConst("PI").?;
    try std.testing.expectEqual(3.14, pi.value.double);
    try std.testing.expectEqual(b.double_type, pi.ty);

    const message_type = try env.addMessage("example.Foo");
    try std.testing.expectEqual(message_type, try env.addMessage("example.Foo"));
    try env.addMessageField("example.Foo", "bar", b.string_type);
    const msg = env.lookupMessage("example.Foo").?;
    try std.testing.expectEqualStrings("example.Foo", msg.name);
    try std.testing.expectEqualStrings("bar", msg.lookupField("bar").?.name);
    // A field makes its message.
    try env.addMessageField("example.Auto", "field1", b.int_type);
    try std.testing.expect(env.lookupMessage("example.Auto") != null);

    try env.addEnumValue("example.Color", "RED", 0);
    try env.addEnumValue("example.Color", "GREEN", 1);
    try env.addEnumValue("example.Color", "BLUE", 2);
    const color = env.lookupEnum("example.Color").?;
    try std.testing.expectEqualStrings("example.Color", color.name);
    try std.testing.expectEqual(0, color.lookupValueName("RED").?.value);
    try std.testing.expectEqual(2, color.lookupValueNumber(2).?.value);
    try std.testing.expect(color.lookupValueName("YELLOW") == null);
}

test "a function is found by its name, style and parameters" {
    var env = try Env.initDefault(std.testing.allocator);
    defer env.deinit();
    const b = env.types.builtins;

    _ = try env.addFunction("size", true, &.{b.string_type}, b.int_type, stubImpl);
    try std.testing.expectEqual(0, env.findOverload("size", true, &.{b.string_type}).?.depth);
    try std.testing.expect(env.findOverload("size", false, &.{b.string_type}) == null);
    try std.testing.expect(env.findOverload("length", true, &.{b.string_type}) == null);
    try std.testing.expect(env.findOverload("size", true, &.{b.int_type}) == null);

    _ = try env.addDynamicFunction("dyn_fn", false, matchingDynamicMatcher, stubImpl);
    try std.testing.expectEqual(b.bool_type, env.findDynamicFunction("dyn_fn", false, &.{}).?.result);
    _ = try env.addDynamicFunction("refuses", false, stubDynamicMatcher, stubImpl);
    try std.testing.expect(env.findDynamicFunction("refuses", false, &.{}) == null);
}

test "each scoped lookup tries the container, unless the name is absolute" {
    const gpa = std.testing.allocator;
    var env = try Env.initDefault(gpa);
    defer env.deinit();
    const int_type = env.types.builtins.int_type;

    try env.addVarTyped("com.example.x", int_type);
    try env.addVarTyped("global_x", int_type);
    try env.addVarTyped("com.other.y", int_type);
    try env.addConst("com.example.MAX", int_type, .{ .int = 100 });
    _ = try env.addMessage("com.example.MyMessage");
    _ = try env.addEnum("com.example.Status");
    _ = try env.addFunction("com.example.myFunc", false, &.{int_type}, int_type, stubImpl);
    try env.setContainer("com.example");

    try std.testing.expectEqual(int_type, (try env.lookupVarScoped(gpa, "x", false)).?);
    try std.testing.expect(try env.lookupVarScoped(gpa, "global_x", false) != null);
    try std.testing.expect(try env.lookupVarScoped(gpa, "x", true) == null);
    try std.testing.expectEqual(100, (try env.lookupConstScoped(gpa, "MAX", false)).?.value.int);
    try std.testing.expectEqualStrings("com.example.MyMessage", (try env.lookupMessageScoped(gpa, "MyMessage", false)).?.name);
    try std.testing.expectEqualStrings("com.example.Status", (try env.lookupEnumScoped(gpa, "Status", false)).?.name);
    try std.testing.expect(try env.findOverloadScoped(gpa, "myFunc", false, false, &.{int_type}) != null);

    // Another container replaces this one, and null takes it away.
    try env.setContainer("com.other");
    try std.testing.expect(try env.lookupVarScoped(gpa, "x", false) == null);
    try std.testing.expect(try env.lookupVarScoped(gpa, "y", false) != null);
    try env.setContainer("com.example");
    try env.setContainer(null);
    try std.testing.expect(try env.lookupVarScoped(gpa, "x", false) == null);
}

/// A library that counts its installations.
const CountedLibrary = struct {
    var installs: u32 = 0;

    fn install(environment: *Env) anyerror!void {
        installs += 1;
        try environment.addVarTyped("lib_var", environment.types.builtins.bool_type);
    }

    const library: Library = .{ .name = "test_lib", .install = install };
};

test "a child sees what its parent declares, and its own declarations stay its own" {
    const gpa = std.testing.allocator;
    var parent = try Env.initDefault(gpa);
    defer parent.deinit();
    const b = parent.types.builtins;

    try parent.setContainer("com.example");
    try parent.addVarTyped("com.example.x", b.int_type);
    try parent.addVarTyped("shadowed", b.int_type);
    try parent.addConst("C", b.int_type, .{ .int = 42 });
    try parent.addMessageField("example.Msg", "parent_field", b.int_type);
    try parent.addEnumValue("example.Dir", "NORTH", 0);
    const add = try parent.addFunction("add", false, &.{ b.int_type, b.int_type }, b.int_type, stubImpl);
    _ = try parent.addDynamicFunction("dyn", false, matchingDynamicMatcher, stubImpl);
    CountedLibrary.installs = 0;
    try parent.addLibrary(CountedLibrary.library);
    try parent.addLibrary(CountedLibrary.library);

    var child = try parent.extend(gpa);
    defer child.deinit();

    try std.testing.expectEqual(b.int_type, (try child.lookupVarScoped(gpa, "x", false)).?);
    try std.testing.expectEqual(42, child.lookupConst("C").?.value.int);
    try std.testing.expect(child.lookupEnum("example.Dir").?.lookupValueName("NORTH") != null);
    const overload = child.findOverload("add", false, &.{ b.int_type, b.int_type }).?;
    try std.testing.expectEqual(1, overload.depth);
    try std.testing.expectEqual(add, overload.index);
    try std.testing.expectEqualStrings("add", child.overloadAt(overload).name);
    const dynamic = child.findDynamicFunction("dyn", false, &.{}).?;
    try std.testing.expectEqual(1, dynamic.ref.depth);
    try std.testing.expectEqualStrings("dyn", child.dynamicFunctionAt(dynamic.ref).name);

    // A library of the parent is not installed again.
    try std.testing.expect(child.hasLibrary("test_lib"));
    try std.testing.expect(!child.hasLibrary("other_lib"));
    try child.addLibrary(CountedLibrary.library);
    try std.testing.expectEqual(1, CountedLibrary.installs);
    try std.testing.expect(child.lookupVar("lib_var") != null);

    try child.addVarTyped("child_only", b.string_type);
    try child.addVarTyped("shadowed", b.string_type);
    try child.addMessageField("example.Msg", "child_field", b.string_type);
    try std.testing.expect(child.lookupVar("child_only") != null);
    try std.testing.expect(parent.lookupVar("child_only") == null);
    try std.testing.expectEqual(b.string_type, child.lookupVar("shadowed").?);
    try std.testing.expectEqual(b.int_type, parent.lookupVar("shadowed").?);
    const extended = child.lookupMessage("example.Msg").?;
    try std.testing.expect(extended.lookupField("parent_field") != null);
    try std.testing.expect(extended.lookupField("child_field") != null);
    try std.testing.expect(parent.lookupMessage("example.Msg").?.lookupField("child_field") == null);
}

test "an enum value is an int constant in legacy mode and typed in strong mode" {
    for ([_]EnumMode{ .legacy, .strong }) |mode| {
        var env = try Env.initDefault(std.testing.allocator);
        defer env.deinit();
        env.setEnumMode(mode);
        try env.addEnumValue("example.Color", "RED", 0);

        const red = env.lookupConst("example.Color.RED").?;
        switch (mode) {
            .legacy => {
                try std.testing.expectEqual(env.types.builtins.int_type, red.ty);
                try std.testing.expectEqual(0, red.value.int);
            },
            .strong => {
                try std.testing.expectEqual(0, red.value.enum_value.value);
                // The type name is a constant too.
                try std.testing.expectEqual(env.types.builtins.type_type, env.lookupConst("example.Color").?.ty);
            },
        }
    }
}

fn buildEnvAndDeinit(allocator: std.mem.Allocator) !void {
    var environment = try Env.init(allocator, &.{.{ .container = "test" }});
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.int_type);
    const name = try value.typeNameValue(allocator, "test.Account");
    try environment.addConst("account_type", environment.types.builtins.type_type, name);
    // A second definition replaces the value and keeps the name.
    const renamed = try value.typeNameValue(allocator, "test.User");
    try environment.addConst("account_type", environment.types.builtins.type_type, renamed);
    var child = try environment.extend(allocator);
    child.deinit();
}

test "an environment frees each value once when an allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, buildEnvAndDeinit, .{});
}

fn pureProbeInstaller(environment: *Env) anyerror!void {
    const bool_type = environment.types.builtins.bool_type;
    _ = try environment.addFunction("outer", false, &.{}, bool_type, stubImpl);
    try environment.addLibrary(.{ .name = "inner", .install = innerProbeInstaller });
    _ = try environment.addBinaryOperator(.add, bool_type, bool_type, bool_type, stubImpl);
}

fn innerProbeInstaller(environment: *Env) anyerror!void {
    _ = try environment.addDynamicFunction("inner", false, matchingDynamicMatcher, stubImpl);
}

test "a library marks the functions that it adds, and an inner library its own" {
    var environment = try Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const bool_type = environment.types.builtins.bool_type;
    const own = try environment.addFunction("own", false, &.{}, bool_type, stubImpl);
    try environment.addLibrary(.{ .name = "outer", .install = pureProbeInstaller, .pure = true });

    try std.testing.expectEqual(@as(?bool, null), environment.overloads.items[own].pure);
    // `outer` and the operator.
    for (environment.overloads.items[own + 1 ..]) |added| try std.testing.expectEqual(@as(?bool, true), added.pure);
    // The inner library says nothing about purity, so it is not pure.
    try std.testing.expectEqual(@as(?bool, false), environment.dynamic_functions.items[0].pure);
}

test "setContainer keeps the container when it fails, and takes a part of it" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var environment = try Env.init(failing.allocator(), &.{.{ .container = "acme.v1" }});
    defer environment.deinit();
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, environment.setContainer("other"));
    try std.testing.expectEqualStrings("acme.v1", environment.container.?);
    failing.fail_index = std.math.maxInt(usize);
    try environment.setContainer(environment.container.?[0..4]);
    try std.testing.expectEqualStrings("acme", environment.container.?);
}

fn failingInstaller(_: *Env) anyerror!void {
    return error.LibraryBroken;
}

fn initWithConstants(allocator: std.mem.Allocator, options: []const EnvOption) !void {
    var environment = try Env.init(allocator, options);
    environment.deinit();
}

fn initTwoConstants(allocator: std.mem.Allocator) !void {
    var first: value.Value = .{ .string = try allocator.dupe(u8, "a") };
    const second = allocator.dupe(u8, "b") catch |err| {
        first.deinit(allocator);
        return err;
    };
    try initWithConstants(allocator, &.{
        .{ .constant = .{ .name = "a", .type = .string, .value = first } },
        .{ .container = "acme" },
        .{ .constant = .{ .name = "b", .type = .string, .value = .{ .string = second } } },
    });
}

test "init takes each constant, wherever it fails" {
    const failing: EnvOption = .{ .library = .{ .name = "broken", .install = failingInstaller } };
    // A constant before the failing option, one after it, and one of each.
    inline for (.{ .{ true, false }, .{ false, true }, .{ true, true } }) |around| {
        var options: [3]EnvOption = undefined;
        var len: usize = 0;
        if (around[0]) {
            options[len] = .{ .constant = .{ .name = "a", .type = .string, .value = .{ .string = try std.testing.allocator.dupe(u8, "a") } } };
            len += 1;
        }
        options[len] = failing;
        len += 1;
        if (around[1]) {
            options[len] = .{ .constant = .{ .name = "b", .type = .string, .value = .{ .string = try std.testing.allocator.dupe(u8, "b") } } };
            len += 1;
        }
        try std.testing.expectError(error.LibraryBroken, initWithConstants(std.testing.allocator, options[0..len]));
    }
    try std.testing.checkAllAllocationFailures(std.testing.allocator, initTwoConstants, .{});
}
