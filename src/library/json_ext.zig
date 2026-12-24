const std = @import("std");
const cel_time = @import("cel_time.zig");
const cel_env = @import("../env/env.zig");
const types = @import("../env/types.zig");
const value = @import("../env/value.zig");
const compile_mod = @import("../compiler/compile.zig");
const eval_impl = @import("../eval/eval.zig");
const Activation = @import("../eval/activation.zig").Activation;

pub const json_library = cel_env.Library{
    .name = "cel.lib.ext.json",
    .install = installJsonLibrary,
};

/// Deepest nesting of arrays and objects that `json.unmarshal` and
/// `json.marshal` accept, so that a value that parses can be written back.
/// `std.json.Stringify` checks nesting up to 256.
const max_json_depth = 250;

fn installJsonLibrary(environment: *cel_env.Env) !void {
    const t = environment.types.builtins;
    _ = try environment.addFunction("json.unmarshal", false, &.{t.string_type}, t.dyn_type, evalJsonUnmarshal);
    _ = try environment.addDynamicFunction("json.marshal", false, matchMarshalJson, evalJsonMarshal);
}

fn matchMarshalJson(environment: *const cel_env.Env, params: []const types.TypeRef) ?types.TypeRef {
    if (params.len != 1) return null;
    return environment.types.builtins.string_type;
}

fn evalJsonUnmarshal(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 1 or args[0] != .string) return value.RuntimeError.TypeMismatch;
    return parseJson(allocator, args[0].string) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CostBudgetExceeded => return error.CostBudgetExceeded,
        error.DeadlineExceeded => return error.DeadlineExceeded,
        else => return value.RuntimeError.TypeMismatch,
    };
}

/// Builds the value from the tokens. `std.json.Value` keeps an object in a
/// hash map with a fixed seed, so data can make each key collide.
fn parseJson(allocator: std.mem.Allocator, text: []const u8) !value.Value {
    var scanner = std.json.Scanner.initCompleteInput(allocator, text);
    defer scanner.deinit();
    var reader: JsonReader = .{ .allocator = allocator, .scanner = &scanner, .max_len = text.len };
    var out = try reader.read(try reader.next(), 0);
    errdefer out.deinit(allocator);
    if (try reader.next() != .end_of_document) return error.SyntaxError;
    return out;
}

const JsonReader = struct {
    allocator: std.mem.Allocator,
    scanner: *std.json.Scanner,
    /// No string or number is longer than the text.
    max_len: usize,

    fn next(self: JsonReader) !std.json.Token {
        return self.scanner.nextAllocMax(self.allocator, .alloc_if_needed, self.max_len);
    }

    /// The value that starts with `token`. `depth` counts the arrays and
    /// objects around it.
    fn read(self: JsonReader, token: std.json.Token, depth: u32) !value.Value {
        switch (token) {
            .null => return .null,
            .true => return .{ .bool = true },
            .false => return .{ .bool = false },
            .number => |digits| return numberValue(digits),
            .allocated_number => |digits| {
                defer self.allocator.free(digits);
                return numberValue(digits);
            },
            .string => |chars| return value.string(self.allocator, chars),
            .allocated_string => |chars| return .{ .string = chars },
            .array_begin => {
                if (depth >= max_json_depth) return error.TooDeep;
                return self.readArray(depth + 1);
            },
            .object_begin => {
                if (depth >= max_json_depth) return error.TooDeep;
                return self.readObject(depth + 1);
            },
            else => return error.SyntaxError,
        }
    }

    fn readArray(self: JsonReader, depth: u32) anyerror!value.Value {
        var out: value.Value = .{ .list = .empty };
        errdefer out.deinit(self.allocator);
        while (true) {
            // Before the token is read: it can own a string that only `read`
            // takes.
            try out.list.ensureUnusedCapacity(self.allocator, 1);
            const token = try self.next();
            if (token == .array_end) return out;
            out.list.appendAssumeCapacity(try self.read(token, depth));
        }
    }

    fn readObject(self: JsonReader, depth: u32) anyerror!value.Value {
        var out: value.Value = .{ .map = .empty };
        errdefer out.deinit(self.allocator);
        while (true) {
            // Before the token is read, as for an array.
            try out.map.ensureUnusedCapacity(self.allocator, 1);
            const token = try self.next();
            if (token == .object_end) break;
            var key = try self.read(token, depth);
            errdefer key.deinit(self.allocator);
            out.map.appendAssumeCapacity(.{ .key = key, .value = try self.read(try self.next(), depth) });
        }
        try self.keepLastOfEachKey(&out.map);
        return out;
    }

    /// A repeated key stays where it first appeared, with its last value.
    fn keepLastOfEachKey(self: JsonReader, entries: *std.ArrayListUnmanaged(value.MapEntry)) !void {
        const group = try value.firstOfEachKey(value.MapEntry, self.allocator, entries.items, entryKey);
        defer self.allocator.free(group);
        // The first entry of a key comes before the others. Its `group` then
        // holds the place where it was kept.
        var kept: u32 = 0;
        for (entries.items, 0..) |entry, i| {
            if (group[i] == i) {
                group[i] = kept;
                entries.items[kept] = entry;
                kept += 1;
                continue;
            }
            const first = &entries.items[group[group[i]]];
            first.value.deinit(self.allocator);
            first.value = entry.value;
            var repeated = entry.key;
            repeated.deinit(self.allocator);
        }
        entries.shrinkRetainingCapacity(kept);
    }

    fn entryKey(entry: value.MapEntry) []const u8 {
        return entry.key.string;
    }
};

