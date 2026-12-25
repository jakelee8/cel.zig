const std = @import("std");

// ---------------------------------------------------------------------------
// Submodule namespaces — access internals via cel.parse.ast, cel.eval.partial, etc.
// ---------------------------------------------------------------------------

pub const parse = @import("parse.zig");
pub const checker = @import("checker.zig");
pub const compiler = @import("compiler.zig");
pub const env = @import("env.zig");
pub const eval = @import("eval.zig");
pub const library = @import("library.zig");
pub const types = @import("types.zig");
pub const util = @import("util.zig");

// ---------------------------------------------------------------------------
// Top-level convenience aliases
// ---------------------------------------------------------------------------

/// What the root file of a program can set, as `pub const cel_options`.
pub const Options = @import("options.zig").Options;
pub const Env = env.Env;
pub const EnvOption = env.EnvOption;
pub const Library = env.Library;
pub const Macro = parse.Macro;
pub const Template = parse.Template;
pub const ParseLimits = parse.Limits;
pub const CompileIssues = compiler.compile.CompileIssues;
pub const TypeProvider = env.TypeProvider;
pub const Activation = eval.Activation;
pub const Program = compiler.Program;
pub const Value = types.Value;
pub const value = env.value;
pub const Type = types.Type;
pub const TypeRef = types.TypeRef;
pub const Param = env.Param;
pub const Denoted = env.Denoted;
pub const EvalOptions = eval.EvalOptions;
pub const EvalScratch = eval.EvalScratch;
pub const EvalState = eval.EvalState;
pub const TrackedResult = eval.TrackedResult;
pub const CostEstimate = eval.cost.CostEstimate;
pub const ValidationResult = checker.validate.ValidationResult;
pub const Decorator = eval.Decorator;
pub const NodeCounter = eval.NodeCounter;
pub const TraceCollector = eval.TraceCollector;

// Extension libraries
pub const strings = library.stdlib_ext.string_library;
pub const math = library.stdlib_ext.math_library;
pub const protos = library.stdlib_ext.proto_library;
pub const lists = library.list_ext.list_library;
/// `lists` with options, such as a cap for `lists.range`.
pub const listsWith = library.list_ext.listLibraryWith;
pub const sets = library.set_ext.set_library;
pub const regex = library.cel_regex.regex_library;
/// The engine with RE2 syntax for `matches`. `regex` includes it.
pub const re2 = library.cel_regex.re2_library;
pub const json = library.json_ext.json_library;
pub const maps = library.maps_ext.maps_library;
pub const format = library.format_ext.format_library;
pub const hash = library.hash_ext.hash_library;
pub const network = library.network_ext.library;
pub const semver = library.semver_ext.semver_library;
pub const urls = library.url_ext.urls_library;
pub const jsonpatch = library.jsonpatch_ext.jsonpatch_library;
pub const comprehensions = library.comprehensions_ext.two_var_comprehensions_library;

// ---------------------------------------------------------------------------
// EnvOption constructors
// ---------------------------------------------------------------------------

pub fn variable(name: []const u8, typ: Type) EnvOption {
    return .{ .variable = .{ .name = name, .type = typ } };
}

/// `Env.init` takes `val`, also when it fails.
pub fn constant(name: []const u8, typ: Type, val: Value) EnvOption {
    return .{ .constant = .{ .name = name, .type = typ, .value = val } };
}

pub fn withLibrary(lib: Library) EnvOption {
    return .{ .library = lib };
}

pub fn container(scope: []const u8) EnvOption {
    return .{ .container = scope };
}

/// Makes the last segment of `qualified` stand for it.
pub fn abbreviation(qualified: []const u8) EnvOption {
    return .{ .abbreviation = qualified };
}

/// Validators that every checked compile runs on its program.
pub fn validators(list: []const checker.validate.Validator) EnvOption {
    return .{ .validators = list };
}

pub fn parseLimits(limits: ParseLimits) EnvOption {
    return .{ .parse_limits = limits };
}

/// Whether the environment has the syntax and functions of optional types.
pub fn optionalTypes(enabled: bool) EnvOption {
    return .{ .optional_types = enabled };
}

