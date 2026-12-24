const std = @import("std");
const activation_mod = @import("activation.zig");
const ast = @import("../parse/ast.zig");
const cel_time = @import("../library/cel_time.zig");
const compiler_program = @import("../compiler/program.zig");
const checker = @import("../checker/check.zig");
pub const decorator_mod = @import("decorator.zig");
const env = @import("../env/env.zig");
const InlineList = @import("../util/inline_list.zig").InlineList;
const cpu_time = @import("../util/cpu_time.zig");
const limits = @import("limits.zig");
const mergeSort = @import("../util/sort.zig").mergeSort;
const partial = @import("partial.zig");
const protobuf = @import("../library/protobuf.zig");
const resolve = @import("../checker/resolve.zig");
const scope_mod = @import("../compiler/scope.zig");
const scratch_mod = @import("scratch.zig");
const static_bool = @import("../compiler/static_bool.zig");
const stdlib = @import("../library/stdlib.zig");
const strings = @import("../parse/string_table.zig");
const types = @import("../env/types.zig");
const value = @import("../env/value.zig");

pub const Decorator = decorator_mod.Decorator;
pub const NodeCounter = decorator_mod.NodeCounter;
pub const TraceCollector = decorator_mod.TraceCollector;

pub const Activation = activation_mod.Activation;

/// How many containers a value that an evaluation copies may nest. Comparing
/// and freeing a value recurse once per level, so this bounds their stack use.
const max_value_depth = 256;

/// What the expression of a binding gave. `cel.bind` and `cel.block` keep an
/// error of CEL, which counts where the binding is read.
pub const Outcome = env.EvalError!value.Value;

pub const EvalState = scratch_mod.EvalState;
pub const EvalScratch = scratch_mod.EvalScratch;
pub const TrackedResult = scratch_mod.TrackedResult;

pub const EvalOptions = struct {
    budget: ?u64 = null,
    deadline_ns: ?u64 = null,
    /// Receives the units that the evaluation spent, rounded down, when it ends,
    /// also in an error. It needs no budget.
    cost: ?*u64 = null,
    /// Another thread stores true, and the evaluation ends with
    /// `error.Cancelled`.
    cancel: ?*const std.atomic.Value(bool) = null,
    exhaustive: bool = false,
    decorators: []const Decorator = &.{},

    fn meter(self: EvalOptions, child: std.mem.Allocator) ?limits.Meter {
        return limits.Meter.init(child, .{
            .budget = self.budget,
            .deadline_ns = self.deadline_ns,
            .cost = self.cost,
            .cancel = self.cancel,
        });
    }
};

pub fn eval(
    allocator: std.mem.Allocator,
    program: *const compiler_program.Program,
    activation: *const Activation,
) env.EvalError!value.Value {
    return evalWithOptions(allocator, program, activation, .{});
}

pub fn evalWithOptions(
    allocator: std.mem.Allocator,
    program: *const compiler_program.Program,
    activation: *const Activation,
    options: EvalOptions,
) env.EvalError!value.Value {
    var evaluator: Evaluator = .create(allocator, program, activation, options);
    return evaluator.runWithOptions(options);
}

/// Evaluates within the limits of `meter`, which the caller can share between
/// evaluations. The meter's child allocates the values of the evaluation, and
/// `allocator` the result.
pub fn evalMetered(
    meter: *limits.Meter,
    allocator: std.mem.Allocator,
    program: *const compiler_program.Program,
    activation: *const Activation,
) env.EvalError!value.Value {
    var evaluator: Evaluator = .create(meter.child, program, activation, .{});
    return evaluator.run(meter, allocator);
}

// Convenience wrappers for backward compat — delegate to evalWithOptions
pub fn evalWithBudget(allocator: std.mem.Allocator, program: *const compiler_program.Program, activation: *const Activation, budget: u64) env.EvalError!value.Value {
    return evalWithOptions(allocator, program, activation, .{ .budget = budget });
}

pub fn evalWithDeadline(allocator: std.mem.Allocator, program: *const compiler_program.Program, activation: *const Activation, timeout_ns: u64) env.EvalError!value.Value {
    return evalWithOptions(allocator, program, activation, .{ .deadline_ns = timeout_ns });
}

pub fn evalExhaustive(allocator: std.mem.Allocator, program: *const compiler_program.Program, activation: *const Activation) env.EvalError!value.Value {
    return evalWithOptions(allocator, program, activation, .{ .exhaustive = true });
}

pub fn evalWithDecorators(allocator: std.mem.Allocator, program: *const compiler_program.Program, activation: *const Activation, decorators: []const Decorator) env.EvalError!value.Value {
    return evalWithOptions(allocator, program, activation, .{ .decorators = decorators });
}

pub fn evalWithScratch(
    scratch: *EvalScratch,
    program: *const compiler_program.Program,
    activation: *const Activation,
) env.EvalError!value.Value {
    return evalWithScratchOptions(scratch, program, activation, .{});
}

pub fn evalWithScratchOptions(
    scratch: *EvalScratch,
    program: *const compiler_program.Program,
    activation: *const Activation,
    options: EvalOptions,
) env.EvalError!value.Value {
    return evalInScratch(scratch, program, activation, options, scratch.allocator);
}

/// The result is valid until the next evaluation with `scratch`.
pub fn evalBorrowedWithScratch(
    scratch: *EvalScratch,
    program: *const compiler_program.Program,
    activation: *const Activation,
) env.EvalError!value.Value {
    return evalBorrowedWithScratchOptions(scratch, program, activation, .{});
}

pub fn evalBorrowedWithScratchOptions(
    scratch: *EvalScratch,
    program: *const compiler_program.Program,
    activation: *const Activation,
    options: EvalOptions,
) env.EvalError!value.Value {
    return evalInScratch(scratch, program, activation, options, null);
}

/// Evaluates in the arena of `scratch`, and copies the result with
/// `result_allocator` when there is one.
inline fn evalInScratch(
    scratch: *EvalScratch,
    program: *const compiler_program.Program,
    activation: *const Activation,
    options: EvalOptions,
    result_allocator: ?std.mem.Allocator,
) env.EvalError!value.Value {
    scratch.prepareBindings(true);
    var meter = options.meter(scratch.transientAllocator());
    var evaluator: Evaluator = .create(scratch.transientAllocator(), program, activation, options);
    evaluator.useScratch(scratch);
    defer scratch.scope = evaluator.scope;
    return evaluator.run(if (meter) |*m| m else null, result_allocator);
}

pub fn evalTracked(
    allocator: std.mem.Allocator,
    program: *const compiler_program.Program,
    activation: *const Activation,
) env.EvalError!TrackedResult {
    return evalTrackedWithOptions(allocator, program, activation, .{});
}

pub fn evalTrackedWithOptions(
    allocator: std.mem.Allocator,
    program: *const compiler_program.Program,
    activation: *const Activation,
    options: EvalOptions,
) env.EvalError!TrackedResult {
    // Before the first allocation, so that the cost is reported whatever fails.
    var meter = options.meter(allocator);
    errdefer if (meter) |*m| m.report();
    var state = try EvalState.init(allocator, program.ast.nodes.items.len);
    errdefer state.deinit();

    var evaluator: Evaluator = .create(allocator, program, activation, options);
    evaluator.state = &state;
    const result = try evaluator.runWithin(&meter);
    return .{ .value = result, .state = state };
}

pub fn evalTrackedWithScratch(
    scratch: *EvalScratch,
    program: *const compiler_program.Program,
    activation: *const Activation,
) env.EvalError!TrackedResult {
    return evalTrackedWithScratchOptions(scratch, program, activation, .{});
}

pub fn evalTrackedWithScratchOptions(
    scratch: *EvalScratch,
    program: *const compiler_program.Program,
    activation: *const Activation,
    options: EvalOptions,
) env.EvalError!TrackedResult {
    var meter = options.meter(scratch.allocator);
    errdefer if (meter) |*m| m.report();
    scratch.prepareBindings(false);
    var state = try scratch.prepareTracked(program.ast.nodes.items.len);
    errdefer state.deinit();

    var evaluator: Evaluator = .create(scratch.allocator, program, activation, options);
    evaluator.state = &state;
    evaluator.useScratch(scratch);
    defer scratch.scope = evaluator.scope;
    const result = try evaluator.runWithin(&meter);
    return .{ .value = result, .state = state };
}

