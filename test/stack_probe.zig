//! Measures the Debug stack that each kind of expression node costs the
//! functions that recurse over an expression, and fails when a weight in
//! `cel.parse.parser.stackWeight` is below it. Run `zig build stack-probe`.
//!
//! An expression of `n` levels of one shape runs on a thread whose stack is
//! painted with a pattern. The deepest changed byte gives the stack use, and
//! the difference between two sizes gives the cost of one level. A level that
//! holds nodes of other kinds charges those their committed weight.

const builtin = @import("builtin");
const std = @import("std");
const cel = @import("cel");

const parser = cel.parse.parser;
const StackKind = parser.StackKind;
const stackWeight = parser.stackWeight;

comptime {
    if (builtin.mode != .debug) @compileError("the weights are of Debug frames");
}

/// `open ** n ++ core ++ close ** n`.
const Shape = struct {
    kind: StackKind,
    open: []const u8 = "",
    core: []const u8,
    close: []const u8 = "",
    /// The other nodes that one level adds to the path through the tree.
    others: []const StackKind = &.{},
    /// Whether a macro takes the expression and copies it. The parser, which
    /// recurses over its height to copy it, is then measured too.
    copied: bool = false,
};

const shapes = [_]Shape{
    .{ .kind = .unary, .open = "!", .core = "b" },
    .{ .kind = .unary, .open = "-", .core = "i" },
    .{ .kind = .arithmetic, .core = "i", .close = " + i" },
    .{ .kind = .arithmetic, .open = "i + (", .core = "i", .close = ")" },
    .{ .kind = .arithmetic, .core = "d", .close = " * d" },
    .{ .kind = .arithmetic, .core = "s", .close = " + s" },
    .{ .kind = .arithmetic, .core = "[i]", .close = " + [i]" },
    .{ .kind = .comparison, .core = "b", .close = " == b" },
    .{ .kind = .comparison, .open = "b != (", .core = "b", .close = ")" },
    .{ .kind = .comparison, .core = "b", .close = " < true" },
    .{ .kind = .comparison, .core = "b", .close = " in [true]" },
    .{ .kind = .logical, .core = "b", .close = " && b" },
    .{ .kind = .logical, .open = "(", .core = "b", .close = " && b)" },
    .{ .kind = .logical, .open = "b || (", .core = "b", .close = ")" },
    .{ .kind = .conditional, .open = "b ? i : ", .core = "i" },
    .{ .kind = .conditional, .open = "(", .core = "b", .close = " ? b : b)" },
    .{ .kind = .conditional, .open = "b ? (", .core = "i", .close = ") : i" },
    .{ .kind = .list, .open = "[", .core = "i", .close = "]" },
    .{ .kind = .list, .open = "[?optional.of(", .core = "i", .close = ")]", .others = &.{.receiver_call} },
    .{ .kind = .map, .open = "{1: ", .core = "i", .close = "}" },
    .{ .kind = .message, .open = "M{f: ", .core = "i", .close = "}" },
    .{ .kind = .call, .open = "int(", .core = "i", .close = ")" },
    .{ .kind = .call, .open = "f(", .core = "i", .close = ")" },
    .{ .kind = .call, .open = "size([", .core = "i", .close = "])", .others = &.{.list} },
    .{ .kind = .receiver_call, .core = "s", .close = ".replace('a', 'b')" },
    .{ .kind = .receiver_call, .open = "s.replace('a', ", .core = "s", .close = ")" },
    .{ .kind = .receiver_call, .open = "math.abs(", .core = "i", .close = ")" },
    .{ .kind = .receiver_call, .core = "i", .close = ".g()" },
    .{ .kind = .receiver_call, .core = "optional.none()", .close = ".or(optional.none())" },
    .{ .kind = .receiver_call, .open = "optional.none().orValue(", .core = "i", .close = ")" },
    // An exhaustive evaluation reads these arguments too.
    .{ .kind = .receiver_call, .open = "optional.of(i).orValue(", .core = "i", .close = ")" },
    .{ .kind = .receiver_call, .open = "optional.of(i).or(", .core = "optional.of(i)", .close = ")" },
    .{ .kind = .receiver_call, .open = "string(s.matches(", .core = "s", .close = "))", .others = &.{.call} },
    .{ .kind = .select, .core = "x", .close = ".a" },
    .{ .kind = .select, .core = "x", .close = ".?a" },
    .{ .kind = .select, .core = "m", .close = ".g" },
    .{ .kind = .index, .core = "x", .close = "['a']" },
    .{ .kind = .index, .core = "l", .close = "[0]" },
    .{ .kind = .index, .open = "x[", .core = "'a'", .close = "]" },
    .{ .kind = .has, .open = "has({'a': ", .core = "true", .close = "}.a)", .others = &.{ .select, .map } },
    .{ .kind = .bind, .open = "cel.bind(v, i, ", .core = "v", .close = ")" },
    .{ .kind = .bind, .open = "cel.bind(v, ", .core = "i", .close = ", v)" },
    .{ .kind = .block, .open = "cel.block([i], ", .core = "i", .close = ")" },
    .{ .kind = .block, .open = "cel.block([", .core = "i", .close = "], cel.index(0))", .others = &.{.list} },
    .{ .kind = .all, .open = "[i].all(a, ", .core = "true", .close = ")" },
    .{ .kind = .all, .open = "[i].all(k, v, ", .core = "true", .close = ")" },
    .{ .kind = .all, .open = "{1: i}.all(a, ", .core = "true", .close = ")" },
    .{ .kind = .exists, .open = "[i].exists(a, ", .core = "true", .close = ")" },
    .{ .kind = .exists, .open = "[i].exists(k, v, ", .core = "true", .close = ")" },
    .{ .kind = .exists, .open = "{1: i}.exists(a, ", .core = "true", .close = ")" },
    .{ .kind = .exists_one, .open = "[i].exists_one(a, ", .core = "true", .close = ")" },
    .{ .kind = .exists_one, .open = "[i].exists_one(k, v, ", .core = "true", .close = ")" },
    .{ .kind = .exists_one, .open = "{1: i}.exists_one(a, ", .core = "true", .close = ")" },
    .{ .kind = .filter, .core = "[i]", .close = ".filter(a, true)" },
    // Host macros, whose nodes the parser makes.
    .{ .kind = .filter, .core = "[i]", .close = ".same()" },
    .{ .kind = .select, .core = "x", .close = ".a", .copied = true },
    .{ .kind = .arithmetic, .core = "i", .close = " + i", .copied = true },
    .{ .kind = .filter, .open = "[i].filter(a, size(", .core = "[i]", .close = ") > 0)", .others = &.{ .comparison, .call } },
    .{ .kind = .map_macro, .core = "[i]", .close = ".map(a, a)" },
    .{ .kind = .map_macro, .open = "[i].map(a, ", .core = "i", .close = ")" },
    .{ .kind = .map_filter, .core = "[i]", .close = ".map(a, true, a)" },
    .{ .kind = .map_filter, .open = "[i].map(a, true, ", .core = "i", .close = ")" },
    .{ .kind = .map_filter, .open = "[i].map(a, size(", .core = "[i]", .close = ") > 0, a)", .others = &.{ .comparison, .call } },
    .{ .kind = .sort_by, .core = "[i]", .close = ".sortBy(a, a)" },
    .{ .kind = .sort_by, .open = "[i].sortBy(a, size(", .core = "[i]", .close = "))", .others = &.{.call} },
    .{ .kind = .opt_map, .core = "optional.of(i)", .close = ".optMap(a, a)" },
    .{ .kind = .opt_map, .open = "optional.of(i).optMap(a, ", .core = "i", .close = ")" },
    .{ .kind = .opt_flat_map, .core = "optional.of(i)", .close = ".optFlatMap(a, optional.of(a))" },
    .{ .kind = .opt_flat_map, .open = "optional.of(i).optFlatMap(a, ", .core = "optional.of(i)", .close = ")" },
    .{ .kind = .transform_list, .core = "[i]", .close = ".transformList(k, v, v)" },
    .{ .kind = .transform_list, .open = "[i].transformList(k, v, ", .core = "i", .close = ")" },
    .{ .kind = .transform_list_filter, .core = "[i]", .close = ".transformList(k, v, true, v)" },
    .{ .kind = .transform_list_filter, .open = "[i].transformList(k, v, true, ", .core = "i", .close = ")" },
    .{ .kind = .transform_map, .core = "{1: i}", .close = ".transformMap(k, v, v)" },
    .{ .kind = .transform_map, .open = "{1: i}.transformMap(k, v, ", .core = "i", .close = ")" },
    .{ .kind = .transform_map_filter, .core = "{1: i}", .close = ".transformMap(k, v, true, v)" },
    .{ .kind = .transform_map_filter, .open = "{1: i}.transformMap(k, v, true, ", .core = "i", .close = ")" },
    .{ .kind = .transform_map_entry, .core = "{1: i}", .close = ".transformMapEntry(k, v, {k: v})" },
    .{ .kind = .transform_map_entry, .open = "{1: i}.transformMapEntry(k, v, {k: ", .core = "i", .close = "})", .others = &.{.map} },
    .{ .kind = .transform_map_entry_filter, .core = "{1: i}", .close = ".transformMapEntry(k, v, true, {k: v})" },
    .{ .kind = .transform_map_entry_filter, .open = "{1: i}.transformMapEntry(k, v, true, {k: ", .core = "i", .close = "})", .others = &.{.map} },
};

