const std = @import("std");
const ast = @import("../parse/ast.zig");
const env_mod = @import("../env/env.zig");
const eval_mod = @import("../eval/eval.zig");
const limits = @import("../eval/limits.zig");
const program_mod = @import("program.zig");
const value_mod = @import("../env/value.zig");
const activation_mod = @import("../eval/activation.zig");
const cpu_time = @import("../util/cpu_time.zig");
const static_bool = @import("static_bool.zig");

pub const Program = program_mod.Program;
pub const Env = env_mod.Env;

pub const OptimizationPass = *const fn (
    allocator: std.mem.Allocator,
    program: *Program,
    env: *const Env,
) anyerror!void;

pub fn optimize(
    allocator: std.mem.Allocator,
    program: *Program,
    env: *const Env,
    passes: []const OptimizationPass,
) !void {
    for (passes) |pass| try pass(allocator, program, env);
}

/// The units that constant folding may spend in one pass over a program: at
/// most 10 MiB of allocation and some milliseconds.
const folding_budget = 10_000;

/// The longest string or bytes value that becomes a literal.
const max_folded_len = 4096;

/// Returns true when a node's tag denotes a compile-time literal.
fn isLiteral(tag: ast.Tag) bool {
    return switch (tag) {
        .literal_int,
        .literal_uint,
        .literal_double,
        .literal_string,
        .literal_bytes,
        .literal_bool,
        .literal_null,
        => true,
        else => false,
    };
}

/// Convert a runtime Value into an AST Data literal node, interning strings
/// into the AST string table when needed. Returns null if the value type
/// cannot be represented as a literal AST node.
fn valueToData(
    tree: *ast.Ast,
    val: value_mod.Value,
) !?ast.Data {
    return switch (val) {
        .int => |v| .{ .literal_int = v },
        .uint => |v| .{ .literal_uint = v },
        // An infinite or NaN double and a string that is not UTF-8 have no
        // literal form, so the unparsed program could not hold them.
        .double => |v| if (std.math.isFinite(v)) .{ .literal_double = v } else null,
        .bool => |v| .{ .literal_bool = v },
        .null => .literal_null,
        .string => |s| if (s.len <= max_folded_len and std.unicode.utf8ValidateSlice(s)) .{ .literal_string = try tree.strings.intern(tree.allocator, s) } else null,
        .bytes => |b| if (b.len <= max_folded_len) .{ .literal_bytes = try tree.strings.intern(tree.allocator, b) } else null,
        else => null,
    };
}

/// Puts a literal at `index`. The resolutions and the prepared argument of
/// the node it replaces do not apply to a literal.
fn replaceWithLiteral(program: *Program, index: ast.Index, data: ast.Data) void {
    const i = @backingInt(index);
    program.ast.nodes.items[i].data = data;
    program.call_resolution.items[i] = .none;
    program.operator_resolution.items[i] = null;
    if (program.name_of.len != 0) program.name_of[i] = 0;
    program.destroyPrepared(i);
}

/// Puts the descendant at `source` in place of the node at `index`, with
/// everything that the program keeps per node. The caller checks that the two
/// have one type.
fn replaceWithNode(program: *Program, index: ast.Index, source: ast.Index) void {
    const i = @backingInt(index);
    const from = @backingInt(source);
    program.ast.nodes.items[i].data = program.ast.nodes.items[from].data;
    program.call_resolution.items[i] = program.call_resolution.items[from];
    program.operator_resolution.items[i] = program.operator_resolution.items[from];
    program.node_types[i] = program.node_types[from];
    if (program.name_of.len != 0) program.name_of[i] = program.name_of[from];
    program.destroyPrepared(i);
    if (from < program.prepared.items.len) {
        // Owned, so it moves.
        program.prepared.items[i] = program.prepared.items[from];
        program.prepared.items[from] = null;
    }
}

/// Constant folding optimization pass.
///
/// Walks the AST bottom-up, iterating until no more changes occur (capped
/// at 100 passes). For each node whose operands are all compile-time
/// constants, evaluates the sub-expression and replaces the AST node with
/// the resulting literal.
///
/// The evaluations of one pass share one budget. When it is spent, the
/// remaining sub-expressions stay as they are. A subtree that calls a function
/// or operator that is not declared pure is not evaluated.
///
/// Also handles:
/// - Logical short-circuit: `true || x` -> `true`, `false && x` -> `false`
/// - Identity elimination: `true && x` -> `x`, `false || x` -> `x`
/// - Dead branch elimination: `true ? a : b` -> `a`, `false ? a : b` -> `b`
/// - `x in []` -> `false`, for an `x` that cannot fail
/// - Aggregate literal propagation: `[1,2,3].size()` -> `3`
/// - Field access on literal maps/messages: `{"a":1}.a` -> `1`
pub fn constantFolding(
    allocator: std.mem.Allocator,
    program: *Program,
    _: *const Env,
) anyerror!void {
    const root = program.ast.root orelse return;
    if (program.fixes_binding_type) return;
    var meter = limits.Meter.init(allocator, .{ .budget = folding_budget }).?;
    var iterations: u32 = 0;
    while (iterations < 100) : (iterations += 1) {
        // Of the tree as this pass finds it: a rewrite can close a subtree.
        var bindings = try static_bool.Bindings.init(allocator, program, true);
        defer bindings.deinit(allocator);
        var changed = false;
        _ = try foldNode(&meter, program, &bindings, root, .other, &changed);
        if (!changed) break;
    }
}

/// Where a node stands: `target` is what a select or a receiver call reads
/// from, where no name may move, see `static_bool.isName`.
const Place = enum { target, other };