pub fn macro(declared: Macro) EnvOption {
    return .{ .macro = declared };
}

// ---------------------------------------------------------------------------
// CEL type constants (mirrors cel-go's cel.StringType, cel.IntType, etc.)
// ---------------------------------------------------------------------------

pub const StringType: Type = .string;
pub const IntType: Type = .int;
pub const UintType: Type = .uint;
pub const DoubleType: Type = .double;
pub const BoolType: Type = .boolean;
pub const BytesType: Type = .bytes;
pub const NullType: Type = .null_type;
pub const DynType: Type = .dyn;
pub const TimestampType: Type = .timestamp;
pub const DurationType: Type = .duration;

pub fn ListType(comptime elem: Type) Type {
    return Type.listOf(elem);
}

pub fn MapType(comptime key: Type, comptime val: Type) Type {
    return Type.mapOf(key, val);
}

pub fn OptionalType(comptime inner: Type) Type {
    return Type.optionalOf(inner);
}

pub fn ObjectType(comptime name: []const u8) Type {
    return .{ .message = name };
}

// Re-export type composite constructors (lowercase aliases)
pub const listOf = Type.listOf;
pub const mapOf = Type.mapOf;
pub const optionalOf = Type.optionalOf;

// ---------------------------------------------------------------------------
// Type definition helpers
// ---------------------------------------------------------------------------

pub const ObjectField = types.ObjectField;

pub fn field(name: []const u8, typ: Type) ObjectField {
    return .{ .name = name, .type = typ };
}

pub fn message(name: []const u8, fields: []const ObjectField) EnvOption {
    return .{ .object = .{ .name = name, .fields = fields } };
}

pub fn customTypes(provider: *types.TypeProvider) EnvOption {
    return .{ .custom_types = provider };
}

// ---------------------------------------------------------------------------
// Core API (free functions - delegate to methods on Env/Program)
// ---------------------------------------------------------------------------

pub fn parseExpr(
    allocator: std.mem.Allocator,
    source: []const u8,
) parse.parser.Error!parse.ast.Ast {
    return parse.parser.parse(allocator, source);
}

pub fn compile(
    allocator: std.mem.Allocator,
    environment: *Env,
    source: []const u8,
) checker.Error!Program {
    return compiler.compile.compile(allocator, environment, source);
}

/// A checked compile that keeps every issue of the environment's validators,
/// warnings too.
pub fn compileWithIssues(
    allocator: std.mem.Allocator,
    environment: *Env,
    source: []const u8,
) checker.Error!CompileIssues {
    return compiler.compile.compileWithIssues(allocator, environment, source);
}