const Evaluator = struct {
    allocator: std.mem.Allocator,
    binding_storage_allocator: std.mem.Allocator,
    program: *const checker.Program,
    activation: *const Activation,
    state: ?*EvalState = null,
    /// What each binding holds.
    scope: scope_mod.Scope(Outcome) = .{},
    borrowed_bindings: bool = false,
    /// Set when the evaluation has a limit. `allocator` is then its allocator.
    meter: ?*limits.Meter = null,
    decorators: []const Decorator = &.{},
    exhaustive: bool = false,

    const CapturedAttribute = struct {
        root_name: []u8,
        root_expr_id: i64,
        qualifiers: std.ArrayListUnmanaged(partial.Qualifier) = .empty,
        /// The node of the link of each qualifier.
        qualifier_expr_ids: std.ArrayListUnmanaged(i64) = .empty,
        /// How many of the first qualifiers are plain selects, which can be
        /// part of a dotted variable name.
        fields: usize = 0,

        /// Takes ownership of `qualifier`.
        fn addQualifier(
            self: *CapturedAttribute,
            allocator: std.mem.Allocator,
            qualifier: partial.Qualifier,
            index: ast.Index,
        ) std.mem.Allocator.Error!void {
            var owned = qualifier;
            errdefer owned.deinit(allocator);
            try self.qualifiers.ensureUnusedCapacity(allocator, 1);
            try self.qualifier_expr_ids.ensureUnusedCapacity(allocator, 1);
            self.qualifiers.appendAssumeCapacity(owned);
            self.qualifier_expr_ids.appendAssumeCapacity(@backingInt(index));
        }

        /// The node that spells the root and the first `count` qualifiers.
        fn nodeAt(self: *const CapturedAttribute, count: usize) ast.Index {
            const id = if (count == 0) self.root_expr_id else self.qualifier_expr_ids.items[count - 1];
            return @fromBackingInt(@intCast(id));
        }

        fn deinit(self: *CapturedAttribute, allocator: std.mem.Allocator) void {
            allocator.free(self.root_name);
            for (self.qualifiers.items) |*qualifier| qualifier.deinit(allocator);
            self.qualifiers.deinit(allocator);
            self.qualifier_expr_ids.deinit(allocator);
        }
    };

    const LogicOutcome = union(enum) {
        bool: bool,
        unknown: value.Value,
        err: env.EvalError,

        fn deinit(self: *LogicOutcome, allocator: std.mem.Allocator) void {
            switch (self.*) {
                .unknown => |*unknown| unknown.deinit(allocator),
                else => {},
            }
        }
    };

    fn create(
        allocator: std.mem.Allocator,
        program: *const compiler_program.Program,
        activation: *const Activation,
        options: EvalOptions,
    ) Evaluator {
        return .{
            .allocator = allocator,
            .binding_storage_allocator = allocator,
            .program = program,
            .activation = activation,
            .exhaustive = options.exhaustive,
            .decorators = options.decorators,
        };
    }

    fn useScratch(self: *Evaluator, scratch: *EvalScratch) void {
        self.binding_storage_allocator = scratch.allocator;
        self.scope = scratch.scope;
        self.borrowed_bindings = true;
    }

    /// Runs within the limits of `options`. The values of a limited evaluation
    /// are built through its meter, so the result is then a copy that the
    /// evaluator's own allocator made, which outlives the meter.
    inline fn runWithOptions(self: *Evaluator, options: EvalOptions) env.EvalError!value.Value {
        var meter = options.meter(self.allocator);
        return self.runWithin(&meter);
    }

    /// `runWithOptions` with a meter that the caller made before it allocated.
    inline fn runWithin(self: *Evaluator, meter: *?limits.Meter) env.EvalError!value.Value {
        const result_allocator = if (meter.* != null) self.allocator else null;
        return self.run(if (meter.*) |*m| m else null, result_allocator);
    }

    /// Every evaluation. With a meter, the evaluator allocates through it, and
    /// a limit that it hit is the result, whatever the expression made of the
    /// failed allocation. The result is a copy that `result_allocator` made,
    /// or else the value as it was built.
    inline fn run(self: *Evaluator, meter: ?*limits.Meter, result_allocator: ?std.mem.Allocator) env.EvalError!value.Value {
        if (meter) |m| {
            self.meter = m;
            self.allocator = m.allocator();
        }
        defer if (meter) |m| m.report();
        defer self.deinit();
        var out = self.evalNode(self.program.ast.root.?) catch |err| {
            if (meter) |m| if (m.err) |limit| return limit;
            return err;
        };
        if (meter) |m| if (m.err) |limit| {
            out.deinit(self.allocator);
            return limit;
        };
        const target = result_allocator orelse return out;
        defer out.deinit(self.allocator);
        return out.clone(target);
    }

    fn cloneValue(self: *Evaluator, source: value.Value) env.EvalError!value.Value {
        return source.cloneBounded(self.allocator, max_value_depth);
    }

    fn deinit(self: *Evaluator) void {
        // Each macro has freed what it bound.
        if (self.borrowed_bindings) return;
        self.scope.deinit(self.binding_storage_allocator);
    }

    fn evalNode(self: *Evaluator, index: ast.Index) env.EvalError!value.Value {
        var out: value.Value = .null;
        if (try self.enterNode(index, &out)) return out;
        const node = self.program.ast.node(index);
        out = try switch (node.data) {
            .literal_int => |v| value.Value{ .int = v },
            .literal_uint => |v| value.Value{ .uint = v },
            .literal_double => |v| value.Value{ .double = v },
            .literal_bool => |v| value.Value{ .bool = v },
            .literal_null => value.Value{ .null = {} },
            .literal_string => |id| try value.string(self.allocator, self.program.ast.strings.get(id)),
            .literal_bytes => |id| try value.bytesValue(self.allocator, self.program.ast.strings.get(id)),
            .ident => |name_ref| self.evalIdent(index, name_ref),
            .unary => |u| self.evalUnary(index, u),
            .binary => |b| self.evalBinary(index, b),
            .conditional => |c| self.evalConditional(c),
            .list => |range| self.evalList(range),
            .map => |range| self.evalMap(range),
            .index, .select => self.evalAccess(index, false),
            .call => |call| self.evalCall(index, call.args, null),
            .receiver_call => |call| self.evalCall(index, call.args, call.target),
            .message => |msg| self.evalMessage(index, msg),
        };
        try self.leaveNode(index, &out);
        return out;
    }

    /// Charges the node and runs the `before_eval` hooks. True when a hook
    /// gave the node's value, which `out` then holds.
    fn enterNode(self: *Evaluator, index: ast.Index, out: *value.Value) env.EvalError!bool {
        if (self.meter) |meter| try meter.spend(limits.unit);
        // before_eval hooks: allow short-circuiting
        for (self.decorators) |d| {
            if (d.before_eval) |hook| {
                if (hook(d.context, index)) |intercepted| {
                    for (self.decorators) |d2| {
                        if (d2.after_eval) |after| after(d2.context, index, intercepted);
                    }
                    out.* = intercepted;
                    return true;
                }
            }
        }
        return false;
    }

    /// Runs the `after_eval` hooks and captures the value of the node. When
    /// that fails, frees the value.
    fn leaveNode(self: *Evaluator, index: ast.Index, out: *value.Value) env.EvalError!void {
        for (self.decorators) |d| {
            if (d.after_eval) |hook| hook(d.context, index, out.*);
        }
        const state = self.state orelse return;
        self.capture(state, index, out.*) catch |err| {
            out.deinit(self.allocator);
            out.* = .null;
            return err;
        };
    }

    /// Records a copy of the value of a node. The state's allocator is not
    /// metered, and one value can be captured at many nodes, so the copy is
    /// charged first.
    fn capture(self: *Evaluator, state: *EvalState, index: ast.Index, result: value.Value) env.EvalError!void {
        if (self.meter) |meter| try meter.spend(result.heapSize());
        try state.capture(index, result);
    }

    fn evalIdent(self: *Evaluator, index: ast.Index, name_ref: ast.NameRef) env.EvalError!value.Value {
        if (!name_ref.absolute and name_ref.segments.len == 1) {
            const id = self.program.ast.name_segments.items[name_ref.segments.start];
            if (self.scope.lookupName(.{ .ident = id })) |bound| return self.cloneValue(try bound);
        }
        if (self.activation.unknown_patterns.items.len != 0) {
            var attribute = try self.rootAttribute(index, name_ref);
            defer attribute.deinit(self.allocator);
            if (try self.matchUnknown(&attribute, 0)) |unknown| return unknown;
        }
        return try self.namedValue(index) orelse error.UndefinedVariable;
    }

    fn evalUnary(self: *Evaluator, index: ast.Index, unary: ast.Unary) env.EvalError!value.Value {
        if (self.program.operator_resolution.items[@backingInt(index)]) |overload_ref| {
            var operand = try self.evalNode(unary.expr);
            if (operand == .unknown) return operand;
            defer operand.deinit(self.allocator);
            const args = [_]value.Value{operand};
            return try self.runOverload(overload_ref, &args) orelse value.RuntimeError.NoMatchingOverload;
        }

        var operand = try self.evalNode(unary.expr);
        if (operand == .unknown) return operand;
        defer operand.deinit(self.allocator);

        return switch (unary.op) {
            .logical_not => switch (operand) {
                .bool => |v| .{ .bool = !v },
                else => value.RuntimeError.TypeMismatch,
            },
            .negate => switch (operand) {
                .int => |v| .{ .int = std.math.negate(v) catch return value.RuntimeError.Overflow },
                .double => |v| .{ .double = -v },
                else => value.RuntimeError.TypeMismatch,
            },
        };
    }

    fn evalBinary(self: *Evaluator, index: ast.Index, binary: ast.Binary) env.EvalError!value.Value {
        if (binary.op == .logical_and or binary.op == .logical_or) {
            return self.evalLogical(binary);
        }

        var lhs = try self.evalNode(binary.left);
        defer lhs.deinit(self.allocator);
        var rhs = try self.evalNode(binary.right);
        defer rhs.deinit(self.allocator);

        if (lhs == .unknown or rhs == .unknown) {
            return mergeUnknownValues(self.allocator, &.{ lhs, rhs });
        }

        if (self.program.operator_resolution.items[@backingInt(index)]) |overload_ref| {
            const args = [_]value.Value{ lhs, rhs };
            return try self.runOverload(overload_ref, &args) orelse value.RuntimeError.NoMatchingOverload;
        }

        return switch (binary.op) {
            .equal => value.Value{ .bool = try self.equals(lhs, rhs) },
            .not_equal => value.Value{ .bool = !(try self.equals(lhs, rhs)) },
            .less => value.Value{ .bool = try compareValues(lhs, rhs, .lt) },
            .less_equal => value.Value{ .bool = try compareValues(lhs, rhs, .lte) },
            .greater => value.Value{ .bool = try compareValues(lhs, rhs, .gt) },
            .greater_equal => value.Value{ .bool = try compareValues(lhs, rhs, .gte) },
            .add => try addValues(self.allocator, lhs, rhs),
            .subtract => try subValues(lhs, rhs),
            .multiply => try mulValues(lhs, rhs),
            .divide => try divValues(lhs, rhs),
            .remainder => try remValues(lhs, rhs),
            .in_set => value.Value{ .bool = try self.contains(rhs, lhs) },
            .logical_and, .logical_or => unreachable,
        };
    }

    fn evalLogical(self: *Evaluator, binary: ast.Binary) env.EvalError!value.Value {
        const deciding = binary.op == .logical_or;
        const left = self.evalNode(binary.left);
        // Two bools, the common case, need no outcome: copying one costs.
        if (boolOf(left)) |lhs| {
            if (lhs == deciding and !self.exhaustive) return .{ .bool = deciding };
            const right = self.evalNode(binary.right);
            if (boolOf(right)) |rhs| return .{ .bool = if (deciding) lhs or rhs else lhs and rhs };
            return self.evalMixedLogical(binary, left, right);
        }
        return self.evalMixedLogical(binary, left, null);
    }

    fn boolOf(result: env.EvalError!value.Value) ?bool {
        const val = result catch return null;
        return if (val == .bool) val.bool else null;
    }

    /// `&&` and `||` with an operand that is no bool. `right` is the right
    /// operand when it is already evaluated, and only after a bool `left`.
    noinline fn evalMixedLogical(
        self: *Evaluator,
        binary: ast.Binary,
        left: env.EvalError!value.Value,
        right: ?env.EvalError!value.Value,
    ) env.EvalError!value.Value {
        var lhs = try self.outcomeOf(left);
        defer lhs.deinit(self.allocator);
        var rhs = try self.outcomeOf(right orelse self.evalNode(binary.right));
        defer rhs.deinit(self.allocator);
        return self.combineLogical(binary.op == .logical_or, lhs, rhs);
    }

    fn evalConditional(self: *Evaluator, conditional: ast.Conditional) env.EvalError!value.Value {
        var cond = try self.evalNode(conditional.condition);
        if (cond == .unknown) return cond;
        defer cond.deinit(self.allocator);
        const taken = switch (cond) {
            .bool => |v| if (v) conditional.then_expr else conditional.else_expr,
            else => return value.RuntimeError.TypeMismatch,
        };
        if (!self.exhaustive) return self.evalNode(taken);

        var out = try self.evalNode(taken);
        errdefer out.deinit(self.allocator);
        // Evaluate the other branch too, and drop its value and its CEL error.
        var other = try self.outcomeOf(self.evalNode(if (cond.bool) conditional.else_expr else conditional.then_expr));
        other.deinit(self.allocator);
        return out;
    }

    fn evalList(self: *Evaluator, range: ast.Range) env.EvalError!value.Value {
        var out: value.Value = .{ .list = .empty };
        errdefer out.deinit(self.allocator);
        var unknowns: ?partial.UnknownCollector = null;
        defer if (unknowns) |*collector| collector.deinit(self.allocator);
        try out.list.ensureTotalCapacity(self.allocator, range.len);
        for (0..range.len) |i| {
            const item = self.program.ast.list_items.items[range.start + i];
            var item_value = try self.evalElement(item.value, item.optional) orelse continue;
            if (item_value == .unknown) {
                defer item_value.deinit(self.allocator);
                try collectUnknown(self.allocator, &unknowns, item_value);
                continue;
            }
            out.list.appendAssumeCapacity(item_value);
        }
        if (try finishUnknown(self.allocator, &unknowns)) |unknown| {
            out.deinit(self.allocator);
            return unknown;
        }
        return out;
    }

    fn evalMap(self: *Evaluator, range: ast.Range) env.EvalError!value.Value {
        var out: value.Value = .{ .map = .empty };
        errdefer out.deinit(self.allocator);
        var unknowns: ?partial.UnknownCollector = null;
        defer if (unknowns) |*collector| collector.deinit(self.allocator);
        try out.map.ensureTotalCapacity(self.allocator, range.len);
        for (0..range.len) |i| {
            const entry = self.program.ast.map_entries.items[range.start + i];
            // An entry that is not appended is freed where it is left. Freeing
            // by a `defer` costs a call for each entry that is appended.
            var key = try self.evalNode(entry.key);
            errdefer key.deinit(self.allocator);
            if (key == .unknown) {
                try collectUnknown(self.allocator, &unknowns, key);
                key.deinit(self.allocator);
                continue;
            }
            var val = try self.evalElement(entry.value, entry.optional) orelse {
                key.deinit(self.allocator);
                continue;
            };
            errdefer val.deinit(self.allocator);
            if (val == .unknown) {
                try collectUnknown(self.allocator, &unknowns, val);
                key.deinit(self.allocator);
                val.deinit(self.allocator);
                continue;
            }
            if (!isValidMapKeyValue(key)) return value.RuntimeError.TypeMismatch;
            for (out.map.items) |existing| {
                if (try self.equals(existing.key, key)) return value.RuntimeError.DuplicateMapKey;
            }
            out.map.appendAssumeCapacity(.{
                .key = key,
                .value = val,
            });
        }
        if (try finishUnknown(self.allocator, &unknowns)) |unknown| {
            out.deinit(self.allocator);
            return unknown;
        }
        return out;
    }

    /// One select or index of a chain.
    const Link = struct {
        node: ast.Index,
        /// The value of the index expression, once evaluated.
        operand: ?value.Value = null,
    };

    /// A select or index chain: its links from the outer one inward, what the
    /// innermost one reads, and the attribute that the whole names.
    const Chain = struct {
        links: InlineList(Link, 8),
        root: ast.Index,
        /// Set when unknown patterns apply to a name at the root. Its
        /// qualifiers count from the root, as far as the index values give one.
        attribute: ?CapturedAttribute = null,

        fn deinit(self: *Chain, allocator: std.mem.Allocator) void {
            for (self.links.itemsMut()) |*link| {
                if (link.operand) |*operand| operand.deinit(allocator);
            }
            self.links.deinit();
            if (self.attribute) |*attribute| attribute.deinit(allocator);
        }
    };

    /// A select or an index. With `presence`, `node` is the argument of `has`.
    fn evalAccess(self: *Evaluator, node: ast.Index, presence: bool) env.EvalError!value.Value {
        // Only patterns need the chain as a whole.
        if (self.activation.unknown_patterns.items.len != 0) return self.evalChain(node, presence);
        return self.evalLink(node, presence);
    }

    /// One link over its target, which is evaluated as any node is.
    fn evalLink(self: *Evaluator, node: ast.Index, presence: bool) env.EvalError!value.Value {
        const data = self.program.ast.node(node).data;
        const target = switch (data) {
            .select => |select| select.target,
            .index => |access| access.target,
            else => return value.RuntimeError.NoMatchingOverload,
        };
        // `has` asks about its argument's field, not about a name.
        if (!presence and data == .select) {
            if (try self.namedValue(node)) |resolved| return resolved;
        }
        var link: Link = .{ .node = node };
        defer if (link.operand) |*operand| operand.deinit(self.allocator);
        var input = try self.evalNode(target);
        if (data == .index and readsOperand(input, presence)) {
            link.operand = self.evalNode(data.index.index) catch |err| {
                input.deinit(self.allocator);
                return err;
            };
        }
        return self.linkValue(&link, input, presence);
    }

    /// Evaluates the chain of selects and indexes that ends at `outer`, from
    /// the expression it reads from outward, with each index expression
    /// evaluated once. The caller enters and leaves `outer`; this function
    /// does that for the links inside it. With `presence`, `outer` is the
    /// argument of `has`.
    ///
    /// An index expression recurses into the evaluator from here and from
    /// `matchChain`, so neither holds more than it must on the stack.
    fn evalChain(self: *Evaluator, outer: ast.Index, presence: bool) env.EvalError!value.Value {
        var chain: Chain = .{ .links = InlineList(Link, 8).init(self.allocator), .root = outer };
        defer chain.deinit(self.allocator);
        try self.collectLinks(&chain);

        // What the next link outward reads, and then what it gives.
        var current: value.Value = .null;
        errdefer current.deinit(self.allocator);
        if (try self.matchChain(&chain, presence, &current)) return current;
        var start: usize = 0;
        if (!try self.startInside(&chain, presence, &start, &current)) current = try self.evalNode(chain.root);

        const links = chain.links.itemsMut();
        while (start > 0) {
            start -= 1;
            const link = &links[start];
            const tested = presence and start == 0;
            if (link.operand == null) {
                if (self.operandNode(link.node)) |node| {
                    if (readsOperand(current, tested)) link.operand = try self.evalNode(node);
                }
            }
            try self.applyLink(link, &current, tested);
            if (start != 0) try self.leaveNode(link.node, &current);
        }
        return current;
    }

    fn collectLinks(self: *Evaluator, chain: *Chain) env.EvalError!void {
        while (true) {
            const target = switch (self.program.ast.node(chain.root).data) {
                .select => |select| select.target,
                .index => |access| access.target,
                else => break,
            };
            try chain.links.append(.{ .node = chain.root });
            chain.root = target;
        }
        if (chain.links.itemsMut().len == 0) return value.RuntimeError.NoMatchingOverload;
    }

    /// The name that the chain reads from, when it is no local binding.
    fn rootName(self: *Evaluator, chain: *const Chain) ?ast.NameRef {
        return switch (self.program.ast.node(chain.root).data) {
            .ident => |name_ref| if (self.isLocalName(name_ref)) null else name_ref,
            else => null,
        };
    }

    /// The index expression of a link, when it is an index.
    fn operandNode(self: *Evaluator, node: ast.Index) ?ast.Index {
        return switch (self.program.ast.node(node).data) {
            .index => |access| access.index,
            else => null,
        };
    }

    /// Whether an index that reads `input` evaluates its index expression: an
    /// unknown passes through, and `has` of an absent optional is false.
    fn readsOperand(input: value.Value, tested: bool) bool {
        return switch (input) {
            .unknown => false,
            .optional => |optional| if (optional.value) |inner| inner.* != .unknown else !tested,
            else => true,
        };
    }

    /// How many plain selects the chain starts with. `has` asks for the field
    /// of its outer link and reads no variable of that name.
    fn leadingFields(self: *Evaluator, chain: *Chain, presence: bool) usize {
        const links = chain.links.itemsMut();
        const tested = @intFromBool(presence);
        var count: usize = 0;
        while (count < links.len - tested) : (count += 1) {
            switch (self.program.ast.node(links[links.len - 1 - count].node).data) {
                .select => |select| if (select.optional) break,
                else => break,
            }
        }
        return count;
    }

    /// Matches the unknown patterns against the attribute of the whole chain,
    /// before the root is evaluated. True when `out` holds the chain's value.
    /// The index expressions are evaluated here, before the root, only when a
    /// pattern applies to a name at the root.
    fn matchChain(self: *Evaluator, chain: *Chain, presence: bool, out: *value.Value) env.EvalError!bool {
        const name_ref = self.rootName(chain) orelse return false;
        chain.attribute = try self.rootAttribute(chain.root, name_ref);
        const attribute = &chain.attribute.?;
        attribute.fields = self.leadingFields(chain, presence);
        const links = chain.links.itemsMut();
        var i = links.len;
        while (i > links.len - attribute.fields) {
            i -= 1;
            _ = try self.addLink(attribute, &links[i]);
        }
        if (!self.patternApplies(attribute)) {
            attribute.deinit(self.allocator);
            chain.attribute = null;
            return false;
        }
        while (i > 0) {
            i -= 1;
            const link = &links[i];
            if (self.operandNode(link.node)) |node| {
                link.operand = try self.evalNode(node);
                if (link.operand.? == .unknown) {
                    out.* = takeValue(&link.operand).?;
                    return true;
                }
            }
            if (!try self.addLink(attribute, link)) return false;
        }
        return self.matchInto(attribute, links.len, out);
    }

    fn patternApplies(self: *const Evaluator, attribute: *const CapturedAttribute) bool {
        for (self.activation.unknown_patterns.items) |pattern| {
            if (self.fieldsUsedBy(attribute, pattern.variable, attribute.fields) != null) return true;
        }
        return false;
    }

    /// How many of the first `count` plain selects belong to `variable`, when
    /// it is a name that one of their nodes, or the root, can stand for.
    fn fieldsUsedBy(self: *const Evaluator, attribute: *const CapturedAttribute, variable: []const u8, count: usize) ?usize {
        for (0..count + 1) |used| {
            const name = self.program.nameAt(attribute.nodeAt(used)) orelse continue;
            if (name.found == .variable and std.mem.eql(u8, name.found.variable.name, variable)) return used;
            if (name.tries == 0) continue;
            // An unchecked program asks the activation for these names too.
            if (self.activation.get(variable) == null and self.program.env.findVar(variable) == null) continue;
            var prefixes = name.open;
            for (0..name.tries) |_| {
                const prefix = prefixes.next() orelse break;
                if (fieldsOfVariable(variable, prefix, attribute.root_name, attribute.qualifiers.items[0..used]) == used) return used;
            }
        }
        return null;
    }

    /// Qualifies `attribute` by `link`. False when its index value is no
    /// qualifier.
    fn addLink(self: *Evaluator, attribute: *CapturedAttribute, link: *const Link) env.EvalError!bool {
        const qualifier: partial.Qualifier = switch (self.program.ast.node(link.node).data) {
            .select => |select| .{ .string = try self.allocator.dupe(u8, self.program.ast.strings.get(select.field)) },
            .index => try qualifierFromValue(self.allocator, link.operand.?) orelse return false,
            else => unreachable,
        };
        try attribute.addQualifier(self.allocator, qualifier, link.node);
        return true;
    }

    fn matchInto(self: *Evaluator, attribute: *const CapturedAttribute, len: usize, out: *value.Value) env.EvalError!bool {
        out.* = try self.matchUnknown(attribute, len) orelse return false;
        return true;
    }

    /// Looks inward for a link to start from: an inner one can be unknown, or
    /// can spell a declared name, as a whole. Enters each link it passes.
    /// False when the chain starts from its root.
    fn startInside(
        self: *Evaluator,
        chain: *Chain,
        presence: bool,
        start: *usize,
        out: *value.Value,
    ) env.EvalError!bool {
        const links = chain.links.itemsMut();
        while (start.* < links.len) : (start.* += 1) {
            const node = links[start.*].node;
            if (start.* != 0) {
                if (try self.enterNode(node, out)) return true;
                if (chain.attribute) |*attribute| {
                    const prefix = links.len - start.*;
                    if (prefix <= attribute.qualifiers.items.len and try self.matchInto(attribute, prefix, out)) {
                        try self.leaveNode(node, out);
                        return true;
                    }
                }
            }
            // `has` asks about its argument's field, not about a name.
            if (presence and start.* == 0) continue;
            if (try self.namedValue(node)) |resolved| {
                out.* = resolved;
                if (start.* != 0) try self.leaveNode(node, out);
                return true;
            }
        }
        return false;
    }

    /// Replaces `current` by what the link reads from it.
    fn applyLink(self: *Evaluator, link: *Link, current: *value.Value, presence: bool) env.EvalError!void {
        const input = current.*;
        current.* = .null;
        current.* = try self.linkValue(link, input, presence);
    }

    /// One select or index of `input`, which it consumes. An absent optional
    /// stays absent, and an unknown stays the unknown it is.
    fn linkValue(self: *Evaluator, link: *Link, input: value.Value, presence: bool) env.EvalError!value.Value {
        if (input == .unknown) return input;
        const optional_chain = input == .optional;
        var base: ?value.Value = if (optional_chain) self.unwrapOptional(input) else input;
        if (base) |found| {
            if (found == .unknown) return found;
        }
        defer if (base) |*found| found.deinit(self.allocator);
        switch (self.program.ast.node(link.node).data) {
            .index => |access| {
                if (presence and base == null) return .{ .bool = false };
                if (link.operand.? == .unknown) return takeValue(&link.operand).?;
                const optional_result = access.optional or optional_chain;
                var maybe = if (base) |found| try self.lookupIndexValue(found, link.operand.?, presence or optional_result) else null;
                if (!presence) return self.accessResult(maybe, optional_result, value.RuntimeError.InvalidIndex);
                defer if (maybe) |*found| found.deinit(self.allocator);
                return .{ .bool = maybe != null };
            },
            .select => |select| {
                if (presence and base == null) return .{ .bool = false };
                const optional_result = select.optional or optional_chain;
                var maybe = if (base) |found| try self.lookupSelectValue(
                    found,
                    self.program.ast.strings.get(select.field),
                    if (presence) .presence else if (optional_result) .optional else .normal,
                ) else null;
                if (!presence) return self.accessResult(maybe, optional_result, value.RuntimeError.NoSuchField);
                defer if (maybe) |*found| found.deinit(self.allocator);
                return .{ .bool = maybe != null };
            },
            else => unreachable,
        }
    }

    fn evalCall(
        self: *Evaluator,
        node_index: ast.Index,
        args_range: ast.Range,
        maybe_target: ?ast.Index,
    ) env.EvalError!value.Value {
        const resolution = self.program.call_resolution.items[@backingInt(node_index)];
        switch (resolution) {
            .macro => |macro_call| return self.evalMacro(macro_call, args_range, maybe_target),
            .iter_var => |ref| return self.readBinding(self.scope.lookupName(.{ .iter_var = ref })),
            .block_index => |ref| return self.readBinding(self.scope.slot(ref.depth, ref.index)),
            .optional_or => |resolved| return self.evalOptionalOr(resolved.unwrap, maybe_target.?, args_range),
            else => {},
        }

        var args = InlineList(value.Value, 8).init(self.allocator);
        defer {
            for (args.itemsMut()) |*arg| arg.deinit(self.allocator);
            args.deinit();
        }

        const include_target = switch (resolution) {
            inline .custom, .dynamic, .several => |resolved| resolved.receiver_style,
            .enum_ctor => false,
            .none, .macro, .optional_or, .iter_var, .block_index => maybe_target != null,
        };
        const total_len = args_range.len + @as(u32, if (include_target) 1 else 0);
        try args.ensureTotalCapacity(total_len);
        if (include_target and maybe_target != null) {
            const target = maybe_target.?;
            try args.append(try self.evalNode(target));
        }
        for (0..args_range.len) |i| {
            try args.append(try self.evalNode(self.program.ast.expr_ranges.items[args_range.start + i]));
        }

        if (argsContainUnknown(args.items())) {
            return try mergeUnknownValues(self.allocator, args.items());
        }

        return switch (resolution) {
            .none => value.RuntimeError.NoMatchingOverload,
            .enum_ctor => |enum_name| try self.evalEnumConstructor(enum_name, args.items()),
            .custom => |resolved| self.runStatic(resolved.ref, args.items()),
            .several => |several| self.runSeveral(several, args.items()),
            .dynamic => |resolved| blk: {
                const func = self.program.env.dynamicFunctionAt(resolved.ref);
                if (func.precompile) |pc| {
                    const idx = @backingInt(node_index);
                    if (idx < self.program.prepared.items.len) {
                        if (self.program.prepared.items[idx]) |ctx| {
                            break :blk pc.eval(self.allocator, ctx.ptr, args.items());
                        }
                    }
                }
                break :blk func.implementation(self.allocator, args.items());
            },
            .macro => unreachable,
            .optional_or => unreachable,
            .iter_var => unreachable,
            .block_index => unreachable,
        };
    }

    /// `or` and `orValue` of an optional, whose argument is read only when the
    /// optional holds nothing.
    fn evalOptionalOr(
        self: *Evaluator,
        unwrap: bool,
        target_index: ast.Index,
        args_range: ast.Range,
    ) env.EvalError!value.Value {
        const argument = self.program.ast.expr_ranges.items[args_range.start];
        var target = try self.evalNode(target_index);
        if (target == .unknown) return target;
        if (target != .optional) {
            target.deinit(self.allocator);
            return value.RuntimeError.NoMatchingOverload;
        }
        if (target.optional.value != null) {
            if (self.exhaustive) {
                // Evaluate the argument too, and drop its value and its CEL error.
                errdefer target.deinit(self.allocator);
                var other = try self.outcomeOf(self.evalNode(argument));
                other.deinit(self.allocator);
            }
            return if (unwrap) self.unwrapOptional(target).? else target;
        }
        var other = try self.evalNode(argument);
        if (!unwrap and other != .optional and other != .unknown) {
            other.deinit(self.allocator);
            return value.RuntimeError.NoMatchingOverload;
        }
        return other;
    }

    /// The one static overload of a call. It and `runSeveral` are functions of
    /// their own, so that their values do not widen the frame of the recursion
    /// over the arguments.
    noinline fn runStatic(self: *Evaluator, ref: env.ResolutionRef, args: []const value.Value) env.EvalError!value.Value {
        return try self.runOverload(ref, args) orelse value.RuntimeError.NoMatchingOverload;
    }

    noinline fn runSeveral(
        self: *Evaluator,
        several: @FieldType(compiler_program.CallResolution, "several"),
        args: []const value.Value,
    ) env.EvalError!value.Value {
        for (self.program.candidates.items[several.start..][0..several.len]) |ref| {
            if (try self.runOverload(ref, args)) |result| return result;
        }
        const ref = several.dynamic orelse return value.RuntimeError.NoMatchingOverload;
        return self.program.env.dynamicFunctionAt(ref).implementation(self.allocator, args);
    }

    /// Runs the static overload at `ref` when its parameters fit the values,
    /// else null. A static type can be wrong at run time. The fit reads the
    /// first element of a list and of a map only, as cel-go does.
    fn runOverload(self: *Evaluator, ref: env.ResolutionRef, args: []const value.Value) env.EvalError!?value.Value {
        const found = self.program.env.declaredOverload(ref);
        for (found.decl.params, args) |param, arg| {
            if (!accepts(self.program.env, found.types, param, arg)) return null;
        }
        // Whether a message is the zero value is a matter of its declaration,
        // which a library function does not see.
        if (found.decl.implementation == &stdlib.evalOptionalOfNonZeroValue and args[0] == .message and
            self.holdsSetField(args[0].message))
        {
            return try stdlib.optionalClone(self.allocator, args[0]);
        }
        return try found.decl.implementation(self.allocator, args);
    }

    /// Whether a field of the message is present, as `has` finds it.
    fn holdsSetField(self: *const Evaluator, message: value.DynamicMessage) bool {
        const desc = self.program.env.lookupMessage(message.name) orelse return message.fields.items.len != 0;
        for (message.fields.items) |entry| {
            const field = desc.lookupField(entry.name) orelse return true;
            if (fieldHasLogicalPresence(field, entry.value)) return true;
        }
        return false;
    }

    fn evalEnumConstructor(self: *Evaluator, enum_name: []const u8, args: []const value.Value) env.EvalError!value.Value {
        if (args.len != 1) return value.RuntimeError.NoMatchingOverload;
        const enum_decl = self.program.env.lookupEnum(enum_name) orelse return value.RuntimeError.NoMatchingOverload;

        return switch (args[0]) {
            .int => |raw| blk: {
                if (raw < std.math.minInt(i32) or raw > std.math.maxInt(i32)) return value.RuntimeError.Overflow;
                break :blk try value.enumValue(self.allocator, enum_name, @intCast(raw));
            },
            .string => |member_name| blk: {
                const member = enum_decl.lookupValueName(member_name) orelse return value.RuntimeError.TypeMismatch;
                break :blk try value.enumValue(self.allocator, enum_name, member.value);
            },
            else => value.RuntimeError.TypeMismatch,
        };
    }

    fn evalMacro(
        self: *Evaluator,
        macro_call: checker.MacroCall,
        args_range: ast.Range,
        maybe_target: ?ast.Index,
    ) env.EvalError!value.Value {
        switch (macro_call) {
            .has => return self.evalHasMacro(args_range),
            .bind => return self.evalBindMacro(args_range),
            .block => return self.evalBlockMacro(args_range),
            .all, .exists, .exists_one, .opt_map, .opt_flat_map, .filter, .map, .map_filter, .sort_by, .transform_list, .transform_list_filter, .transform_map, .transform_map_filter, .transform_map_entry, .transform_map_entry_filter => {
                const target = maybe_target orelse return value.RuntimeError.NoMatchingOverload;
                return self.evalReceiverMacro(macro_call, target, args_range);
            },
        }
    }

    fn evalHasMacro(self: *Evaluator, args_range: ast.Range) env.EvalError!value.Value {
        return self.evalAccess(self.program.ast.expr_ranges.items[args_range.start], true);
    }

    fn evalBindMacro(self: *Evaluator, args_range: ast.Range) env.EvalError!value.Value {
        if (args_range.len != 3) return value.RuntimeError.NoMatchingOverload;
        const binding_id = scope_mod.bindingRefOf(&self.program.ast, self.program.ast.expr_ranges.items[args_range.start]) orelse {
            return value.RuntimeError.NoMatchingOverload;
        };
        const bound = try self.outcomeToBind(self.program.ast.expr_ranges.items[args_range.start + 1]);
        try self.pushBinding(binding_id, bound);
        defer self.popBinding();
        return self.evalNode(self.program.ast.expr_ranges.items[args_range.start + 2]);
    }

    /// The outcome of the expression of a binding. An unknown or an error of
    /// CEL counts only where the binding is read; a resource failure ends the
    /// evaluation.
    fn outcomeToBind(self: *Evaluator, index: ast.Index) env.EvalError!Outcome {
        const outcome = self.evalNode(index);
        _ = outcome catch |err| if (env.isResourceError(err)) return err;
        return outcome;
    }

    fn evalBlockMacro(self: *Evaluator, args_range: ast.Range) env.EvalError!value.Value {
        if (args_range.len != 2) return value.RuntimeError.NoMatchingOverload;
        const bindings_index = self.program.ast.expr_ranges.items[args_range.start];
        const body_index = self.program.ast.expr_ranges.items[args_range.start + 1];
        const bindings_range = switch (self.program.ast.node(bindings_index).data) {
            .list => |range| range,
            else => return value.RuntimeError.NoMatchingOverload,
        };

        try self.scope.openFrame(self.binding_storage_allocator);
        defer {
            for (self.scope.frameSlots()) |*slot| self.freeOutcome(slot);
            self.scope.closeFrame();
        }

        for (0..bindings_range.len) |i| {
            const item = self.program.ast.list_items.items[bindings_range.start + i];
            var bound = try self.outcomeToBind(item.value);
            errdefer self.freeOutcome(&bound);
            try self.scope.appendSlot(self.binding_storage_allocator, bound);
        }

        return self.evalNode(body_index);
    }

    fn freeOutcome(self: *Evaluator, outcome: *Outcome) void {
        if (outcome.*) |*held| held.deinit(self.allocator) else |_| {}
    }

    fn evalReceiverMacro(
        self: *Evaluator,
        macro_call: checker.MacroCall,
        target_index: ast.Index,
        args_range: ast.Range,
    ) env.EvalError!value.Value {
        var target = try self.evalNode(target_index);
        if (target == .unknown) return target;
        defer target.deinit(self.allocator);

        const args = self.program.ast.expr_ranges.items[args_range.start..][0..args_range.len];
        const first_binding_id = scope_mod.bindingRefOf(&self.program.ast, args[0]) orelse return value.RuntimeError.NoMatchingOverload;
        const second_binding_id = if (compiler_program.macroArguments(macro_call, args.len).binders == 2)
            scope_mod.bindingRefOf(&self.program.ast, args[1]) orelse return value.RuntimeError.NoMatchingOverload
        else
            null;

        if (macro_call == .opt_map or macro_call == .opt_flat_map) {
            if (target != .optional) return value.RuntimeError.NoMatchingOverload;
            const inner_ptr = target.optional.value orelse return value.optionalNone();
            const mapped = try self.withBinding(first_binding_id, try self.cloneValue(inner_ptr.*), args[1]);
            if (macro_call == .opt_flat_map or mapped == .unknown) return mapped;
            return value.optionalSomeOwned(self.allocator, mapped);
        }

        const loop: Loop = .{
            .range = switch (target) {
                .list => |items| .{ .list = items.items },
                .map => |entries| .{ .map = entries.items },
                else => return value.RuntimeError.NoMatchingOverload,
            },
            .first = first_binding_id,
            .second = second_binding_id,
        };

        const last = args[args.len - 1];
        return switch (macro_call) {
            .all => self.evalQuantifier(.all, loop, last),
            .exists => self.evalQuantifier(.exists, loop, last),
            .exists_one => self.evalQuantifier(.exists_one, loop, last),
            .filter => self.evalCollect(.list, loop, last, null),
            .map => self.evalCollect(.list, loop, null, last),
            .map_filter => self.evalCollect(.list, loop, args[args.len - 2], last),
            .transform_list => self.evalCollect(.list, loop, null, last),
            .transform_list_filter => self.evalCollect(.list, loop, args[args.len - 2], last),
            .transform_map => self.evalCollect(.map, loop, null, last),
            .transform_map_filter => self.evalCollect(.map, loop, args[args.len - 2], last),
            .transform_map_entry => self.evalCollect(.map_entry, loop, null, last),
            .transform_map_entry_filter => self.evalCollect(.map_entry, loop, args[args.len - 2], last),
            .sort_by => switch (loop.range) {
                .list => self.evalSortByList(loop, last),
                .map => value.RuntimeError.NoMatchingOverload,
            },
            .opt_map, .opt_flat_map, .block, .bind, .has => unreachable,
        };
    }

    /// The target of a comprehension and the names that each step binds.
    const Loop = struct {
        range: union(enum) {
            list: []const value.Value,
            map: []const value.MapEntry,
        },
        first: checker.BindingRef,
        /// Set by the two-variable forms: `first` is then the index or key.
        second: ?checker.BindingRef,

        fn len(self: Loop) usize {
            return switch (self.range) {
                inline else => |items| items.len,
            };
        }

        /// What a one-variable form binds and `filter` keeps.
        fn element(self: Loop, i: usize) value.Value {
            return switch (self.range) {
                .list => |items| items[i],
                .map => |entries| entries[i].key,
            };
        }

        fn key(self: Loop, i: usize) value.Value {
            return switch (self.range) {
                .list => .{ .int = @intCast(i) },
                .map => |entries| entries[i].key,
            };
        }
    };

    /// Binds `name` to `owned`, and frees `owned` when it cannot.
    fn pushBinding(self: *Evaluator, name: checker.BindingRef, owned: Outcome) env.EvalError!void {
        var outcome = owned;
        errdefer self.freeOutcome(&outcome);
        try self.scope.pushName(self.binding_storage_allocator, name, outcome);
    }

    fn popBinding(self: *Evaluator) void {
        var outcome = self.scope.popName();
        self.freeOutcome(&outcome);
    }

    /// Takes ownership of `bound_value`.
    fn withBinding(
        self: *Evaluator,
        binding_id: checker.BindingRef,
        bound_value: value.Value,
        expr_index: ast.Index,
    ) env.EvalError!value.Value {
        try self.pushBinding(binding_id, bound_value);
        defer self.popBinding();
        return self.evalNode(expr_index);
    }

    /// Runs a body, filter, transform or key for one element. Its nodes are
    /// evaluated once per element, so no value in them describes its node, and
    /// there is no state to capture one into.
    fn evalStep(self: *Evaluator, loop: Loop, i: usize, expr_index: ast.Index) env.EvalError!value.Value {
        const state = self.state;
        self.state = null;
        defer self.state = state;
        const second = loop.second orelse
            return self.withBinding(loop.first, try self.cloneValue(loop.element(i)), expr_index);
        try self.pushBinding(loop.first, try self.cloneValue(loop.key(i)));
        defer self.popBinding();
        try self.pushBinding(second, try self.cloneValue(switch (loop.range) {
            .list => |items| items[i],
            .map => |entries| entries[i].value,
        }));
        defer self.popBinding();
        return self.evalNode(expr_index);
    }

    /// `all`, `exists` and `exists_one`. An element that decides the result
    /// wins over an unknown, and an unknown wins over an error.
    fn evalQuantifier(
        self: *Evaluator,
        kind: enum { all, exists, exists_one },
        loop: Loop,
        expr_index: ast.Index,
    ) env.EvalError!value.Value {
        var matches: usize = 0;
        var unknowns: ?partial.UnknownCollector = null;
        defer if (unknowns) |*collector| collector.deinit(self.allocator);
        var first_err: ?env.EvalError = null;
        for (0..loop.len()) |i| {
            var outcome = try self.outcomeOf(self.evalStep(loop, i, expr_index));
            defer outcome.deinit(self.allocator);
            switch (outcome) {
                .bool => |pred| switch (kind) {
                    .all => if (!pred) return .{ .bool = false },
                    .exists => if (pred) return .{ .bool = true },
                    .exists_one => matches += @intFromBool(pred),
                },
                .unknown => try collectUnknown(self.allocator, &unknowns, outcome.unknown),
                .err => |err| {
                    if (first_err == null) first_err = err;
                },
            }
        }
        if (try finishUnknown(self.allocator, &unknowns)) |unknown| return unknown;
        if (first_err) |err| return err;
        return .{ .bool = switch (kind) {
            .all => true,
            .exists => false,
            .exists_one => matches == 1,
        } };
    }

    /// `filter`, `map` and the two-variable transforms. Without
    /// `transform_expr` the result holds the elements that the predicate keeps.
    fn evalCollect(
        self: *Evaluator,
        shape: enum { list, map, map_entry },
        loop: Loop,
        maybe_predicate: ?ast.Index,
        transform_expr: ?ast.Index,
    ) env.EvalError!value.Value {
        var out: value.Value = if (shape == .list) .{ .list = .empty } else .{ .map = .empty };
        errdefer out.deinit(self.allocator);
        var unknowns: ?partial.UnknownCollector = null;
        defer if (unknowns) |*collector| collector.deinit(self.allocator);
        switch (shape) {
            .list => try out.list.ensureTotalCapacity(self.allocator, loop.len()),
            .map, .map_entry => try out.map.ensureTotalCapacity(self.allocator, loop.len()),
        }

        for (0..loop.len()) |i| {
            if (maybe_predicate) |predicate_expr| {
                var outcome = try self.outcomeOf(self.evalStep(loop, i, predicate_expr));
                defer outcome.deinit(self.allocator);
                switch (outcome) {
                    .bool => |pred| if (!pred) continue,
                    .unknown => {
                        try collectUnknown(self.allocator, &unknowns, outcome.unknown);
                        continue;
                    },
                    .err => |err| return err,
                }
            }
            const expr_index = transform_expr orelse {
                out.list.appendAssumeCapacity(try self.cloneValue(loop.element(i)));
                continue;
            };

            // What moves into the result is left `.null` here.
            var transformed = try self.evalStep(loop, i, expr_index);
            defer transformed.deinit(self.allocator);
            if (transformed == .unknown) {
                try collectUnknown(self.allocator, &unknowns, transformed);
                continue;
            }
            switch (shape) {
                .list => {
                    out.list.appendAssumeCapacity(transformed);
                    transformed = .null;
                },
                .map => {
                    out.map.appendAssumeCapacity(.{
                        .key = try self.cloneValue(loop.key(i)),
                        .value = transformed,
                    });
                    transformed = .null;
                },
                .map_entry => {
                    if (transformed != .map or transformed.map.items.len != 1) return value.RuntimeError.TypeMismatch;
                    const entry = transformed.map.items[0];
                    for (out.map.items) |existing| {
                        if (try self.equals(existing.key, entry.key)) return value.RuntimeError.DuplicateMapKey;
                    }
                    out.map.appendAssumeCapacity(entry);
                    // The entry moved; only the list that held it is freed.
                    transformed.map.items.len = 0;
                },
            }
        }

        if (try finishUnknown(self.allocator, &unknowns)) |unknown| {
            out.deinit(self.allocator);
            return unknown;
        }
        return out;
    }

    fn evalSortByList(self: *Evaluator, loop: Loop, key_expr: ast.Index) env.EvalError!value.Value {
        const SortPair = struct {
            key: value.Value,
            item: value.Value,
        };

        var pairs: std.ArrayListUnmanaged(SortPair) = .empty;
        defer {
            for (pairs.items) |*pair| {
                pair.key.deinit(self.allocator);
                pair.item.deinit(self.allocator);
            }
            pairs.deinit(self.allocator);
        }
        var unknowns: ?partial.UnknownCollector = null;
        defer if (unknowns) |*collector| collector.deinit(self.allocator);

        try pairs.ensureTotalCapacity(self.allocator, loop.len());
        for (0..loop.len()) |i| {
            var key = try self.evalStep(loop, i, key_expr);
            defer key.deinit(self.allocator);
            if (key == .unknown) {
                try collectUnknown(self.allocator, &unknowns, key);
                continue;
            }
            pairs.appendAssumeCapacity(.{
                .key = key,
                .item = try self.cloneValue(loop.element(i)),
            });
            key = .null;
        }
        if (try finishUnknown(self.allocator, &unknowns)) |unknown| return unknown;

        for (pairs.items) |pair| {
            if (!pair.key.sortsWith(pairs.items[0].key)) return value.RuntimeError.TypeMismatch;
        }
        try mergeSort(SortPair, limits.Error, self.allocator, pairs.items, self.allocator, struct {
            fn lessThan(allocator: std.mem.Allocator, lhs: SortPair, rhs: SortPair) limits.Error!bool {
                return value.Value.sortsBefore(allocator, lhs.key, rhs.key);
            }
        }.lessThan);

        var out: std.ArrayListUnmanaged(value.Value) = .empty;
        try out.ensureTotalCapacity(self.allocator, pairs.items.len);
        for (pairs.items) |*pair| {
            out.appendAssumeCapacity(pair.item);
            pair.item = .null;
        }
        return .{ .list = out };
    }

    fn evalMessage(self: *Evaluator, index: ast.Index, msg: ast.MessageInit) env.EvalError!value.Value {
        const name = self.program.nameAt(index) orelse return value.RuntimeError.NoSuchField;
        const found = self.program.env.findMessage(name.found.type_name) orelse return value.RuntimeError.NoSuchField;
        const desc = found.decl;
        var inits: std.ArrayListUnmanaged(protobuf.MessageFieldInit) = .empty;
        var unknowns: ?partial.UnknownCollector = null;
        defer if (unknowns) |*collector| collector.deinit(self.allocator);
        defer {
            for (inits.items) |*init| init.value.deinit(self.allocator);
            inits.deinit(self.allocator);
        }
        try inits.ensureTotalCapacity(self.allocator, msg.fields.len);
        for (0..msg.fields.len) |i| {
            const init_field = self.program.ast.field_inits.items[msg.fields.start + i];
            const field_name = self.program.ast.strings.get(init_field.name);
            const field = desc.lookupField(field_name) orelse return value.RuntimeError.NoSuchField;
            for (inits.items) |existing| {
                if (std.mem.eql(u8, existing.field.name, field_name)) return value.RuntimeError.DuplicateMessageField;
            }
            var raw = try self.evalElement(init_field.value, init_field.optional) orelse continue;
            defer raw.deinit(self.allocator);
            if (raw == .unknown) {
                try collectUnknown(self.allocator, &unknowns, raw);
                continue;
            }
            const coerced = try protobuf.coerceDeclaredFieldValue(self.allocator, self.program.env, .{ .types = found.types, .decl = field }, raw);
            const out_value = coerced orelse continue;
            inits.appendAssumeCapacity(.{
                .field = field,
                .value = out_value,
            });
        }
        // Before the message is built: what is left of the fields need not
        // make one.
        if (try finishUnknown(self.allocator, &unknowns)) |unknown| return unknown;
        return protobuf.buildMessageLiteral(self.allocator, self.program.env, desc, inits.items);
    }

    /// Evaluates a list, map or message element. Null is an absent optional
    /// element. An unknown is returned as it is.
    fn evalElement(self: *Evaluator, index: ast.Index, optional: bool) env.EvalError!?value.Value {
        var out = try self.evalNode(index);
        if (!optional or out == .unknown) return out;
        if (out != .optional) {
            out.deinit(self.allocator);
            return value.RuntimeError.TypeMismatch;
        }
        return self.unwrapOptional(out);
    }

    /// Takes the value out of an owned optional.
    fn unwrapOptional(self: *Evaluator, owned: value.Value) ?value.Value {
        const inner = owned.optional.value orelse return null;
        defer self.allocator.destroy(inner);
        return inner.*;
    }

    /// The result of a select or index: `maybe` wrapped when the chain is
    /// optional, and `missing` when a plain access found nothing.
    fn accessResult(
        self: *Evaluator,
        maybe: ?value.Value,
        optional_result: bool,
        missing: value.RuntimeError,
    ) env.EvalError!value.Value {
        if (optional_result) {
            if (maybe) |found| return value.optionalSomeOwned(self.allocator, found);
            return value.optionalNone();
        }
        return maybe orelse missing;
    }

    const SelectLookupMode = enum {
        normal,
        optional,
        presence,
    };

    fn lookupSelectValue(
        self: *Evaluator,
        target: value.Value,
        field_name: []const u8,
        mode: SelectLookupMode,
    ) env.EvalError!?value.Value {
        return switch (target) {
            .map => |entries| blk: {
                for (entries.items) |entry| {
                    switch (entry.key) {
                        .string => |s| if (std.mem.eql(u8, s, field_name)) break :blk try self.cloneValue(entry.value),
                        else => {},
                    }
                }
                break :blk null;
            },
            .message => |msg| blk: {
                const found = self.program.env.findMessage(msg.name) orelse return value.RuntimeError.NoSuchField;
                const field = found.decl.lookupField(field_name) orelse return value.RuntimeError.NoSuchField;
                for (msg.fields.items) |entry| {
                    if (std.mem.eql(u8, entry.name, field_name)) {
                        switch (mode) {
                            .normal => break :blk try self.cloneValue(entry.value),
                            .optional => {
                                if (!fieldHasLogicalPresence(field, entry.value)) break :blk null;
                                break :blk try self.cloneValue(entry.value);
                            },
                            .presence => {
                                if (!fieldHasLogicalPresence(field, entry.value)) break :blk null;
                                break :blk .null;
                            },
                        }
                    }
                }
                switch (mode) {
                    .presence => break :blk null,
                    .optional => break :blk null,
                    .normal => break :blk try protobuf.declaredDefaultFieldValue(self.allocator, self.program.env, .{ .types = found.types, .decl = field }),
                }
            },
            .host => |host| {
                if (host.vtable.getField) |getter| {
                    const result = getter(self.allocator, host.ptr, field_name) catch |err| {
                        if (env.isResourceError(err)) return err;
                        return value.RuntimeError.NoSuchField;
                    };
                    if (result) |val| return val;
                    return switch (mode) {
                        .presence => null,
                        .optional => null,
                        .normal => value.RuntimeError.NoSuchField,
                    };
                }
                return if (mode == .presence) null else value.RuntimeError.NoSuchField;
            },
            // `has` on a value without fields is false, but an error on a
            // list, which is indexed, as in cel-go.
            .list => value.RuntimeError.NoSuchField,
            else => if (mode == .presence) null else value.RuntimeError.NoSuchField,
        };
    }

    fn lookupIndexValue(
        self: *Evaluator,
        target: value.Value,
        idx: value.Value,
        presence_sensitive: bool,
    ) env.EvalError!?value.Value {
        return switch (target) {
            .list => |items| switch (idx) {
                // Compared as u64: a 32-bit usize cannot hold every index.
                .int => |i| {
                    if (i < 0 or @as(u64, @intCast(i)) >= items.items.len) {
                        return if (presence_sensitive) null else value.RuntimeError.InvalidIndex;
                    }
                    return try self.cloneValue(items.items[@intCast(i)]);
                },
                .uint => |u| {
                    if (u >= items.items.len) return if (presence_sensitive) null else value.RuntimeError.InvalidIndex;
                    return try self.cloneValue(items.items[@intCast(u)]);
                },
                .double => |d| {
                    if (!std.math.isFinite(d) or @trunc(d) != d) return value.RuntimeError.InvalidIndex;
                    if (d < 0 or d >= @as(f64, @floatFromInt(items.items.len))) {
                        return if (presence_sensitive) null else value.RuntimeError.InvalidIndex;
                    }
                    const i: usize = @as(usize, @intFromFloat(d));
                    return try self.cloneValue(items.items[i]);
                },
                else => value.RuntimeError.InvalidIndex,
            },
            .map => |entries| blk: {
                if (!isValidMapLookupValue(idx)) return value.RuntimeError.TypeMismatch;
                for (entries.items) |entry| {
                    if (try self.equals(entry.key, idx)) break :blk try self.cloneValue(entry.value);
                }
                if (presence_sensitive) break :blk null;
                return value.RuntimeError.NoSuchField;
            },
            else => value.RuntimeError.InvalidIndex,
        };
    }

    /// A copy of what `cel.iterVar` or `cel.index` found, which fails when it
    /// found nothing.
    fn readBinding(self: *Evaluator, bound: ?Outcome) env.EvalError!value.Value {
        return self.cloneValue(try (bound orelse return value.RuntimeError.NoMatchingOverload));
    }

    /// The value of what the node names: null when it names nothing, or only
    /// what the activation does not hold.
    inline fn namedValue(self: *Evaluator, node: ast.Index) env.EvalError!?value.Value {
        const name = self.program.nameAt(node) orelse return null;
        if (name.tries != 0) {
            if (try self.openValue(node, name)) |found| return found;
        }
        return switch (name.found) {
            .none => null,
            .variable => |variable| blk: {
                const held = self.activation.get(variable.name) orelse return error.UndefinedVariable;
                // The rewrites of `&&` and `||` rely on it.
                if (variable.bool and held != .bool and held != .unknown) return value.RuntimeError.TypeMismatch;
                break :blk try self.cloneValue(held);
            },
            .constant => |ref| try self.cloneValue(self.program.env.constantAt(ref).value),
            .type_name => |type_name| try value.typeNameValue(self.allocator, type_name),
        };
    }

    /// The activation's value for the names that an unchecked program asks
    /// for before what it found.
    fn openValue(self: *Evaluator, node: ast.Index, name: *const compiler_program.Name) env.EvalError!?value.Value {
        var buffer: std.ArrayListUnmanaged(u8) = .empty;
        defer buffer.deinit(self.allocator);
        var absolute = false;
        _ = try static_bool.appendQualifiedName(self.allocator, &self.program.ast, node, &buffer, &absolute);
        var names: env.Candidates = .{ .prefixes = name.open, .name = buffer.items };
        defer names.deinit(self.allocator);
        for (0..name.tries) |_| {
            const full = try names.next(self.allocator) orelse break;
            if (self.activation.get(full)) |held| return try self.cloneValue(held);
        }
        return null;
    }

    /// Whether an enclosing macro binds the name.
    fn isLocalName(self: *Evaluator, name_ref: ast.NameRef) bool {
        if (name_ref.absolute or name_ref.segments.len != 1) return false;
        return self.scope.binds(self.program.ast.name_segments.items[name_ref.segments.start]);
    }

    /// The attribute of a root name, before any qualifier.
    fn rootAttribute(self: *Evaluator, index: ast.Index, name_ref: ast.NameRef) env.EvalError!CapturedAttribute {
        const root_name = try self.allocator.alloc(u8, resolve.joinedNameRefLen(&self.program.ast, name_ref));
        resolve.writeJoinedNameRef(&self.program.ast, name_ref, root_name);
        return .{
            .root_name = root_name,
            .root_expr_id = @backingInt(index),
        };
    }

    /// The unknown that the patterns make of the first `len` qualifiers of
    /// `attribute`, if any. The variable of a pattern is a name that the root
    /// and the fields of leading selects stand for.
    fn matchUnknown(self: *Evaluator, attribute: *const CapturedAttribute, len: usize) env.EvalError!?value.Value {
        var unknowns: partial.UnknownSet = .{};
        errdefer unknowns.deinit(self.allocator);
        const fields = attribute.qualifiers.items[0..@min(attribute.fields, len)];
        var matched = false;
        // The set keeps the order of the causes: those of the name as it is
        // written come first.
        for ([_]bool{ true, false }) |as_written| {
            for (self.activation.unknown_patterns.items) |pattern| {
                if ((fieldsOfVariable(pattern.variable, "", attribute.root_name, fields) != null) != as_written) continue;
                const used = self.fieldsUsedBy(attribute, pattern.variable, fields.len) orelse continue;
                const rest = attribute.qualifiers.items[used..len];
                const shared = sharedQualifierCount(rest, pattern.qualifiers.items) orelse continue;

                var trail = try partial.AttributeTrail.init(self.allocator, pattern.variable);
                errdefer trail.deinit(self.allocator);
                for (rest[0..shared]) |qualifier| {
                    try trail.append(self.allocator, qualifier);
                }
                try unknowns.add(self.allocator, @backingInt(attribute.nodeAt(used + shared)), trail);
                matched = true;
            }
        }
        // Without a match the set holds nothing.
        return if (matched) value.unknownFromSet(unknowns) else null;
    }

    /// What an operand of `&&`, `||` or a predicate gives. CEL lets these
    /// absorb an operand's error, but not a resource failure: the operand was
    /// then never computed, and it is returned as the error it is.
    fn outcomeOf(self: *Evaluator, operand: env.EvalError!value.Value) env.EvalError!LogicOutcome {
        var result = operand catch |err| {
            if (env.isResourceError(err)) return err;
            return .{ .err = err };
        };
        switch (result) {
            .bool => |boolean| return .{ .bool = boolean },
            .unknown => return .{ .unknown = result },
            else => {
                result.deinit(self.allocator);
                return .{ .err = value.RuntimeError.TypeMismatch };
            },
        }
    }

    /// `==`.
    fn equals(self: *Evaluator, lhs: value.Value, rhs: value.Value) limits.Error!bool {
        return value.Value.equal(self.allocator, lhs, rhs);
    }

    /// `in`.
    fn contains(self: *Evaluator, container: value.Value, element: value.Value) env.EvalError!bool {
        switch (container) {
            .list => |items| for (items.items) |item| {
                if (try self.equals(item, element)) return true;
            },
            .map => |entries| for (entries.items) |entry| {
                if (try self.equals(entry.key, element)) return true;
            },
            else => return value.RuntimeError.TypeMismatch,
        }
        return false;
    }

    /// `&&` and `||`. `deciding` is the bool that gives the result on its own.
    /// It wins over an unknown, and an unknown wins over an error.
    fn combineLogical(self: *Evaluator, deciding: bool, lhs: LogicOutcome, rhs: LogicOutcome) env.EvalError!value.Value {
        if ((lhs == .bool and lhs.bool == deciding) or (rhs == .bool and rhs.bool == deciding)) return .{ .bool = deciding };
        if (lhs == .unknown or rhs == .unknown) {
            return mergeUnknownValues(self.allocator, &.{
                if (lhs == .unknown) lhs.unknown else .null,
                if (rhs == .unknown) rhs.unknown else .null,
            });
        }
        if (lhs == .bool and rhs == .bool) return .{ .bool = !deciding };
        if (lhs == .err) return lhs.err;
        return rhs.err;
    }
};