/// Returns true when a node is all-constant (scalar literal or aggregate
/// whose children are all constant). The `changed` flag is set whenever
/// a node is replaced, signaling the multi-pass loop to re-run.
fn foldNode(
    meter: *limits.Meter,
    program: *Program,
    bindings: *const static_bool.Bindings,
    index: ast.Index,
    place: Place,
    changed: *bool,
) anyerror!bool {
    const node = program.ast.node(index);
    switch (node.data) {
        .literal_int,
        .literal_uint,
        .literal_double,
        .literal_string,
        .literal_bytes,
        .literal_bool,
        .literal_null,
        => return true,

        .ident => {
            // Inline environment constants. A name that the activation is
            // asked for first is none.
            if (program.nameAt(index)) |name| {
                if (name.tries == 0 and name.found == .constant and !program.type_arguments.contains(index)) {
                    const constant = program.env.constantAt(name.found.constant);
                    if (!static_bool.literalHasType(program.typeSpec(program.nodeType(index)), constant.value)) return false;
                    if (try valueToData(&program.ast, constant.value)) |data| {
                        replaceWithLiteral(program, index, data);
                        changed.* = true;
                        return true;
                    }
                }
            }
            return false;
        },

        .unary => |u| {
            const child_is_lit = try foldNode(meter, program, bindings, u.expr, .other, changed);
            if (child_is_lit) {
                return tryEvalAndReplace(meter, program, bindings, index, changed);
            }
            return false;
        },

        .binary => |b| {
            const left_is_lit = try foldNode(meter, program, bindings, b.left, .other, changed);
            const right_is_lit = try foldNode(meter, program, bindings, b.right, .other, changed);

            // Both literal: evaluate whole expression.
            if (left_is_lit and right_is_lit) {
                return tryEvalAndReplace(meter, program, bindings, index, changed);
            }

            // `x in []` is false for every x, so only an x that can fail
            // keeps the operator.
            if (b.op == .in_set and program.operator_resolution.items[@backingInt(index)] == null and
                isEmptyAggregate(program, b.right) and static_bool.cannotFail(program, bindings, b.left))
            {
                replaceWithLiteral(program, index, .{ .literal_bool = false });
                changed.* = true;
                return true;
            }

            // Partial folding for logical operators.
            if (b.op == .logical_and or b.op == .logical_or) {
                return tryFoldLogical(program, index, b, place, changed);
            }

            return false;
        },

        .conditional => |c| {
            const cond_is_lit = try foldNode(meter, program, bindings, c.condition, .other, changed);
            _ = try foldNode(meter, program, bindings, c.then_expr, .other, changed);
            _ = try foldNode(meter, program, bindings, c.else_expr, .other, changed);

            if (cond_is_lit and !program.type_arguments.contains(index)) {
                const cond_node = program.ast.node(c.condition);
                if (cond_node.data == .literal_bool) {
                    const kept = if (cond_node.data.literal_bool) c.then_expr else c.else_expr;
                    // A branch of another type would let the unparsed text
                    // resolve a function around it differently.
                    if (program.nodeType(kept) == program.nodeType(index) and
                        !program.free_branches.contains(kept) and
                        !(place == .target and static_bool.isName(&program.ast, kept)))
                    {
                        replaceWithNode(program, index, kept);
                        changed.* = true;
                        return isLiteral(program.ast.node(index).tag());
                    }
                }
            }
            return false;
        },

        .call => |call| {
            var all_lit = true;
            const arg_indices = program.ast.expr_ranges.items[call.args.start..][0..call.args.len];
            if (static_bool.macroOf(program, index) == .has) {
                // `has` reads the form of its argument, so only what is inside
                // that select or index may become a literal.
                for (arg_indices) |arg_idx| switch (program.ast.node(arg_idx).data) {
                    .select => |sel| all_lit = try foldNode(meter, program, bindings, sel.target, .target, changed) and all_lit,
                    .index => |acc| {
                        const target_is_lit = try foldNode(meter, program, bindings, acc.target, .other, changed);
                        const idx_is_lit = try foldNode(meter, program, bindings, acc.index, .other, changed);
                        all_lit = all_lit and target_is_lit and idx_is_lit;
                    },
                    else => all_lit = false,
                };
            } else for (arg_indices) |arg_idx| {
                const is_lit = try foldNode(meter, program, bindings, arg_idx, .other, changed);
                if (!is_lit) all_lit = false;
            }
            if (all_lit) {
                return tryEvalAndReplace(meter, program, bindings, index, changed);
            }
            return false;
        },

        .receiver_call => |call| {
            // A namespace such as `math` or `cel` is not an expression.
            const target_is_lit = targetIsValue(program, index) and
                try foldNode(meter, program, bindings, call.target, .target, changed);
            var all_lit = target_is_lit;
            const arg_indices = program.ast.expr_ranges.items[call.args.start..][0..call.args.len];
            for (arg_indices) |arg_idx| {
                const is_lit = try foldNode(meter, program, bindings, arg_idx, .other, changed);
                if (!is_lit) all_lit = false;
            }
            if (all_lit) {
                return tryEvalAndReplace(meter, program, bindings, index, changed);
            }
            // Comprehension macros (.all, .exists, .map, .filter, etc.)
            // bind their loop variable internally during evaluation, so
            // we can fold them when the target iterable is all-literal
            // even though the predicate references the loop variable.
            // `tryEvalAndReplace` refuses a predicate that also reads a
            // variable, or a name that an outer macro binds.
            if (target_is_lit and static_bool.macroOf(program, index) != null) {
                return tryEvalAndReplace(meter, program, bindings, index, changed);
            }
            return false;
        },

        .select => |sel| {
            // `a.b` can be one declared name; its `a` is then no expression.
            if (program.nameAt(index)) |name| {
                if (name.found != .none) return false;
            }
            const target_is_lit = try foldNode(meter, program, bindings, sel.target, .target, changed);
            if (target_is_lit) {
                return tryEvalAndReplace(meter, program, bindings, index, changed);
            }
            return false;
        },

        .index => |acc| {
            const target_is_lit = try foldNode(meter, program, bindings, acc.target, .other, changed);
            const idx_is_lit = try foldNode(meter, program, bindings, acc.index, .other, changed);
            if (target_is_lit and idx_is_lit) {
                return tryEvalAndReplace(meter, program, bindings, index, changed);
            }
            return false;
        },

        .list => |range| {
            const items = program.ast.list_items.items[range.start..][0..range.len];
            var all_lit = true;
            for (items) |item| {
                if (item.optional) all_lit = false;
                const is_lit = try foldNode(meter, program, bindings, item.value, .other, changed);
                if (!is_lit) all_lit = false;
            }
            return all_lit;
        },

        .map => |range| {
            const entries = program.ast.map_entries.items[range.start..][0..range.len];
            var all_lit = true;
            for (entries) |entry| {
                if (entry.optional) all_lit = false;
                const k = try foldNode(meter, program, bindings, entry.key, .other, changed);
                const v = try foldNode(meter, program, bindings, entry.value, .other, changed);
                if (!k or !v) all_lit = false;
            }
            return all_lit;
        },

        .message => |msg| {
            const fields = program.ast.field_inits.items[msg.fields.start..][0..msg.fields.len];
            var all_lit = true;
            for (fields) |field| {
                if (field.optional) all_lit = false;
                const is_lit = try foldNode(meter, program, bindings, field.value, .other, changed);
                if (!is_lit) all_lit = false;
            }
            return all_lit;
        },
    }
}