pub fn compileOptimized(
    allocator: std.mem.Allocator,
    environment: *Env,
    source: []const u8,
) (checker.Error || error{OptimizationFailed})!Program {
    var program = try compile(allocator, environment, source);
    errdefer program.deinit();
    compiler.optimize.optimize(allocator, &program, environment, &.{
        compiler.optimize.constantFolding,
        compiler.optimize.precompileArguments,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.OptimizationFailed,
    };
    return program;
}

/// Compiles text that cel.zig wrote from a checked program: a residual, or an
/// unparsed program. Its macros are expanded, so the host macros of
/// `environment` are not applied, which could expand a call of the text once
/// more. The rest is as `compile`.
pub fn compileExpanded(
    allocator: std.mem.Allocator,
    environment: *Env,
    text: []const u8,
) checker.Error!Program {
    return compiler.compile.compileParsed(allocator, environment, try parseExpanded(allocator, environment, text));
}

/// `compileExpanded` for the text of an unchecked program, which it compiles
/// as `compileUnchecked`: a checked compile could run another function.
pub fn compileExpandedUnchecked(
    allocator: std.mem.Allocator,
    environment: *Env,
    text: []const u8,
) parse.parser.Error!Program {
    return compiler.compile.compileParsedUnchecked(allocator, environment, try parseExpanded(allocator, environment, text));
}

/// The tree of written text, which the caller owns.
fn parseExpanded(allocator: std.mem.Allocator, environment: *const Env, text: []const u8) parse.parser.Error!parse.ast.Ast {
    var options = environment.parserOptions();
    options.macros = &.{};
    return parse.parser.parseWithOptions(allocator, text, options);
}

pub fn unparseProgram(allocator: std.mem.Allocator, program: *const Program) std.mem.Allocator.Error![]u8 {
    return parse.unparse.unparse(allocator, &program.ast);
}

pub fn compileParsed(
    analysis_allocator: std.mem.Allocator,
    environment: *Env,
    tree: parse.ast.Ast,
) checker.Error!Program {
    return compiler.compile.compileParsed(analysis_allocator, environment, tree);
}

pub fn compileUnchecked(
    allocator: std.mem.Allocator,
    environment: *Env,
    source: []const u8,
) parse.parser.Error!Program {
    return compiler.compile.compileUnchecked(allocator, environment, source);
}

pub fn compileParsedUnchecked(
    analysis_allocator: std.mem.Allocator,
    environment: *Env,
    tree: parse.ast.Ast,
) parse.parser.Error!Program {
    return compiler.compile.compileParsedUnchecked(analysis_allocator, environment, tree);
}

pub fn prepareEnvironment(environment: *Env) compiler.compile.PrepareError!void {
    return compiler.compile.prepareEnvironment(environment);
}

pub fn evaluate(
    allocator: std.mem.Allocator,
    program: *const Program,
    activation: *const Activation,
    options: EvalOptions,
) env.EvalError!Value {
    return program.evaluate(allocator, activation, options);
}

pub fn evaluateWithScratch(
    scratch: *EvalScratch,
    program: *const Program,
    activation: *const Activation,
) env.EvalError!Value {
    return eval.eval.evalWithScratch(scratch, program, activation);
}

pub fn evaluateWithScratchOptions(
    scratch: *EvalScratch,
    program: *const Program,
    activation: *const Activation,
    options: EvalOptions,
) env.EvalError!Value {
    return eval.eval.evalWithScratchOptions(scratch, program, activation, options);
}

pub fn evaluateBorrowedWithScratch(
    scratch: *EvalScratch,
    program: *const Program,
    activation: *const Activation,
) env.EvalError!Value {
    return eval.eval.evalBorrowedWithScratch(scratch, program, activation);
}

pub fn evaluateBorrowedWithScratchOptions(
    scratch: *EvalScratch,
    program: *const Program,
    activation: *const Activation,
    options: EvalOptions,
) env.EvalError!Value {
    return eval.eval.evalBorrowedWithScratchOptions(scratch, program, activation, options);
}

/// Evaluates and keeps the value of each node. A node in the body of a
/// comprehension macro has none, also when the loop ran once.
pub fn evaluateTracked(
    allocator: std.mem.Allocator,
    program: *const Program,
    activation: *const Activation,
) env.EvalError!eval.TrackedResult {
    return eval.eval.evalTracked(allocator, program, activation);
}

pub fn evaluateTrackedWithOptions(
    allocator: std.mem.Allocator,
    program: *const Program,
    activation: *const Activation,
    options: EvalOptions,
) env.EvalError!eval.TrackedResult {
    return eval.eval.evalTrackedWithOptions(allocator, program, activation, options);
}

pub fn evaluateTrackedWithScratch(
    scratch: *EvalScratch,
    program: *const Program,
    activation: *const Activation,
) env.EvalError!eval.TrackedResult {
    return eval.eval.evalTrackedWithScratch(scratch, program, activation);
}

pub fn evaluateTrackedWithScratchOptions(
    scratch: *EvalScratch,
    program: *const Program,
    activation: *const Activation,
    options: EvalOptions,
) env.EvalError!eval.TrackedResult {
    return eval.eval.evalTrackedWithScratchOptions(scratch, program, activation, options);
}

/// The static cost, without the size of the data, which `EvalOptions.budget`
/// also counts. `CostEstimate` says what its bounds are.
pub fn estimateCost(program: *const Program) CostEstimate {
    return eval.cost.estimateCost(program);
}

pub fn validateProgram(allocator: std.mem.Allocator, program: *const Program) !ValidationResult {
    return checker.validate.validateDefault(allocator, program);
}

// ---------------------------------------------------------------------------
// Compile diagnostics
// ---------------------------------------------------------------------------

pub const Diagnostic = struct {
    error_code: checker.Error,
    source: []const u8,
    message: []const u8,
    offset: u32,
    line: u32,
    column: u32,
    allocator: ?std.mem.Allocator,

    pub fn deinit(self: *Diagnostic) void {
        if (self.allocator) |a| a.free(self.message);
    }

    pub fn format(self: *const Diagnostic, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "{d}:{d}: {s}", .{
            self.line,
            self.column,
            self.message,
        }) catch self.message;
    }
};