/// The value of a JSON number, as `std.json.Value` reads it.
fn numberValue(digits: []const u8) !value.Value {
    switch (std.json.Value.parseFromNumberSlice(digits)) {
        .integer => |i| return .{ .int = i },
        .float => |f| return .{ .double = f },
        // Outside `i64`, or not finite as a double.
        .number_string => |text| {
            if (std.fmt.parseInt(i64, text, 10)) |i| return .{ .int = i } else |_| {}
            if (std.fmt.parseInt(u64, text, 10)) |u| return .{ .uint = u } else |_| {}
            return .{ .double = try std.fmt.parseFloat(f64, text) };
        },
        else => unreachable,
    }
}

fn evalJsonMarshal(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 1) return value.RuntimeError.TypeMismatch;
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();

    var jws: std.json.Stringify = .{
        .writer = &writer.writer,
        .options = .{},
    };

    stringifyValueAsJson(allocator, args[0], &jws, 0) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.WriteFailed => return error.OutOfMemory,
        error.UnsupportedJsonValue => return value.RuntimeError.TypeMismatch,
    };

    return .{ .string = try writer.toOwnedSlice() };
}

const JsonStringifyError = error{ UnsupportedJsonValue, WriteFailed } || std.mem.Allocator.Error;

fn stringifyValueAsJson(
    allocator: std.mem.Allocator,
    v: value.Value,
    jws: *std.json.Stringify,
    depth: u32,
) JsonStringifyError!void {
    if (depth >= max_json_depth and (v == .list or v == .map or v == .message)) return error.UnsupportedJsonValue;
    switch (v) {
        .null => try jws.write(null),
        .bool => |b| try jws.write(b),
        .int => |i| try jws.write(i),
        .uint => |u| try jws.write(u),
        .double => |d| {
            if (!std.math.isFinite(d)) return error.UnsupportedJsonValue;
            try jws.write(d);
        },
        .string => |s| try jws.write(s),
        .bytes => |data| {
            const encoded_len = std.base64.standard.Encoder.calcSize(data.len);
            const encoded = try allocator.alloc(u8, encoded_len);
            defer allocator.free(encoded);
            _ = std.base64.standard.Encoder.encode(encoded, data);
            try jws.write(encoded);
        },
        .timestamp => |ts| {
            const text = try cel_time.formatTimestamp(allocator, ts);
            defer allocator.free(text);
            try jws.write(text);
        },
        .duration => |dur| {
            const text = try cel_time.formatDuration(allocator, dur);
            defer allocator.free(text);
            try jws.write(text);
        },
        .enum_value => |enum_value| try jws.write(enum_value.value),
        .optional => |opt| {
            if (opt.value) |inner| {
                try stringifyValueAsJson(allocator, inner.*, jws, depth);
            } else {
                try jws.write(null);
            }
        },
        .list => |items| {
            try jws.beginArray();
            for (items.items) |item| {
                try stringifyValueAsJson(allocator, item, jws, depth + 1);
            }
            try jws.endArray();
        },
        .map => |entries| {
            try jws.beginObject();
            for (entries.items) |entry| {
                if (entry.key != .string) return error.UnsupportedJsonValue;
                try jws.objectField(entry.key.string);
                try stringifyValueAsJson(allocator, entry.value, jws, depth + 1);
            }
            try jws.endObject();
        },
        .message => |msg| {
            try jws.beginObject();
            for (msg.fields.items) |field| {
                try jws.objectField(field.name);
                try stringifyValueAsJson(allocator, field.value, jws, depth + 1);
            }
            try jws.endObject();
        },
        .host, .unknown, .type_name => return error.UnsupportedJsonValue,
    }
}

