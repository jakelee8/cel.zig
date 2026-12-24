const std = @import("std");
const ast = @import("../parse/ast.zig");
const compiler_program = @import("../compiler/program.zig");
const env_mod = @import("../env/env.zig");

pub const CostEstimate = struct {
    /// No evaluation that returns a value costs less.
    min: u64,
    /// A weight for gates: a call, list, map or message counts more than one
    /// node, and a comprehension 1000 elements.
    max: u64,

    const zero: CostEstimate = .{ .min = 0, .max = 0 };

    fn add(a: CostEstimate, b: CostEstimate) CostEstimate {
        return .{
            .min = a.min +| b.min,
            .max = a.max +| b.max,
        };
    }

    fn addScalar(self: CostEstimate, n: u64) CostEstimate {
        return .{
            .min = self.min +| n,
            .max = self.max +| n,
        };
    }

    /// The node over its operands. It is one evaluated node, and `weight` in
    /// the maximum.
    fn node(operands: CostEstimate, weight: u64) CostEstimate {
        return .{
            .min = operands.min +| 1,
            .max = operands.max +| weight,
        };
    }

    /// What a node adds that may not run, or may run in part.
    fn optional(self: CostEstimate) CostEstimate {
        return .{ .min = 0, .max = self.max };
    }

    /// What a node adds that runs, and whose error the evaluation can keep
    /// to itself: it can end at its first node.
    fn absorbed(self: CostEstimate) CostEstimate {
        return .{ .min = @min(self.min, 1), .max = self.max };
    }
};

const Program = compiler_program.Program;
const MacroCall = compiler_program.MacroCall;
const CallResolution = compiler_program.CallResolution;

/// Walk a checked Program's AST and produce a static cost estimate. It counts
/// nodes: the size of the data is not in the estimate, while an evaluation's
/// budget also counts the bytes that it allocates and compares.
///
/// `min` is a bound for an evaluation that returns a value, one that is no
/// error and no unknown, and in which no `before_eval` hook gives the value of
/// a node.
pub fn estimateCost(program: *const Program) CostEstimate {
    const root = program.ast.root orelse return .zero;
    return estimateNode(program, root);
}

fn estimateNode(program: *const Program, index: ast.Index) CostEstimate {
    const node = program.ast.node(index);
    return switch (node.data) {
        .literal_int,
        .literal_uint,
        .literal_double,
        .literal_bool,
        .literal_null,
        .literal_string,
        .literal_bytes,
        => .zero,

        .ident => .{ .min = 1, .max = 1 },

        .unary => |u| estimateNode(program, u.expr).addScalar(1),

        .binary => |b| blk: {
            const left = estimateNode(program, b.left);
            const right = estimateNode(program, b.right);
            if (b.op == .logical_and or b.op == .logical_or) {
                // A left side that is a bool can decide. One that is not ends
                // at its first node at the latest, and the right side runs.
                break :blk .{
                    .min = 1 +| @min(left.min, 1 +| right.min),
                    .max = 1 +| left.max +| right.max,
                };
            }
            break :blk left.add(right).addScalar(1);
        },

        .conditional => |c| blk: {
            const cond = estimateNode(program, c.condition);
            const then_cost = estimateNode(program, c.then_expr);
            const else_cost = estimateNode(program, c.else_expr);
            break :blk cond.add(.{
                .min = @min(then_cost.min, else_cost.min),
                .max = @max(then_cost.max, else_cost.max),
            }).addScalar(1);
        },

        .list => |range| blk: {
            var sum: CostEstimate = .zero;
            for (0..range.len) |i| {
                const item = program.ast.list_items.items[range.start + i];
                sum = sum.add(estimateNode(program, item.value));
            }
            break :blk sum.node(10);
        },

        .map => |range| blk: {
            var sum: CostEstimate = .zero;
            for (0..range.len) |i| {
                const entry = program.ast.map_entries.items[range.start + i];
                sum = sum.add(estimateNode(program, entry.key));
                sum = sum.add(estimateNode(program, entry.value));
            }
            break :blk sum.node(30);
        },

        .message => |msg| blk: {
            var sum: CostEstimate = .zero;
            for (0..msg.fields.len) |i| {
                const field = program.ast.field_inits.items[msg.fields.start + i];
                sum = sum.add(estimateNode(program, field.value));
            }
            break :blk sum.node(40);
        },

        .select => |sel| blk: {
            const target = estimateNode(program, sel.target);
            // A dotted name can be one variable, constant or type, which is
            // read as one node.
            break :blk .{
                .min = if (spellsName(program, sel.target)) 1 else 1 +| target.min,
                .max = 1 +| target.max,
            };
        },

        .index => |access| blk: {
            const target = estimateNode(program, access.target);
            const idx = estimateNode(program, access.index);
            break :blk target.add(idx).addScalar(1);
        },

        .call => |call| estimateCall(program, index, call.args, null),

        .receiver_call => |call| estimateCall(program, index, call.args, call.target),
    };
}