/// Whether the parameter type `param` of `provider` accepts `arg` at run time:
/// by the name of the type, and for a list or a map by its first element, as
/// cel-go's `IsAssignableRuntimeType`.
fn accepts(environment: *const env.Env, provider: *const types.TypeProvider, param: types.TypeRef, arg: value.Value) bool {
    return switch (provider.spec(param)) {
        .dyn, .type_param => true,
        .null_type => arg == .null,
        .bool => arg == .bool,
        .int => arg == .int,
        .uint => arg == .uint,
        .double => arg == .double,
        .string => arg == .string,
        .bytes => arg == .bytes,
        .type_type => arg == .type_name,
        .list => |elem| arg == .list and
            (arg.list.items.len == 0 or accepts(environment, provider, elem, arg.list.items[0])),
        .map => |pair| arg == .map and (arg.map.items.len == 0 or
            (accepts(environment, provider, pair.key, arg.map.items[0].key) and
                accepts(environment, provider, pair.value, arg.map.items[0].value))),
        .wrapper => |inner| arg == .null or accepts(environment, provider, inner, arg),
        // Without strong enums a value of an enum is an int.
        .enum_type => |name| (arg == .int and environment.enum_mode == .legacy) or named(arg, name),
        .message => |name| acceptsMessage(name, arg),
        .abstract => |abstract_ty| named(arg, abstract_ty.name),
        .host_scalar => |name| named(arg, name),
    };
}

fn named(arg: value.Value, name: []const u8) bool {
    return std.mem.eql(u8, arg.typeName(), name);
}

/// `accepts` for a message type. A well-known type takes the values that
/// cel-go declares it as.
fn acceptsMessage(name: []const u8, arg: value.Value) bool {
    const prefix = "google.protobuf.";
    if (!std.mem.startsWith(u8, name, prefix)) return named(arg, name);
    const WellKnown = enum { Timestamp, Duration, Struct, ListValue, Value, Any, NullValue, BoolValue, BytesValue, DoubleValue, FloatValue, Int32Value, Int64Value, UInt32Value, UInt64Value, StringValue };
    const known = std.meta.stringToEnum(WellKnown, name[prefix.len..]) orelse return named(arg, name);
    return switch (known) {
        .Timestamp => arg == .timestamp,
        .Duration => arg == .duration,
        .Struct => arg == .map,
        .ListValue => arg == .list,
        .Value, .Any => true,
        .NullValue => arg == .null,
        .BoolValue => arg == .null or arg == .bool,
        .BytesValue => arg == .null or arg == .bytes,
        .DoubleValue, .FloatValue => arg == .null or arg == .double,
        .Int32Value, .Int64Value => arg == .null or arg == .int,
        .UInt32Value, .UInt64Value => arg == .null or arg == .uint,
        .StringValue => arg == .null or arg == .string,
    };
}