fn targetIsValue(program: *const Program, index: ast.Index) bool {
    return switch (program.call_resolution.items[@backingInt(index)]) {
        inline .custom, .dynamic, .several => |resolved| resolved.receiver_style,
        .macro => |macro| macro != .bind and macro != .block,
        .enum_ctor, .iter_var, .block_index => false,
        .optional_or, .none => true,
    };
}

/// The units, of 1 KiB, that preparing the arguments of one program may
/// allocate, freed memory included. So compile time and memory are bounded
/// for any number of patterns. About 140 of the largest patterns of the small
/// engine and 9,600 ordinary ones fit, and `zig build perf` ("prepared
/// patterns") measures what that costs: 30 ms and 948 ms in ReleaseFast.
const prepare_budget = 32 * 1024;

/// Compile-time argument preparation pass.
///
/// Walks every dynamic function call. When the function declares a
/// Precompile hook, gathers each argument as either a literal Value
/// or null (for runtime arguments) and calls prepare(). The function
/// decides whether it can precompile based on which slots are literal.
/// Must run after constantFolding so that foldable arguments are
/// already reduced to literal nodes.
///
/// When `prepare_budget` is spent, the other calls run without a prepared
/// argument, under the limits of the evaluation.
pub fn precompileArguments(
    _: std.mem.Allocator,
    program: *Program,
    _: *const Env,
) anyerror!void {
    const node_count = program.ast.nodes.items.len;
    if (program.prepared.items.len < node_count) {
        const old_len = program.prepared.items.len;
        try program.prepared.resize(program.analysis_allocator, node_count);
        @memset(program.prepared.items[old_len..], null);
    }

    var arg_buffer: [16]?value_mod.Value = undefined;

    for (program.ast.nodes.items, 0..) |node, raw_idx| {
        if (raw_idx >= program.call_resolution.items.len) continue;
        const resolution = program.call_resolution.items[raw_idx];
        const dyn = switch (resolution) {
            .dynamic => |d| program.env.dynamicFunctionAt(d.ref),
            else => continue,
        };
        const precompile = dyn.precompile orelse continue;
        // A rewrite of a node drops what was prepared for it.
        if (program.prepared.items[raw_idx] != null) continue;

        var arg_count: usize = 0;
        const ok = gatherArgs(program, node, &arg_buffer, &arg_count);
        if (!ok) continue;

        const meter = program.prepare_meter orelse blk: {
            const made = try program.analysis_allocator.create(limits.Meter);
            made.* = limits.Meter.init(program.analysis_allocator, .{ .budget = prepare_budget }).?;
            program.prepare_meter = made;
            break :blk made;
        };
        // `error.Skip` and an argument that the function rejects leave the
        // call to the normal implementation.
        const prepared_ptr = precompile.prepare(meter.allocator(), arg_buffer[0..arg_count]) catch |err| {
            // A spent meter fails each later allocation too.
            if (meter.err != null) break;
            if (env_mod.isResourceError(err)) return err;
            continue;
        };
        program.prepared.items[raw_idx] = .{
            .ptr = prepared_ptr,
            .destroy = precompile.destroy,
        };
    }
}

/// Build the optional-value argument list for a call node. Each slot
/// is non-null when the corresponding AST node is a literal. Returns
/// false only if the call has more arguments than the buffer can hold,
/// or if the node is not a call kind. Literal string/bytes Values
/// point into the AST string table -- the caller must not deinit them.
pub fn gatherArgs(
    program: *const Program,
    node: ast.Node,
    buffer: []?value_mod.Value,
    out_count: *usize,
) bool {
    var count: usize = 0;
    switch (node.data) {
        .receiver_call => |call| {
            if (1 + call.args.len > buffer.len) return false;
            buffer[count] = literalNodeToValue(program, call.target);
            count += 1;
            const args = program.ast.expr_ranges.items[call.args.start..][0..call.args.len];
            for (args) |a| {
                buffer[count] = literalNodeToValue(program, a);
                count += 1;
            }
        },
        .call => |call| {
            if (call.args.len > buffer.len) return false;
            const args = program.ast.expr_ranges.items[call.args.start..][0..call.args.len];
            for (args) |a| {
                buffer[count] = literalNodeToValue(program, a);
                count += 1;
            }
        },
        else => return false,
    }
    out_count.* = count;
    return true;
}

/// Convert a literal AST node into a borrowed Value. Returns null if
/// the node is not a literal. String/bytes values point into the AST
/// string table -- do not deinit them.
fn literalNodeToValue(program: *const Program, index: ast.Index) ?value_mod.Value {
    return switch (program.ast.node(index).data) {
        .literal_int => |v| .{ .int = v },
        .literal_uint => |v| .{ .uint = v },
        .literal_double => |v| .{ .double = v },
        .literal_bool => |v| .{ .bool = v },
        .literal_null => .null,
        .literal_string => |id| .{ .string = @constCast(program.ast.strings.get(id)) },
        .literal_bytes => |id| .{ .bytes = @constCast(program.ast.strings.get(id)) },
        else => null,
    };
}

fn isEmptyAggregate(program: *const Program, index: ast.Index) bool {
    const data = program.ast.node(index).data;
    return switch (data) {
        .list => |r| r.len == 0,
        .map => |r| r.len == 0,
        else => false,
    };
}

