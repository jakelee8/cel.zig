//! The order in which each lookup tries the prefixes of a container.

const std = @import("std");
const cel = @import("cel.zig");

const gpa = std.testing.allocator;

/// The names under which a declaration `x` is found from the container
/// `a.b.c`, most qualified first.
const names = [_][]const u8{ "a.b.c.x", "a.b.x", "a.x", "x" };

fn returns(comptime level: i64) cel.env.env.FunctionImpl {
    return struct {
        fn call(_: std.mem.Allocator, _: []const cel.Value) cel.env.EvalError!cel.Value {
            return .{ .int = level };
        }
    }.call;
}

const functions = [_]cel.env.env.FunctionImpl{ returns(0), returns(1), returns(2), returns(3) };

fn takesNothing(environment: *const cel.Env, params: []const cel.TypeRef) ?cel.TypeRef {
    return if (params.len == 0) environment.types.builtins.int_type else null;
}

const Kind = enum { variable, constant, message, enumeration, static_function, dynamic_function };

fn declare(environment: *cel.Env, kind: Kind, level: usize) !void {
    const name = names[level];
    const int_type = environment.types.builtins.int_type;
    switch (kind) {
        .variable => try environment.addVarTyped(name, int_type),
        .constant => try environment.addConst(name, int_type, .{ .int = @intCast(level) }),
        .message => _ = try environment.addMessage(name),
        .enumeration => _ = try environment.addEnum(name),
        .static_function => _ = try environment.addFunction(name, false, &.{}, int_type, functions[level]),
        .dynamic_function => _ = try environment.addDynamicFunction(name, false, takesNothing, functions[level]),
    }
}

test "each lookup takes the most qualified prefix of the container" {
    for (std.enums.values(Kind)) |kind| {
        const source = switch (kind) {
            .variable, .constant => "x",
            .message => "x{}",
            .enumeration => "x(1)",
            .static_function, .dynamic_function => "x()",
        };
        // The declarations of one level and of all the less qualified ones.
        for (0..names.len) |best| {
            var environment = try cel.Env.initDefault(gpa);
            defer environment.deinit();
            environment.setEnumMode(.strong);
            try environment.setContainer("a.b.c");
            for (best..names.len) |level| try declare(&environment, kind, level);

            var activation = cel.Activation.init(gpa);
            defer activation.deinit();
            for (names, 0..) |name, level| try activation.put(name, .{ .int = @intCast(level) });

            var program = try cel.compile(gpa, &environment, source);
            defer program.deinit();
            // A constant is found only where no value has the name.
            var empty = cel.Activation.init(gpa);
            defer empty.deinit();
            var result = try cel.evaluate(gpa, &program, if (kind == .variable) &activation else &empty, .{});
            defer result.deinit(gpa);

            switch (kind) {
                .message => try std.testing.expectEqualStrings(names[best], result.message.name),
                .enumeration => try std.testing.expectEqualStrings(names[best], result.enum_value.type_name),
                .variable, .constant, .static_function, .dynamic_function => try std.testing.expectEqual(@as(i64, @intCast(best)), result.int),
            }
        }
    }
}

test "a variable's type and an activation's value come from the most qualified prefix" {
    for (0..names.len) |best| {
        var environment = try cel.Env.initDefault(gpa);
        defer environment.deinit();
        try environment.setContainer("a.b.c");
        const b = environment.types.builtins;
        const declared = [_]cel.TypeRef{ b.int_type, b.uint_type, b.double_type, b.string_type };
        for (best..names.len) |level| try environment.addVarTyped(names[level], declared[level]);

        var program = try cel.compile(gpa, &environment, "x");
        defer program.deinit();
        try std.testing.expectEqual(declared[best], program.result_type);

        var activation = cel.Activation.init(gpa);
        defer activation.deinit();
        for (best..names.len) |level| try activation.put(names[level], .{ .int = @intCast(level) });
        var result = try cel.evaluate(gpa, &program, &activation, .{});
        defer result.deinit(gpa);
        try std.testing.expectEqual(@as(i64, @intCast(best)), result.int);
    }
}

test "an unknown pattern applies to the full name of the variable that a program reads" {
    var environment = try cel.Env.initDefault(gpa);
    defer environment.deinit();
    try environment.setContainer("a.b.c");
    for (names[2..]) |name| try environment.addVarTyped(name, environment.types.builtins.int_type);

    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    for (names) |name| {
        try activation.put(name, .{ .int = 0 });
        try activation.addUnknownVariable(name);
    }

    var checked = try cel.compile(gpa, &environment, "x");
    defer checked.deinit();
    var unchecked = try cel.compiler.compile.compileUnchecked(gpa, &environment, "x");
    defer unchecked.deinit();
    // An unchecked program asks for each name up to the declaration, and the
    // causes of the name as it is written come first.
    for ([_]struct { program: *const cel.Program, causes: []const []const u8 }{
        .{ .program = &checked, .causes = &.{"a.x"} },
        .{ .program = &unchecked, .causes = &.{ "a.b.c.x", "a.b.x", "a.x" } },
    }) |case| {
        var result = try cel.evaluate(gpa, case.program, &activation, .{});
        defer result.deinit(gpa);
        try std.testing.expectEqual(case.causes.len, result.unknown.causes.items.len);
        for (case.causes, result.unknown.causes.items) |expected, cause| {
            try std.testing.expectEqualStrings(expected, cause.trail.variable);
        }
    }
}