/// How many of `fields` follow `prefix` and `root` to spell `variable`, all
/// joined by dots. Null when they do not spell it.
fn fieldsOfVariable(variable: []const u8, prefix: []const u8, root: []const u8, fields: []const partial.Qualifier) ?usize {
    var rest = variable;
    if (prefix.len != 0) {
        rest = afterSegment(rest, prefix) orelse return null;
        if (rest.len == 0) return null;
        rest = rest[1..];
    }
    rest = afterSegment(rest, root) orelse return null;
    var used: usize = 0;
    while (rest.len != 0) : (used += 1) {
        if (used == fields.len) return null;
        rest = afterSegment(rest[1..], fields[used].string) orelse return null;
    }
    return used;
}

/// What follows `segment` in `name`: nothing, or a dot and more.
fn afterSegment(name: []const u8, segment: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, segment)) return null;
    const rest = name[segment.len..];
    return if (rest.len == 0 or rest[0] == '.') rest else null;
}

fn sharedQualifierCount(actual: []const partial.Qualifier, pattern: []const partial.Qualifier) ?usize {
    const shared = @min(actual.len, pattern.len);
    for (0..shared) |i| {
        if (!actual[i].matchesPattern(pattern[i])) return null;
    }
    return shared;
}

fn fieldHasLogicalPresence(field: *const @import("../env/schema.zig").FieldDecl, candidate: value.Value) bool {
    return switch (field.encoding) {
        .repeated => switch (candidate) {
            .list => |items| items.items.len != 0,
            else => true,
        },
        .map => switch (candidate) {
            .map => |entries| entries.items.len != 0,
            else => true,
        },
        .singular => |raw| switch (raw) {
            .message => true,
            .scalar => |scalar| if (field.presence == .explicit) true else !fieldScalarEqualsDefault(field, scalar, candidate),
        },
    };
}

fn fieldScalarEqualsDefault(
    field: *const @import("../env/schema.zig").FieldDecl,
    scalar: @import("../env/schema.zig").ProtoScalarKind,
    candidate: value.Value,
) bool {
    if (field.default_value) |default_value| {
        return switch (default_value) {
            .bool => |v| candidate == .bool and candidate.bool == v,
            .int => |v| switch (candidate) {
                .int => candidate.int == v,
                .enum_value => |enum_value| enum_value.value == v,
                else => false,
            },
            .uint => |v| candidate == .uint and candidate.uint == v,
            .double => |v| candidate == .double and candidate.double == v,
            .string => |text| candidate == .string and std.mem.eql(u8, candidate.string, text),
            .bytes => |data| candidate == .bytes and std.mem.eql(u8, candidate.bytes, data),
        };
    }

    return switch (scalar) {
        .bool => candidate == .bool and !candidate.bool,
        .int32, .int64, .sint32, .sint64, .sfixed32, .sfixed64 => candidate == .int and candidate.int == 0,
        .enum_value => switch (candidate) {
            .int => candidate.int == 0,
            .enum_value => |enum_value| enum_value.value == 0,
            else => false,
        },
        .uint32, .uint64, .fixed32, .fixed64 => candidate == .uint and candidate.uint == 0,
        .float, .double => candidate == .double and candidate.double == 0,
        .string => candidate == .string and candidate.string.len == 0,
        .bytes => candidate == .bytes and candidate.bytes.len == 0,
    };
}

fn qualifierFromValue(allocator: std.mem.Allocator, v: value.Value) std.mem.Allocator.Error!?partial.Qualifier {
    return switch (v) {
        .string => .{ .string = try allocator.dupe(u8, v.string) },
        .int => .{ .int = v.int },
        .uint => .{ .uint = v.uint },
        .double => if (std.math.isFinite(v.double) and @trunc(v.double) == v.double) .{ .double = v.double } else null,
        .bool => .{ .bool = v.bool },
        else => null,
    };
}

fn argsContainUnknown(args: []const value.Value) bool {
    for (args) |arg| {
        if (arg == .unknown) return true;
    }
    return false;
}

fn mergeUnknownValues(allocator: std.mem.Allocator, vals: []const value.Value) env.EvalError!value.Value {
    var unknowns: ?partial.UnknownCollector = null;
    defer if (unknowns) |*collector| collector.deinit(allocator);
    for (vals) |val| try collectUnknown(allocator, &unknowns, val);
    return (try finishUnknown(allocator, &unknowns)).?;
}

/// Adds the causes of `next`, when it is an unknown. A null collector says that
/// no unknown was seen.
fn collectUnknown(
    allocator: std.mem.Allocator,
    unknowns: *?partial.UnknownCollector,
    next: value.Value,
) env.EvalError!void {
    if (next != .unknown) return;
    if (unknowns.* == null) unknowns.* = .{};
    try unknowns.*.?.append(allocator, &next.unknown);
}

/// The unknown of the collected causes, when there is one.
fn finishUnknown(allocator: std.mem.Allocator, unknowns: *?partial.UnknownCollector) env.EvalError!?value.Value {
    const collector = if (unknowns.*) |*collector| collector else return null;
    return value.unknownFromSet(try collector.finish(allocator));
}

fn takeValue(slot: *?value.Value) ?value.Value {
    defer slot.* = null;
    return slot.*;
}

fn compareValues(lhs: value.Value, rhs: value.Value, op: std.math.CompareOperator) value.RuntimeError!bool {
    // No comparison holds for NaN, which has no order.
    const order = try value.Value.order(lhs, rhs) orelse return false;
    return order.compare(op);
}

fn isValidMapKeyValue(v: value.Value) bool {
    return switch (v) {
        .int, .uint, .bool, .string => true,
        else => false,
    };
}

fn isValidMapLookupValue(v: value.Value) bool {
    return switch (v) {
        .int, .uint, .double, .bool, .string => true,
        else => false,
    };
}

fn addValues(allocator: std.mem.Allocator, lhs: value.Value, rhs: value.Value) env.EvalError!value.Value {
    if (lhs == .timestamp and rhs == .duration) {
        return .{ .timestamp = cel_time.addDurationToTimestamp(lhs.timestamp, rhs.duration) catch return value.RuntimeError.Overflow };
    }
    if (lhs == .duration and rhs == .timestamp) {
        return .{ .timestamp = cel_time.addDurationToTimestamp(rhs.timestamp, lhs.duration) catch return value.RuntimeError.Overflow };
    }
    if (std.meta.activeTag(lhs) != std.meta.activeTag(rhs)) return value.RuntimeError.TypeMismatch;
    return switch (lhs) {
        .int => .{ .int = std.math.add(i64, lhs.int, rhs.int) catch return value.RuntimeError.Overflow },
        .uint => .{ .uint = std.math.add(u64, lhs.uint, rhs.uint) catch return value.RuntimeError.Overflow },
        .double => .{ .double = lhs.double + rhs.double },
        .duration => .{ .duration = cel_time.addDurations(lhs.duration, rhs.duration) catch return value.RuntimeError.Overflow },
        .string => blk: {
            const out = try allocator.alloc(u8, lhs.string.len + rhs.string.len);
            @memcpy(out[0..lhs.string.len], lhs.string);
            @memcpy(out[lhs.string.len..], rhs.string);
            break :blk .{ .string = out };
        },
        .bytes => blk: {
            const out = try allocator.alloc(u8, lhs.bytes.len + rhs.bytes.len);
            @memcpy(out[0..lhs.bytes.len], lhs.bytes);
            @memcpy(out[lhs.bytes.len..], rhs.bytes);
            break :blk .{ .bytes = out };
        },
        .list => blk: {
            var out: std.ArrayListUnmanaged(value.Value) = .empty;
            errdefer {
                for (out.items) |*item| item.deinit(allocator);
                out.deinit(allocator);
            }
            try out.ensureTotalCapacity(allocator, lhs.list.items.len + rhs.list.items.len);
            for (lhs.list.items) |item| out.appendAssumeCapacity(try item.cloneBounded(allocator, max_value_depth));
            for (rhs.list.items) |item| out.appendAssumeCapacity(try item.cloneBounded(allocator, max_value_depth));
            break :blk .{ .list = out };
        },
        .unknown => value.RuntimeError.TypeMismatch,
        else => value.RuntimeError.TypeMismatch,
    };
}

fn subValues(lhs: value.Value, rhs: value.Value) value.RuntimeError!value.Value {
    if (lhs == .timestamp and rhs == .duration) {
        return .{ .timestamp = cel_time.subDurationFromTimestamp(lhs.timestamp, rhs.duration) catch return value.RuntimeError.Overflow };
    }
    if (lhs == .timestamp and rhs == .timestamp) {
        return .{ .duration = cel_time.diffTimestamps(lhs.timestamp, rhs.timestamp) catch return value.RuntimeError.Overflow };
    }
    if (std.meta.activeTag(lhs) != std.meta.activeTag(rhs)) return value.RuntimeError.TypeMismatch;
    return switch (lhs) {
        .int => .{ .int = std.math.sub(i64, lhs.int, rhs.int) catch return value.RuntimeError.Overflow },
        .uint => .{ .uint = std.math.sub(u64, lhs.uint, rhs.uint) catch return value.RuntimeError.Overflow },
        .double => .{ .double = lhs.double - rhs.double },
        .duration => .{ .duration = cel_time.subDurations(lhs.duration, rhs.duration) catch return value.RuntimeError.Overflow },
        .unknown => value.RuntimeError.TypeMismatch,
        else => value.RuntimeError.TypeMismatch,
    };
}

fn mulValues(lhs: value.Value, rhs: value.Value) value.RuntimeError!value.Value {
    if (std.meta.activeTag(lhs) != std.meta.activeTag(rhs)) return value.RuntimeError.TypeMismatch;
    return switch (lhs) {
        .int => .{ .int = std.math.mul(i64, lhs.int, rhs.int) catch return value.RuntimeError.Overflow },
        .uint => .{ .uint = std.math.mul(u64, lhs.uint, rhs.uint) catch return value.RuntimeError.Overflow },
        .double => .{ .double = lhs.double * rhs.double },
        .unknown => value.RuntimeError.TypeMismatch,
        else => value.RuntimeError.TypeMismatch,
    };
}

fn divValues(lhs: value.Value, rhs: value.Value) value.RuntimeError!value.Value {
    if (std.meta.activeTag(lhs) != std.meta.activeTag(rhs)) return value.RuntimeError.TypeMismatch;
    return switch (lhs) {
        .int => {
            if (rhs.int == 0) return value.RuntimeError.DivisionByZero;
            if (lhs.int == std.math.minInt(i64) and rhs.int == -1) return value.RuntimeError.Overflow;
            return .{ .int = @divTrunc(lhs.int, rhs.int) };
        },
        .uint => {
            if (rhs.uint == 0) return value.RuntimeError.DivisionByZero;
            return .{ .uint = @divTrunc(lhs.uint, rhs.uint) };
        },
        .double => .{ .double = lhs.double / rhs.double },
        .unknown => value.RuntimeError.TypeMismatch,
        else => value.RuntimeError.TypeMismatch,
    };
}

fn remValues(lhs: value.Value, rhs: value.Value) value.RuntimeError!value.Value {
    if (std.meta.activeTag(lhs) != std.meta.activeTag(rhs)) return value.RuntimeError.TypeMismatch;
    return switch (lhs) {
        .int => {
            if (rhs.int == 0) return value.RuntimeError.DivisionByZero;
            if (lhs.int == std.math.minInt(i64) and rhs.int == -1) return .{ .int = 0 };
            return .{ .int = @rem(lhs.int, rhs.int) };
        },
        .uint => {
            if (rhs.uint == 0) return value.RuntimeError.DivisionByZero;
            return .{ .uint = @rem(lhs.uint, rhs.uint) };
        },
        .unknown => value.RuntimeError.TypeMismatch,
        else => value.RuntimeError.TypeMismatch,
    };
}

test "compile and eval core expressions" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("a", environment.types.builtins.int_type);
    try environment.addVarTyped("name", environment.types.builtins.string_type);
    try environment.addVarTyped("items", try environment.types.listOf(environment.types.builtins.int_type));

    var program = try checker.compile(
        std.testing.allocator,
        &environment,
        "a < 10 && name.contains('x') ? size(items) : 0",
    );
    defer program.deinit();
    try std.testing.expectEqual(environment.types.builtins.int_type, program.result_type);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.put("a", .{ .int = 5 });
    var name_value = try value.string(std.testing.allocator, "x-ray");
    defer name_value.deinit(std.testing.allocator);
    try activation.put("name", name_value);

    var list: std.ArrayListUnmanaged(value.Value) = .empty;
    defer {
        var temp: value.Value = .{ .list = list };
        temp.deinit(std.testing.allocator);
    }
    try list.append(std.testing.allocator, .{ .int = 1 });
    try list.append(std.testing.allocator, .{ .int = 2 });
    try list.append(std.testing.allocator, .{ .int = 3 });
    try activation.put("items", .{ .list = list });

    var result = try eval(std.testing.allocator, &program, &activation);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(i64, 3), result.int);
}

test "activation owned puts and clear support request reuse" {
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    try activation.putString("name", "first");
    try std.testing.expectEqualStrings("first", activation.get("name").?.string);

    const replacement = try std.testing.allocator.dupe(u8, "second");
    try activation.putOwned("name", .{ .string = replacement });
    try std.testing.expectEqualStrings("second", activation.get("name").?.string);

    try activation.putBytes("payload", "abc");
    try std.testing.expectEqualStrings("abc", activation.get("payload").?.bytes);

    activation.clearRetainingCapacity();
    try std.testing.expect(activation.get("name") == null);
    try std.testing.expect(activation.get("payload") == null);
}

test "logical operators short circuit and absorb errors per CEL semantics" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const cases = [_]struct {
        expr: []const u8,
        want_bool: ?bool,
        want_err: ?anyerror,
    }{
        .{ .expr = "false && (1 / 0 > 0)", .want_bool = false, .want_err = null },
        .{ .expr = "true || (1 / 0 > 0)", .want_bool = true, .want_err = null },
        .{ .expr = "(1 / 0 > 0) && false", .want_bool = false, .want_err = null },
        .{ .expr = "(1 / 0 > 0) || true", .want_bool = true, .want_err = null },
        .{ .expr = "true && (1 / 0 > 0)", .want_bool = null, .want_err = value.RuntimeError.DivisionByZero },
        .{ .expr = "false || (1 / 0 > 0)", .want_bool = null, .want_err = value.RuntimeError.DivisionByZero },
    };

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        if (case.want_bool) |expected| {
            var result = try eval(std.testing.allocator, &program, &activation);
            defer result.deinit(std.testing.allocator);
            try std.testing.expectEqual(expected, result.bool);
        } else {
            try std.testing.expectError(case.want_err.?, eval(std.testing.allocator, &program, &activation));
        }
    }
}

test "map select index and membership" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const map_ty = try environment.types.mapOf(
        environment.types.builtins.string_type,
        environment.types.builtins.int_type,
    );
    try environment.addVarTyped("m", map_ty);

    var program = try checker.compile(
        std.testing.allocator,
        &environment,
        "m.foo == m['foo'] && 'foo' in m",
    );
    defer program.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    var entries: std.ArrayListUnmanaged(value.MapEntry) = .empty;
    defer {
        var temp: value.Value = .{ .map = entries };
        temp.deinit(std.testing.allocator);
    }
    try entries.append(std.testing.allocator, .{
        .key = try value.string(std.testing.allocator, "foo"),
        .value = .{ .int = 42 },
    });
    try activation.put("m", .{ .map = entries });

    var result = try eval(std.testing.allocator, &program, &activation);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.bool);
}

test "custom functions work through env overloads" {
    const Custom = struct {
        fn twice(allocator: std.mem.Allocator, args: []const value.Value) env.EvalError!value.Value {
            _ = allocator;
            if (args.len != 1 or args[0] != .int) return value.RuntimeError.NoMatchingOverload;
            return .{ .int = args[0].int * 2 };
        }
    };

    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    _ = try environment.addFunction(
        "twice",
        false,
        &.{environment.types.builtins.int_type},
        environment.types.builtins.int_type,
        Custom.twice,
    );

    var program = try checker.compile(std.testing.allocator, &environment, "twice(21)");
    defer program.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    var result = try eval(std.testing.allocator, &program, &activation);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(i64, 42), result.int);
}

test "extended env inherits parent libraries and overloads without copying them" {
    const Custom = struct {
        fn twice(allocator: std.mem.Allocator, args: []const value.Value) env.EvalError!value.Value {
            _ = allocator;
            if (args.len != 1 or args[0] != .int) return value.RuntimeError.NoMatchingOverload;
            return .{ .int = args[0].int * 2 };
        }
    };

    var base = try env.Env.initDefault(std.testing.allocator);
    defer base.deinit();
    try checker.prepareEnvironment(&base);
    _ = try base.addFunction(
        "acme.twice",
        false,
        &.{base.types.builtins.int_type},
        base.types.builtins.int_type,
        Custom.twice,
    );

    var child = try base.extend(std.testing.allocator);
    defer child.deinit();
    try std.testing.expectEqual(@as(usize, 0), child.overloads.items.len);
    try std.testing.expectEqual(@as(usize, 0), child.dynamic_functions.items.len);
    try child.addVarTyped("x", child.types.builtins.int_type);

    var program = try checker.compile(
        std.testing.allocator,
        &child,
        "size([1, 2, 3]) == 3 && acme.twice(x) == 6",
    );
    defer program.deinit();

    try std.testing.expect(child.hasLibrary(stdlib.standard_library.name));
    try std.testing.expectEqual(@as(usize, 0), child.overloads.items.len);
    try std.testing.expectEqual(@as(usize, 0), child.dynamic_functions.items.len);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.put("x", .{ .int = 3 });

    var result = try eval(std.testing.allocator, &program, &activation);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.bool);
}

test "container scoped names and absolute names resolve" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.setContainer("acme.auth.v1");
    try environment.addVarTyped("acme.auth.v1.user_id", environment.types.builtins.string_type);
    try environment.addVarTyped("acme.auth.enabled", environment.types.builtins.bool_type);

    var program = try checker.compile(
        std.testing.allocator,
        &environment,
        "user_id == .acme.auth.v1.user_id && enabled",
    );
    defer program.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    var user_id = try value.string(std.testing.allocator, "pokemon");
    defer user_id.deinit(std.testing.allocator);
    try activation.put("acme.auth.v1.user_id", user_id);
    try activation.put("acme.auth.enabled", .{ .bool = true });

    var result = try eval(std.testing.allocator, &program, &activation);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.bool);
}

test "qualified globals do not override local comprehension bindings" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped(
        "x.ok",
        environment.types.builtins.bool_type,
    );

    var program = try checker.compile(
        std.testing.allocator,
        &environment,
        "[{'ok': false}].all(x, !x.ok)",
    );
    defer program.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.put("x.ok", .{ .bool = true });

    var result = try eval(std.testing.allocator, &program, &activation);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.bool);
}

test "qualified function names resolve through scoped lookup" {
    const Custom = struct {
        fn twice(allocator: std.mem.Allocator, args: []const value.Value) env.EvalError!value.Value {
            _ = allocator;
            if (args.len != 1 or args[0] != .int) return value.RuntimeError.NoMatchingOverload;
            return .{ .int = args[0].int * 2 };
        }
    };

    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.setContainer("acme");
    _ = try environment.addFunction(
        "acme.math.twice",
        false,
        &.{environment.types.builtins.int_type},
        environment.types.builtins.int_type,
        Custom.twice,
    );

    var program = try checker.compile(std.testing.allocator, &environment, "math.twice(21) == .acme.math.twice(21)");
    defer program.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    var result = try eval(std.testing.allocator, &program, &activation);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.bool);
}

test "overload dispatch prefers exact overloads, fresh generics, and receiver style" {
    const Custom = struct {
        fn staticPick(allocator: std.mem.Allocator, args: []const value.Value) env.EvalError!value.Value {
            _ = args;
            return value.string(allocator, "static-int");
        }

        fn dynamicPick(allocator: std.mem.Allocator, args: []const value.Value) env.EvalError!value.Value {
            _ = args;
            return value.string(allocator, "dynamic");
        }

        fn identity(allocator: std.mem.Allocator, args: []const value.Value) env.EvalError!value.Value {
            return args[0].clone(allocator);
        }

        fn receiverMark(allocator: std.mem.Allocator, args: []const value.Value) env.EvalError!value.Value {
            if (args.len != 1 or args[0] != .string) return value.RuntimeError.NoMatchingOverload;
            return .{ .string = try std.fmt.allocPrint(allocator, "recv:{s}", .{args[0].string}) };
        }

        fn globalMark(allocator: std.mem.Allocator, args: []const value.Value) env.EvalError!value.Value {
            if (args.len != 1 or args[0] != .int) return value.RuntimeError.NoMatchingOverload;
            return .{ .string = try std.fmt.allocPrint(allocator, "free:{d}", .{args[0].int}) };
        }

        fn matchAnySingle(environment: *const env.Env, params: []const types.TypeRef) ?types.TypeRef {
            if (params.len != 1) return null;
            return environment.types.builtins.string_type;
        }
    };

    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const any_param = try environment.types.typeParamOf("A");

    _ = try environment.addFunction(
        "pick",
        false,
        &.{environment.types.builtins.int_type},
        environment.types.builtins.string_type,
        Custom.staticPick,
    );
    _ = try environment.addDynamicFunction("pick", false, Custom.matchAnySingle, Custom.dynamicPick);
    _ = try environment.addFunction("id", false, &.{any_param}, any_param, Custom.identity);
    _ = try environment.addFunction(
        "mark",
        true,
        &.{environment.types.builtins.string_type},
        environment.types.builtins.string_type,
        Custom.receiverMark,
    );
    _ = try environment.addFunction(
        "mark",
        false,
        &.{environment.types.builtins.int_type},
        environment.types.builtins.string_type,
        Custom.globalMark,
    );

    var program = try checker.compile(
        std.testing.allocator,
        &environment,
        "pick(1) == 'static-int' && pick('x') == 'dynamic' && id(1) == 1 && id('x') == 'x' && 'go'.mark() == 'recv:go' && mark(7) == 'free:7'",
    );
    defer program.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    var result = try eval(std.testing.allocator, &program, &activation);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.bool);

    try std.testing.expectError(
        checker.Error.InvalidCall,
        checker.compile(std.testing.allocator, &environment, "mark('x')"),
    );
    try std.testing.expectError(
        checker.Error.InvalidCall,
        checker.compile(std.testing.allocator, &environment, "1.mark()"),
    );
}

test "message literals and field selection use descriptor layer" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const account_ty = try environment.addMessage("Account");
    try environment.addMessageField("Account", "user_id", environment.types.builtins.string_type);
    try environment.addMessageField("Account", "enabled", environment.types.builtins.bool_type);

    var program = try checker.compile(
        std.testing.allocator,
        &environment,
        "Account{user_id: 'Pokemon'}.user_id == 'Pokemon' && !Account{}.enabled",
    );
    defer program.deinit();
    try std.testing.expectEqual(environment.types.builtins.bool_type, program.result_type);
    _ = account_ty;

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    var result = try eval(std.testing.allocator, &program, &activation);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.bool);
}

test "protobuf field presence distinguishes optional access from implicit defaults" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    _ = try environment.addMessage("example.Presence");
    try environment.addProtobufField("example.Presence", "count", 1, environment.types.builtins.int_type, .{
        .singular = .{ .scalar = .int64 },
    });
    _ = try environment.addMessage("example.Container");
    try environment.addProtobufField("example.Container", "wrapped", 1, environment.types.builtins.int_type, .{
        .singular = .{ .message = "google.protobuf.Int32Value" },
    });

    var program = try checker.compile(
        std.testing.allocator,
        &environment,
        "example.Presence{}.count == 0 && example.Presence{}.?count.orValue(7) == 7 && example.Container{}.?wrapped.orValue(7) == 7",
    );
    defer program.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    var result = try eval(std.testing.allocator, &program, &activation);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.bool);
}

