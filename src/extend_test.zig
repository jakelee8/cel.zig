//! What a child environment finds of the declarations that its parent gets
//! after `extend`, whose types the parent's table numbers.

const std = @import("std");
const cel = @import("cel.zig");
const schema = @import("env/schema.zig");

const gpa = std.testing.allocator;
const protobuf = cel.library.protobuf;
const value = cel.value;

fn stub(_: std.mem.Allocator, _: []const cel.Value) cel.env.EvalError!cel.Value {
    return .{ .int = 1 };
}

fn emptyList(_: std.mem.Allocator, _: []const cel.Value) cel.env.EvalError!cel.Value {
    return .{ .list = .empty };
}

fn oneAndAHalf(allocator: std.mem.Allocator, _: []const cel.Value) cel.env.EvalError!cel.Value {
    var out: cel.Value = .{ .list = .empty };
    errdefer out.deinit(allocator);
    try out.list.append(allocator, .{ .double = 1.5 });
    return out;
}

fn firstItem(allocator: std.mem.Allocator, args: []const cel.Value) cel.env.EvalError!cel.Value {
    return args[0].list.items[0].clone(allocator);
}

fn doubled(allocator: std.mem.Allocator, args: []const cel.Value) cel.env.EvalError!cel.Value {
    var out: cel.Value = .{ .list = .empty };
    errdefer out.deinit(allocator);
    for (args[0].list.items) |item| try out.list.append(allocator, .{ .double = item.double * 2 });
    return out;
}

fn expectTrueWith(program: *const cel.Program, activation: *const cel.Activation) !void {
    var result = try cel.evaluate(gpa, program, activation, .{});
    defer result.deinit(gpa);
    try std.testing.expect(result.bool);
}

fn expectTrue(environment: *cel.Env, source: []const u8, activation: *const cel.Activation) !void {
    var program = cel.compile(gpa, environment, source) catch |err| {
        std.debug.print("{s}\n", .{source});
        return err;
    };
    defer program.deinit();
    try expectTrueWith(&program, activation);
}