/// A value of up to `value.max_value_depth` levels recurses below the deepest
/// node. Each chain here ends in a leaf that walks such a value in one way. The
/// activation gives `z` as such a value and `p` as the bytes of a message that
/// nests as deep as the decoder accepts.
const deep_shapes = [_]Shape{
    // A copy and the release of it.
    .{ .kind = .arithmetic, .core = "size([z])", .close = " - 1" },
    .{ .kind = .comparison, .core = "[z] == [z]", .close = " == true" },
    // The conversion to a `google.protobuf.Value`.
    .{ .kind = .arithmetic, .core = "size(M{f: z}.f)", .close = " - 1" },
    .{ .kind = .arithmetic, .core = "size(json.marshal(z))", .close = " - 1" },
    .{ .kind = .arithmetic, .core = "size('%s'.format([z]))", .close = " - 1" },
    // A residual writes `z`, as `u` is unknown.
    .{ .kind = .comparison, .core = "u == z", .close = " == true" },
    // The decoder.
    .{ .kind = .arithmetic, .core = "size([google.protobuf.Any{type_url: 'type.googleapis.com/M', value: p}])", .close = " - 1" },
};
const deep_levels = 248;
const message_levels = 99;

/// Both sizes stay below `max_left_deep_operands`, so that a chain keeps one
/// level per operand.
const small_levels = 8;
const large_levels = 40;