test "comprehension macros work on lists and shadow outer bindings" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.string_type);

    var program = try checker.compile(
        std.testing.allocator,
        &environment,
        "[1, 2, 3].all(x, x > 0) && [1, 2, 3].exists_one(x, x == 2) && [1, 2, 3, 4].filter(x, x % 2 == 0).size() == 2 && [1, 2, 3].map(x, x * 2)[1] == 4",
    );
    defer program.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    var outer_x = try value.string(std.testing.allocator, "outer");
    defer outer_x.deinit(std.testing.allocator);
    try activation.put("x", outer_x);

    var result = try eval(std.testing.allocator, &program, &activation);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.bool);
}

test "map macros and has macro work" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const map_ty = try environment.types.mapOf(
        environment.types.builtins.string_type,
        environment.types.builtins.int_type,
    );
    try environment.addVarTyped("m", map_ty);
    _ = try environment.addMessage("Account");
    try environment.addMessageField("Account", "user_id", environment.types.builtins.string_type);

    var program = try checker.compile(
        std.testing.allocator,
        &environment,
        "has(m.foo) && m.filter(k, k == 'foo').size() == 1 && m.map(k, k)[0] == 'foo' && has(Account{user_id: 'u'}.user_id) && !has(Account{}.user_id)",
    );
    defer program.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    var entries: std.ArrayListUnmanaged(value.MapEntry) = .empty;
    defer {
        var temp: value.Value = .{ .map = entries };
        temp.deinit(std.testing.allocator);
    }
    try entries.append(std.testing.allocator, .{
        .key = try value.string(std.testing.allocator, "foo"),
        .value = .{ .int = 1 },
    });
    try activation.put("m", .{ .map = entries });

    var result = try eval(std.testing.allocator, &program, &activation);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.bool);
}

test "duplicate map keys fail at evaluation" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var program = try checker.compile(
        std.testing.allocator,
        &environment,
        "{'x': 1, 'x': 2}",
    );
    defer program.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    try std.testing.expectError(
        value.RuntimeError.DuplicateMapKey,
        eval(std.testing.allocator, &program, &activation),
    );
}

test "optionals support chaining and literal elision" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.setContainer("cel.expr.conformance.proto2");

    var program = try checker.compile(
        std.testing.allocator,
        &environment,
        "[?{}.?c, ?optional.of(42), ?optional.none()].size() == 1 && optional.of({'c': {'index': 'goodbye'}}).c['index'].orValue('default') == 'goodbye' && {?'nested': optional.none(), 'present': true}.present",
    );
    defer program.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    var result = try eval(std.testing.allocator, &program, &activation);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.bool);
}

test "partial activation produces path-sensitive unknowns" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("request", environment.types.builtins.dyn_type);

    var program = try checker.compile(
        std.testing.allocator,
        &environment,
        "request.auth.claims['role'] == 'admin'",
    );
    defer program.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    var pattern = try partial.AttributePattern.init(std.testing.allocator, "request");
    defer pattern.deinit(std.testing.allocator);
    try pattern.qualString(std.testing.allocator, "auth");
    try pattern.qualString(std.testing.allocator, "claims");
    try pattern.qualString(std.testing.allocator, "role");
    try activation.addUnknownPattern(&pattern);

    var result = try eval(std.testing.allocator, &program, &activation);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result == .unknown);
    try std.testing.expectEqual(@as(usize, 1), result.unknown.causes.items.len);
    const cause = result.unknown.causes.items[0];
    try std.testing.expect(std.mem.eql(u8, cause.trail.variable, "request"));
    try std.testing.expectEqual(@as(usize, 3), cause.trail.qualifiers.items.len);
    try std.testing.expect(cause.trail.qualifiers.items[0] == .string);
    try std.testing.expect(std.mem.eql(u8, cause.trail.qualifiers.items[0].string, "auth"));
    try std.testing.expect(cause.trail.qualifiers.items[1] == .string);
    try std.testing.expect(std.mem.eql(u8, cause.trail.qualifiers.items[1].string, "claims"));
    try std.testing.expect(cause.trail.qualifiers.items[2] == .string);
    try std.testing.expect(std.mem.eql(u8, cause.trail.qualifiers.items[2].string, "role"));
}

test "unknowns obey CEL short-circuit and error precedence" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.int_type);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.addUnknownVariable("x");

    const cases = [_]struct {
        expr: []const u8,
        want_bool: ?bool,
        want_unknown: bool,
        want_err: ?anyerror,
    }{
        .{ .expr = "false && x == 1", .want_bool = false, .want_unknown = false, .want_err = null },
        .{ .expr = "true && x == 1", .want_bool = null, .want_unknown = true, .want_err = null },
        .{ .expr = "((1 / 0) > 0) && x == 1", .want_bool = null, .want_unknown = true, .want_err = null },
        .{ .expr = "(1 / 0) + x", .want_bool = null, .want_unknown = false, .want_err = value.RuntimeError.DivisionByZero },
    };

    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        if (case.want_err) |expected_err| {
            try std.testing.expectError(expected_err, eval(std.testing.allocator, &program, &activation));
            continue;
        }

        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        if (case.want_bool) |expected_bool| {
            try std.testing.expect(result == .bool);
            try std.testing.expectEqual(expected_bool, result.bool);
        } else if (case.want_unknown) {
            try std.testing.expect(result == .unknown);
            try std.testing.expectEqual(@as(usize, 1), result.unknown.causes.items.len);
            try std.testing.expect(std.mem.eql(u8, result.unknown.causes.items[0].trail.variable, "x"));
        } else {
            unreachable;
        }
    }
}

test "has macro propagates unknown presence" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("request", environment.types.builtins.dyn_type);

    var program = try checker.compile(
        std.testing.allocator,
        &environment,
        "has(request.auth)",
    );
    defer program.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    var pattern = try partial.AttributePattern.init(std.testing.allocator, "request");
    defer pattern.deinit(std.testing.allocator);
    try pattern.qualString(std.testing.allocator, "auth");
    try activation.addUnknownPattern(&pattern);

    var result = try eval(std.testing.allocator, &program, &activation);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result == .unknown);
}

test "host-defined primitives participate in native operators and type checking" {
    const Money = struct {
        cents: i64,
    };

    const Helpers = struct {
        fn asConst(ptr: *const anyopaque) *const Money {
            return @ptrCast(@alignCast(ptr));
        }

        fn asMut(ptr: *anyopaque) *Money {
            return @ptrCast(@alignCast(ptr));
        }

        fn fromValue(val: value.Value) *const Money {
            return asConst(val.host.ptr);
        }

        fn makeValue(allocator: std.mem.Allocator, cents: i64) !value.Value {
            const ptr = try allocator.create(Money);
            ptr.* = .{ .cents = cents };
            return value.hostValue(ptr, &@This().money_vtable);
        }

        fn clone(allocator: std.mem.Allocator, ptr: *const anyopaque) std.mem.Allocator.Error!*anyopaque {
            const out = try allocator.create(Money);
            out.* = asConst(ptr).*;
            return out;
        }

        fn deinit(allocator: std.mem.Allocator, ptr: *anyopaque) void {
            allocator.destroy(asMut(ptr));
        }

        fn eql(lhs: *const anyopaque, rhs: *const anyopaque) bool {
            return asConst(lhs).cents == asConst(rhs).cents;
        }

        fn negate(allocator: std.mem.Allocator, args: []const value.Value) env.EvalError!value.Value {
            return makeValue(allocator, -fromValue(args[0]).cents);
        }

        fn add(allocator: std.mem.Allocator, args: []const value.Value) env.EvalError!value.Value {
            return makeValue(allocator, fromValue(args[0]).cents + fromValue(args[1]).cents);
        }

        fn greater(allocator: std.mem.Allocator, args: []const value.Value) env.EvalError!value.Value {
            _ = allocator;
            return .{ .bool = fromValue(args[0]).cents > fromValue(args[1]).cents };
        }

        fn stringify(allocator: std.mem.Allocator, args: []const value.Value) env.EvalError!value.Value {
            const money = fromValue(args[0]).cents;
            const abs_value: i64 = if (money < 0) -money else money;
            const text = try std.fmt.allocPrint(allocator, "{s}{d}.{d:0>2} USD", .{
                if (money < 0) "-" else "",
                @divTrunc(abs_value, 100),
                @as(u8, @intCast(@mod(abs_value, 100))),
            });
            return .{ .string = text };
        }

        const money_vtable = value.HostValueVTable{
            .type_name = "example.Money",
            .clone = clone,
            .deinit = deinit,
            .eql = eql,
        };
    };

    const money_vtable = Helpers.money_vtable;

    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const money_ty = try environment.addHostTypeFromVTable(&money_vtable);
    try environment.addVarTyped("price", money_ty);
    try environment.addVarTyped("tax", money_ty);
    try environment.addVarTyped("limit", money_ty);
    try environment.addVarTyped("discount", money_ty);

    _ = try environment.addUnaryOperator(.negate, money_ty, money_ty, Helpers.negate);
    _ = try environment.addBinaryOperator(.add, money_ty, money_ty, money_ty, Helpers.add);
    _ = try environment.addBinaryOperator(.greater, money_ty, money_ty, environment.types.builtins.bool_type, Helpers.greater);
    _ = try environment.addFunction("string", false, &.{money_ty}, environment.types.builtins.string_type, Helpers.stringify);

    var typed_program = try checker.compile(std.testing.allocator, &environment, "price + tax");
    defer typed_program.deinit();
    try std.testing.expectEqual(money_ty, typed_program.result_type);

    var program = try checker.compile(
        std.testing.allocator,
        &environment,
        "-discount + price > limit && string(price + tax) == '12.50 USD' && price != tax",
    );
    defer program.deinit();
    try std.testing.expectEqual(environment.types.builtins.bool_type, program.result_type);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    var price = try Helpers.makeValue(std.testing.allocator, 1_000);
    defer price.deinit(std.testing.allocator);
    try activation.put("price", price);

    var tax = try Helpers.makeValue(std.testing.allocator, 250);
    defer tax.deinit(std.testing.allocator);
    try activation.put("tax", tax);

    var limit = try Helpers.makeValue(std.testing.allocator, 700);
    defer limit.deinit(std.testing.allocator);
    try activation.put("limit", limit);

    var discount = try Helpers.makeValue(std.testing.allocator, 200);
    defer discount.deinit(std.testing.allocator);
    try activation.put("discount", discount);

    var compare_program = try checker.compile(std.testing.allocator, &environment, "-discount + price > limit");
    defer compare_program.deinit();
    var compare_result = try eval(std.testing.allocator, &compare_program, &activation);
    defer compare_result.deinit(std.testing.allocator);
    try std.testing.expect(compare_result.bool);

    var string_program = try checker.compile(std.testing.allocator, &environment, "string(price + tax)");
    defer string_program.deinit();
    var string_result = try eval(std.testing.allocator, &string_program, &activation);
    defer string_result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("12.50 USD", string_result.string);

    var neq_program = try checker.compile(std.testing.allocator, &environment, "price != tax");
    defer neq_program.deinit();
    var neq_result = try eval(std.testing.allocator, &neq_program, &activation);
    defer neq_result.deinit(std.testing.allocator);
    try std.testing.expect(neq_result.bool);

    var result = try eval(std.testing.allocator, &program, &activation);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.bool);
}

test "eval runtime errors" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected_error: anyerror }{
        .{ .expr = "1 / 0", .expected_error = value.RuntimeError.DivisionByZero },
        .{ .expr = "10 % 0", .expected_error = value.RuntimeError.DivisionByZero },
        .{ .expr = "1u / 0u", .expected_error = value.RuntimeError.DivisionByZero },
        .{ .expr = "9223372036854775807 + 1", .expected_error = value.RuntimeError.Overflow },
        .{ .expr = "-9223372036854775807 - 2", .expected_error = value.RuntimeError.Overflow },
        .{ .expr = "9223372036854775807 * 2", .expected_error = value.RuntimeError.Overflow },
        .{ .expr = "[1, 2, 3][5]", .expected_error = value.RuntimeError.InvalidIndex },
        .{ .expr = "[1, 2, 3][-1]", .expected_error = value.RuntimeError.InvalidIndex },
        .{ .expr = "{'a': 1}['missing']", .expected_error = value.RuntimeError.NoSuchField },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        try std.testing.expectError(case.expected_error, eval(std.testing.allocator, &program, &activation));
    }
}

test "eval string concatenation" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected: []const u8 }{
        .{ .expr = "'hello' + ' ' + 'world'", .expected = "hello world" },
        .{ .expr = "'' + ''", .expected = "" },
        .{ .expr = "'a' + 'b' + 'c'", .expected = "abc" },
        .{ .expr = "'' + 'nonempty'", .expected = "nonempty" },
        .{ .expr = "'prefix' + ''", .expected = "prefix" },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.expected, result.string);
    }
}

test "eval list concatenation" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    var program = try checker.compile(std.testing.allocator, &environment, "[1, 2] + [3, 4]");
    defer program.deinit();
    var result = try eval(std.testing.allocator, &program, &activation);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result == .list);
    try std.testing.expectEqual(@as(usize, 4), result.list.items.len);
    try std.testing.expectEqual(@as(i64, 1), result.list.items[0].int);
    try std.testing.expectEqual(@as(i64, 4), result.list.items[3].int);
}

test "eval integer arithmetic" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected: i64 }{
        .{ .expr = "1 + 2", .expected = 3 },
        .{ .expr = "10 - 3", .expected = 7 },
        .{ .expr = "4 * 5", .expected = 20 },
        .{ .expr = "10 / 3", .expected = 3 },
        .{ .expr = "10 % 3", .expected = 1 },
        .{ .expr = "-(5)", .expected = -5 },
        .{ .expr = "-(-3)", .expected = 3 },
        .{ .expr = "0 + 0", .expected = 0 },
        .{ .expr = "100 - 100", .expected = 0 },
        .{ .expr = "size([size([1,2]), size([3,4,5])])", .expected = 2 },
        .{ .expr = "((((1 + 2) * 3) - 4) / 5)", .expected = 1 },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected, result.int);
    }
}

test "eval boolean short-circuit" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected: bool }{
        .{ .expr = "true || (1/0 > 0)", .expected = true },
        .{ .expr = "false && (1/0 > 0)", .expected = false },
        .{ .expr = "true || false", .expected = true },
        .{ .expr = "false || true", .expected = true },
        .{ .expr = "true && true", .expected = true },
        .{ .expr = "false && false", .expected = false },
        .{ .expr = "false || false", .expected = false },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected, result.bool);
    }
}

test "eval ternary conditional" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected: i64 }{
        .{ .expr = "true ? 1 : 2", .expected = 1 },
        .{ .expr = "false ? 1 : 2", .expected = 2 },
        .{ .expr = "(1 < 2) ? 10 : 20", .expected = 10 },
        .{ .expr = "(1 > 2) ? 10 : 20", .expected = 20 },
        .{ .expr = "true ? (true ? 1 : 2) : 3", .expected = 1 },
        .{ .expr = "false ? 1 : (false ? 2 : 3)", .expected = 3 },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected, result.int);
    }
}

test "eval has() macro on maps and messages" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    _ = try environment.addMessage("Msg");
    try environment.addMessageField("Msg", "field", environment.types.builtins.string_type);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected: bool }{
        .{ .expr = "has({'a': 1}.a)", .expected = true },
        .{ .expr = "has({'a': 1}.b)", .expected = false },
        .{ .expr = "has({'x': 1, 'y': 2}.x)", .expected = true },
        .{ .expr = "has({'x': 1, 'y': 2}.z)", .expected = false },
        .{ .expr = "has(Msg{field: 'x'}.field)", .expected = true },
        .{ .expr = "has(Msg{}.field)", .expected = false },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected, result.bool);
    }
}

test "eval quantifier macros on lists" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected: bool }{
        // all
        .{ .expr = "[1, 2, 3].all(x, x > 0)", .expected = true },
        .{ .expr = "[1, -1, 3].all(x, x > 0)", .expected = false },
        .{ .expr = "[].all(x, x > 0)", .expected = true },
        .{ .expr = "[5].all(x, x == 5)", .expected = true },
        // exists
        .{ .expr = "[1, 2, 3].exists(x, x == 2)", .expected = true },
        .{ .expr = "[1, 2, 3].exists(x, x == 5)", .expected = false },
        .{ .expr = "[].exists(x, x > 0)", .expected = false },
        // exists_one
        .{ .expr = "[1, 2, 3].exists_one(x, x == 2)", .expected = true },
        .{ .expr = "[1, 2, 2, 3].exists_one(x, x == 2)", .expected = false },
        .{ .expr = "[1, 2, 3].exists_one(x, x == 5)", .expected = false },
        .{ .expr = "[1].exists_one(x, x == 1)", .expected = true },
        // macros on maps
        .{ .expr = "{'a': 1, 'b': 2}.exists(k, k == 'a')", .expected = true },
        .{ .expr = "{'a': 1, 'b': 2}.exists(k, k == 'c')", .expected = false },
        .{ .expr = "{'ab': 1, 'ac': 2}.all(k, k.startsWith('a'))", .expected = true },
        .{ .expr = "{'ab': 1, 'bc': 2}.all(k, k.startsWith('a'))", .expected = false },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected, result.bool);
    }
}

test "eval filter and map macros on lists" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    // filter
    {
        var program = try checker.compile(std.testing.allocator, &environment, "[1, 2, 3, 4, 5].filter(x, x > 3)");
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result == .list);
        try std.testing.expectEqual(@as(usize, 2), result.list.items.len);
        try std.testing.expectEqual(@as(i64, 4), result.list.items[0].int);
        try std.testing.expectEqual(@as(i64, 5), result.list.items[1].int);
    }

    // map
    {
        var program = try checker.compile(std.testing.allocator, &environment, "[1, 2, 3].map(x, x * 10)");
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result == .list);
        try std.testing.expectEqual(@as(usize, 3), result.list.items.len);
        try std.testing.expectEqual(@as(i64, 10), result.list.items[0].int);
        try std.testing.expectEqual(@as(i64, 20), result.list.items[1].int);
        try std.testing.expectEqual(@as(i64, 30), result.list.items[2].int);
    }
}

test "eval optional chaining with .?" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected: i64 }{
        .{ .expr = "{}.?c.orValue(42)", .expected = 42 },
        .{ .expr = "{'c': 10}.?c.orValue(42)", .expected = 10 },
        .{ .expr = "{'c': 0}.?c.orValue(99)", .expected = 0 },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected, result.int);
    }
}

test "type coercion functions" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct {
        expr: []const u8,
        check: enum { int_val, uint_val, double_val, string_val, bool_val },
        expected_int: i64 = 0,
        expected_uint: u64 = 0,
        expected_double: f64 = 0.0,
        expected_string: []const u8 = "",
        expected_bool: bool = false,
    }{
        .{ .expr = "int(2.5)", .check = .int_val, .expected_int = 2 },
        .{ .expr = "int('42')", .check = .int_val, .expected_int = 42 },
        .{ .expr = "uint(42)", .check = .uint_val, .expected_uint = 42 },
        .{ .expr = "double(10)", .check = .double_val, .expected_double = 10.0 },
        .{ .expr = "string(123)", .check = .string_val, .expected_string = "123" },
        .{ .expr = "string(true)", .check = .string_val, .expected_string = "true" },
    };

    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        switch (case.check) {
            .int_val => try std.testing.expectEqual(case.expected_int, result.int),
            .uint_val => try std.testing.expectEqual(case.expected_uint, result.uint),
            .double_val => try std.testing.expectEqual(case.expected_double, result.double),
            .string_val => try std.testing.expectEqualStrings(case.expected_string, result.string),
            .bool_val => try std.testing.expectEqual(case.expected_bool, result.bool),
        }
    }
}

test "size() on string, list, map, bytes" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("b", environment.types.builtins.bytes_type);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.putBytes("b", "abc");

    const cases = [_]struct { expr: []const u8, expected: i64 }{
        .{ .expr = "size('hello')", .expected = 5 },
        .{ .expr = "size('')", .expected = 0 },
        .{ .expr = "size([1, 2, 3])", .expected = 3 },
        .{ .expr = "size([])", .expected = 0 },
        .{ .expr = "size({'a': 1, 'b': 2})", .expected = 2 },
        .{ .expr = "size({})", .expected = 0 },
        .{ .expr = "size(b)", .expected = 3 },
    };

    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected, result.int);
    }
}

test "contains, startsWith, endsWith on strings" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected: bool }{
        .{ .expr = "'hello world'.contains('world')", .expected = true },
        .{ .expr = "'hello world'.contains('xyz')", .expected = false },
        .{ .expr = "'hello'.startsWith('hel')", .expected = true },
        .{ .expr = "'hello'.startsWith('xyz')", .expected = false },
        .{ .expr = "'hello'.endsWith('llo')", .expected = true },
        .{ .expr = "'hello'.endsWith('xyz')", .expected = false },
        .{ .expr = "''.contains('')", .expected = true },
        .{ .expr = "'hello'.startsWith('')", .expected = true },
        .{ .expr = "'hello'.endsWith('')", .expected = true },
    };

    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected, result.bool);
    }
}

test "eval matches() regex" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected: bool }{
        .{ .expr = "'hello'.matches('hello')", .expected = true },
        .{ .expr = "'hello'.matches('x')", .expected = false },
        .{ .expr = "'hello'.matches('h.*o')", .expected = true },
        .{ .expr = "'hello'.matches('hel.*')", .expected = true },
        .{ .expr = "'hello'.matches('.*llo')", .expected = true },
        .{ .expr = "'hello'.matches('world')", .expected = false },
        .{ .expr = "''.matches('')", .expected = true },
        .{ .expr = "'abc'.matches('a.c')", .expected = true },
        .{ .expr = "'abc'.matches('a.d')", .expected = false },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected, result.bool);
    }
}

test "eval boolean expressions on various types" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected: bool }{
        // deeply nested arithmetic
        .{ .expr = "((((1 + 2) * 3) - 4) / 5) == 1", .expected = true },
        // empty list/map operations
        .{ .expr = "size([]) == 0", .expected = true },
        .{ .expr = "size({}) == 0", .expected = true },
        .{ .expr = "[] + [1] == [1]", .expected = true },
        .{ .expr = "[].all(x, x > 0)", .expected = true },
        .{ .expr = "[].exists(x, x > 0)", .expected = false },
        // unary
        .{ .expr = "!false", .expected = true },
        .{ .expr = "!true", .expected = false },
        .{ .expr = "!!true", .expected = true },
        // null equality
        .{ .expr = "null == null", .expected = true },
        .{ .expr = "null != null", .expected = false },
        // timestamp/duration comparisons
        .{ .expr = "duration('1h') > duration('30m')", .expected = true },
        .{ .expr = "timestamp('2023-01-02T00:00:00Z') > timestamp('2023-01-01T00:00:00Z')", .expected = true },
        .{ .expr = "timestamp('2023-01-01T00:00:00Z') + duration('24h') == timestamp('2023-01-02T00:00:00Z')", .expected = true },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected, result.bool);
    }
}

test "eval comparison and membership operators" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_]struct { expr: []const u8, expected: bool }{
        // int comparisons
        .{ .expr = "1 < 2", .expected = true },
        .{ .expr = "2 < 1", .expected = false },
        .{ .expr = "2 <= 2", .expected = true },
        .{ .expr = "3 > 2", .expected = true },
        .{ .expr = "3 >= 3", .expected = true },
        .{ .expr = "1 == 1", .expected = true },
        .{ .expr = "1 != 2", .expected = true },
        .{ .expr = "1 == 2", .expected = false },
        .{ .expr = "1 != 1", .expected = false },
        // string comparisons
        .{ .expr = "'a' < 'b'", .expected = true },
        .{ .expr = "'abc' == 'abc'", .expected = true },
        .{ .expr = "'abc' != 'def'", .expected = true },
        // double comparisons
        .{ .expr = "1.0 < 2.0", .expected = true },
        .{ .expr = "1.0 == 1.0", .expected = true },
        // bool comparisons
        .{ .expr = "true == true", .expected = true },
        .{ .expr = "true != false", .expected = true },
        .{ .expr = "false == false", .expected = true },
        // in operator
        .{ .expr = "2 in [1, 2, 3]", .expected = true },
        .{ .expr = "5 in [1, 2, 3]", .expected = false },
        .{ .expr = "'a' in {'a': 1}", .expected = true },
        .{ .expr = "'z' in {'a': 1}", .expected = false },
        .{ .expr = "1 in []", .expected = false },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected, result.bool);
    }
}