fn expectCompileError(expected: anyerror, environment: *cel.Env, source: []const u8) !void {
    if (cel.compile(gpa, environment, source)) |compiled| {
        var program = compiled;
        program.deinit();
        std.debug.print("compiled: {s}\n", .{source});
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(expected, err);
}

fn compileInParent(parent: *cel.Env) !void {
    var program = try cel.compile(gpa, parent, "1");
    program.deinit();
}

/// Types of the child's own, which take the numbers that the parent's next
/// types take.
fn addOwnTypes(child: *cel.Env) !void {
    for ([_][]const u8{ "own.A", "own.B", "own.C", "own.D", "own.E", "own.F" }) |name| _ = try child.addHostType(name);
}

test "a child compiles what the standard library of its parent declares after extend" {
    for ([_]bool{ false, true }) |own| {
        var parent = try cel.Env.init(gpa, &.{});
        defer parent.deinit();
        var child = try parent.extend(gpa);
        defer child.deinit();
        if (own) try addOwnTypes(&child);
        try compileInParent(&parent);
        var activation = cel.Activation.init(gpa);
        defer activation.deinit();
        try expectTrue(&child, "optional.of(1).hasValue() && optional.of(2).value() + 1 == 3", &activation);
    }
}

test "libraries with types in parent and child, in each order with compile and extend" {
    const cases = [_]struct { library: cel.Library, source: []const u8 }{
        .{ .library = cel.lists, .source = "lists.range(3) == [0, 1, 2] && [[1], [2]].flatten().first().value() + 1 == 2" },
        .{ .library = cel.regex, .source = "regex.extract('ab', 'a').value() == 'a' && 'aa'.findAll('a') == ['a', 'a']" },
        .{ .library = cel.format, .source = "!format.dns1123Label().validate('a').hasValue() && format.named('uri').hasValue()" },
        .{ .library = cel.network, .source = "ip('1.2.3.4').family() == 4 && cidr('10.0.0.0/8').containsIP(ip('10.1.1.1'))" },
        .{ .library = cel.semver, .source = "semver('1.2.3').major() == 1 && isSemver('1.0.0')" },
        .{ .library = cel.urls, .source = "url('https://a.example/p').getScheme() == 'https'" },
    };
    const Step = enum { extend, install, compile };
    const orders = [_][3]Step{
        .{ .extend, .install, .compile }, .{ .extend, .compile, .install },
        .{ .install, .extend, .compile }, .{ .install, .compile, .extend },
        .{ .compile, .extend, .install }, .{ .compile, .install, .extend },
    };
    for (cases) |case| {
        for (orders) |order| {
            for ([_]bool{ false, true }) |own| {
                for ([_]bool{ false, true }) |install_in_child| {
                    var parent = try cel.Env.init(gpa, &.{});
                    defer parent.deinit();
                    var child: ?cel.Env = null;
                    defer if (child) |*made| made.deinit();
                    for (order) |step| switch (step) {
                        .extend => {
                            child = try parent.extend(gpa);
                            if (own) try addOwnTypes(&child.?);
                        },
                        .install => try parent.addLibrary(case.library),
                        .compile => try compileInParent(&parent),
                    };
                    if (install_in_child) try child.?.addLibrary(case.library);
                    var activation = cel.Activation.init(gpa);
                    defer activation.deinit();
                    try expectTrue(&child.?, case.source, &activation);
                    try expectTrue(&parent, case.source, &activation);
                }
            }
        }
    }
}

/// What the child holds before the parent's late declaration of `list(double)`.
const Before = enum {
    nothing,
    /// The same type, which the child made for itself.
    same_type,
    /// Other types, at the numbers that the parent's new ones take.
    other_types,

    fn apply(self: Before, child: *cel.Env) !void {
        switch (self) {
            .nothing => {},
            .same_type => _ = try child.types.listOf(child.types.builtins.double_type),
            .other_types => try addOwnTypes(child),
        }
    }
};

test "a late variable, constant and overload of the parent" {
    for (std.enums.values(Before)) |before| {
        var parent = try cel.Env.init(gpa, &.{});
        defer parent.deinit();
        try compileInParent(&parent);
        var child = try parent.extend(gpa);
        defer child.deinit();
        var grandchild = try child.extend(gpa);
        defer grandchild.deinit();
        try before.apply(&child);

        const t = parent.types.builtins;
        const list_double = try parent.types.listOf(t.double_type);
        try parent.addVarTyped("v", list_double);
        try parent.addVarTyped("w", try parent.types.wrapperOf(t.uint_type));
        try parent.addConst("k", list_double, .{ .list = .empty });
        _ = try parent.addFunction("twice", false, &.{list_double}, list_double, doubled);
        _ = try parent.addFunction("made", false, &.{t.double_type}, list_double, oneAndAHalf);
        const param = try parent.types.typeParamOf("T");
        _ = try parent.addFunction("head", false, &.{try parent.types.listOf(param)}, param, firstItem);
        _ = try parent.addBinaryOperator(.add, t.bool_type, t.bool_type, list_double, oneAndAHalf);
        _ = try parent.addUnaryOperator(.negate, t.string_type, list_double, oneAndAHalf);

        var activation = cel.Activation.init(gpa);
        defer activation.deinit();
        var one: cel.Value = .{ .list = .empty };
        defer one.deinit(gpa);
        try one.list.append(gpa, .{ .double = 1.5 });
        try activation.put("v", one);
        try activation.put("w", .{ .uint = 3 });

        for ([_]*cel.Env{ &child, &grandchild, &parent }) |environment| {
            try expectTrue(environment, "v == [1.5] && v[0] + 1.0 == 2.5 && w + 1u == 4u", &activation);
            try expectTrue(environment, "k == [] && twice(k) == []", &activation);
            try expectTrue(environment, "twice(v)[0] == 3.0 && made(0.0)[0] + 1.0 == 2.5", &activation);
            try expectTrue(environment, "head(['a']) == 'a' && head([1]) + 1 == 2", &activation);
            try expectTrue(environment, "(true + false)[0] + 1.0 == 2.5 && (-'x')[0] + 1.0 == 2.5", &activation);
            for ([_][]const u8{ "v[0] + 1", "k[0] + 1", "twice(v)[0] + 1", "(true + false)[0] + 1" }) |wrong| {
                try expectCompileError(error.InvalidBinaryOperand, environment, wrong);
            }

            var unchecked = try cel.compileUnchecked(gpa, environment, "made(0.0) == (true + false) && (-'x') == v");
            defer unchecked.deinit();
            try expectTrueWith(&unchecked, &activation);
        }

        // A lookup of a host gives a type of the environment that is asked.
        try std.testing.expectEqual(child.types.builtins.double_type, child.types.spec(child.lookupVar("v").?).list);
        try std.testing.expectEqual(child.types.builtins.double_type, child.types.spec(child.lookupConst("k").?.ty).list);
        // And a struct context reads the late type to make its `uint`.
        var program = try cel.compile(gpa, &child, "w == 7u");
        defer program.deinit();
        var result = try program.evaluate(gpa, .{ .w = @as(u64, 7) }, .{});
        defer result.deinit(gpa);
        try std.testing.expect(result.bool);
    }
}

test "a late overload with a type deeper than the limit on derived types" {
    var parent = try cel.Env.init(gpa, &.{});
    defer parent.deinit();
    try compileInParent(&parent);
    var child = try parent.extend(gpa);
    defer child.deinit();
    try addOwnTypes(&child);

    var deep = parent.types.builtins.int_type;
    for (0..300) |_| deep = try parent.types.listOf(deep);
    _ = try parent.addFunction("deep", false, &.{}, deep, emptyList);
    _ = try parent.addFunction("take", false, &.{deep}, parent.types.builtins.int_type, stub);
    try parent.addVarTyped("d", deep);

    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try activation.put("d", .{ .list = .empty });
    try expectTrue(&child, "take(deep()) == 1 && take(d) == 1", &activation);
    var program = try cel.compile(gpa, &child, "deep()");
    defer program.deinit();
    var spec = program.typeSpec(program.result_type);
    var depth: usize = 0;
    while (spec == .list) : (depth += 1) spec = program.typeSpec(spec.list);
    try std.testing.expectEqual(@as(usize, 300), depth);
}

/// Field 2 `b`, a repeated double with 1.5, and field 3 `e`, an enum with 1.
const wire = [_]u8{ 0x11, 0, 0, 0, 0, 0, 0, 0xf8, 0x3f, 0x18, 0x01 };

fn addLateFields(parent: *cel.Env) !void {
    const list_double = try parent.types.listOf(parent.types.builtins.double_type);
    try parent.addProtobufField("acme.M", "b", 2, list_double, .{ .repeated = .{ .element = .{ .scalar = .double } } });
    const late_enum = try parent.addEnum("acme.Late");
    try parent.addEnumValue("acme.Late", "ONE", 1);
    try parent.addProtobufField("acme.M", "e", 3, late_enum, .{ .singular = .{ .scalar = .enum_value } });
}

test "late message fields and enums of the parent" {
    for (std.enums.values(Before)) |before| {
        var parent = try cel.Env.init(gpa, &.{});
        defer parent.deinit();
        parent.setEnumMode(.strong);
        try parent.addMessageField("acme.M", "a", parent.types.builtins.int_type);
        try compileInParent(&parent);
        var child = try parent.extend(gpa);
        defer child.deinit();
        try before.apply(&child);
        var activation = cel.Activation.init(gpa);
        defer activation.deinit();

        var earlier = try cel.compile(gpa, &child, "acme.M{a: 1}.a == 1");
        defer earlier.deinit();
        try addLateFields(&parent);
        try expectTrueWith(&earlier, &activation);

        const sources = [_][]const u8{
            "acme.M{a: 1, b: [1.5]}.b == [1.5] && acme.M{}.b == [] && acme.M{b: [1.5]}.b[0] + 1.0 == 2.5",
            "acme.M{e: acme.Late.ONE}.e == acme.Late.ONE && acme.M{}.e == acme.Late(0) && acme.Late(1) == acme.Late.ONE",
        };
        for (sources) |source| {
            var unchecked = try cel.compileUnchecked(gpa, &child, source);
            defer unchecked.deinit();
            try expectTrueWith(&unchecked, &activation);
        }
        // An evaluation and a decoding add no type.
        const held = child.types.items.items.len;
        var decoded = try protobuf.decodeMessage(gpa, &child, "acme.M", &wire);
        defer decoded.deinit(gpa);
        try std.testing.expectEqual(held, child.types.items.items.len);
        try std.testing.expectEqual(@as(f64, 1.5), decoded.message.fields.items[0].value.list.items[0].double);
        try std.testing.expectEqualStrings("acme.Late", decoded.message.fields.items[1].value.enum_value.type_name);

        for (sources) |source| try expectTrue(&child, source, &activation);
        try expectCompileError(error.InvalidBinaryOperand, &child, "acme.M{}.b[0] + 1");

        // The host helpers find the table of a late field, and take a field
        // that the host made as one of the environment that it passes.
        const late = child.lookupMessage("acme.M").?.lookupField("e").?;
        try std.testing.expectError(error.TypeMismatch, protobuf.coerceFieldValue(gpa, &child, late, .{ .int = 1 }));
        var zero = try protobuf.defaultFieldValue(gpa, &child, late);
        defer zero.deinit(gpa);
        try std.testing.expectEqualStrings("acme.Late", zero.enum_value.type_name);

        var name = "own".*;
        const made: schema.FieldDecl = .{
            .name = &name,
            .number = 1,
            .ty = try child.addEnum("own.Enum"),
            .encoding = .{ .singular = .{ .scalar = .enum_value } },
            .presence = .explicit,
        };
        var own = try protobuf.defaultFieldValue(gpa, &child, &made);
        defer own.deinit(gpa);
        try std.testing.expectEqualStrings("own.Enum", own.enum_value.type_name);
        try std.testing.expectError(error.TypeMismatch, protobuf.coerceFieldValue(gpa, &child, &made, .{ .int = 1 }));

        // A message that the child extends after the late fields has them.
        try child.addMessageField("acme.M", "c", child.types.builtins.int_type);
        try expectTrue(&child, "acme.M{b: [1.5], c: 1}.b[0] + 1.0 == 2.5", &activation);
        try expectTrue(&child, sources[1], &activation);
    }
}

fn compileLate(allocator: std.mem.Allocator, parent: *const cel.Env) !void {
    var child = try parent.extend(allocator);
    defer child.deinit();
    try child.addConst("c", child.types.builtins.int_type, .{ .int = 1 });
    var program = try cel.compile(allocator, &child, "v[0] + 1.0 > 0.0 && twice(v) == [3.0] && acme.M{b: v}.b == v");
    program.deinit();
    // The parent's variable is in front of the constant: nothing is inlined.
    var optimized = try cel.compileOptimized(allocator, &child, "c == c && c[0] == 1.5");
    defer optimized.deinit();
    var activation = cel.Activation.init(allocator);
    defer activation.deinit();
    var one: cel.Value = .{ .list = .empty };
    defer one.deinit(allocator);
    try one.list.append(allocator, .{ .double = 1.5 });
    try activation.put("c", one);
    var result = try cel.evaluate(allocator, &optimized, &activation, .{});
    defer result.deinit(allocator);
    try std.testing.expect(result.bool);
}

test "allocation failures of a compile that imports" {
    var parent = try cel.Env.init(gpa, &.{});
    defer parent.deinit();
    _ = try parent.addMessage("acme.M");
    try compileInParent(&parent);
    var early = try parent.extend(gpa);
    defer early.deinit();
    // The parent's types now lie beyond what a child that is made before them
    // shares, so this is run on an environment in between.
    var middle = try parent.extend(gpa);
    defer middle.deinit();
    var child_of_middle = try middle.extend(gpa);
    defer child_of_middle.deinit();

    const list_double = try parent.types.listOf(parent.types.builtins.double_type);
    try parent.addVarTyped("v", list_double);
    try parent.addVarTyped("c", list_double);
    _ = try parent.addFunction("twice", false, &.{list_double}, list_double, doubled);
    try parent.addProtobufField("acme.M", "b", 2, list_double, .{ .repeated = .{ .element = .{ .scalar = .double } } });

    try std.testing.checkAllAllocationFailures(gpa, compileLate, .{&middle});
}