/// Whether the node is an identifier, or selects from one.
fn spellsName(program: *const Program, index: ast.Index) bool {
    return switch (program.ast.node(index).data) {
        .ident => true,
        .select => |sel| spellsName(program, sel.target),
        else => false,
    };
}

fn estimateCall(
    program: *const Program,
    node_index: ast.Index,
    args_range: ast.Range,
    maybe_target: ?ast.Index,
) CostEstimate {
    const resolution = program.call_resolution.items[@backingInt(node_index)];

    switch (resolution) {
        .macro => |macro_call| return estimateMacro(program, macro_call, args_range, maybe_target),
        else => {},
    }

    // Regular function call: cost 10 + sum(args) + target if present
    var sum: CostEstimate = .zero;
    // The name before a function such as `math.abs` is no value.
    const receives = switch (resolution) {
        inline .custom, .dynamic, .several => |resolved| resolved.receiver_style,
        .enum_ctor => false,
        .none, .macro, .optional_or, .iter_var, .block_index => true,
    };
    if (receives) {
        if (maybe_target) |target| sum = sum.add(estimateNode(program, target));
    }
    const name = functionName(program, node_index);
    for (0..args_range.len) |i| {
        const arg = estimateNode(program, program.ast.expr_ranges.items[args_range.start + i]);
        sum = sum.add(if (resolution == .optional_or) arg.optional() else arg);
    }
    // A binding that the program reads by number evaluates no argument.
    switch (resolution) {
        .iter_var, .block_index => sum.min = 0,
        else => {},
    }

    return sum.node(if (std.mem.eql(u8, name, "matches")) 30 else 10);
}

/// The last segment of the name that the call is written with.
fn functionName(program: *const Program, node_index: ast.Index) []const u8 {
    const name = switch (program.ast.node(node_index).data) {
        .receiver_call => |call| call.name,
        .call => |call| if (call.name.segments.len == 1) program.ast.name_segments.items[call.name.segments.start] else return "",
        else => return "",
    };
    return program.ast.strings.get(name);
}