/// A `&&` chain has no limit of its own. This is the length that it must take.
const most_levels = 10_000;

/// The weights cover the recursion. The frames around it and at its leaf, a
/// walk of a deep value among them, come on top, and must leave half of the
/// margin below 8 MiB to the caller.
const most_stack = parser.max_stack_weight + 1024 * 1024;

const stack_size = 16 * 1024 * 1024;
const paint = 0xa5;
const painted_word: u64 = 0x0101010101010101 * paint;

extern "c" fn pthread_attr_setstack(attr: *std.c.pthread_attr_t, addr: *anyopaque, size: usize) c_int;
extern "c" fn printf(format: [*:0]const u8, ...) c_int;

const gpa = std.heap.c_allocator;

pub fn main() !void {
    var environment = try makeEnv();
    defer environment.deinit();
    var activation = try makeActivation(&environment);
    defer activation.deinit();
    // Made here: a copy of `z` on the measured stack would cover what is
    // measured.
    var unknowns = cel.Activation.init(gpa);
    defer unknowns.deinit();
    for ([_][]const u8{ "b", "i", "d", "s", "x", "l", "m", "u" }) |name| try unknowns.addUnknownVariable(name);
    try unknowns.put("z", activation.get("z").?);
    const activations: Activations = .{ .known = &activation, .unknowns = &unknowns };

    const stack = try gpa.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_max), stack_size);
    defer gpa.free(stack);
    @memset(stack, paint);

    var measured = std.EnumArray(StackKind, usize).initFill(0);
    var deepest: usize = 0;
    var failed = false;

    _ = printf("shape | bytes per level | levels accepted | stack at that size\n");
    for (shapes) |shape| {
        const small = try measure(&environment, activations, stack, shape, small_levels);
        const large = try measure(&environment, activations, stack, shape, large_levels);
        const per_level = (large -| small) / (large_levels - small_levels);

        var others: usize = 0;
        for (shape.others) |kind| others += stackWeight(kind);
        const own = per_level -| others;
        measured.set(shape.kind, @max(measured.get(shape.kind), own));

        const levels = try acceptedLevels(&environment, shape);
        const used = try measure(&environment, activations, stack, shape, levels);
        deepest = @max(deepest, used);
        _ = printf(
            "%.*s%.*s%.*s | %zu | %zu | %zu\n",
            len(shape.open),
            shape.open.ptr,
            len(shape.core),
            shape.core.ptr,
            len(shape.close),
            shape.close.ptr,
            per_level,
            levels,
            used,
        );
    }

    _ = printf("\ndeep leaf | stack of the tallest chain over it\n");
    for (deep_shapes) |shape| {
        const used = try measure(&environment, activations, stack, shape, try acceptedLevels(&environment, shape));
        deepest = @max(deepest, used);
        _ = printf("%.*s | %zu\n", len(shape.core), shape.core.ptr, used);
    }

    _ = printf("\nkind | measured | committed\n");
    for (std.enums.values(StackKind)) |kind| {
        if (kind == .leaf) continue;
        const committed = stackWeight(kind);
        const low = measured.get(kind) > committed;
        failed = failed or low;
        const name = @tagName(kind);
        _ = printf("%s | %zu | %u%s\n", name.ptr, measured.get(kind), committed, @as([*:0]const u8, if (low) "  TOO LOW" else ""));
    }

    _ = printf("\nmost stack of an accepted expression: %zu bytes\n", deepest);
    if (deepest > most_stack) {
        _ = printf("it is above max_stack_weight plus the frames around the recursion, %zu\n", @as(usize, most_stack));
        failed = true;
    }
    if (failed) std.process.exit(1);
}