/// Try to evaluate a sub-expression rooted at `index` and replace the node
/// with the resulting literal. Returns true on success.
fn tryEvalAndReplace(
    meter: *limits.Meter,
    program: *Program,
    bindings: *const static_bool.Bindings,
    index: ast.Index,
    changed: *bool,
) !bool {
    if (meter.err != null or program.type_arguments.contains(index)) return false;
    if (!bindings.isClosed(index)) return false;
    const allocator = meter.child;
    const original_root = program.ast.root;
    program.ast.root = index;
    defer program.ast.root = original_root;

    var activation = activation_mod.Activation.init(allocator);
    defer activation.deinit();

    var result = eval_mod.evalMetered(meter, allocator, program, &activation) catch |err| {
        // The budget of the pass is the optimizer's own: once spent, it only
        // leaves the node as it is.
        if (meter.err == null and env_mod.isResourceError(err)) return err;
        return false;
    };
    defer result.deinit(allocator);

    // The unparsed program compiles the literal again: one of another type,
    // such as the `8` of `dyn(8)`, can resolve a function around it
    // differently.
    if (!static_bool.literalHasType(program.typeSpec(program.nodeType(index)), result)) return false;
    const new_data = try valueToData(&program.ast, result);
    if (new_data) |data| {
        replaceWithLiteral(program, index, data);
        changed.* = true;
        return true;
    }
    return false;
}

/// Handle partial folding for logical AND/OR:
/// - `true || x`  -> `true`   (short-circuit)
/// - `false && x`  -> `false`  (short-circuit)
/// - `true && x`  -> `x`      (identity elimination)
/// - `false || x`  -> `x`      (identity elimination)
/// Same rules apply symmetrically when the right side is the literal. Identity
/// elimination drops the bool check of the operator, so it applies only to an
/// `x` that is statically bool.
fn tryFoldLogical(
    program: *Program,
    index: ast.Index,
    b: ast.Binary,
    place: Place,
    changed: *bool,
) !bool {
    // The literal that decides the result on its own.
    const deciding = b.op == .logical_or;
    const sides = [_][2]ast.Index{ .{ b.left, b.right }, .{ b.right, b.left } };
    for (sides) |side| {
        if (literalBool(program, side[0]) == deciding) {
            replaceWithLiteral(program, index, .{ .literal_bool = deciding });
            changed.* = true;
            return true;
        }
    }
    for (sides) |side| {
        if (literalBool(program, side[0]) == !deciding and
            !(place == .target and static_bool.isName(&program.ast, side[1])) and
            static_bool.isStaticBool(program, side[1]))
        {
            replaceWithNode(program, index, side[1]);
            changed.* = true;
            return isLiteral(program.ast.node(index).tag());
        }
    }
    return false;
}

fn literalBool(program: *const Program, index: ast.Index) ?bool {
    return switch (program.ast.node(index).data) {
        .literal_bool => |v| v,
        else => null,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const compile_mod = @import("compile.zig");
const types = @import("../env/types.zig");

fn expectFolded(
    env_ptr: *Env,
    expr: []const u8,
    expected_int: ?i64,
    expected_bool: ?bool,
    expected_str: ?[]const u8,
    expected_uint: ?u64,
    expected_double: ?f64,
) !void {
    var prog = try compile_mod.compile(testing.allocator, env_ptr, expr);
    defer prog.deinit();

    optimize(testing.allocator, &prog, env_ptr, &.{constantFolding}) catch {};

    var activation = activation_mod.Activation.init(testing.allocator);
    defer activation.deinit();

    var result = try eval_mod.eval(testing.allocator, &prog, &activation);
    defer result.deinit(testing.allocator);

    if (expected_int) |exp| try testing.expectEqual(exp, result.int);
    if (expected_bool) |exp| try testing.expectEqual(exp, result.bool);
    if (expected_uint) |exp| try testing.expectEqual(exp, result.uint);
    if (expected_double) |exp| try testing.expectEqual(exp, result.double);
    if (expected_str) |exp| try testing.expectEqualStrings(exp, result.string);
}

test "constant folding - arithmetic" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();

    const cases = [_]struct { expr: []const u8, expected: i64 }{
        .{ .expr = "1 + 2", .expected = 3 },
        .{ .expr = "2 * 3 + 1", .expected = 7 },
        .{ .expr = "10 - 3", .expected = 7 },
        .{ .expr = "15 / 3", .expected = 5 },
        .{ .expr = "17 % 5", .expected = 2 },
        .{ .expr = "(1 + 2) * (3 + 4)", .expected = 21 },
        .{ .expr = "2 * (3 + 4) - 1", .expected = 13 },
        .{ .expr = "100 / 10 / 2", .expected = 5 },
    };
    for (cases) |case| {
        try expectFolded(&environment, case.expr, case.expected, null, null, null, null);
    }
}

test "constant folding - boolean logic" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();

    const cases = [_]struct { expr: []const u8, expected: bool }{
        .{ .expr = "!true", .expected = false },
        .{ .expr = "!false", .expected = true },
        .{ .expr = "true && false", .expected = false },
        .{ .expr = "true && true", .expected = true },
        .{ .expr = "false || true", .expected = true },
        .{ .expr = "false || false", .expected = false },
        .{ .expr = "1 < 2", .expected = true },
        .{ .expr = "2 <= 2", .expected = true },
        .{ .expr = "3 > 2", .expected = true },
        .{ .expr = "2 >= 3", .expected = false },
        .{ .expr = "1 == 1", .expected = true },
        .{ .expr = "1 != 2", .expected = true },
    };
    for (cases) |case| {
        try expectFolded(&environment, case.expr, null, case.expected, null, null, null);
    }
}

test "constant folding - string concatenation" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();

    const cases = [_]struct { expr: []const u8, expected: []const u8 }{
        .{ .expr = "'hello' + ' world'", .expected = "hello world" },
        .{ .expr = "'a' + 'b' + 'c'", .expected = "abc" },
    };
    for (cases) |case| {
        try expectFolded(&environment, case.expr, null, null, case.expected, null, null);
    }
}

test "constant folding - stdlib function on literals" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();

    // size("hello") -> 5
    try expectFolded(&environment, "size('hello')", 5, null, null, null, null);
}

test "constant folding - logical short-circuit" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    try environment.addVarTyped("x", b.bool_type);

    // true || x -> true (regardless of x)
    {
        var prog = try compile_mod.compile(testing.allocator, &environment, "true || x");
        defer prog.deinit();
        optimize(testing.allocator, &prog, &environment, &.{constantFolding}) catch {};

        // The root node should now be a literal bool.
        const root = prog.ast.node(prog.ast.root.?);
        try testing.expectEqual(ast.Tag.literal_bool, root.tag());
        try testing.expectEqual(true, root.data.literal_bool);
    }

    // false && x -> false (regardless of x)
    {
        var prog = try compile_mod.compile(testing.allocator, &environment, "false && x");
        defer prog.deinit();
        optimize(testing.allocator, &prog, &environment, &.{constantFolding}) catch {};

        const root = prog.ast.node(prog.ast.root.?);
        try testing.expectEqual(ast.Tag.literal_bool, root.tag());
        try testing.expectEqual(false, root.data.literal_bool);
    }
}