test "evalWithScratch reuses scratch across evaluations" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var program = try checker.compile(std.testing.allocator, &environment, "1 + 2");
    defer program.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    var scratch = EvalScratch.init(std.testing.allocator);
    defer scratch.deinit();

    // First evaluation
    {
        var result = try evalWithScratch(&scratch, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(i64, 3), result.int);
    }

    // Second evaluation with same scratch
    {
        var result = try evalWithScratch(&scratch, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(i64, 3), result.int);
    }
}

test "exhaustive eval returns same results as normal eval" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const bt = environment.types.builtins;
    try environment.addVarTyped("x", bt.int_type);
    try environment.addVarTyped("y", bt.int_type);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.put("x", .{ .int = 10 });
    try activation.put("y", .{ .int = 20 });

    const cases = [_]struct { expr: []const u8, expected_int: ?i64 = null, expected_bool: ?bool = null }{
        .{ .expr = "1 + 2", .expected_int = 3 },
        .{ .expr = "true || false", .expected_bool = true },
        .{ .expr = "false && true", .expected_bool = false },
        .{ .expr = "true ? 1 : 2", .expected_int = 1 },
        .{ .expr = "false ? 1 : 2", .expected_int = 2 },
        .{ .expr = "x + y", .expected_int = 30 },
        .{ .expr = "x > 5", .expected_bool = true },
        .{ .expr = "true && true", .expected_bool = true },
        .{ .expr = "false || false", .expected_bool = false },
        .{ .expr = "true || true", .expected_bool = true },
        .{ .expr = "false && false", .expected_bool = false },
        .{ .expr = "true ? x : y", .expected_int = 10 },
        .{ .expr = "false ? x : y", .expected_int = 20 },
        .{ .expr = "1 + 2 + 3", .expected_int = 6 },
        .{ .expr = "x == 10", .expected_bool = true },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var normal = try eval(std.testing.allocator, &program, &activation);
        defer normal.deinit(std.testing.allocator);

        var exhaustive_result = try evalWithOptions(std.testing.allocator, &program, &activation, .{
            .exhaustive = true,
        });
        defer exhaustive_result.deinit(std.testing.allocator);

        if (case.expected_int) |expected| {
            try std.testing.expectEqual(expected, normal.int);
            try std.testing.expectEqual(expected, exhaustive_result.int);
        }
        if (case.expected_bool) |expected| {
            try std.testing.expectEqual(expected, normal.bool);
            try std.testing.expectEqual(expected, exhaustive_result.bool);
        }
    }
}

test "exhaustive eval evaluates both branches of logical or when left is true" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const bt = environment.types.builtins;
    try environment.addVarTyped("x", bt.int_type);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.put("x", .{ .int = 5 });

    var program = try checker.compile(std.testing.allocator, &environment, "true || x > 0");
    defer program.deinit();

    var result = try evalWithOptions(std.testing.allocator, &program, &activation, .{
        .exhaustive = true,
    });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(true, result.bool);
}

test "exhaustive eval evaluates both branches of logical and when left is false" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const bt = environment.types.builtins;
    try environment.addVarTyped("x", bt.int_type);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.put("x", .{ .int = 5 });

    var program = try checker.compile(std.testing.allocator, &environment, "false && x > 0");
    defer program.deinit();

    var result = try evalWithOptions(std.testing.allocator, &program, &activation, .{
        .exhaustive = true,
    });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(false, result.bool);
}

test "exhaustive eval evaluates both branches of ternary" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const bt = environment.types.builtins;
    try environment.addVarTyped("x", bt.int_type);
    try environment.addVarTyped("y", bt.int_type);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.put("x", .{ .int = 10 });
    try activation.put("y", .{ .int = 20 });

    {
        var program = try checker.compile(std.testing.allocator, &environment, "true ? x : y");
        defer program.deinit();

        var result = try evalWithOptions(std.testing.allocator, &program, &activation, .{
            .exhaustive = true,
        });
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(i64, 10), result.int);
    }

    {
        var program = try checker.compile(std.testing.allocator, &environment, "false ? x : y");
        defer program.deinit();

        var result = try evalWithOptions(std.testing.allocator, &program, &activation, .{
            .exhaustive = true,
        });
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(i64, 20), result.int);
    }
}

test "exhaustive eval still produces correct result with chained logical ops" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    const bt = environment.types.builtins;
    try environment.addVarTyped("a", bt.bool_type);
    try environment.addVarTyped("bv", bt.bool_type);
    try environment.addVarTyped("c", bt.bool_type);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.put("a", .{ .bool = true });
    try activation.put("bv", .{ .bool = false });
    try activation.put("c", .{ .bool = true });

    const cases = [_]struct { expr: []const u8, expected: bool }{
        .{ .expr = "a || bv || c", .expected = true },
        .{ .expr = "a && bv && c", .expected = false },
        .{ .expr = "a || bv && c", .expected = true },
        .{ .expr = "(a || bv) && c", .expected = true },
        .{ .expr = "a && (bv || c)", .expected = true },
        .{ .expr = "!bv || a", .expected = true },
        .{ .expr = "bv && a", .expected = false },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();

        var result = try evalWithOptions(std.testing.allocator, &program, &activation, .{
            .exhaustive = true,
        });
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected, result.bool);
    }
}

test "eval options compose" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();

    var program = try checker.compile(std.testing.allocator, &environment, "true || false");
    defer program.deinit();

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    var counter = NodeCounter{};
    var tracer = TraceCollector.init(std.testing.allocator);
    defer tracer.deinit();

    const decorators = [_]Decorator{ counter.decorator(), tracer.decorator() };
    var result = try evalWithOptions(std.testing.allocator, &program, &activation, .{
        .budget = 8,
        .deadline_ns = std.time.ns_per_min,
        .exhaustive = true,
        .decorators = &decorators,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result == .bool);
    try std.testing.expect(result.bool);
    try std.testing.expectEqual(@as(u64, 3), counter.count);
    try std.testing.expectEqual(@as(usize, 3), tracer.entries.items.len);
}

test "host type adapter with field access via getField vtable" {
    const Point = struct { x: i64, y: i64 };

    const PointHelpers = struct {
        fn asConst(ptr: *const anyopaque) *const Point {
            return @ptrCast(@alignCast(ptr));
        }
        fn clone(allocator: std.mem.Allocator, ptr: *const anyopaque) std.mem.Allocator.Error!*anyopaque {
            const out = try allocator.create(Point);
            out.* = asConst(ptr).*;
            return out;
        }
        fn deinit_fn(allocator: std.mem.Allocator, ptr: *anyopaque) void {
            const p: *Point = @ptrCast(@alignCast(ptr));
            allocator.destroy(p);
        }
        fn eql(lhs: *const anyopaque, rhs: *const anyopaque) bool {
            const a = asConst(lhs);
            const b = asConst(rhs);
            return a.x == b.x and a.y == b.y;
        }
        fn getField(_: std.mem.Allocator, ptr: *const anyopaque, field: []const u8) value.RuntimeError!?value.Value {
            const p = asConst(ptr);
            if (std.mem.eql(u8, field, "x")) return .{ .int = p.x };
            if (std.mem.eql(u8, field, "y")) return .{ .int = p.y };
            return null;
        }

        const vtable = value.HostValueVTable{
            .type_name = "test.Point",
            .clone = clone,
            .deinit = deinit_fn,
            .eql = eql,
            .getField = getField,
        };
    };

    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const point_ty = try environment.addHostTypeFromVTable(&PointHelpers.vtable);
    try environment.addVarTyped("p", point_ty);

    // Register fields for type checking
    try environment.addMessageField("test.Point", "x", environment.types.builtins.int_type);
    try environment.addMessageField("test.Point", "y", environment.types.builtins.int_type);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const ptr = try std.testing.allocator.create(Point);
    ptr.* = .{ .x = 10, .y = 20 };
    try activation.put("p", value.hostValue(ptr, &PointHelpers.vtable));
    std.testing.allocator.destroy(ptr);

    // Field access works
    {
        var program = try checker.compile(std.testing.allocator, &environment, "p.x + p.y");
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(i64, 30), result.int);
    }
    // Comparison using fields
    {
        var program = try checker.compile(std.testing.allocator, &environment, "p.x < p.y");
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(true, result.bool);
    }
}

fn testActivation() !Activation {
    var activation = Activation.init(std.testing.allocator);
    errdefer activation.deinit();
    try activation.addUnknownVariable("x");
    return activation;
}

test "an unknown access target is returned once" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.dyn_type);
    var activation = try testActivation();
    defer activation.deinit();

    for ([_][]const u8{
        "[x][0]",
        "[x][?0]",
        "[x][0].a",
        "cel.bind(v, x, v)[0]",
        "cel.bind(v, x, v).a",
        "has(cel.bind(v, x, v).a)",
        "has(cel.bind(v, x, v)['a'])",
    }) |expr| {
        var program = try checker.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result == .unknown);
        try std.testing.expectEqualStrings("x", result.unknown.causes.items[0].trail.variable);
    }
}

test "an index expression of a chain is evaluated once" {
    const Probe = struct {
        var calls: usize = 0;

        fn call(allocator: std.mem.Allocator, args: []const value.Value) env.EvalError!value.Value {
            calls += 1;
            return args[0].clone(allocator);
        }
    };

    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    try environment.addVarTyped("s", try environment.types.mapOf(b.string_type, b.string_type));
    try environment.addVarTyped("m", try environment.types.mapOf(b.string_type, b.dyn_type));
    try environment.addVarTyped("l", try environment.types.listOf(b.int_type));
    _ = try environment.addFunction("probe", false, &.{b.string_type}, b.string_type, Probe.call);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    try activation.addUnknownVariable("other");
    // `s['a']` is 'a' and `m['a']['a']` is 'a', so each form nests to any depth.
    var entry = [_]value.MapEntry{.{ .key = .{ .string = @constCast("a") }, .value = .{ .string = @constCast("a") } }};
    try activation.put("s", .{ .map = .fromOwnedSlice(&entry) });
    var outer = [_]value.MapEntry{.{ .key = .{ .string = @constCast("a") }, .value = .{ .map = .fromOwnedSlice(&entry) } }};
    try activation.put("m", .{ .map = .fromOwnedSlice(&outer) });
    var items = [_]value.Value{ .{ .int = 7 }, .{ .int = 8 } };
    try activation.put("l", .{ .list = .fromOwnedSlice(&items) });

    for ([_][]const u8{
        "s[s[s[probe('a')]]]",
        "m[m[m[probe('a')]['a']]['a']]['a']",
        "has(m[m[m[probe('a')].a].a].a)",
        "has(s[s[s[probe('a')]]])",
    }) |expr| {
        var program = try checker.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        Probe.calls = 0;
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(1, Probe.calls);
    }

    // Each iteration of a loop computes its own index.
    {
        var program = try checker.compile(std.testing.allocator, &environment, "[0, 1].map(i, l[i]) == [7, 8]");
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.bool);
    }

    const depth = 40;
    for ([_][2][]const u8{ .{ "s[", "]" }, .{ "m[", "]['a']" }, .{ "m[", "].a" } }) |form| {
        var source: std.ArrayListUnmanaged(u8) = .empty;
        defer source.deinit(std.testing.allocator);
        for (0..depth) |_| try source.appendSlice(std.testing.allocator, form[0]);
        try source.appendSlice(std.testing.allocator, "'a'");
        for (0..depth) |_| try source.appendSlice(std.testing.allocator, form[1]);
        var program = try checker.compile(std.testing.allocator, &environment, source.items);
        defer program.deinit();
        var result = try eval(std.testing.allocator, &program, &activation);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("a", result.string);
    }
}

test "each link of an index chain is a node of the evaluation" {
    const allocator = std.testing.allocator;
    const Hooks = struct {
        entered: usize = 0,
        left: usize = 0,
        replaced: ?ast.Index = null,

        fn before(context: *anyopaque, index: ast.Index) ?value.Value {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.entered += 1;
            if (self.replaced == null or self.replaced.? != index) return null;
            var items = std.ArrayListUnmanaged(value.Value).initCapacity(std.testing.allocator, 1) catch unreachable;
            items.appendAssumeCapacity(.{ .int = 9 });
            return .{ .list = items };
        }

        fn after(context: *anyopaque, _: ast.Index, _: value.Value) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.left += 1;
        }
    };

    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    try environment.addVarTyped("m", try environment.types.mapOf(b.string_type, b.dyn_type));
    try environment.addVarTyped("i", b.string_type);
    try environment.addVarTyped("d", b.dyn_type);
    // No expression reads it: a pattern on it changes only the path taken.
    try environment.addVarTyped("unused", b.dyn_type);

    var activation = Activation.init(allocator);
    defer activation.deinit();
    var inner = [_]value.MapEntry{.{ .key = .{ .string = @constCast("b") }, .value = .{ .int = 7 } }};
    var outer = [_]value.MapEntry{.{ .key = .{ .string = @constCast("a") }, .value = .{ .map = .fromOwnedSlice(&inner) } }};
    try activation.put("m", .{ .map = .fromOwnedSlice(&outer) });

    // Once as single links, and once as a whole chain, which any pattern makes
    // of it.
    for ([_]bool{ false, true }) |patterns| {
        if (patterns) try activation.addUnknownVariable("unused");
        var program = try checker.compile(allocator, &environment, "m['a']['b']");
        defer program.deinit();
        var hooks: Hooks = .{};
        const decorators = [_]Decorator{.{ .context = &hooks, .before_eval = Hooks.before, .after_eval = Hooks.after }};
        // Five nodes, and a unit for the maps that the chain copies.
        var result = try evalWithOptions(allocator, &program, &activation, .{ .budget = 6, .decorators = &decorators });
        try std.testing.expectEqual(7, result.int);
        try std.testing.expectEqual(5, hooks.entered);
        try std.testing.expectEqual(5, hooks.left);
        try std.testing.expectError(error.CostBudgetExceeded, evalWithBudget(allocator, &program, &activation, 4));
        var tracked = try evalTracked(allocator, &program, &activation);
        defer tracked.deinit();
        // The inner link holds the map it gave.
        const inner_link = program.ast.node(program.ast.root.?).data.index.target;
        try std.testing.expect(tracked.state.get(inner_link).?.* == .map);

        // A hook's value for an inner link is what the chain reads from then on.
        var replacing = try checker.compile(allocator, &environment, "m['a'][0]");
        defer replacing.deinit();
        hooks = .{ .replaced = replacing.ast.node(replacing.ast.root.?).data.index.target };
        result = try evalWithOptions(allocator, &replacing, &activation, .{ .decorators = &decorators });
        try std.testing.expectEqual(9, result.int);
        // The outer node, the replaced link and the index of the outer one. No
        // pattern is about `m`, so nothing else is read before the root.
        try std.testing.expectEqual(3, hooks.entered);
        try std.testing.expectEqual(3, hooks.left);
    }

    // The evaluation stops at the first unknown, also when a later index
    // would fail, and also when the chain reads from no name.
    try activation.addUnknownVariable("i");
    for ([_][]const u8{ "m[i][string(1/0)]", "{'a': m}[i][string(1/0)]" }) |source| {
        var stopped = try checker.compile(allocator, &environment, source);
        defer stopped.deinit();
        var unknown = try eval(allocator, &stopped, &activation);
        defer unknown.deinit(allocator);
        try std.testing.expect(unknown == .unknown);
    }

    // An index value that is no qualifier ends the attribute, and a pattern
    // still matches the links before it.
    var pattern = try partial.AttributePattern.init(allocator, "m");
    defer pattern.deinit(allocator);
    try pattern.qualString(allocator, "a");
    try activation.addUnknownPattern(&pattern);
    try activation.put("d", .{ .list = .empty });
    var ended = try checker.compile(allocator, &environment, "m['a'][d]['b']");
    defer ended.deinit();
    var unknown = try eval(allocator, &ended, &activation);
    defer unknown.deinit(allocator);
    try std.testing.expect(unknown == .unknown);
    try std.testing.expectEqual(1, unknown.unknown.causes.items.len);
    const cause = unknown.unknown.causes.items[0].trail;
    try std.testing.expectEqualStrings("m", cause.variable);
    try std.testing.expectEqual(1, cause.qualifiers.items.len);
    try std.testing.expectEqualStrings("a", cause.qualifiers.items[0].string);
}

test "a chain over an unknown root gives an error of its indexes before the root" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    const map = try environment.types.mapOf(b.string_type, b.dyn_type);
    try environment.addVarTyped("m", map);
    try environment.addVarTyped("i", b.string_type);

    var activation = Activation.init(allocator);
    defer activation.deinit();
    try activation.addUnknownVariable("m");
    try activation.addUnknownVariable("i");

    for ([_]struct { source: []const u8, err: ?env.EvalError }{
        .{ .source = "m[i][1/0]", .err = null },
        // The indexes of a named root are evaluated to match the patterns.
        .{ .source = "m['a'][1/0]", .err = value.RuntimeError.DivisionByZero },
    }) |case| {
        errdefer std.debug.print("expression: {s}\n", .{case.source});
        var program = try checker.compile(allocator, &environment, case.source);
        defer program.deinit();
        if (case.err) |err| {
            try std.testing.expectError(err, eval(allocator, &program, &activation));
            continue;
        }
        var result = try eval(allocator, &program, &activation);
        defer result.deinit(allocator);
        try std.testing.expect(result == .unknown);
    }
}

test "partial evaluation frees an index target on every exit" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    try environment.addVarTyped("l", try environment.types.listOf(b.int_type));
    try environment.addVarTyped("x", b.dyn_type);
    var activation = try testActivation();
    defer activation.deinit();
    var items = [_]value.Value{.{ .int = 1 }};
    try activation.put("l", .{ .list = .fromOwnedSlice(&items) });

    const Want = union(enum) { unknown, err: env.EvalError };
    const cases = [_]struct { expr: []const u8, want: Want }{
        .{ .expr = "l[x]", .want = .unknown },
        .{ .expr = "l[1 / 0]", .want = .{ .err = value.RuntimeError.DivisionByZero } },
        .{ .expr = "l[dyn([1])]", .want = .{ .err = value.RuntimeError.InvalidIndex } },
    };
    for (cases) |case| {
        var program = try checker.compile(std.testing.allocator, &environment, case.expr);
        defer program.deinit();
        switch (case.want) {
            .unknown => {
                var result = try eval(std.testing.allocator, &program, &activation);
                defer result.deinit(std.testing.allocator);
                try std.testing.expect(result == .unknown);
            },
            .err => |err| try std.testing.expectError(err, eval(std.testing.allocator, &program, &activation)),
        }
    }
}

test "a failing custom operator frees its operands once" {
    const Fail = struct {
        fn overflow(_: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
            return value.RuntimeError.Overflow;
        }
    };
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    _ = try environment.addFunction("@op_add", false, &.{ b.string_type, b.int_type }, b.string_type, Fail.overflow);
    _ = try environment.addFunction("@op_negate", false, &.{b.string_type}, b.string_type, Fail.overflow);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    for ([_][]const u8{ "'amount' + 1", "-'amount'" }) |expr| {
        var program = try checker.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        try std.testing.expectError(value.RuntimeError.Overflow, eval(std.testing.allocator, &program, &activation));
    }
}

test "a list index above the address space is out of range" {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    for ([_][]const u8{ "[1, 2][4294967296]", "[1, 2][dyn(4294967297u)]", "[1, 2][dyn(4294967296.0)]" }) |expr| {
        var program = try checker.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        try std.testing.expectError(value.RuntimeError.InvalidIndex, eval(std.testing.allocator, &program, &activation));
    }
    var program = try checker.compile(std.testing.allocator, &environment, "has(dyn([1, 2])[4294967296])");
    defer program.deinit();
    var result = try eval(std.testing.allocator, &program, &activation);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.bool);
}

/// `[1]` through `stages` comprehensions that each wrap their element in
/// `brackets` lists.
fn appendDeepStages(source: *std.ArrayListUnmanaged(u8), name: []const u8, stages: usize, brackets: usize) !void {
    const allocator = std.testing.allocator;
    try source.appendSlice(allocator, "[1]");
    for (0..stages) |_| {
        try source.print(allocator, ".map({s}, dyn(", .{name});
        try source.appendNTimes(allocator, '[', brackets);
        try source.appendSlice(allocator, name);
        try source.appendNTimes(allocator, ']', brackets);
        try source.appendSlice(allocator, "))");
    }
}

test "a copied value nests at most max_value_depth containers" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();
    var activation = Activation.init(allocator);
    defer activation.deinit();
    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(allocator);

    for ([_][]const u8{ "a", "cel.iterVar(0, 0)" }) |name| {
        for ([_]usize{ 100, 200 }) |size| {
            source.clearRetainingCapacity();
            try appendDeepStages(&source, name, size, size);
            var program = try checker.compile(allocator, &environment, source.items);
            defer program.deinit();
            try std.testing.expectError(value.RuntimeError.Overflow, eval(allocator, &program, &activation));
        }
    }

    source.clearRetainingCapacity();
    try source.appendSlice(allocator, "cel.block([dyn(1)");
    for (0..99) |i| {
        try source.appendSlice(allocator, ", dyn(");
        try source.appendNTimes(allocator, '[', 100);
        try source.print(allocator, "cel.index({d})", .{i});
        try source.appendNTimes(allocator, ']', 100);
        try source.appendSlice(allocator, ")");
    }
    try source.appendSlice(allocator, "], cel.index(99))");
    var program = try checker.compile(allocator, &environment, source.items);
    defer program.deinit();
    try std.testing.expectError(value.RuntimeError.Overflow, eval(allocator, &program, &activation));

    // A variable of the limit's depth is read, and one level more is not.
    try environment.addVarTyped("v", environment.types.builtins.dyn_type);
    var read = try checker.compile(allocator, &environment, "v");
    defer read.deinit();
    var nested: value.Value = .{ .int = 1 };
    defer nested.deinit(allocator);
    for (0..max_value_depth + 1) |level| {
        var list: std.ArrayListUnmanaged(value.Value) = .empty;
        try list.append(allocator, nested);
        nested = .{ .list = list };
        if (level + 1 < max_value_depth) continue;
        try activation.put("v", nested);
        if (level + 1 == max_value_depth) {
            var result = try eval(allocator, &read, &activation);
            result.deinit(allocator);
        } else {
            try std.testing.expectError(value.RuntimeError.Overflow, eval(allocator, &read, &activation));
        }
    }
}

test "no operator, macro or branch absorbs a resource failure" {
    const Fail = struct {
        fn outOfMemory(_: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
            return error.OutOfMemory;
        }
    };
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    const b = environment.types.builtins;
    _ = try environment.addFunction("f", false, &.{}, b.bool_type, Fail.outOfMemory);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    for ([_][]const u8{
        "f() || true",
        "true || f()",
        "f() && false",
        "[1].all(i, f())",
        "[1, 2].exists(i, i == 2 || f())",
        "[1, 2].exists_one(i, f())",
        "[1].exists(i, v, f())",
        "true ? true : f()",
        "false ? f() : true",
    }) |expr| {
        var program = try checker.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        try std.testing.expectError(error.OutOfMemory, evalExhaustive(std.testing.allocator, &program, &activation));
    }

    var program = try checker.compile(std.testing.allocator, &environment, "[1, 2, 3].size() == 3 || true");
    defer program.deinit();
    try std.testing.expectError(error.CostBudgetExceeded, evalWithBudget(std.testing.allocator, &program, &activation, 3));
}

