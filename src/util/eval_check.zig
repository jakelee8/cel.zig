//! Test functions that compile and evaluate expressions.

const std = @import("std");
const env = @import("../env/env.zig");
const compile = @import("../compiler/compile.zig").compile;
const evalWithOptions = @import("../eval/eval.zig").evalWithOptions;
const Activation = @import("../eval/activation.zig").Activation;

/// Expects each expression to be true in the default environment with
/// `library`.
pub fn expectAllTrue(library: env.Library, exprs: []const []const u8) !void {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(library);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    for (exprs) |expr| {
        errdefer std.debug.print("expression: {s}\n", .{expr});
        var program = try compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        var result = try evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.bool);
    }
}

/// Expects each expression to be an error, at the compile or at the
/// evaluation, in the default environment with `library`.
pub fn expectAllFail(library: env.Library, exprs: []const []const u8) !void {
    var environment = try env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(library);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    for (exprs) |expr| {
        errdefer std.debug.print("expression: {s}\n", .{expr});
        var program = compile(std.testing.allocator, &environment, expr) catch continue;
        defer program.deinit();
        var result = evalWithOptions(std.testing.allocator, &program, &activation, .{}) catch continue;
        result.deinit(std.testing.allocator);
        return error.ExpectedAnError;
    }
}