test "constant folding - identity elimination" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    try environment.addVarTyped("x", b.bool_type);

    // true && x -> x (identity: the root should become an ident, not a binary)
    {
        var prog = try compile_mod.compile(testing.allocator, &environment, "true && x");
        defer prog.deinit();
        optimize(testing.allocator, &prog, &environment, &.{constantFolding}) catch {};

        const root = prog.ast.node(prog.ast.root.?);
        try testing.expectEqual(ast.Tag.ident, root.tag());
    }

    // false || x -> x
    {
        var prog = try compile_mod.compile(testing.allocator, &environment, "false || x");
        defer prog.deinit();
        optimize(testing.allocator, &prog, &environment, &.{constantFolding}) catch {};

        const root = prog.ast.node(prog.ast.root.?);
        try testing.expectEqual(ast.Tag.ident, root.tag());
    }
}

test "dead branch elimination" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();

    // true ? 42 : 0 -> 42
    try expectFolded(&environment, "true ? 42 : 0", 42, null, null, null, null);

    // false ? 0 : 99 -> 99
    try expectFolded(&environment, "false ? 0 : 99", 99, null, null, null, null);

    // Nested: true ? (1 + 2) : 0 -> 3
    try expectFolded(&environment, "true ? (1 + 2) : 0", 3, null, null, null, null);
}

test "partial folding with variables" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    try environment.addVarTyped("x", b.int_type);
    try environment.addVarTyped("flag", b.bool_type);

    // Expressions mixing constants and variables should still evaluate correctly.
    const cases = [_]struct { expr: []const u8, vars: struct { x: i64, flag: bool }, expected_int: ?i64 = null, expected_bool: ?bool = null }{
        .{ .expr = "x + (1 + 2)", .vars = .{ .x = 10, .flag = true }, .expected_int = 13 },
        .{ .expr = "(2 * 3) + x", .vars = .{ .x = 5, .flag = true }, .expected_int = 11 },
        .{ .expr = "true && flag", .vars = .{ .x = 0, .flag = true }, .expected_bool = true },
        .{ .expr = "true && flag", .vars = .{ .x = 0, .flag = false }, .expected_bool = false },
        .{ .expr = "false || flag", .vars = .{ .x = 0, .flag = true }, .expected_bool = true },
    };
    for (cases) |case| {
        var prog = try compile_mod.compile(testing.allocator, &environment, case.expr);
        defer prog.deinit();

        optimize(testing.allocator, &prog, &environment, &.{constantFolding}) catch {};

        var activation = activation_mod.Activation.init(testing.allocator);
        defer activation.deinit();
        try activation.put("x", .{ .int = case.vars.x });
        try activation.put("flag", .{ .bool = case.vars.flag });

        var result = try eval_mod.eval(testing.allocator, &prog, &activation);
        defer result.deinit(testing.allocator);

        if (case.expected_int) |exp| try testing.expectEqual(exp, result.int);
        if (case.expected_bool) |exp| try testing.expectEqual(exp, result.bool);
    }
}

test "constant folding - no-op on variable-only expressions" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    try environment.addVarTyped("a", b.int_type);
    try environment.addVarTyped("b_var", b.int_type);

    // Pure variable expression should remain unchanged (no crash, correct eval).
    var prog = try compile_mod.compile(testing.allocator, &environment, "a + b_var");
    defer prog.deinit();
    optimize(testing.allocator, &prog, &environment, &.{constantFolding}) catch {};

    var activation = activation_mod.Activation.init(testing.allocator);
    defer activation.deinit();
    try activation.put("a", .{ .int = 3 });
    try activation.put("b_var", .{ .int = 7 });

    var result = try eval_mod.eval(testing.allocator, &prog, &activation);
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(i64, 10), result.int);
}

test "constant folding - double arithmetic" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();

    try expectFolded(&environment, "1.5 + 2.5", null, null, null, null, 4.0);
    try expectFolded(&environment, "3.0 * 2.0", null, null, null, null, 6.0);
}

test "optimize with empty pass list is no-op" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();

    var prog = try compile_mod.compile(testing.allocator, &environment, "1 + 2");
    defer prog.deinit();

    try optimize(testing.allocator, &prog, &environment, &.{});

    var activation = activation_mod.Activation.init(testing.allocator);
    defer activation.deinit();
    var result = try eval_mod.eval(testing.allocator, &prog, &activation);
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(i64, 3), result.int);
}

test "aggregate literal folding - list receiver calls fold" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();

    // [1, 2, 3].size() should fold to 3 at compile time.
    try expectFolded(&environment, "[1, 2, 3].size()", 3, null, null, null, null);
    // String method on literal.
    try expectFolded(&environment, "'hello world'.contains('world')", null, true, null, null, null);
    // Nested: size of a list built from literals.
    try expectFolded(&environment, "size([1, 2])", 2, null, null, null, null);
}

test "aggregate literal folding - map field access folds" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();

    // {"a": 1}.a should fold to 1.
    try expectFolded(&environment, "{\"a\": 42}.a", 42, null, null, null, null);
    // Map index access.
    try expectFolded(&environment, "{\"k\": true}[\"k\"]", null, true, null, null, null);
}

test "in on empty list folds to false" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    try environment.addVarTyped("x", b.int_type);

    // Evaluating a variable or a binding of `cel.bind` can fail, so only the
    // variable of a comprehension is left out.
    for ([_]struct { source: []const u8, folds: bool }{
        .{ .source = "x in []", .folds = false },
        .{ .source = "cel.bind(y, 1 / 0, y in [])", .folds = false },
        .{ .source = "[x].all(y, y in [])", .folds = true },
    }) |case| {
        var prog = try compile_mod.compile(testing.allocator, &environment, case.source);
        defer prog.deinit();
        try optimize(testing.allocator, &prog, &environment, &.{constantFolding});
        try testing.expectEqual(case.folds, for (prog.ast.nodes.items) |node| {
            if (node.tag() == .literal_bool and !node.data.literal_bool) break true;
        } else false);
    }
}