/// The environment and values of the allocation-failure corpus, which reaches
/// each evaluator function and macro.
pub const Corpus = struct {
    environment: env.Env,
    activation: Activation,
    unknown: Activation,

    const Host = struct {
        fn hostClone(allocator: std.mem.Allocator, _: *const anyopaque) std.mem.Allocator.Error!*anyopaque {
            return @ptrCast(try allocator.create(u8));
        }
        fn hostDeinit(allocator: std.mem.Allocator, ptr: *anyopaque) void {
            allocator.destroy(@as(*u8, @ptrCast(ptr)));
        }
        fn eql(_: *const anyopaque, _: *const anyopaque) bool {
            return true;
        }
        fn getField(
            allocator: std.mem.Allocator,
            _: *const anyopaque,
            field: []const u8,
        ) (value.RuntimeError || std.mem.Allocator.Error)!?value.Value {
            if (std.mem.eql(u8, field, "name")) return try value.string(allocator, "host");
            return if (std.mem.eql(u8, field, "size")) .{ .int = 1 } else null;
        }
        const vtable: value.HostValueVTable = .{
            .type_name = "Host",
            .clone = hostClone,
            .deinit = hostDeinit,
            .eql = eql,
            .getField = getField,
        };
    };

    fn concat(allocator: std.mem.Allocator, args: []const value.Value) env.EvalError!value.Value {
        return .{ .string = try std.fmt.allocPrint(allocator, "{s}{d}", .{ args[0].string, args[1].int }) };
    }

    fn not(allocator: std.mem.Allocator, args: []const value.Value) env.EvalError!value.Value {
        return value.string(allocator, args[0].string);
    }

    /// Expressions that evaluate to a value or an unknown.
    pub const expressions = [_][]const u8{
        "[1, 2u, 3.0, true, null, 's', b'b']",
        "!b || -x < 0 && x + 1 - 1 * 1 / 1 % 2 >= 0 && x <= 5 && x > -5 && x != 7",
        "s + s == 'abab' && l + l != [] && x in [1] && 'k' in m && s < 'z' && b'a' + b'a' == b'aa'",
        "s + x + -s",
        "b ? s : s + s",
        "[?optional.of(s), ?optional.none(), s]",
        "{s: l, 'x': [s], ?'o': optional.of(s), ?'n': optional.none()}",
        "{d: d}",
        "[l[0], l[?5].orValue(s), m['k'], m.k, n.k.k, m.?k.orValue(1), optional.of(l)[0].value()]",
        "[optional.of(n).k.value(), optional.none().k.hasValue(), has(n.k.k), has(m.k), has(n['k'].k), has(n.?k.k)]",
        "[l[x], n['k'][s], n[s], optional.of(m)[s].hasValue()]",
        "[a.b.c, a.b.c + s, int, Account, type(1)]",
        "[s.size(), size(l), mark(s), h.size, has(dyn(h).size), dyn(h) == h]",
        "dyn(h).name == s || true",
        "[Color(1), Color('RED'), Color.RED]",
        "cel.bind(v, l, v + v)",
        "cel.block([s, [cel.index(0)]], cel.index(1) + [cel.index(0)])",
        "[s].map(cel.iterVar(0, 0), cel.iterVar(0, 0) + s)",
        "[l.all(i, i == s), l.exists(i, i == s), l.exists_one(i, i == s)]",
        "[m.all(k, k == s), m.exists(k, k == s), m.exists_one(k, k == s)]",
        "[l.all(i, v, v == s), l.exists(i, v, v == s), l.exists_one(i, v, v == s)]",
        "[m.all(k, v, k == s), m.exists(k, v, k == s), m.exists_one(k, v, k == s)]",
        "[l.filter(i, i != s), l.map(i, i + s), l.map(i, i != s, [i]), l.sortBy(i, i + s)]",
        "[m.filter(k, k != s), m.map(k, k + s), m.map(k, k != s, [k])]",
        "[l.transformList(i, v, v + s), l.transformList(i, v, i > 0, [v])]",
        "[l.transformMap(i, v, v + s), l.transformMap(i, v, i > 0, [v])]",
        "[l.transformMapEntry(i, v, {v: [v]}), l.transformMapEntry(i, v, i > 0, {v + s: v})]",
        "[m.transformList(k, v, k + s), m.transformList(k, v, v > 0, [k])]",
        "[m.transformMap(k, v, [k]), m.transformMap(k, v, v > 0, k + s)]",
        "[m.transformMapEntry(k, v, {k + s: [k]}), m.transformMapEntry(k, v, v > 0, {k: s})]",
        "[optional.of(s).optMap(v, v + s), optional.of(s).optFlatMap(v, optional.of(v + s)), optional.none().optMap(v, v)]",
        "[Account{name: s, tags: l}, Account{?name: optional.of(s), ?tags: optional.none()}]",
        "[Account{name: s}.name, Account{}.tags, has(p.name), p.name, p.?tags.orValue([])]",
        "l.map(i, [n.k.k, n['k'][i.size() > 9 ? i : 'k']])",
        "1 / 0 == 0 || [s].exists(i, i == s)",
        "[s].exists(i, 1 / 0 == 0 || i == s)",
    };

    pub fn init() !*Corpus {
        const allocator = std.testing.allocator;
        const self = try allocator.create(Corpus);
        self.* = .{
            .environment = try env.Env.initDefault(allocator),
            .activation = Activation.init(allocator),
            .unknown = Activation.init(allocator),
        };
        const e = &self.environment;
        const b = e.types.builtins;
        e.setEnumMode(.strong);
        try e.addLibrary(@import("../library/list_ext.zig").list_library);
        try e.addLibrary(@import("../library/comprehensions_ext.zig").two_var_comprehensions_library);
        try e.addEnumValue("Color", "RED", 1);
        const account = try e.addMessage("Account");
        try e.addMessageField("Account", "name", b.string_type);
        try e.addProtobufField("Account", "tags", 2, try e.types.listOf(b.string_type), .{ .repeated = .{ .element = .{ .scalar = .string } } });
        const list = try e.types.listOf(b.string_type);
        const int_map = try e.types.mapOf(b.string_type, b.int_type);
        const host = try e.addHostTypeFromVTable(&Host.vtable);
        for ([_]struct { []const u8, types.TypeRef }{
            .{ "x", b.int_type },                                   .{ "b", b.bool_type },       .{ "s", b.string_type },
            .{ "l", list },                                         .{ "m", int_map },           .{ "d", b.string_type },
            .{ "n", try e.types.mapOf(b.string_type, b.dyn_type) }, .{ "a.b.c", b.string_type }, .{ "p", account },
            .{ "h", host },
        }) |variable| try e.addVarTyped(variable[0], variable[1]);
        _ = try e.addFunction("mark", false, &.{b.string_type}, b.string_type, not);
        _ = try e.addFunction("@op_add", false, &.{ b.string_type, b.int_type }, b.string_type, concat);
        _ = try e.addFunction("@op_negate", false, &.{b.string_type}, b.string_type, not);

        for ([_]*Activation{ &self.activation, &self.unknown }) |activation| {
            try activation.put("x", .{ .int = 0 });
            try activation.put("b", .{ .bool = true });
            try activation.putString("s", "k");
            try activation.putString("d", "d");
            try activation.putString("a.b.c", "abc");
            var strings_value = try self.evaluateSource("['k', 'j']");
            defer strings_value.deinit(allocator);
            try activation.put("l", strings_value);
            var map_value = try self.evaluateSource("{'k': 1, 'j': 2}");
            defer map_value.deinit(allocator);
            try activation.put("m", map_value);
            var nested = try self.evaluateSource("{'k': {'k': 'k', 'j': 'j'}}");
            defer nested.deinit(allocator);
            try activation.put("n", nested);
            var message = try self.evaluateSource("Account{name: 'a', tags: ['t']}");
            defer message.deinit(allocator);
            try activation.put("p", message);
            try activation.putOwned("h", value.hostValue(try Host.hostClone(allocator, undefined), &Host.vtable));
        }
        try self.unknown.addUnknownVariable("s");
        var pattern = try partial.AttributePattern.init(allocator, "n");
        defer pattern.deinit(allocator);
        try pattern.qualString(allocator, "k");
        try pattern.qualString(allocator, "j");
        try self.unknown.addUnknownPattern(&pattern);
        return self;
    }

    pub fn deinit(self: *Corpus) void {
        self.activation.deinit();
        self.unknown.deinit();
        self.environment.deinit();
        std.testing.allocator.destroy(self);
    }

    fn evaluateSource(self: *Corpus, source: []const u8) !value.Value {
        var program = try checker.compile(std.testing.allocator, &self.environment, source);
        defer program.deinit();
        var activation = Activation.init(std.testing.allocator);
        defer activation.deinit();
        return eval(std.testing.allocator, &program, &activation);
    }
};

fn evaluateEachWay(allocator: std.mem.Allocator, program: *const compiler_program.Program, activation: *const Activation) !void {
    for ([_]bool{ false, true }) |exhaustive| {
        var result = try evalWithOptions(allocator, program, activation, .{ .exhaustive = exhaustive });
        result.deinit(allocator);
    }
    var tracked = try evalTracked(allocator, program, activation);
    tracked.deinit();
    var scratch = EvalScratch.init(allocator);
    defer scratch.deinit();
    var scratched = try evalWithScratch(&scratch, program, activation);
    scratched.deinit(allocator);
    var tracked_scratch = try evalTrackedWithScratch(&scratch, program, activation);
    tracked_scratch.deinit();
}

test "every allocation failure in evaluation is returned and leaves nothing behind" {
    const corpus = try Corpus.init();
    defer corpus.deinit();
    for (Corpus.expressions) |expr| {
        errdefer std.debug.print("expression: {s}\n", .{expr});
        var program = try checker.compile(std.testing.allocator, &corpus.environment, expr);
        defer program.deinit();
        for ([_]*const Activation{ &corpus.activation, &corpus.unknown }) |activation| {
            try std.testing.checkAllAllocationFailures(std.testing.allocator, evaluateEachWay, .{ &program, activation });
        }
    }
}

fn buildActivation(allocator: std.mem.Allocator, source: value.Value) !void {
    var activation = Activation.init(allocator);
    defer activation.deinit();
    try activation.put("a", source);
    try activation.put("a", source);
    try activation.putString("s", "text");
    try activation.putBytes("y", "bytes");
    try activation.addUnknownVariable("x");
    var pattern = try partial.AttributePattern.init(allocator, "m");
    defer pattern.deinit(allocator);
    try pattern.qualString(allocator, "k");
    try pattern.qualString(allocator, "j");
    try activation.addUnknownPattern(&pattern);
}

test "every allocation failure in an activation is returned and leaves nothing behind" {
    var items = [_]value.Value{.{ .string = @constCast("a") }};
    try std.testing.checkAllAllocationFailures(std.testing.allocator, buildActivation, .{
        value.Value{ .list = .fromOwnedSlice(&items) },
    });
}

/// Calls of each registered library function, by the library that installs it.
const library_calls = [_][]const u8{
    // standard
    "[optional.none(), optional.of('a'), optional.ofNonZeroValue(''), optional.ofNonZeroValue('a')]",
    "[optional.of('a').hasValue(), optional.of('a').value() == 'a', optional.of([1]).or(optional.none()).hasValue()]",
    "[optional.of('a').orValue('b'), optional.none().orValue('b'), optional.none().or(optional.of('c')).value()]",
    "[size('ab'), size([1]), size(b'a'), size({'a': 1}), 'ab'.size(), [1].size(), b'a'.size(), {'a': 1}.size()]",
    "'abc'.startsWith('a') && 'abc'.endsWith('c') && 'abc'.contains('b') && 'abc'.matches('a(b)c')",
    "[base64.encode(b'hello'), base64.decode('aGVsbG8=')]",
    "[base64.encodeUrl(b'hello'), base64.decodeUrl('aGVsbG8'), base64.decodeUrl('_-_-')]",
    "[optional.of('a').hasValue('a'), optional.none().hasValue('a')]",
    "[optional.unwrap([optional.of('a'), optional.none()]), [optional.of(['a'])].unwrapOpt()]",
    "[type(1), dyn(1), duration('1h'), timestamp('2024-01-01T00:00:00Z'), timestamp(1), string(1), string(b'a')]",
    "[string(duration('1s')), string(timestamp(1)), string(1.5), string(true), int('1'), uint('1'), double('1'), bool('true'), bytes('a')]",
    "[timestamp(1).getDate(), timestamp(1).getDayOfMonth(), timestamp(1).getDayOfWeek(), timestamp(1).getDayOfYear()]",
    "[timestamp(1).getFullYear(), timestamp(1).getHours('Europe/London'), timestamp(1).getMilliseconds()]",
    "[timestamp(1).getMinutes(), timestamp(1).getMonth('+01:00'), timestamp(1).getSeconds(), duration('1h').getHours()]",
    // strings
    "['abc'.charAt(1), 'abcb'.indexOf('b'), 'abcb'.indexOf('b', 2), 'abcb'.lastIndexOf('b'), 'abcb'.lastIndexOf('b', 2)]",
    "['aB'.lowerAscii(), 'aB'.upperAscii(), 'aaa'.replace('a', 'bb'), 'aaa'.replace('a', 'bb', 2)]",
    "['a,b,c'.split(','), 'a,b,c'.split(',', 2), 'abc'.split('')]",
    "['abc'.substring(1), 'abc'.substring(1, 2), ' a '.trim(), 'abc'.reverse(), strings.quote('a\"b')]",
    "[['a', 'b'].join(), ['a', 'b'].join(', ')]",
    "'%s %d %f %e %x %X %o %b'.format([{'b': [1, 2u, 3.5, null, true, b'c', duration('1s'), timestamp(1)], 'a': 'x'}, 1, 1.5, 2.5, 'ab', b'ab', 8, 5])",
    "'%.100f'.format([1.5])",
    // math
    "[math.greatest(1, 2), math.greatest([1, 2.5]), math.least(1u, 2), math.least([3, 2])]",
    "[math.ceil(1.5), math.floor(1.5), math.round(1.5), math.trunc(1.5), math.sqrt(4), math.abs(-1), math.sign(-1)]",
    "[math.isNaN(1.5), math.isInf(1.5), math.isFinite(1.5), math.bitAnd(3, 5), math.bitOr(3, 5), math.bitXor(3, 5)]",
    "[math.bitNot(3), math.bitShiftLeft(1, 2), math.bitShiftRight(4, 1)]",
    // protos
    "[proto.hasExt(Account{name: 'a'}, 'name'), proto.getExt(Account{name: 'a'}, 'name') == 'a']",
    // lists
    "[['b', 'a'].sort(), [['a'], [['b']]].flatten(), [[1], [[2]]].flatten(2), ['a', 'b'].slice(0, 1)]",
    "[['a', 'b', 'a'].distinct(), ['a', 'b'].reverse(), ['a'].first(), ['a'].last()]",
    "[list.range(3), lists.range(3), [1, 2].isSorted(), [1, 2].sum(), ['b', 'a'].min(), ['b', 'a'].max()]",
    "[['a', 'b'].indexOf('b'), ['a', 'b'].lastIndexOf('a'), lists.setAtIndex(['a'], 0, 'b')]",
    "[lists.insertAtIndex(['a'], 1, 'b'), lists.removeAtIndex(['a', 'b'], 0), ['a', 'b'].zip(['c', 'd'])]",
    // sets
    "[sets.contains(['a', 'b'], ['a']), sets.equivalent(['a'], ['a']), sets.intersects(['a'], ['b', 'a'])]",
    "[['a', 'b'].hasAll(['a']), ['a'].hasOnly(['a', 'b']), ['a'].hasAny(['b', 'a']), ['a'].hasExactly(['a', 'a'])]",
    // maps
    "{'a': ['x'], 'b': ['y']}.merge({'a': ['z'], 'c': ['w']})",
    // regex
    "['abab'.matches('a(b)'), matches('abab', 'ab'), 'abab'.matches('(?i)' + 'AB'), matches('abab', '^' + 'a')]",
    "['abab'.find('ab'), 'abab'.findAll('ab'), 'abab'.findAll('ab', 1), regex.extract('abab', 'ab')]",
    "[regex.extractAll('abab', 'ab'), regex.replace('abab', 'ab', 'c'), regex.replaceN('abab', 'ab', 'c', 1)]",
    "[regex.extractAll('abab', 'a(b)'), [regex.extract('abab', 'a(b)').value()], [regex.replace('abab', 'a(b)', 'x\\\\1\\\\\\\\', 2)]]",
    // json, hash, jsonpatch
    "[json.unmarshal('{\"a\": [1, \"b\", null]}'), json.marshal({'a': [1, b'x', duration('1s'), timestamp(1)]})]",
    "[json.encode({'a': [1, b'x', 1.5, '<', duration('1.5s'), timestamp(1)]}), json.encode({1: 'a', 'b': 2u, true: null})]",
    "[json.parse('{\"a\": [1.5, \"b\\\\ud800\", {\"c\": null}]}'), json.parseStrict(b'[\"\\\\u0041\", {\"a\": 1, \"b\": 2}]')]",
    "[json.parse('\"a\\\\nb\"', string), json.parse(b'\"aGVsbG8=\"', bytes), json.parse('[\"a\"]', list), json.parse('{\"a\": \"b\"}', map)]",
    "[json.parse('\"1\\\\u0030\"', int), json.parse(b'2', uint), json.parse('1e2', double), json.parse('true', bool)]",
    "[json.parseStrict('\"2024-01-01T00:00:00Z\"', type(timestamp(1))), json.parseStrict(b'\"1h\"', type(duration('1s')))]",
    "[json.parseStrict('null', null_type), json.parse('nope', int), json.parseStrict('{\"a\": 1, \"a\": 2}', map)]",
    "[hash.fnv64a('a'), hash.sha256('a'), hash.md5('a')]",
    "jsonpatch.escapeKey('a/b~c')",
    // format
    "[format.named('uri'), format.dns1123Label().validate('A'), format.byte().validate('aGVsbG8='), format.byte().validate('!')]",
    "[format.dns1123Label(), format.dns1123Subdomain(), format.dns1035Label(), format.qualifiedName()]",
    "[format.dns1123LabelPrefix(), format.dns1123SubdomainPrefix(), format.dns1035LabelPrefix(), format.labelValue()]",
    "[format.uri(), format.uuid(), format.byte(), format.date(), format.datetime()]",
    // network
    // `isIP` of a CIDR is a CEL error, which `||` absorbs.
    "[ip('10.0.0.1'), cidr('10.0.0.0/8'), isIP('::1'), isIP(ip('::1')), isIP(cidr('::/8')) || true, isCIDR('::/8')]",
    "[isCIDR(cidr('::/8')), ip.isCanonical('::1'), string(ip('2001:db8::1')), string(cidr('10.0.0.0/8'))]",
    "[ip('::1').family(), ip('::1').isUnspecified(), ip('::1').isLoopback(), ip('::1').isGlobalUnicast()]",
    "[ip('::1').isLinkLocalMulticast(), ip('::1').isLinkLocalUnicast(), cidr('10.0.0.0/8').containsIP(ip('10.0.0.1'))]",
    "[cidr('10.0.0.0/8').containsIP('10.0.0.1'), cidr('10.0.0.0/8').containsCIDR(cidr('10.1.0.0/16'))]",
    "[cidr('10.0.0.0/8').containsCIDR('10.1.0.0/16'), cidr('10.0.0.1/8').ip(), cidr('10.0.0.1/8').masked()]",
    "cidr('10.0.0.0/8').prefixLength()",
    "cidr('10.0.0.0/8').isMask()",
    // semver
    "[semver('1.2.3-a+b'), semver('v1.2', true), isSemver('1.2.3'), isSemver('v1', true), semver('1.2.3').major()]",
    "[semver('1.2.3').minor(), semver('1.2.3').patch(), semver('1.2.3').isGreaterThan(semver('1.0.0'))]",
    "[semver('1.2.3').isLessThan(semver('1.0.0')), semver('1.2.3').compareTo(semver('1.0.0'))]",
    "string(semver('1.2.3-a+b'))",
    // urls
    "[url('https://h:1/a b?k=%61&j&k=c'), isURL('/a'), url('https://h/a').getScheme(), url('https://h:1/a').getHost()]",
    "[url('https://[::1]/a').getHostname(), url('https://h:1').getPort(), url('https://h/a b').getEscapedPath()]",
    "url('https://h/?k=%61&j&k=c&l=d').getQuery()",
};

fn libraryEnvironment() !env.Env {
    var environment = try env.Env.initDefault(std.testing.allocator);
    errdefer environment.deinit();
    for ([_]env.Library{
        stdlib.standard_library,
        @import("../library/stdlib_ext.zig").string_library,
        @import("../library/stdlib_ext.zig").math_library,
        @import("../library/stdlib_ext.zig").proto_library,
        @import("../library/list_ext.zig").list_library,
        @import("../library/set_ext.zig").set_library,
        @import("../library/maps_ext.zig").maps_library,
        @import("../library/cel_regex.zig").regex_library,
        @import("../library/json_ext.zig").json_library,
        @import("../library/jsonpatch_ext.zig").jsonpatch_library,
        @import("../library/format_ext.zig").format_library,
        @import("../library/hash_ext.zig").hash_library,
        @import("../library/network_ext.zig").library,
        @import("../library/semver_ext.zig").semver_library,
        @import("../library/url_ext.zig").urls_library,
        @import("../library/comprehensions_ext.zig").two_var_comprehensions_library,
    }) |library| try environment.addLibrary(library);
    _ = try environment.addMessage("Account");
    try environment.addMessageField("Account", "name", environment.types.builtins.string_type);
    return environment;
}

fn evaluateLimited(allocator: std.mem.Allocator, program: *const compiler_program.Program, activation: *const Activation) !void {
    for ([_]?u64{ null, 1 << 30 }) |budget| {
        var result = try evalWithOptions(allocator, program, activation, .{ .budget = budget });
        result.deinit(allocator);
    }
}

test "every allocation failure in each library function is returned and leaves nothing behind" {
    var environment = try libraryEnvironment();
    defer environment.deinit();
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    var called: std.AutoHashMapUnmanaged(struct { bool, u32 }, void) = .empty;
    defer called.deinit(std.testing.allocator);
    for (library_calls) |expr| {
        errdefer std.debug.print("expression: {s}\n", .{expr});
        var program = try checker.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        for (program.call_resolution.items) |resolution| switch (resolution) {
            .custom => |resolved| try called.put(std.testing.allocator, .{ false, resolved.ref.index }, {}),
            .several => |several| {
                for (program.candidates.items[several.start..][0..several.len]) |ref| {
                    try called.put(std.testing.allocator, .{ false, ref.index }, {});
                }
                if (several.dynamic) |ref| try called.put(std.testing.allocator, .{ true, ref.index }, {});
            },
            .dynamic => |resolved| try called.put(std.testing.allocator, .{ true, resolved.ref.index }, {}),
            // The evaluator runs these itself.
            .optional_or => |resolved| {
                const implementation: env.FunctionImpl = if (resolved.unwrap) stdlib.evalOptionalOrValue else stdlib.evalOptionalOr;
                for (environment.overloads.items, 0..) |overload, i| {
                    if (overload.implementation == implementation) try called.put(std.testing.allocator, .{ false, @intCast(i) }, {});
                }
            },
            else => {},
        };
        try std.testing.checkAllAllocationFailures(std.testing.allocator, evaluateLimited, .{ &program, &activation });
    }

    // The function table, and not this list, says what there is to call.
    var missing = false;
    for (environment.overloads.items, 0..) |overload, i| {
        if (called.contains(.{ false, @intCast(i) })) continue;
        std.debug.print("no call of {s}\n", .{overload.name});
        missing = true;
    }
    for (environment.dynamic_functions.items, 0..) |function, i| {
        // `cel.re2` comes before these, and cel_regex.zig calls them.
        if (function.rank == .default) continue;
        if (called.contains(.{ true, @intCast(i) })) continue;
        std.debug.print("no call of {s}\n", .{function.name});
        missing = true;
    }
    try std.testing.expect(!missing);
}