fn len(text: []const u8) c_int {
    return @intCast(text.len);
}

fn makeEnv() !cel.Env {
    var environment = try cel.Env.init(gpa, &.{
        cel.variable("b", cel.BoolType),
        cel.variable("i", cel.IntType),
        cel.variable("d", cel.DoubleType),
        cel.variable("s", cel.StringType),
        cel.variable("x", cel.DynType),
        cel.variable("l", cel.DynType),
        cel.variable("z", cel.DynType),
        cel.variable("u", cel.DynType),
        cel.variable("p", cel.BytesType),
        cel.withLibrary(cel.strings),
        cel.withLibrary(cel.json),
        cel.withLibrary(cel.math),
        cel.withLibrary(cel.lists),
        cel.withLibrary(cel.comprehensions),
        cel.macro(.{ .name = "same", .receiver = true, .args = 0, .expand = same }),
        cel.macro(.{ .name = "twice", .args = 1, .expand = twice }),
    });
    const dyn = environment.types.builtins.dyn_type;
    const message = try environment.addMessage("M");
    try environment.addProtobufField("M", "f", 1, dyn, .{ .singular = .{ .message = "google.protobuf.Value" } });
    try environment.addMessageField("M", "g", message);
    try environment.addProtobufField("M", "n", 9, try environment.types.mapOf(environment.types.builtins.string_type, message), .{ .map = .{ .key = .string, .value = .{ .message = "M" } } });
    try environment.addVarTyped("m", message);
    _ = try environment.addFunction("f", false, &.{dyn}, dyn, identity);
    _ = try environment.addFunction("g", true, &.{dyn}, dyn, identity);
    return environment;
}

fn identity(allocator: std.mem.Allocator, args: []const cel.Value) cel.env.EvalError!cel.Value {
    return args[0].clone(allocator);
}

/// `x.same()` is `x.filter(v, true)`.
fn same(_: ?*anyopaque, _: std.mem.Allocator, _: cel.parse.macro.CallSite) std.mem.Allocator.Error!?*const cel.Template {
    return &.{ .receiver_call = .{ .target = &.target, .name = "filter", .args = &.{ &.{ .fresh = 0 }, &.{ .boolean = true } } } };
}

/// `twice(e)` is `[e, e]`.
fn twice(_: ?*anyopaque, _: std.mem.Allocator, _: cel.parse.macro.CallSite) std.mem.Allocator.Error!?*const cel.Template {
    return &.{ .list = &.{ &.{ .arg = 0 }, &.{ .arg = 0 } } };
}