test "multi-pass catches cascading opportunities" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    try environment.addVarTyped("x", b.bool_type);

    // `true && (1 + 2 == 3)`: first pass folds `1+2` to `3`, then `3==3`
    // to `true`, then `true && true` to `true`. Requires multiple passes
    // (or bottom-up handles it in one, but the point is it converges).
    try expectFolded(&environment, "true && (1 + 2 == 3)", null, true, null, null, null);

    // Identity then fold: `false || (2 * 3 > 5)` -> `2*3 > 5` -> `6 > 5` -> `true`
    try expectFolded(&environment, "false || (2 * 3 > 5)", null, true, null, null, null);
}

test "variable inlining replaces env constants" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    try environment.addVarTyped("x", b.int_type);
    try environment.addConst("MAX_SIZE", b.int_type, .{ .int = 100 });
    try environment.addConst("PREFIX", b.string_type, try value_mod.string(testing.allocator, "api/"));

    // MAX_SIZE is a constant, so `x < MAX_SIZE` inlines to `x < 100`.
    // Can't fold further (x is a variable), but the constant is gone.
    {
        var prog = try compile_mod.compile(testing.allocator, &environment, "x < MAX_SIZE");
        defer prog.deinit();
        optimize(testing.allocator, &prog, &environment, &.{constantFolding}) catch {};

        var activation = activation_mod.Activation.init(testing.allocator);
        defer activation.deinit();
        try activation.put("x", .{ .int = 50 });
        var result = try eval_mod.eval(testing.allocator, &prog, &activation);
        defer result.deinit(testing.allocator);
        try testing.expectEqual(true, result.bool);
    }

    // Two constants fold away entirely: `MAX_SIZE + 1` -> 101.
    try expectFolded(&environment, "MAX_SIZE + 1", 101, null, null, null, null);

    // String constant inlines.
    try expectFolded(&environment, "size(PREFIX)", 4, null, null, null, null);
}

/// Host functions whose calls a test counts.
const Effects = struct {
    var calls: u32 = 0;

    fn now(_: std.mem.Allocator, _: []const value_mod.Value) env_mod.EvalError!value_mod.Value {
        calls += 1;
        return .{ .int = 5 };
    }
    fn matchNow(environment: *const Env, params: []const types.TypeRef) ?types.TypeRef {
        return if (params.len <= 1) environment.types.builtins.int_type else null;
    }
    fn installPure(environment: *Env) anyerror!void {
        const int = environment.types.builtins.int_type;
        _ = try environment.addFunction("twice", false, &.{int}, int, now);
    }
};

test "folding runs a host function or operator only when its library is pure" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    const int = environment.types.builtins.int_type;
    const bool_type = environment.types.builtins.bool_type;
    _ = try environment.addFunction("now", false, &.{}, int, Effects.now);
    _ = try environment.addDynamicFunction("tick", false, Effects.matchNow, Effects.now);
    _ = try environment.addBinaryOperator(.add, bool_type, int, int, Effects.now);
    // Two static overloads are candidates for `dyn`, and one is not pure.
    _ = try environment.addFunction("twice", false, &.{environment.types.builtins.string_type}, int, Effects.now);
    try environment.addLibrary(.{ .name = "test.pure", .install = Effects.installPure, .pure = true });

    for ([_]struct { source: []const u8, calls: u32 }{
        .{ .source = "now() < 10", .calls = 0 },
        .{ .source = "tick(1) + 1", .calls = 0 },
        .{ .source = "true + 1", .calls = 0 },
        .{ .source = "[1, 2].all(x, tick(x) > 0)", .calls = 0 },
        .{ .source = "[now()].size()", .calls = 0 },
        .{ .source = "twice(dyn(1))", .calls = 0 },
        .{ .source = "twice(1)", .calls = 1 },
    }) |case| {
        errdefer std.debug.print("expression: {s}\n", .{case.source});
        Effects.calls = 0;
        var program = try compile_mod.compile(testing.allocator, &environment, case.source);
        defer program.deinit();
        try optimize(testing.allocator, &program, &environment, &.{constantFolding});
        try testing.expectEqual(case.calls, Effects.calls);
    }

    // A rewrite closes a subtree, so a later pass folds it.
    try environment.addVarTyped("x", bool_type);
    var program = try compile_mod.compile(testing.allocator, &environment, "!(x && false)");
    defer program.deinit();
    try optimize(testing.allocator, &program, &environment, &.{constantFolding});
    try testing.expect(program.ast.node(program.ast.root.?).data.literal_bool);
}

test "a pass that has spent its meter leaves the other calls to the evaluation" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    var program = try compile_mod.compile(testing.allocator, &environment, "['a'.matches('a'), 'a'.matches('(a{100}){99}'), 'b'.matches('b')]");
    defer program.deinit();
    // The pass uses the meter that the program has: one with room for the
    // first pattern only.
    const meter = try testing.allocator.create(limits.Meter);
    meter.* = limits.Meter.init(testing.allocator, .{ .budget = 20 }).?;
    program.prepare_meter = meter;
    try optimize(testing.allocator, &program, &environment, &.{precompileArguments});

    var prepared: u32 = 0;
    for (program.prepared.items) |maybe| prepared += @intFromBool(maybe != null);
    try testing.expectEqual(1, prepared);
    var activation = activation_mod.Activation.init(testing.allocator);
    defer activation.deinit();
    var result = try eval_mod.eval(testing.allocator, &program, &activation);
    defer result.deinit(testing.allocator);
    for (result.list.items, [_]bool{ true, false, true }) |item, want| try testing.expectEqual(want, item.bool);
}

test "precompileArguments limits what it prepares" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    var program = try compile_mod.compile(testing.allocator, &environment, "'a'.matches('a')");
    defer program.deinit();
    try optimize(testing.allocator, &program, &environment, &.{precompileArguments});
    try testing.expectEqual(prepare_budget * limits.unit + limits.unit - 1, program.prepare_meter.?.limit);
}