test "json library marshals and unmarshals" {
    var environment = try cel_env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(json_library);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_][]const u8{
        "json.unmarshal('{\"a\":1,\"b\":[true,null]}').a == 1",
        "json.unmarshal('{\"a\":1,\"b\":[true,null]}').b[0] == true",
        "json.marshal({'name':'test','count':42}) == '{\"name\":\"test\",\"count\":42}' || json.marshal({'name':'test','count':42}) == '{\"count\":42,\"name\":\"test\"}'",
    };
    for (cases) |expr| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.bool);
    }
}

test "a repeated field keeps its place and its last value, and numbers keep their type" {
    var text = "{\"a\":1,\"b\":2,\"a\":[3],\"b\":18446744073709551615,\"c\":1.25e2,\"d\":-0,\"e\":1e999}".*;
    var parsed = try evalJsonUnmarshal(std.testing.allocator, &.{.{ .string = &text }});
    defer parsed.deinit(std.testing.allocator);
    const entries = parsed.map.items;
    try std.testing.expectEqual(5, entries.len);
    for ([_][]const u8{ "a", "b", "c", "d", "e" }, entries) |key, entry| {
        try std.testing.expectEqualStrings(key, entry.key.string);
    }
    try std.testing.expectEqual(3, entries[0].value.list.items[0].int);
    try std.testing.expectEqual(std.math.maxInt(u64), entries[1].value.uint);
    try std.testing.expectEqual(125.0, entries[2].value.double);
    try std.testing.expect(std.math.signbit(entries[3].value.double));
    try std.testing.expect(std.math.isPositiveInf(entries[4].value.double));
}

test "json marshal covers bytes and optionals and rejects unsupported values" {
    var bytes_value = try value.bytesValue(std.testing.allocator, "hi");
    defer bytes_value.deinit(std.testing.allocator);

    var marshaled_bytes = try evalJsonMarshal(std.testing.allocator, &.{bytes_value});
    defer marshaled_bytes.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("\"aGk=\"", marshaled_bytes.string);

    var marshaled_none = try evalJsonMarshal(std.testing.allocator, &.{value.optionalNone()});
    defer marshaled_none.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("null", marshaled_none.string);

    var unsupported: value.Value = .{ .type_name = try std.testing.allocator.dupe(u8, "int") };
    defer unsupported.deinit(std.testing.allocator);
    try std.testing.expectError(value.RuntimeError.TypeMismatch, evalJsonMarshal(std.testing.allocator, &.{unsupported}));
}

fn nestedText(allocator: std.mem.Allocator, open: []const u8, close: []const u8, levels: usize) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    for (0..levels) |_| try out.appendSlice(allocator, open);
    try out.append(allocator, '0');
    for (0..levels) |_| try out.appendSlice(allocator, close);
    return out.toOwnedSlice(allocator);
}

test "json-unmarshal-recursion: nesting above 250 is rejected" {
    const shapes = [_][2][]const u8{ .{ "[", "]" }, .{ "{\"a\":", "}" } };
    for (shapes) |shape| {
        const limit = try nestedText(std.testing.allocator, shape[0], shape[1], max_json_depth);
        defer std.testing.allocator.free(limit);
        var parsed = try evalJsonUnmarshal(std.testing.allocator, &.{.{ .string = limit }});
        defer parsed.deinit(std.testing.allocator);

        // What parses can be written back.
        var written = try evalJsonMarshal(std.testing.allocator, &.{parsed});
        defer written.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(limit, written.string);

        for ([_]usize{ max_json_depth + 1, 100_000 }) |levels| {
            const deep = try nestedText(std.testing.allocator, shape[0], shape[1], levels);
            defer std.testing.allocator.free(deep);
            try std.testing.expectError(value.RuntimeError.TypeMismatch, evalJsonUnmarshal(std.testing.allocator, &.{.{ .string = deep }}));
        }
    }
}

test "json-marshal-depth-panic: a value nested above 250 is an error" {
    var nested: value.Value = .{ .int = 0 };
    defer nested.deinit(std.testing.allocator);
    for (0..257) |_| {
        var list: std.ArrayListUnmanaged(value.Value) = .empty;
        try list.append(std.testing.allocator, nested);
        nested = .{ .list = list };
    }
    try std.testing.expectError(value.RuntimeError.TypeMismatch, evalJsonMarshal(std.testing.allocator, &.{nested}));
}

test "allocation-failure-double-free: json reports OutOfMemory without leaks" {
    // A string with an escape is one that the scanner allocates.
    for ([_][]const u8{
        "{\"a\":[\"b\",{\"c\":\"d\"}],\"e\":\"f\"}",
        "[\"a\\nb\"]",
        "{\"a\\nb\":\"c\\nd\",\"a\\nb\":1}",
    }) |text| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, callAndFree, .{ evalJsonUnmarshal, @as([]const value.Value, &.{.{ .string = @constCast(text) }}) });
    }
}

const callAndFree = @import("../util/alloc_check.zig").callAndFree;
