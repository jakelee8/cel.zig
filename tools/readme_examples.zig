//! Writes the Zig examples of a Markdown file as a test file, so that each one
//! compiles and runs: `readme_examples README.md out.zig`.
//!
//! The examples under one heading are one test. Its parts, in the order of the
//! file:
//! - a fence ```` ```zig ```` holds statements of the test;
//! - a fence ```` ```zig top ```` holds declarations;
//! - a comment that opens with `<!--zig` or `<!--zig top` and ends with `-->`
//!   holds the same, and a reader of the page does not see it. Both markers are
//!   lines of their own.
//! The statements can use `cel`, `std` and `allocator`, which is
//! `std.testing.allocator`.

const std = @import("std");

const Part = enum { statements, declarations };

const Example = struct {
    /// The line of the first part.
    line: usize = 0,
    statements: std.ArrayListUnmanaged(u8) = .empty,
    declarations: std.ArrayListUnmanaged(u8) = .empty,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) return error.MissingArguments;
    const cwd = std.Io.Dir.cwd();
    const source = try cwd.readFileAlloc(init.io, args[1], arena, .limited(16 * 1024 * 1024));
    try cwd.writeFile(init.io, .{ .sub_path = args[2], .data = try generate(arena, source) });
}

fn generate(arena: std.mem.Allocator, source: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.appendSlice(arena,
        \\const std = @import("std");
        \\const cel = @import("cel");
        \\const allocator = std.testing.allocator;
        \\
    );

    var example: Example = .{};
    // The part that the current fence or comment holds, and its closing line.
    var part: ?Part = null;
    var closing: []const u8 = "";
    // A fence of another language, whose lines are no headings.
    var other_fence = false;
    var lines = std.mem.splitScalar(u8, source, '\n');
    var line_number: usize = 0;
    while (lines.next()) |line| {
        line_number += 1;
        if (other_fence) {
            other_fence = !std.mem.startsWith(u8, line, "```");
        } else if (part) |kind| {
            if (std.mem.eql(u8, line, closing)) {
                part = null;
            } else if (!std.mem.eql(u8, line, "const cel = @import(\"cel\");")) {
                // The file imports `cel` once for all examples.
                const text = if (kind == .declarations) &example.declarations else &example.statements;
                // `refAllDecls` compiles only what is public.
                if (kind == .declarations and (std.mem.startsWith(u8, line, "const ") or std.mem.startsWith(u8, line, "fn "))) {
                    try text.appendSlice(arena, "pub ");
                }
                try text.appendSlice(arena, line);
                try text.append(arena, '\n');
            }
        } else if (std.mem.startsWith(u8, line, "```zig") or std.mem.startsWith(u8, line, "<!--zig")) {
            const comment = line[0] == '<';
            const info = line[if (comment) "<!--zig".len else "```zig".len..];
            part = if (info.len == 0)
                .statements
            else if (std.mem.eql(u8, info, " top"))
                .declarations
            else
                return fail(line_number, "an example is `zig` or `zig top`");
            closing = if (comment) "-->" else "```";
            if (example.line == 0) example.line = line_number;
        } else if (std.mem.startsWith(u8, line, "```")) {
            other_fence = true;
        } else if (std.mem.startsWith(u8, line, "#")) {
            try flush(arena, &out, &example);
        }
    }
    if (part != null or other_fence) return fail(line_number, "a fence or comment is not closed");
    try flush(arena, &out, &example);
    return out.items;
}

fn flush(arena: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), example: *Example) !void {
    if (example.line == 0) return;
    try out.appendSlice(arena, try std.fmt.allocPrint(arena,
        \\
        \\const example_{d} = struct {{
        \\{s}
        \\    fn run() !void {{
        \\{s}    }}
        \\}};
        \\
        \\test "README.md:{d}" {{
        \\    std.testing.refAllDecls(example_{d});
        \\    try example_{d}.run();
        \\}}
        \\
    , .{ example.line, example.declarations.items, example.statements.items, example.line, example.line, example.line }));
    example.* = .{};
}

fn fail(line: usize, message: []const u8) error{BadExample} {
    std.debug.print("line {d}: {s}\n", .{ line, message });
    return error.BadExample;
}