test "precompileArguments caches regex matches() patterns" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    try environment.addVarTyped("text", b.string_type);

    var prog = try compile_mod.compile(testing.allocator, &environment, "text.matches('h.*o')");
    defer prog.deinit();
    try optimize(testing.allocator, &prog, &environment, &.{
        constantFolding,
        precompileArguments,
    });

    // The matches() node should have a precompiled context.
    var has_prepared = false;
    for (prog.prepared.items) |maybe| {
        if (maybe != null) {
            has_prepared = true;
            break;
        }
    }
    try testing.expect(has_prepared);

    // Evaluate twice and verify both produce correct results via the
    // cached pattern.
    var activation = activation_mod.Activation.init(testing.allocator);
    defer activation.deinit();
    try activation.putString("text", "hello");
    var r1 = try eval_mod.eval(testing.allocator, &prog, &activation);
    defer r1.deinit(testing.allocator);
    try testing.expectEqual(true, r1.bool);

    activation.clearRetainingCapacity();
    try activation.putString("text", "world");
    var r2 = try eval_mod.eval(testing.allocator, &prog, &activation);
    defer r2.deinit(testing.allocator);
    try testing.expectEqual(false, r2.bool);
}

test "precompileArguments is idempotent on re-run (no leak)" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    try environment.addVarTyped("text", b.string_type);

    var prog = try compile_mod.compile(testing.allocator, &environment, "text.matches('h.*o')");
    defer prog.deinit();

    // Running the pass twice must not leak the first context.
    try optimize(testing.allocator, &prog, &environment, &.{
        constantFolding,
        precompileArguments,
    });
    try optimize(testing.allocator, &prog, &environment, &.{
        precompileArguments,
    });

    // Eval still works after the re-run.
    var activation = activation_mod.Activation.init(testing.allocator);
    defer activation.deinit();
    try activation.putString("text", "hello");
    var r = try eval_mod.eval(testing.allocator, &prog, &activation);
    defer r.deinit(testing.allocator);
    try testing.expectEqual(true, r.bool);
}

test "precompileArguments skips when pattern is not a literal" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    try environment.addVarTyped("text", b.string_type);
    try environment.addVarTyped("pat", b.string_type);

    var prog = try compile_mod.compile(testing.allocator, &environment, "text.matches(pat)");
    defer prog.deinit();
    try optimize(testing.allocator, &prog, &environment, &.{
        constantFolding,
        precompileArguments,
    });

    // No precompiled context because the pattern arg is a variable.
    for (prog.prepared.items) |maybe| {
        try testing.expect(maybe == null);
    }

    // Falls through to the normal implementation; eval still works.
    var activation = activation_mod.Activation.init(testing.allocator);
    defer activation.deinit();
    try activation.putString("text", "hello");
    try activation.putString("pat", "h.*o");
    var r = try eval_mod.eval(testing.allocator, &prog, &activation);
    defer r.deinit(testing.allocator);
    try testing.expectEqual(true, r.bool);
}

test "comprehension folding on literal iterables" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();

    // exists with literal list and literal predicate folds to true.
    try expectFolded(&environment, "[1, 2, 3].exists(x, x > 2)", null, true, null, null, null);
    // all with literal list folds.
    try expectFolded(&environment, "[1, 2, 3].all(x, x > 0)", null, true, null, null, null);
    try expectFolded(&environment, "[1, 2, 3].all(x, x > 5)", null, false, null, null, null);
    // exists_one.
    try expectFolded(&environment, "[1, 2, 3].exists_one(x, x == 2)", null, true, null, null, null);
    // filter produces a list, which can't become a literal, so the
    // root stays a receiver_call. But size(filter(...)) should fold.
    try expectFolded(&environment, "[1, 2, 3].filter(x, x > 1).size()", 2, null, null, null, null);
    // map then size.
    try expectFolded(&environment, "[1, 2].map(x, x * 2).size()", 2, null, null, null, null);
}

fn optimized(environment: *Env, expr: []const u8, passes: []const OptimizationPass) !Program {
    var program = try compile_mod.compile(testing.allocator, environment, expr);
    errdefer program.deinit();
    try optimize(testing.allocator, &program, environment, passes);
    return program;
}

/// Compiles `expr` with and without the passes and expects the same value or
/// error from both.
fn expectSameOutcome(
    environment: *Env,
    activation: *const activation_mod.Activation,
    expr: []const u8,
    passes: []const OptimizationPass,
) !void {
    errdefer std.debug.print("expression: {s}\n", .{expr});
    var plain = try compile_mod.compile(testing.allocator, environment, expr);
    defer plain.deinit();
    var program = try optimized(environment, expr, passes);
    defer program.deinit();

    if (eval_mod.eval(testing.allocator, &plain, activation)) |result| {
        var want = result;
        defer want.deinit(testing.allocator);
        var got = try eval_mod.eval(testing.allocator, &program, activation);
        defer got.deinit(testing.allocator);
        try testing.expect(want.eql(got));
    } else |err| {
        try testing.expectError(err, eval_mod.eval(testing.allocator, &program, activation));
    }
}

test "a rewrite keeps the bool check and the resolutions of the node it keeps" {
    const Host = struct {
        fn join(allocator: std.mem.Allocator, args: []const value_mod.Value) env_mod.EvalError!value_mod.Value {
            return .{ .string = try std.fmt.allocPrint(allocator, "{s}{d}", .{ args[0].string, args[1].int }) };
        }
        fn isAdmin(_: std.mem.Allocator, args: []const value_mod.Value) env_mod.EvalError!value_mod.Value {
            return .{ .bool = std.mem.eql(u8, args[0].string, "admin") };
        }
    };
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    try environment.addVarTyped("claim", b.dyn_type);
    try environment.addVarTyped("name", b.string_type);
    try environment.addVarTyped("flag", b.bool_type);
    _ = try environment.addFunction("@op_add", false, &.{ b.string_type, b.int_type }, b.string_type, Host.join);
    _ = try environment.addFunction("isAdmin", false, &.{b.string_type}, b.bool_type, Host.isAdmin);
    var activation = activation_mod.Activation.init(testing.allocator);
    defer activation.deinit();
    try activation.putString("claim", "no");
    try activation.putString("name", "admin");
    try activation.put("flag", .{ .bool = false });

    for ([_][]const u8{
        "true && claim",
        "claim && true",
        "false || claim",
        "true && name.startsWith('a')",
        "true && isAdmin(name)",
        "false || (true ? claim : true)",
        "true && flag",
        "flag || false",
        "true && (name == 'admin' ? flag : !flag)",
        "true ? name + 1 : name",
        "false ? name : name + 1",
        "true && (true ? name + 1 : name) == 'admin1'",
        "1 == 2 || claim == 'no'",
        "claim in []",
        "!((1 / 0) in [])",
        "!({'a': 1}[claim] in [])",
    }) |expr| try expectSameOutcome(&environment, &activation, expr, &.{constantFolding});

    // The kept operand is statically bool, so the operator goes away.
    var program = try optimized(&environment, "true && (false || isAdmin(name))", &.{constantFolding});
    defer program.deinit();
    try testing.expect(program.ast.node(program.ast.root.?).data == .call);
}