/// Fails with `expected`, and in Debug well within the CPU time that the work
/// takes without a limit.
fn expectStopped(
    environment: *env.Env,
    activation: *const Activation,
    source: []const u8,
    options: EvalOptions,
    expected: env.EvalError,
) !void {
    errdefer std.debug.print("expression: {s}\n", .{source[0..@min(source.len, 200)]});
    var program = try checker.compile(std.testing.allocator, environment, source);
    defer program.deinit();
    const start = cpu_time.threadNanoseconds();
    try std.testing.expectError(expected, evalWithOptions(std.testing.allocator, &program, activation, options));
    try std.testing.expect(cpu_time.threadNanoseconds() - start < 2 * std.time.ns_per_s);
}

test "eval-limits-ignore-work-size: a budget counts the bytes that are allocated" {
    var environment = try libraryEnvironment();
    defer environment.deinit();
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "['xxxxxxxxxxxxxxxx']");
    for (0..30) |_| try source.appendSlice(std.testing.allocator, ".map(a, a+a)");
    var program = try checker.compile(std.testing.allocator, &environment, source.items);
    defer program.deinit();

    // Without the limit, the last stage alone allocates 16 GiB.
    const memory = try std.testing.allocator.alloc(u8, 4 << 20);
    defer std.testing.allocator.free(memory);
    var buffer = std.heap.FixedBufferAllocator.init(memory);
    try std.testing.expectError(error.CostBudgetExceeded, evalWithBudget(buffer.allocator(), &program, &activation, 1000));
}

test "eval-limits-ignore-work-size: superlinear work ends at the deadline" {
    const allocator = std.testing.allocator;
    var environment = try libraryEnvironment();
    defer environment.deinit();
    const b = environment.types.builtins;
    var activation = Activation.init(allocator);
    defer activation.deinit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Long text that the pattern never finishes a match in.
    const text = try arena.alloc(u8, 1 << 20);
    @memset(text, 'a');
    try environment.addVarTyped("text", b.string_type);
    try activation.put("text", .{ .string = text });
    // Strings that differ at the end.
    const long = try arena.alloc(value.Value, 40);
    for (long, 0..) |*item, i| {
        const copy = try arena.alloc(u8, 4 << 20);
        @memset(copy, 'a');
        copy[copy.len - 1] = @intCast(i);
        item.* = .{ .string = copy };
    }
    try environment.addVarTyped("long", try environment.types.listOf(b.string_type));
    try activation.put("long", .{ .list = .fromOwnedSlice(long) });
    try environment.addVarTyped("u", try environment.types.listOf(b.int_type));
    try activation.addUnknownVariable("u");

    const deadline: EvalOptions = .{ .deadline_ns = 100 * std.time.ns_per_ms };
    for ([_][]const u8{
        "sets.contains(lists.range(100000), lists.range(100000))",
        "lists.range(100000).distinct().size()",
        "text.matches('(a|a|a|a|a|a|a|a){200}b')",
        "text.findAll('a+b|a').size()",
        "long.distinct().size()",
    }) |source| {
        try expectStopped(&environment, &activation, source, deadline, error.DeadlineExceeded);
    }
    var replaced: std.ArrayListUnmanaged(u8) = .empty;
    try replaced.appendSlice(arena, "'aaaaaaaaaaaaaaaa'");
    for (0..12) |_| try replaced.appendSlice(arena, ".replace('a', 'aaaaaaaa')");
    for ([_][]const u8{ "lists.range(100000000).size()", replaced.items }) |source| {
        try expectStopped(&environment, &activation, source, .{ .budget = 100_000 }, error.CostBudgetExceeded);
    }
}

/// The CPU time of the fastest of three evaluations of `source`, whose last
/// value goes to `result`.
fn timeEval(environment: *env.Env, activation: *const Activation, source: []const u8, result: *value.Value) !u64 {
    const allocator = std.heap.smp_allocator;
    var program = try checker.compile(allocator, environment, source);
    defer program.deinit();
    var fastest: u64 = std.math.maxInt(u64);
    for (0..3) |i| {
        if (i != 0) result.deinit(allocator);
        const start = cpu_time.threadNanoseconds();
        result.* = try eval(allocator, &program, activation);
        fastest = @min(fastest, cpu_time.threadNanoseconds() - start);
    }
    return fastest;
}

/// Times four evaluations that each sort out the duplicates of `count` items
/// or more: unknown causes, URL query keys, JSON object keys and map keys.
/// The keys all collide under `std.hash.Wyhash`.
fn timeSorting(comptime count: usize) ![4]u64 {
    const allocator = std.heap.smp_allocator;
    var environment = try libraryEnvironment();
    defer environment.deinit();
    const b = environment.types.builtins;
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var times: [4]u64 = undefined;
    var result: value.Value = undefined;

    // `u[*]`: each element is its own cause.
    try environment.addVarTyped("u", try environment.types.listOf(b.int_type));
    var pattern = try partial.AttributePattern.init(std.testing.allocator, "u");
    defer pattern.deinit(std.testing.allocator);
    try pattern.wildcard(std.testing.allocator);
    try activation.addUnknownPattern(&pattern);
    times[0] = try timeEval(&environment, &activation, std.fmt.comptimePrint("lists.range({d}).all(k, u[k] == 1)", .{count}), &result);
    try std.testing.expectEqual(count, result.unknown.causes.items.len);
    result.deinit(allocator);

    // Keys that collide: a first half of the second secret of the hash zeroes
    // what the next eight bytes are mixed into.
    const secret: u64 = 0xe7037ed1a0b428db;
    var query: std.ArrayListUnmanaged(u8) = .empty;
    try query.appendSlice(arena, "https://h/?");
    var seen: ?u64 = null;
    for (0..count) |i| {
        var key: [32]u8 = @splat('x');
        std.mem.writeInt(u64, key[0..8], secret, .little);
        _ = try std.fmt.bufPrint(key[8..16], "{d:0>8}", .{i});
        const hash = std.hash.Wyhash.hash(0, &key);
        try std.testing.expectEqual(seen orelse hash, hash);
        seen = hash;
        for (key) |byte| try query.print(arena, "%{X:0>2}", .{byte});
        try query.appendSlice(arena, "=v&");
    }
    try environment.addVarTyped("s", b.string_type);
    try activation.put("s", .{ .string = query.items });
    times[1] = try timeEval(&environment, &activation, "url(s).getQuery().size()", &result);
    try std.testing.expectEqual(@as(i64, count), result.int);

    // The same for a JSON object, whose keys must be text: a first block whose
    // hash state is printable, and that state as the next eight bytes.
    const primary: u64 = 0xa0761d6478bd642f;
    const mix = struct {
        fn mix(a: u64, c: u64) u64 {
            const product = @as(u128, a) *% c;
            return @as(u64, @truncate(product)) ^ @as(u64, @truncate(product >> 64));
        }
    }.mix;
    var block: [16]u8 = @splat('x');
    var state: [8]u8 = undefined;
    for (0..1 << 30) |attempt| {
        _ = try std.fmt.bufPrint(block[0..8], "{d:0>8}", .{attempt});
        std.mem.writeInt(u64, &state, mix(
            std.mem.readInt(u64, block[0..8], .little) ^ secret,
            std.mem.readInt(u64, block[8..16], .little) ^ mix(primary, secret),
        ), .little);
        for (state) |byte| {
            if (byte < 0x20 or byte > 0x7e or byte == '"' or byte == '\\') break;
        } else break;
    }
    var object: std.ArrayListUnmanaged(u8) = .empty;
    try object.append(arena, '{');
    seen = null;
    const members = 2 * count;
    for (0..members) |i| {
        var key: [48]u8 = @splat('x');
        key[0..16].* = block;
        _ = try std.fmt.bufPrint(key[16..24], "{d:0>8}", .{i});
        key[24..32].* = state;
        const hash = std.hash.Wyhash.hash(0, &key);
        try std.testing.expectEqual(seen orelse hash, hash);
        seen = hash;
        try object.print(arena, "{s}\"{s}\":1", .{ if (i == 0) "" else ",", &key });
    }
    try object.append(arena, '}');
    try activation.put("s", .{ .string = object.items });
    times[2] = try timeEval(&environment, &activation, "size(json.unmarshal(s))", &result);
    try std.testing.expectEqual(@as(i64, members), result.int);

    const entries = try arena.alloc(value.MapEntry, count * 2);
    for (entries, 0..) |*entry, i| entry.* = .{
        .key = .{ .int = @intCast(entries.len - i) },
        .value = .{ .int = 0 },
    };
    try environment.addVarTyped("m", try environment.types.mapOf(b.int_type, b.int_type));
    try activation.put("m", .{ .map = .fromOwnedSlice(entries) });
    times[3] = try timeEval(&environment, &activation, "'%s'.format([m]).startsWith('{1: 0, 10: 0, ')", &result);
    try std.testing.expect(result.bool);
    return times;
}

test "eval-limits-ignore-work-size: duplicate unknowns, keys and map keys are sorted out" {
    const small = try timeSorting(4_000);
    const large = try timeSorting(16_000);
    // Four times the items: about 4 times the time when sorted out, and 16
    // times when each item is compared with every other one.
    for (small, large) |few, many| try std.testing.expect(many < 10 * few);
}

test "eval-limits-ignore-work-size: every entry point has the limits" {
    const allocator = std.testing.allocator;
    var environment = try libraryEnvironment();
    defer environment.deinit();
    var activation = Activation.init(allocator);
    defer activation.deinit();
    var program = try checker.compile(allocator, &environment, "lists.range(1000).map(i, i).size()");
    defer program.deinit();
    const small: EvalOptions = .{ .budget = 10 };
    const enough: EvalOptions = .{ .budget = 100_000 };
    var scratch = EvalScratch.init(allocator);
    defer scratch.deinit();

    try std.testing.expectError(error.CostBudgetExceeded, evalWithOptions(allocator, &program, &activation, small));
    try std.testing.expectError(error.CostBudgetExceeded, evalWithScratchOptions(&scratch, &program, &activation, small));
    try std.testing.expectError(error.CostBudgetExceeded, evalBorrowedWithScratchOptions(&scratch, &program, &activation, small));
    try std.testing.expectError(error.CostBudgetExceeded, evalTrackedWithOptions(allocator, &program, &activation, small));
    try std.testing.expectError(error.CostBudgetExceeded, evalTrackedWithScratchOptions(&scratch, &program, &activation, small));
    const residual = @import("residual.zig");
    try std.testing.expectError(error.CostBudgetExceeded, residual.partialEvaluateWithOptions(allocator, &program, &activation, small));

    try std.testing.expectEqual(1000, (try evalWithScratchOptions(&scratch, &program, &activation, enough)).int);
    try std.testing.expectEqual(1000, (try evalBorrowedWithScratchOptions(&scratch, &program, &activation, enough)).int);
    var tracked = try evalTrackedWithScratchOptions(&scratch, &program, &activation, enough);
    tracked.deinit();
    var partly = try residual.partialEvaluateWithOptions(allocator, &program, &activation, enough);
    defer partly.deinit();
    try std.testing.expectEqualStrings("1000", partly.residual);
}

test "every entry point reports its cost and ends when it is cancelled" {
    const allocator = std.testing.allocator;
    var environment = try libraryEnvironment();
    defer environment.deinit();
    var activation = Activation.init(allocator);
    defer activation.deinit();
    var program = try checker.compile(allocator, &environment, "lists.range(1000).map(i, i).size()");
    defer program.deinit();
    var scratch = EvalScratch.init(allocator);
    defer scratch.deinit();
    const residual = @import("residual.zig");

    var cancel: std.atomic.Value(bool) = .init(false);
    var cost: u64 = 0;
    const counted: EvalOptions = .{ .cost = &cost, .cancel = &cancel };

    try std.testing.expectEqual(1000, (try evalWithOptions(allocator, &program, &activation, counted)).int);
    const units = cost;
    // At least one unit for each node that the macro evaluates.
    try std.testing.expect(units > 1000);
    // The same units pass as the budget, and one less does not.
    _ = try evalWithBudget(allocator, &program, &activation, units);
    cost = 0;
    try std.testing.expectError(error.CostBudgetExceeded, evalWithOptions(allocator, &program, &activation, .{ .budget = units / 2, .cost = &cost }));
    try std.testing.expect(cost > units / 2 and cost <= units);

    for ([_]bool{ false, true }) |cancelled| {
        cancel.store(cancelled, .monotonic);
        inline for (0..6) |entry| {
            cost = 0;
            const outcome: env.EvalError!void = switch (entry) {
                0 => if (evalWithOptions(allocator, &program, &activation, counted)) |_| {} else |err| err,
                1 => if (evalWithScratchOptions(&scratch, &program, &activation, counted)) |_| {} else |err| err,
                2 => if (evalBorrowedWithScratchOptions(&scratch, &program, &activation, counted)) |_| {} else |err| err,
                3 => if (evalTrackedWithOptions(allocator, &program, &activation, counted)) |result| {
                    var tracked = result;
                    tracked.deinit();
                } else |err| err,
                4 => if (evalTrackedWithScratchOptions(&scratch, &program, &activation, counted)) |result| {
                    var tracked = result;
                    tracked.deinit();
                } else |err| err,
                else => if (residual.partialEvaluateWithOptions(allocator, &program, &activation, counted)) |result| {
                    var partly = result;
                    partly.deinit();
                } else |err| err,
            };
            if (cancelled) {
                try std.testing.expectError(error.Cancelled, outcome);
                // The first node already sees the flag.
                try std.testing.expectEqual(1, cost);
            } else {
                try outcome;
                try std.testing.expect(cost >= units);
            }
        }
    }
}

test "a flag that is set during an evaluation ends it, and nothing absorbs that" {
    const Host = struct {
        var cancel: std.atomic.Value(bool) = .init(false);
        fn stop(_: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
            cancel.store(true, .monotonic);
            return .{ .bool = false };
        }
    };
    const allocator = std.testing.allocator;
    var environment = try libraryEnvironment();
    defer environment.deinit();
    _ = try environment.addFunction("stop", false, &.{}, environment.types.builtins.bool_type, Host.stop);
    var activation = Activation.init(allocator);
    defer activation.deinit();

    for ([_][]const u8{
        "stop() || lists.range(1000).all(i, i >= 0) || true",
        "[1].all(i, stop() || lists.range(1000).size() > 0) || true",
    }) |source| {
        Host.cancel.store(false, .monotonic);
        var program = try checker.compile(allocator, &environment, source);
        defer program.deinit();
        try std.testing.expectError(error.Cancelled, evalWithOptions(allocator, &program, &activation, .{ .cancel = &Host.cancel }));
    }
}

test "eval-limits-ignore-work-size: a captured value is charged at each node" {
    const allocator = std.testing.allocator;
    var environment = try libraryEnvironment();
    defer environment.deinit();
    try environment.addVarTyped("s", environment.types.builtins.string_type);
    var activation = Activation.init(allocator);
    defer activation.deinit();
    const text: [8 << 10]u8 = @splat('a');
    try activation.putString("s", &text);
    // The value of `s` is captured at each of the eight nodes.
    var program = try checker.compile(allocator, &environment, "dyn(dyn(dyn(dyn(dyn(dyn(dyn(s)))))))");
    defer program.deinit();
    const budget: EvalOptions = .{ .budget = 100 };
    var plain = try evalWithOptions(allocator, &program, &activation, budget);
    plain.deinit(allocator);
    try std.testing.expectError(error.CostBudgetExceeded, evalTrackedWithOptions(allocator, &program, &activation, budget));
}

test "eval-limits-ignore-work-size: a host function charges, and its limit is the result" {
    const allocator = std.testing.allocator;
    const Host = struct {
        /// Turns the refused charge into a value.
        fn work(working: std.mem.Allocator, _: []const value.Value) env.EvalError!value.Value {
            limits.charge(working, 16_000) catch return .{ .bool = true };
            return .{ .bool = false };
        }
    };
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();
    _ = try environment.addFunction("work", false, &.{}, environment.types.builtins.bool_type, Host.work);
    var activation = Activation.init(allocator);
    defer activation.deinit();
    var program = try checker.compile(allocator, &environment, "work() || true");
    defer program.deinit();

    try std.testing.expectError(error.CostBudgetExceeded, evalWithBudget(allocator, &program, &activation, 999));
    const result = try evalWithBudget(allocator, &program, &activation, 2000);
    try std.testing.expect(result.bool);
}

test "eval-limits-ignore-work-size: a named time zone costs a read of its file" {
    const allocator = std.testing.allocator;
    var environment = try libraryEnvironment();
    defer environment.deinit();
    var activation = Activation.init(allocator);
    defer activation.deinit();
    for ([_]struct { []const u8, bool }{
        .{ "timestamp(0).getHours('Europe/London')", false },
        .{ "timestamp(0).getDayOfWeek('Europe/London')", false },
        .{ "timestamp(0).getHours('+01:00')", true },
    }) |case| {
        var program = try checker.compile(allocator, &environment, case[0]);
        defer program.deinit();
        const result = evalWithBudget(allocator, &program, &activation, 10);
        if (case[1]) {
            _ = try result;
        } else {
            try std.testing.expectError(error.CostBudgetExceeded, result);
        }
    }
}

test "cel.block scopes: the innermost block, outer names, and no forward reference" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();
    var activation = Activation.init(allocator);
    defer activation.deinit();

    const cases = [_]struct { source: []const u8, expected: i64 }{
        .{ .source = "cel.block([1, 2], cel.index(1))", .expected = 2 },
        .{ .source = "cel.block([1], cel.block([2], cel.index(0)))", .expected = 2 },
        .{ .source = "cel.block([1], cel.block([2], cel.index(0)) * 10 + cel.index(0))", .expected = 21 },
        .{ .source = "cel.block([1, cel.block([5, cel.index(0)], cel.index(1)), cel.index(1)], cel.index(2))", .expected = 5 },
        .{ .source = "cel.block([3], [1].map(cel.iterVar(0, 0), cel.iterVar(0, 0) + cel.index(0))[0])", .expected = 4 },
    };
    for (cases) |case| {
        var program = try checker.compile(allocator, &environment, case.source);
        defer program.deinit();
        var result = try eval(allocator, &program, &activation);
        defer result.deinit(allocator);
        try std.testing.expectEqual(case.expected, result.int);
    }
    for ([_][]const u8{
        "cel.block([cel.index(0)], 1)",
        "cel.block([cel.index(1), 1], 1)",
        "cel.block([1], cel.block([cel.index(0)], 1))",
        "cel.block([1], cel.index(1))",
        "cel.block([1], cel.block([], cel.index(0)))",
        "[cel.block([1], 1), cel.index(0)]",
    }) |source| {
        try std.testing.expectError(error.InvalidCall, checker.compile(allocator, &environment, source));
    }
}

/// The CPU time of the fastest of three checks and of three evaluations of
/// a block of `slots` slots that each read a variable.
fn timeBlock(environment: *env.Env, activation: *const Activation, slots: usize) ![2]u64 {
    const allocator = std.heap.smp_allocator;
    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, "cel.block([x");
    for (1..slots) |_| try source.appendSlice(allocator, ", x");
    try source.appendSlice(allocator, "], cel.index(0))");

    var best: [2]u64 = @splat(std.math.maxInt(u64));
    for (0..3) |_| {
        const start = cpu_time.threadNanoseconds();
        var program = try checker.compile(allocator, environment, source.items);
        defer program.deinit();
        const checked = cpu_time.threadNanoseconds();
        var result = try eval(allocator, &program, activation);
        result.deinit(allocator);
        best[0] = @min(best[0], checked - start);
        best[1] = @min(best[1], cpu_time.threadNanoseconds() - checked);
    }
    return best;
}

test "a block of many slots is checked and evaluated in linear time" {
    const allocator = std.testing.allocator;
    var environment = try env.Env.initDefault(allocator);
    defer environment.deinit();
    try environment.addVarTyped("x", environment.types.builtins.int_type);
    var activation = Activation.init(allocator);
    defer activation.deinit();
    try activation.put("x", .{ .int = 1 });

    const small = try timeBlock(&environment, &activation, 4_000);
    const large = try timeBlock(&environment, &activation, 16_000);
    // Four times the slots: about 4 times the time when linear, 16 when not.
    try std.testing.expect(large[0] < 10 * small[0]);
    try std.testing.expect(large[1] < 10 * small[1]);
}

test "an unknown pattern applies to a dotted variable" {
    const allocator = std.testing.allocator;
    const Qualified = enum { none, c, wildcard };
    // The names of `a` and `a.b` as the environment declares them, and what an
    // expression writes before `a`.
    const Scoping = struct { container: ?[]const u8, a: []const u8, ab: []const u8, dot: []const u8 };
    for ([_]Scoping{
        .{ .container = null, .a = "a", .ab = "a.b", .dot = "" },
        .{ .container = "ns", .a = "ns.a", .ab = "ns.a.b", .dot = "" },
        .{ .container = "ns", .a = "a", .ab = "a.b", .dot = "." },
    }) |scoping| {
        for ([_]bool{ false, true }) |declares_a| {
            for ([_]bool{ false, true }) |has_value| {
                var environment = try env.Env.initDefault(allocator);
                defer environment.deinit();
                if (scoping.container) |container| try environment.setContainer(container);
                const map = try environment.types.mapOf(environment.types.builtins.string_type, environment.types.builtins.int_type);
                if (declares_a) try environment.addVarTyped(scoping.a, try environment.types.mapOf(environment.types.builtins.string_type, map));
                try environment.addVarTyped(scoping.ab, map);

                for ([_]Qualified{ .none, .c, .wildcard }) |qualified| {
                    var activation = Activation.init(allocator);
                    defer activation.deinit();
                    var pattern = try partial.AttributePattern.init(allocator, scoping.ab);
                    defer pattern.deinit(allocator);
                    switch (qualified) {
                        .none => {},
                        .c => try pattern.qualString(allocator, "c"),
                        .wildcard => try pattern.wildcard(allocator),
                    }
                    try activation.addUnknownPattern(&pattern);
                    if (declares_a) try activation.put(scoping.a, .{ .map = .empty });
                    if (has_value) try activation.put(scoping.ab, .{ .map = .empty });

                    for ([_]struct { open: []const u8, path: []const u8, close: []const u8, trail: usize }{
                        .{ .open = "", .path = "a.b", .close = "", .trail = 0 },
                        .{ .open = "", .path = "a.b['c']", .close = "", .trail = 1 },
                        .{ .open = "", .path = "a.b.c", .close = "", .trail = 1 },
                        .{ .open = "", .path = "a.b.?c", .close = "", .trail = 1 },
                        .{ .open = "has(", .path = "a.b.c", .close = ")", .trail = 1 },
                    }) |case| {
                        var buffer: [32]u8 = undefined;
                        const source = try std.fmt.bufPrint(&buffer, "{s}{s}{s}{s}", .{ case.open, scoping.dot, case.path, case.close });
                        errdefer std.debug.print("{s} declares a: {} value: {} pattern: {t}\n", .{ source, declares_a, has_value, qualified });
                        var program = try checker.compile(allocator, &environment, source);
                        defer program.deinit();
                        var result = try eval(allocator, &program, &activation);
                        defer result.deinit(allocator);
                        try std.testing.expectEqual(1, result.unknown.causes.items.len);
                        const trail = result.unknown.causes.items[0].trail;
                        try std.testing.expectEqualStrings(scoping.ab, trail.variable);
                        try std.testing.expectEqual(if (qualified == .none) 0 else case.trail, trail.qualifiers.items.len);

                        var residual = try @import("residual.zig").partialEvaluate(allocator, &program, &activation);
                        defer residual.deinit();
                        const written = try @import("../parse/unparse.zig").unparse(allocator, &program.ast);
                        defer allocator.free(written);
                        try std.testing.expectEqualStrings(written, residual.residual);
                    }

                    // `has(a.b)` asks for the field `b` of `a`.
                    var buffer: [32]u8 = undefined;
                    const presence = try std.fmt.bufPrint(&buffer, "has({s}a.b)", .{scoping.dot});
                    if (!declares_a) {
                        try std.testing.expectError(error.UndefinedIdentifier, checker.compile(allocator, &environment, presence));
                        continue;
                    }
                    var program = try checker.compile(allocator, &environment, presence);
                    defer program.deinit();
                    var result = try eval(allocator, &program, &activation);
                    defer result.deinit(allocator);
                    try std.testing.expect(!result.bool);
                }
            }
        }
    }
}

test {
    _ = @import("../meaning_test.zig");
}