pub const CompileResult = union(enum) {
    ok: Program,
    err: Diagnostic,

    pub fn deinit(self: *CompileResult) void {
        switch (self.*) {
            .ok => |*p| p.deinit(),
            .err => |*d| d.deinit(),
        }
    }

    pub fn unwrap(self: CompileResult) checker.Error!Program {
        return switch (self) {
            .ok => |p| p,
            .err => |d| d.error_code,
        };
    }
};

pub fn compileWithDiagnostic(
    allocator: std.mem.Allocator,
    environment: *Env,
    source: []const u8,
) CompileResult {
    var outcome = compiler.compile.compileWithIssues(allocator, environment, source) catch |err| {
        return .{ .err = diagnostic(allocator, source, err, @errorName(err), 0) };
    };
    // Only the issues: the program is the caller's.
    defer outcome.issues.deinit();
    if (outcome.program) |program| return .{ .ok = program };
    // Without a program one issue is an error.
    const issue = for (outcome.issues.issues.items) |issue| {
        if (issue.severity == .err) break issue;
    } else unreachable;
    return .{ .err = diagnostic(allocator, source, error.ValidationFailed, issue.message, issue.offset) };
}

/// A diagnostic at the byte `offset` of `source`, with a copy of `text`.
fn diagnostic(
    allocator: std.mem.Allocator,
    source: []const u8,
    error_code: checker.Error,
    text: []const u8,
    offset: u32,
) Diagnostic {
    const before = source[0..@min(offset, source.len)];
    const line_start = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |newline| newline + 1 else 0;
    // Columns count code points.
    var column: u32 = 1;
    for (before[line_start..]) |byte| column += @intFromBool(byte & 0xC0 != 0x80);
    const copy: ?[]u8 = allocator.dupe(u8, text) catch null;
    return .{
        .error_code = error_code,
        .source = source,
        // Without memory for a copy, only the name of the error remains.
        .message = copy orelse @errorName(error_code),
        .offset = offset,
        .line = @intCast(1 + std.mem.count(u8, before, "\n")),
        .column = column,
        .allocator = if (copy != null) allocator else null,
    };
}

// ---------------------------------------------------------------------------
// Source caching (stores source text for later recompilation)
// ---------------------------------------------------------------------------

pub fn cacheSource(allocator: std.mem.Allocator, source: []const u8) std.mem.Allocator.Error![]u8 {
    var buf = std.ArrayListUnmanaged(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "CEL0");
    const source_len: u32 = @intCast(source.len);
    try buf.appendSlice(allocator, std.mem.asBytes(&source_len));
    try buf.appendSlice(allocator, source);
    return buf.toOwnedSlice(allocator);
}