/// `x` is a map nested under the key `a`, and `l` a list nested at index 0, so
/// that the chains over them evaluate to the end.
fn makeActivation(environment: *cel.Env) !cel.Activation {
    var activation = cel.Activation.init(gpa);
    try activation.put("b", .{ .bool = true });
    try activation.put("i", .{ .int = 1 });
    try activation.put("d", .{ .double = 1 });
    try activation.putString("s", "a");
    inline for (.{ .{ "x", "{'a': ", "}" }, .{ "l", "[", "]" } }) |nest| {
        const source = try repeat(nest[1], "1", nest[2], large_levels + 1);
        defer gpa.free(source);
        var program = try cel.compile(gpa, environment, source);
        defer program.deinit();
        var result = try cel.evaluate(gpa, &program, &activation, .{});
        defer result.deinit(gpa);
        try activation.put(nest[0], result);
    }
    const source = try repeat("[", "1", "]", deep_levels);
    defer gpa.free(source);
    var program = try cel.compile(gpa, environment, source);
    defer program.deinit();
    var result = try cel.evaluate(gpa, &program, &activation, .{});
    defer result.deinit(gpa);
    try activation.put("z", result);
    const payload = try nestedMessage(message_levels);
    defer gpa.free(payload);
    try activation.put("p", .{ .bytes = payload });
    return activation;
}

/// The bytes of a message `M` that nests `levels` deep through its map `M.n`,
/// which takes more of the decoder than a message field does.
fn nestedMessage(levels: usize) ![]u8 {
    var inner: std.ArrayListUnmanaged(u8) = .empty;
    defer inner.deinit(gpa);
    for (0..levels) |_| {
        // The value of the entry, field 2, and then the entry, field 9.
        for ([_]u8{ 0x12, 0x4a }) |tag| {
            var header: [11]u8 = @splat(tag);
            var at: usize = 1;
            var rest = inner.items.len;
            while (rest >= 0x80) : (rest >>= 7) {
                header[at] = @as(u8, @truncate(rest)) | 0x80;
                at += 1;
            }
            header[at] = @intCast(rest);
            try inner.insertSlice(gpa, 0, header[0 .. at + 1]);
        }
    }
    return inner.toOwnedSlice(gpa);
}

fn repeat(open: []const u8, core: []const u8, close: []const u8, levels: usize) ![]u8 {
    const out = try gpa.alloc(u8, (open.len + close.len) * levels + core.len);
    var at: usize = 0;
    for (0..levels) |_| {
        @memcpy(out[at..][0..open.len], open);
        at += open.len;
    }
    @memcpy(out[at..][0..core.len], core);
    at += core.len;
    for (0..levels) |_| {
        @memcpy(out[at..][0..close.len], close);
        at += close.len;
    }
    return out;
}

/// The largest number of levels of `shape` that the parser accepts, up to
/// `most_levels`.
fn acceptedLevels(environment: *const cel.Env, shape: Shape) !usize {
    if (try accepts(environment, shape, most_levels)) return most_levels;
    var low: usize = 0;
    var high: usize = most_levels;
    while (low + 1 < high) {
        const mid = low + (high - low) / 2;
        if (try accepts(environment, shape, mid)) low = mid else high = mid;
    }
    return low;
}

fn sourceOf(shape: Shape, levels: usize) ![]u8 {
    const source = try repeat(shape.open, shape.core, shape.close, levels);
    if (!shape.copied) return source;
    defer gpa.free(source);
    return std.mem.concat(gpa, u8, &.{ "twice(", source, ")" });
}

fn accepts(environment: *const cel.Env, shape: Shape, levels: usize) !bool {
    const source = try sourceOf(shape, levels);
    defer gpa.free(source);
    var tree = cel.parse.parseWithOptions(gpa, source, environment.parserOptions()) catch |err| switch (err) {
        error.ExpressionNestingExceeded => return false,
        else => return err,
    };
    tree.deinit();
    return true;
}

/// The values of the variables, and one that leaves all of them but `z`
/// unknown.
const Activations = struct { known: *cel.Activation, unknowns: *cel.Activation };

