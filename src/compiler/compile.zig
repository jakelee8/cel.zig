const std = @import("std");
const ast = @import("../parse/ast.zig");
const checker = @import("../checker/check.zig");
const env = @import("../env/env.zig");
const parser = @import("../parse/parser.zig");
const prepare = @import("prepare.zig");
const program = @import("program.zig");

pub const Error = checker.Error;
pub const CompileIssues = checker.CompileIssues;
pub const Program = program.Program;
pub const PrepareError = prepare.PrepareError;

pub fn compile(
    allocator: std.mem.Allocator,
    environment: *env.Env,
    source: []const u8,
) Error!Program {
    return checker.compile(allocator, environment, source);
}

pub fn compileWithIssues(
    allocator: std.mem.Allocator,
    environment: *env.Env,
    source: []const u8,
) Error!CompileIssues {
    return checker.compileWithIssues(allocator, environment, source);
}

pub fn compileUnchecked(
    allocator: std.mem.Allocator,
    environment: *env.Env,
    source: []const u8,
) parser.Error!Program {
    return checker.compileUnchecked(allocator, environment, source);
}

pub fn compileParsed(
    analysis_allocator: std.mem.Allocator,
    environment: *env.Env,
    tree: ast.Ast,
) Error!Program {
    return checker.compileParsed(analysis_allocator, environment, tree);
}

pub fn compileParsedUnchecked(
    analysis_allocator: std.mem.Allocator,
    environment: *env.Env,
    tree: ast.Ast,
) parser.Error!Program {
    return checker.compileParsedUnchecked(analysis_allocator, environment, tree);
}

pub fn prepareEnvironment(environment: *env.Env) PrepareError!void {
    return prepare.prepareEnvironment(environment);
}