fn estimateMacro(
    program: *const Program,
    macro_call: MacroCall,
    args_range: ast.Range,
    maybe_target: ?ast.Index,
) CostEstimate {
    const args = program.ast.expr_ranges.items[args_range.start..][0..args_range.len];
    switch (macro_call) {
        // has(x.field) => cost 1 + x, and has(x[i]) also i
        .has => return switch (program.ast.node(args[0]).data) {
            .select => |sel| estimateNode(program, sel.target).addScalar(1),
            // An absent optional skips the index.
            .index => |access| estimateNode(program, access.target).add(estimateNode(program, access.index).optional()).addScalar(1),
            else => estimateNode(program, args[0]).addScalar(1),
        },

        // cel.bind(var, init, body) => cost 1 + init + body
        .bind => return estimateNode(program, args[1]).absorbed().add(estimateNode(program, args[2])).addScalar(1),

        // block([bindings], body) => cost 1 + the list of bindings + body
        .block => {
            var sum: CostEstimate = .zero;
            // An unchecked program can hold another node here, and then gives
            // no value. The list itself is not evaluated.
            switch (program.ast.node(args[0]).data) {
                .list => |bindings| for (program.ast.list_items.items[bindings.start..][0..bindings.len]) |item| {
                    sum = sum.add(estimateNode(program, item.value).absorbed());
                },
                else => {},
            }
            sum.max +|= 10;
            return sum.add(estimateNode(program, args[1])).addScalar(1);
        },

        else => {},
    }

    const sum: CostEstimate = if (maybe_target) |target| estimateNode(program, target) else .zero;
    // What runs for each element, or for the value of an optional.
    var body: CostEstimate = .zero;
    for (args[compiler_program.macroArguments(macro_call, args.len).body..]) |arg| body = body.add(estimateNode(program, arg));
    switch (macro_call) {
        .opt_map, .opt_flat_map => {},
        // Unknown collection size: 1000 elements in the maximum.
        else => body.max *|= 1000,
    }
    // A range can be empty, and an optional absent.
    return sum.add(body.optional()).addScalar(1);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const compile_mod = @import("../compiler/compile.zig");
const eval_impl = @import("eval.zig");
const Activation = @import("activation.zig").Activation;

test "static cost estimation" {
    var environment = try env_mod.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const b = environment.types.builtins;
    try environment.addVarTyped("x", b.int_type);
    try environment.addVarTyped("y", b.int_type);
    try environment.addVarTyped("s", b.string_type);
    try environment.addVarTyped("flag", b.bool_type);
    try environment.addVarTyped("items", try environment.types.listOf(b.int_type));

    const cases = [_]struct { expr: []const u8, expected_min: u64, expected_max: u64 }{
        // Literals (cel-go: cost 0)
        .{ .expr = "1", .expected_min = 0, .expected_max = 0 },
        .{ .expr = "true", .expected_min = 0, .expected_max = 0 },
        .{ .expr = "null", .expected_min = 0, .expected_max = 0 },
        .{ .expr = "'hello'", .expected_min = 0, .expected_max = 0 },
        .{ .expr = "1.5", .expected_min = 0, .expected_max = 0 },
        .{ .expr = "42u", .expected_min = 0, .expected_max = 0 },

        // Identifiers (cost 1)
        .{ .expr = "x", .expected_min = 1, .expected_max = 1 },

        // Unary (1 + child)
        .{ .expr = "!flag", .expected_min = 2, .expected_max = 2 },
        .{ .expr = "-x", .expected_min = 2, .expected_max = 2 },

        // Binary (1 + children)
        .{ .expr = "1 + 2", .expected_min = 1, .expected_max = 1 },
        .{ .expr = "x + y", .expected_min = 3, .expected_max = 3 },
        .{ .expr = "x + y + 1", .expected_min = 4, .expected_max = 4 },
        .{ .expr = "x == y", .expected_min = 3, .expected_max = 3 },

        // Conditional (1 + cond + max(then, else))
        .{ .expr = "flag ? x : y", .expected_min = 3, .expected_max = 3 },
        .{ .expr = "flag ? 1 + 2 : 3", .expected_min = 2, .expected_max = 3 },

        // List construction: one node, a weight of 10 in the maximum
        .{ .expr = "[1, 2, 3]", .expected_min = 1, .expected_max = 10 },
        .{ .expr = "[]", .expected_min = 1, .expected_max = 10 },

        // Map construction
        .{ .expr = "{1: 2}", .expected_min = 1, .expected_max = 30 },

        // Index access (1 + target + index)
        .{ .expr = "items[0]", .expected_min = 2, .expected_max = 2 },

        // Function call (one node, a weight of 10, and the args)
        .{ .expr = "size(items)", .expected_min = 2, .expected_max = 11 },
        .{ .expr = "int(1.5)", .expected_min = 1, .expected_max = 10 },

        // Receiver call (the call, the target and the args)
        .{ .expr = "s.size()", .expected_min = 2, .expected_max = 11 },
    };

    for (cases) |case| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        const est = estimateCost(&program);
        if (est.min != case.expected_min or est.max != case.expected_max) {
            std.debug.print("FAIL: '{s}' => min={d}, max={d}, expected min={d}, max={d}\n", .{
                case.expr, est.min, est.max, case.expected_min, case.expected_max,
            });
        }
        try std.testing.expectEqual(case.expected_min, est.min);
        try std.testing.expectEqual(case.expected_max, est.max);
    }
}