const Job = struct {
    environment: *cel.Env,
    activations: Activations,
    trees: [3]cel.parse.ast.Ast,
    /// Parsed on the measured stack too.
    parsed: ?[]const u8,
    failure: ?anyerror = null,
};

/// Returns the stack that the functions over a `levels` deep `shape` use. Of
/// the parser only the copy of a macro's argument is among them: the nesting
/// limit bounds its other recursion.
fn measure(environment: *cel.Env, activations: Activations, stack: []align(std.heap.page_size_max) u8, shape: Shape, levels: usize) !usize {
    const source = try sourceOf(shape, levels);
    defer gpa.free(source);

    var job: Job = .{
        .environment = environment,
        .activations = activations,
        .trees = undefined,
        .parsed = if (shape.copied) source else null,
    };
    for (&job.trees) |*tree| tree.* = try cel.parse.parseWithOptions(gpa, source, environment.parserOptions());

    var attr: std.c.pthread_attr_t = undefined;
    if (std.c.pthread_attr_init(&attr) != .SUCCESS) return error.ThreadAttributes;
    defer _ = std.c.pthread_attr_destroy(&attr);
    if (pthread_attr_setstack(&attr, stack.ptr, stack.len) != 0) return error.ThreadStack;
    var thread: std.c.pthread_t = undefined;
    if (std.c.pthread_create(&thread, &attr, run, &job) != .SUCCESS) return error.ThreadStart;
    if (std.c.pthread_join(thread, null) != .SUCCESS) return error.ThreadJoin;
    if (job.failure) |err| {
        _ = printf("failed on %.*s\n", len(source), source.ptr);
        return err;
    }

    const words = std.mem.bytesAsSlice(u64, stack);
    var low: usize = 0;
    while (low < words.len and words[low] == painted_word) low += 1;
    const untouched = low * @sizeOf(u64);
    @memset(stack[untouched..], paint);
    return stack.len - untouched;
}

fn run(context: ?*anyopaque) callconv(.c) ?*anyopaque {
    const job: *Job = @ptrCast(@alignCast(context.?));
    exercise(job) catch |err| {
        job.failure = err;
    };
    return null;
}

/// Every function that recurses over an expression tree. An evaluation may
/// fail: it has recursed to the failing node by then.
fn exercise(job: *Job) !void {
    const environment = job.environment;
    const activations = job.activations;

    if (job.parsed) |source| {
        var tree = try cel.parse.parseWithOptions(gpa, source, environment.parserOptions());
        tree.deinit();
    }

    var checked = try cel.compileParsed(gpa, environment, job.trees[0]);
    defer checked.deinit();
    try useProgram(&checked, activations);

    var optimized = try cel.compileParsed(gpa, environment, job.trees[1]);
    defer optimized.deinit();
    try cel.compiler.optimize.optimize(gpa, &optimized, environment, &.{
        cel.compiler.optimize.constantFolding,
        cel.compiler.optimize.precompileArguments,
    });
    try useProgram(&optimized, activations);

    var unchecked = try cel.compileParsedUnchecked(gpa, environment, job.trees[2]);
    defer unchecked.deinit();
    try useProgram(&unchecked, activations);
}

fn useProgram(program: *const cel.Program, activations: Activations) !void {
    const activation = activations.known;
    for ([_]bool{ false, true }) |exhaustive| {
        if (program.evaluate(gpa, activation, .{ .exhaustive = exhaustive })) |result| {
            var owned = result;
            owned.deinit(gpa);
        } else |err| {
            if (err == error.OutOfMemory) return err;
        }
    }

    for ([_]*cel.Activation{ activation, activations.unknowns }) |input| {
        if (cel.eval.residual.partialEvaluate(gpa, program, input)) |result| {
            var owned = result;
            owned.deinit();
        } else |err| {
            if (err == error.OutOfMemory) return err;
        }
    }

    std.mem.doNotOptimizeAway(cel.estimateCost(program));
    gpa.free(try cel.unparseProgram(gpa, program));
    var validation = try cel.validateProgram(gpa, program);
    validation.deinit();
    const validate = cel.checker.validate;
    var literals = try validate.validate(gpa, program, &.{ validate.homogeneousLiterals, validate.timeLiteralValidator });
    literals.deinit();
}