pub fn restoreFromSource(
    allocator: std.mem.Allocator,
    environment: *Env,
    data: []const u8,
) error{ InvalidData, OutOfMemory, ValidationFailed }!Program {
    if (data.len < 8) return error.InvalidData;
    if (!std.mem.eql(u8, data[0..4], "CEL0")) return error.InvalidData;
    const source_len = std.mem.readInt(u32, data[4..8], .little);
    if (source_len > data.len -| 8) return error.InvalidData;
    const source = data[8..][0..source_len];
    return compiler.compile.compile(allocator, environment, source) catch |err| switch (err) {
        error.OutOfMemory, error.ValidationFailed => |passed| passed,
        else => error.InvalidData,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test {
    _ = parse;
    _ = checker;
    _ = compiler;
    _ = env;
    _ = eval;
    _ = library;
    _ = util;
    _ = @import("extend_test.zig");
    _ = @import("functions_test.zig");
    _ = @import("options_test.zig");
    _ = @import("prefix_order_test.zig");
    _ = @import("type_value_test.zig");
}

test "each library of cel.zig says that its functions are pure" {
    for ([_]Library{
        strings, math, protos,  lists,  listsWith(.{ .max_range = 1 }), sets,      regex,          re2,                             json, maps,
        format,  hash, network, semver, urls,                           jsonpatch, comprehensions, library.stdlib.standard_library,
    }) |shipped| {
        errdefer std.debug.print("library: {s}\n", .{shipped.name});
        var environment = try Env.init(std.testing.allocator, &.{.{ .library = shipped }});
        defer environment.deinit();
        for (environment.overloads.items) |added| try std.testing.expectEqual(@as(?bool, true), added.pure);
        for (environment.dynamic_functions.items) |added| try std.testing.expectEqual(@as(?bool, true), added.pure);
    }
}

test "Type resolves builtins and composites" {
    var provider = try env.types.TypeProvider.init(std.testing.allocator);
    defer provider.deinit();
    const b = provider.builtins;

    for ([_]struct { Type, TypeRef }{
        .{ StringType, b.string_type },
        .{ IntType, b.int_type },
        .{ UintType, b.uint_type },
        .{ DoubleType, b.double_type },
        .{ BoolType, b.bool_type },
        .{ BytesType, b.bytes_type },
        .{ NullType, b.null_type },
        .{ DynType, b.dyn_type },
        .{ TimestampType, b.timestamp_type },
        .{ DurationType, b.duration_type },
        .{ ListType(StringType), try provider.listOf(b.string_type) },
        .{ MapType(StringType, IntType), try provider.mapOf(b.string_type, b.int_type) },
        .{ OptionalType(BoolType), try provider.optionalOf(b.bool_type) },
        .{
            ListType(MapType(StringType, ListType(IntType))),
            try provider.listOf(try provider.mapOf(b.string_type, try provider.listOf(b.int_type))),
        },
    }) |case| {
        try std.testing.expectEqual(case[1], try case[0].resolve(&provider));
    }
}

test "a field of cel.message can be a list or a map" {
    var environment = try Env.init(std.testing.allocator, &.{
        message("t.M", &.{
            field("xs", ListType(IntType)),
            field("m", MapType(StringType, UintType)),
            field("ms", ListType(ObjectType("t.M"))),
        }),
        variable("p", ObjectType("t.M")),
    });
    defer environment.deinit();
    // A variable of the message type has its fields.
    var of_variable = try environment.compile("p.xs + [1]");
    of_variable.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    var program = try compile(std.testing.allocator, &environment,
        \\t.M{xs: [1], m: {'a': 2u}, ms: [t.M{}]}.ms == [t.M{xs: [], m: {}}] &&
        \\t.M{xs: [1]}.xs == [1] && t.M{m: {'a': 2u}}.m['a'] == 2u && !has(t.M{xs: []}.xs) &&
        \\t.M{xs: [], m: {}} == t.M{}
    );
    defer program.deinit();
    const result = try program.evaluate(std.testing.allocator, &activation, .{});
    try std.testing.expect(result.bool);
}

test "customTypes with external TypeProvider" {
    var provider = try env.types.TypeProvider.init(std.testing.allocator);
    defer provider.deinit();
    _ = try provider.defineMessage("Widget", &.{
        .{ .name = "name", .type = StringType },
        .{ .name = "count", .type = IntType },
    });

    var environment = try Env.init(std.testing.allocator, &.{
        customTypes(&provider),
        variable("w", ObjectType("Widget")),
    });
    defer environment.deinit();

    var program = try environment.compile("w.name");
    defer program.deinit();
}

test "Program.evaluate reads a struct context" {
    var environment = try Env.init(std.testing.allocator, &.{
        variable("name", StringType),
        variable("age", IntType),
        variable("active", BoolType),
        variable("score", DoubleType),
        variable("missing", NullType),
    });
    defer environment.deinit();

    for ([_]struct { []const u8, Value }{
        .{ "name == 'Alice'", .{ .bool = true } },
        .{ "name == 'Bob'", .{ .bool = false } },
        .{ "age > 18", .{ .bool = true } },
        .{ "age - 32", .{ .int = -7 } },
        .{ "!active", .{ .bool = false } },
        .{ "score > 3.0", .{ .bool = true } },
        .{ "missing == null", .{ .bool = true } },
    }) |case| {
        errdefer std.debug.print("expression: {s}\n", .{case[0]});
        var program = try environment.compile(case[0]);
        defer program.deinit();
        var result = try program.evaluate(std.testing.allocator, .{
            .name = "Alice",
            .age = @as(i64, 25),
            .active = true,
            .score = @as(f64, 3.14),
            .missing = @as(?i64, null),
        }, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(case[1].eql(result));
    }
}

test "a result is read by the accessor of its type" {
    var environment = try Env.init(std.testing.allocator, &.{});
    defer environment.deinit();
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    var program = try compile(std.testing.allocator, &environment, "[true, 42, 'hello', null]");
    defer program.deinit();
    var result = try program.evaluate(std.testing.allocator, &activation, .{});
    defer result.deinit(std.testing.allocator);
    const items = result.list.items;
    try std.testing.expectEqual(@as(?bool, true), items[0].toBool());
    try std.testing.expectEqual(@as(?i64, null), items[0].toInt());
    try std.testing.expectEqual(@as(?i64, 42), items[1].toInt());
    try std.testing.expectEqualStrings("hello", items[2].toString().?);
    try std.testing.expect(items[3].isNull());
}

test "compileWithDiagnostic success and failure" {
    var environment = try Env.init(std.testing.allocator, &.{});
    defer environment.deinit();

    var ok = compileWithDiagnostic(std.testing.allocator, &environment, "1 + 2");
    defer ok.deinit();
    try std.testing.expect(ok == .ok);

    for ([_][]const u8{ "missing_var", "1 + 'x'", "(" }) |expr| {
        var result = compileWithDiagnostic(std.testing.allocator, &environment, expr);
        defer result.deinit();
        try std.testing.expect(result == .err);
    }
}

test "a cached source restores to the same program, and other data does not" {
    var environment = try Env.init(std.testing.allocator, &.{
        variable("x", IntType),
    });
    defer environment.deinit();

    const data = try cacheSource(std.testing.allocator, "x + 1");
    defer std.testing.allocator.free(data);
    var restored = try restoreFromSource(std.testing.allocator, &environment, data);
    defer restored.deinit();
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.put("x", .{ .int = 10 });
    const result = try restored.evaluate(std.testing.allocator, &activation, .{});
    try std.testing.expectEqual(11, result.int);

    for ([_][]const u8{ "", "CEL", "CEL0", "XXXX\x00\x00\x00\x00", "CEL0\xff\xff\xff\xff" }) |invalid| {
        try std.testing.expectError(error.InvalidData, restoreFromSource(std.testing.allocator, &environment, invalid));
    }
}

test "budget enforcement" {
    var environment = try Env.init(std.testing.allocator, &.{});
    defer environment.deinit();
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    for ([_]struct { expr: []const u8, budget: u64, succeeds: bool }{
        .{ .expr = "1", .budget = 1, .succeeds = true },
        .{ .expr = "1", .budget = 0, .succeeds = false },
        .{ .expr = "1 + 2", .budget = 3, .succeeds = true },
        .{ .expr = "1 + 2", .budget = 1, .succeeds = false },
    }) |case| {
        var program = try environment.compile(case.expr);
        defer program.deinit();
        const result = program.evaluate(std.testing.allocator, &activation, .{ .budget = case.budget });
        if (case.succeeds) {
            var v = try result;
            v.deinit(std.testing.allocator);
        } else {
            try std.testing.expectError(error.CostBudgetExceeded, result);
        }
    }
}