test "a rewrite moves or destroys a prepared argument" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("s", environment.types.builtins.string_type);
    var activation = activation_mod.Activation.init(testing.allocator);
    defer activation.deinit();
    try activation.putString("s", "abc");

    for ([_][]const u8{
        "true && s.matches('a.c')",
        "true ? s.matches('b') : s.matches('z')",
        "false ? s.matches('z') : s.matches('b') && true",
        "false && s.matches('a')",
        "s.matches('a') || true",
    }) |expr| try expectSameOutcome(&environment, &activation, expr, &.{ precompileArguments, constantFolding });
}

test "only the identifier that the checker resolved to a constant is folded" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    try environment.setContainer("a");
    try environment.addVarTyped("a.x", b.bool_type);
    try environment.addConst("x", b.bool_type, .{ .bool = true });
    try environment.addConst("k", b.int_type, .{ .int = 5 });
    try environment.addVarTyped("v", b.int_type);
    try environment.addConst("v", b.int_type, .{ .int = 7 });
    try environment.addConst("obj", b.dyn_type, .{ .int = 1 });
    try environment.addVarTyped("obj.field", b.int_type);
    var activation = activation_mod.Activation.init(testing.allocator);
    defer activation.deinit();
    try activation.put("a.x", .{ .bool = false });
    try activation.put("v", .{ .int = 1 });
    try activation.put("obj.field", .{ .int = 3 });

    for ([_][]const u8{
        "x",
        "[1, 2].exists(k, k == 2)",
        "[1].exists(k, [2].all(j, k == 1))",
        "[1].exists(i, v == i)",
        "cel.bind(k, 1, k + 1)",
        "[k].map(k, k + 1) + [k]",
        "obj.field == 3",
        "has({'a': 1}.a)",
        "has({'a': {'b': 1}}.a.b)",
    }) |expr| try expectSameOutcome(&environment, &activation, expr, &.{constantFolding});
}

test "a value without a literal form is not folded" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    try environment.addConst("bad", environment.types.builtins.string_type, .{ .string = try testing.allocator.dupe(u8, "a\xff") });

    for ([_][]const u8{ "1.0 / 0.0", "-1.0 / 0.0", "0.0 / 0.0", "bad" }) |expr| {
        errdefer std.debug.print("expression: {s}\n", .{expr});
        var program = try optimized(&environment, expr, &.{constantFolding});
        defer program.deinit();
        const tag = program.ast.node(program.ast.root.?).tag();
        try testing.expect(tag != .literal_double and tag != .literal_string);
    }
}

test "optimizer-unbounded-constant-folding: folding stops at its budget" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(testing.allocator);
    const levels = 12;
    for (0..levels) |i| try source.print(testing.allocator, "[0,1,2,3,4,5,6,7,8,9].all(v{d}, ", .{i});
    try source.appendSlice(testing.allocator, "v0 < 10");
    try source.appendNTimes(testing.allocator, ')', levels);

    const cel = @import("../cel.zig");
    const start = cpu_time.threadNanoseconds();
    var program = try cel.compileOptimized(testing.allocator, &environment, source.items);
    defer program.deinit();
    try testing.expect(cpu_time.threadNanoseconds() - start < std.time.ns_per_s);

    // Left as it was, and still the expression it was.
    var activation = activation_mod.Activation.init(testing.allocator);
    defer activation.deinit();
    try testing.expectError(error.CostBudgetExceeded, eval_mod.evalWithBudget(testing.allocator, &program, &activation, 1000));
}

test "optimizer-unbounded-constant-folding: a long string is not folded" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    const letters: [max_folded_len / 2]u8 = @splat('a');
    const half = "'" ++ letters ++ "'";
    for ([_]struct { source: []const u8, folded: bool }{
        .{ .source = half ++ " + " ++ half, .folded = true },
        .{ .source = half ++ " + " ++ half ++ " + 'b'", .folded = false },
        .{ .source = "b" ++ half ++ " + b" ++ half ++ " + b'b'", .folded = false },
    }) |case| {
        var program = try compile_mod.compile(testing.allocator, &environment, case.source);
        defer program.deinit();
        try constantFolding(testing.allocator, &program, &environment);
        try testing.expectEqual(case.folded, isLiteral(program.ast.node(program.ast.root.?).tag()));
    }
}

test "compileOptimized keeps the slots that a macro inside a block reads" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    var activation = activation_mod.Activation.init(testing.allocator);
    defer activation.deinit();

    for ([_]struct { source: []const u8, expected: i64 }{
        .{ .source = "cel.block([5], [1].map(x, cel.index(0)))[0]", .expected = 5 },
        .{ .source = "cel.block([5], [1].map(x, cel.block([7], cel.index(0))))[0]", .expected = 7 },
        .{ .source = "cel.block([5], [1].exists(x, cel.index(0) == 5) ? 1 : 2)", .expected = 1 },
    }) |case| {
        var program = try compile_mod.compile(testing.allocator, &environment, case.source);
        defer program.deinit();
        try optimize(testing.allocator, &program, &environment, &.{constantFolding});
        var result = try eval_mod.eval(testing.allocator, &program, &activation);
        defer result.deinit(testing.allocator);
        try testing.expectEqual(case.expected, result.int);
    }
}

test "constant folding folds a macro over cel.iterVar" {
    var environment = try Env.initDefault(testing.allocator);
    defer environment.deinit();
    var program = try compile_mod.compile(testing.allocator, &environment, "[1, 2].exists(cel.iterVar(0, 0), cel.iterVar(0, 0) == 2)");
    defer program.deinit();
    try optimize(testing.allocator, &program, &environment, &.{constantFolding});
    try testing.expect(program.ast.node(program.ast.root.?).data.literal_bool);
}