test "comprehension cost estimation has range" {
    var environment = try env_mod.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const b = environment.types.builtins;
    try environment.addVarTyped("items", try environment.types.listOf(b.int_type));

    const cases = [_]struct { expr: []const u8, expect_min_gt: u64, expect_max_gt: u64 }{
        // all/exists/filter have min < max due to unknown collection size
        .{ .expr = "items.all(x, x > 0)", .expect_min_gt = 2, .expect_max_gt = 100 },
        .{ .expr = "items.exists(x, x > 0)", .expect_min_gt = 2, .expect_max_gt = 100 },
        .{ .expr = "items.filter(x, x > 0)", .expect_min_gt = 2, .expect_max_gt = 100 },
        .{ .expr = "items.map(x, x + 1)", .expect_min_gt = 2, .expect_max_gt = 100 },
    };

    for (cases) |case| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        const est = estimateCost(&program);
        try std.testing.expect(est.min >= case.expect_min_gt);
        try std.testing.expect(est.max >= case.expect_max_gt);
        // Comprehensions must have max > min
        try std.testing.expect(est.max > est.min);
    }
}

test "the minimum is not above the cost of an evaluation that returns a value" {
    var environment = try env_mod.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(@import("../library/list_ext.zig").list_library);
    try environment.addLibrary(@import("../library/stdlib_ext.zig").math_library);

    const b = environment.types.builtins;
    try environment.addVarTyped("t", b.bool_type);
    try environment.addVarTyped("a.b.c", b.int_type);
    try environment.addVarTyped("items", try environment.types.listOf(b.int_type));

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.put("t", .{ .bool = true });
    try activation.put("a.b.c", .{ .int = 1 });
    try activation.put("items", .{ .list = .empty });

    // Each one leaves out a part of its tree, or reads a name or a function
    // that is more nodes than one as written.
    const exprs = [_][]const u8{
        "t || size([1, 2, 3]) > 0",
        "!t && size([1, 2, 3]) > 0",
        "size([1 / 0, 2, 3]) > 0 || t",
        "t ? 1 : size([1, 2, 3])",
        "items.all(x, size([x, x]) > 0)",
        "items.map(x, x > 0, [x, x])",
        "items.sortBy(x, [x][0])",
        "optional.none().optMap(x, size([1, 2, 3]))",
        "optional.of(1).orValue(size([1, 2, 3]))",
        "a.b.c",
        "math.abs(-1)",
        "cel.bind(v, size([1, 2, 3]), 1)",
        "has({'k': size([1, 2, 3])}.k)",
    };
    for (exprs) |expr| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        var cost: u64 = 0;
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{ .cost = &cost });
        defer result.deinit(std.testing.allocator);
        const min = estimateCost(&program).min;
        if (min > cost) {
            std.debug.print("'{s}': min {d}, cost {d}\n", .{ expr, min, cost });
            return error.MinimumAboveCost;
        }
    }
}

test "the maximum counts each argument that runs for each element" {
    var environment = try env_mod.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(@import("../library/list_ext.zig").list_library);

    const inner = "lists.range(9).all(j, i + j >= 0)";
    var filtered = try compile_mod.compile(std.testing.allocator, &environment, "lists.range(9).filter(i, " ++ inner ++ ")");
    defer filtered.deinit();
    var mapped = try compile_mod.compile(std.testing.allocator, &environment, "lists.range(9).map(i, " ++ inner ++ ", 1)");
    defer mapped.deinit();
    // The predicate of the four-argument form is as much work as the filter's.
    try std.testing.expectEqual(estimateCost(&filtered).max, estimateCost(&mapped).max);

    // `has` evaluates what it selects from.
    var tested = try compile_mod.compile(std.testing.allocator, &environment, "has({'a': lists.range(9).filter(i, " ++ inner ++ ")}.a)");
    defer tested.deinit();
    try std.testing.expect(estimateCost(&tested).max > estimateCost(&filtered).max);
}

test "cost estimate properties" {
    var environment = try env_mod.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    // Empty program (no root)
    const empty_est = estimateCost(&Program{
        .env = @ptrCast(&environment),
        .ast = ast.Ast.init(std.testing.allocator),
        .analysis_allocator = std.testing.allocator,
        .result_type = environment.types.builtins.dyn_type,
    });
    try std.testing.expectEqual(@as(u64, 0), empty_est.min);
    try std.testing.expectEqual(@as(u64, 0), empty_est.max);

    // min <= max for all expressions
    const exprs = [_][]const u8{
        "1",
        "1 + 2",
        "true ? 1 : 2",
        "[1, 2]",
        "{1: 2}",
    };
    for (exprs) |expr| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        const est = estimateCost(&program);
        try std.testing.expect(est.min <= est.max);
    }
}

// Cost calibration benchmark lives in src/perf.zig (run via `make bench`).
// The test runner suppresses debug output, so benchmarks must be standalone binaries.
