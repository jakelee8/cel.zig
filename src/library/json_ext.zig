const std = @import("std");
const cel_time = @import("cel_time.zig");
const cel_env = @import("../env/env.zig");
const decodeBase64 = @import("stdlib.zig").decodeBase64;
const go_number = @import("../util/go_number.zig");
const limits = @import("../eval/limits.zig");
const types = @import("../env/types.zig");
const value = @import("../env/value.zig");
const utf8 = @import("../util/utf8.zig");
const compile_mod = @import("../compiler/compile.zig");
const eval_impl = @import("../eval/eval.zig");
const Activation = @import("../eval/activation.zig").Activation;

pub const json_library = cel_env.Library{
    .name = "cel.lib.ext.json",
    .pure = true,
    .install = installJsonLibrary,
};

/// Deepest nesting of arrays and objects that the functions of this library
/// read and write, so that a value that parses can be written back.
/// `std.json.Stringify` checks nesting up to 256.
const max_json_depth = 250;

/// The largest integer that a double holds with every smaller one.
const max_safe_integer = 9_007_199_254_740_991;

fn installJsonLibrary(environment: *cel_env.Env) !void {
    const t = environment.types.builtins;
    _ = try environment.addFunction("json.unmarshal", false, &.{t.string_type}, t.dyn_type, evalJsonUnmarshal);
    _ = try environment.addDynamicFunction("json.marshal", false, matchToString, evalJsonMarshal);
    _ = try environment.addDynamicFunction("json.encode", false, matchToString, evalJsonEncode);

    const target = try environment.types.typeParamOf("T");
    const optional_target = try environment.types.optionalOf(target);
    inline for ([_]struct { name: []const u8, rules: Rules }{
        .{ .name = "json.parse", .rules = .parse },
        .{ .name = "json.parseStrict", .rules = .parse_strict },
    }) |function| {
        const implementation = jsonParser(function.rules);
        // What a checked compile takes first: it binds the type to parse.
        for ([_]types.TypeRef{ t.string_type, t.bytes_type }) |input| {
            _ = try environment.addFunctionSignature(function.name, false, &.{
                .{ .value = input },
                .{ .type_value = .{ .type = target } },
            }, .{ .value = optional_target }, implementation);
        }
        _ = try environment.addDynamicFunction(function.name, false, matchParse, implementation);
    }
}

/// `json.parse(input)`, and in an unchecked compile the form with a type.
fn matchParse(environment: *const cel_env.Env, params: []const types.TypeRef) ?types.TypeRef {
    if (params.len != 1 and params.len != 2) return null;
    const t = environment.types.builtins;
    if (params[0] != t.string_type and params[0] != t.bytes_type and params[0] != t.dyn_type) return null;
    if (params.len == 2 and params[1] != t.type_type and params[1] != t.dyn_type) return null;
    return environment.types.optionalOf(t.dyn_type) catch null;
}

fn matchToString(environment: *const cel_env.Env, params: []const types.TypeRef) ?types.TypeRef {
    if (params.len != 1) return null;
    return environment.types.builtins.string_type;
}

fn evalJsonUnmarshal(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 1 or args[0] != .string) return value.RuntimeError.TypeMismatch;
    return parseJson(allocator, args[0].string) catch |err| switch (err) {
        error.OutOfMemory, error.CostBudgetExceeded, error.DeadlineExceeded, error.Cancelled => |e| return e,
        else => return value.RuntimeError.TypeMismatch,
    };
}

/// Builds the value from the tokens. `std.json.Value` keeps an object in a
/// hash map with a fixed seed, so data can make each key collide.
fn parseJson(allocator: std.mem.Allocator, text: []const u8) !value.Value {
    var scanner = std.json.Scanner.initCompleteInput(allocator, text);
    defer scanner.deinit();
    var reader: JsonReader = .{ .allocator = allocator, .scanner = &scanner, .max_len = text.len, .rules = .unmarshal };
    var out = try reader.read(try reader.next(), 0);
    errdefer out.deinit(allocator);
    if (try reader.next() != .end_of_document) return error.SyntaxError;
    return out;
}

const Rules = enum {
    /// `json.unmarshal`: a number is an int, a uint or a double, and a
    /// repeated key keeps its last value.
    unmarshal,
    /// `json.parse`: the number types of cel-go, an int or else a double.
    parse,
    /// `json.parseStrict`: `parse`, and a repeated key is no JSON.
    parse_strict,
};

/// The type names that `json.parse` converts to.
const Target = enum { bool, int, uint, double, string, bytes, null_type, list, map, timestamp, duration };

const targets = std.StaticStringMap(Target).initComptime(.{
    .{ "bool", .bool },
    .{ "int", .int },
    .{ "uint", .uint },
    .{ "double", .double },
    .{ "string", .string },
    .{ "bytes", .bytes },
    .{ "null_type", .null_type },
    .{ "list", .list },
    .{ "map", .map },
    .{ "google.protobuf.Timestamp", .timestamp },
    .{ "google.protobuf.Duration", .duration },
});

/// An optional of what the first argument says as JSON, as the type that the
/// second names when there is one. None when the text is no JSON or does not
/// convert.
fn jsonParser(comptime rules: Rules) cel_env.FunctionImpl {
    return &struct {
        fn parse(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
            if (args.len != 1 and args.len != 2) return value.RuntimeError.TypeMismatch;
            const target: ?Target = if (args.len == 1) null else blk: {
                if (args[1] != .type_name) return value.RuntimeError.TypeMismatch;
                // No function reaches the fields of a message.
                break :blk targets.get(args[1].type_name) orelse return value.RuntimeError.TypeMismatch;
            };
            const text = switch (args[0]) {
                .string => |text| text,
                .bytes => |data| if (std.unicode.utf8ValidateSlice(data)) data else return value.optionalNone(),
                else => return value.RuntimeError.TypeMismatch,
            };
            const found = parseAs(allocator, text, target, rules) catch |err| switch (err) {
                error.OutOfMemory, error.CostBudgetExceeded, error.DeadlineExceeded, error.Cancelled => |e| return e,
                else => return value.optionalNone(),
            };
            return value.optionalSomeOwned(allocator, found orelse return value.optionalNone());
        }
    }.parse;
}

/// The value of `text`, converted to `target` when there is one. Null when it
/// does not convert, and an error when it is no JSON.
fn parseAs(allocator: std.mem.Allocator, text: []const u8, target: ?Target, rules: Rules) !?value.Value {
    // cel-go reads an unpaired surrogate and a byte that is no UTF-8 as
    // U+FFFD, and the scanner rejects both.
    var valid: std.ArrayListUnmanaged(u8) = .empty;
    defer valid.deinit(allocator);
    if (rules == .parse and !std.unicode.utf8ValidateSlice(text)) try utf8.appendValid(&valid, allocator, text);
    const checked = if (valid.items.len != 0) valid.items else text;
    const paired = if (rules == .parse) try pairSurrogates(allocator, checked) else null;
    defer if (paired) |copy| allocator.free(copy);
    const input = paired orelse checked;

    var scanner = std.json.Scanner.initCompleteInput(allocator, input);
    defer scanner.deinit();
    var reader: JsonReader = .{ .allocator = allocator, .scanner = &scanner, .max_len = input.len, .rules = rules };
    const first = try reader.next();
    var out: value.Value = if (target) |wanted|
        try reader.convert(first, wanted) orelse return null
    else
        try reader.read(first, 0);
    errdefer out.deinit(allocator);
    if (try reader.next() != .end_of_document) return error.SyntaxError;
    return out;
}

/// A copy of `text` with `\ufffd` in place of each surrogate escape that has no
/// partner, or null when there is none.
fn pairSurrogates(allocator: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!?[]u8 {
    var copy: ?[]u8 = null;
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, text, i, '\\')) |at| {
        const first = escapedUnit(text[at..]) orelse {
            i = @min(at + 2, text.len);
            continue;
        };
        i = at + 6;
        if (first < 0xD800 or first > 0xDFFF) continue;
        if (first <= 0xDBFF) {
            if (escapedUnit(text[i..])) |second| {
                if (second >= 0xDC00 and second <= 0xDFFF) {
                    i += 6;
                    continue;
                }
            }
        }
        if (copy == null) copy = try allocator.dupe(u8, text);
        @memcpy(copy.?[at + 2 ..][0..4], "fffd");
    }
    return copy;
}

/// The code unit of a `\uXXXX` escape at the start of `text`.
fn escapedUnit(text: []const u8) ?u16 {
    if (text.len < 6 or text[0] != '\\' or text[1] != 'u') return null;
    var unit: u16 = 0;
    for (text[2..6]) |digit| unit = unit * 16 + (std.fmt.charToDigit(digit, 16) catch return null);
    return unit;
}

const JsonReader = struct {
    allocator: std.mem.Allocator,
    scanner: *std.json.Scanner,
    /// No string or number is longer than the text.
    max_len: usize,
    rules: Rules,

    /// The value that starts with `token` as a `target`, by the rules of
    /// cel-go. Null when it is none.
    fn convert(self: JsonReader, token: std.json.Token, target: Target) !?value.Value {
        const text: []const u8, const quoted: bool = switch (token) {
            .string => |chars| .{ chars, true },
            .allocated_string => |chars| .{ chars, true },
            .number => |digits| .{ digits, false },
            .allocated_number => |digits| .{ digits, false },
            .true, .false => return if (target == .bool) .{ .bool = token == .true } else null,
            .null => return if (target == .null_type) .null else null,
            .array_begin => return if (target == .list) try self.read(token, 0) else null,
            .object_begin => return if (target == .map) try self.read(token, 0) else null,
            else => return error.SyntaxError,
        };
        defer switch (token) {
            .allocated_string, .allocated_number => self.allocator.free(text),
            else => {},
        };
        switch (target) {
            .bool, .null_type, .list, .map => return null,
            .string => return if (quoted) try value.string(self.allocator, text) else null,
            // A 64-bit integer and a double can be written as a string.
            .int, .uint => {
                if (quoted and !try isNumber(self.allocator, text)) return null;
                const integer = decimalInteger(text) orelse return null;
                return if (target == .int)
                    .{ .int = std.math.cast(i64, integer) orelse return null }
                else
                    .{ .uint = std.math.cast(u64, integer) orelse return null };
            },
            .double => {
                if (quoted) {
                    if (std.mem.eql(u8, text, "NaN")) return .{ .double = std.math.nan(f64) };
                    if (std.mem.eql(u8, text, "Infinity")) return .{ .double = std.math.inf(f64) };
                    if (std.mem.eql(u8, text, "-Infinity")) return .{ .double = -std.math.inf(f64) };
                    if (!try isNumber(self.allocator, text)) return null;
                }
                // A JSON number is a number of Go, and one beyond the range is none.
                return .{ .double = try go_number.parseFloat(self.allocator, text) orelse return null };
            },
            .bytes => {
                if (!quoted) return null;
                return .{ .bytes = try decodeBase64(self.allocator, std.base64.standard, text) orelse return null };
            },
            .timestamp => return if (quoted) .{ .timestamp = try timestampOf(self.allocator, text) orelse return null } else null,
            .duration => return if (quoted) .{ .duration = cel_time.parseDuration(text) catch return null } else null,
        }
    }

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
            .number => |digits| return self.numberOf(digits),
            .allocated_number => |digits| {
                defer self.allocator.free(digits);
                return self.numberOf(digits);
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

    fn numberOf(self: JsonReader, digits: []const u8) !value.Value {
        if (self.rules == .unmarshal) return numberValue(digits);
        if (std.fmt.parseInt(i64, digits, 10)) |i| return .{ .int = i } else |_| {}
        // Beyond the range of a double it is an infinity.
        return .{ .double = try std.fmt.parseFloat(f64, digits) };
    }

    /// A repeated key stays where it first appeared, with its last value.
    fn keepLastOfEachKey(self: JsonReader, entries: *std.ArrayListUnmanaged(value.MapEntry)) !void {
        const group = try value.firstOfEachKey(value.MapEntry, self.allocator, entries.items, entryKey);
        defer self.allocator.free(group);
        if (self.rules == .parse_strict) {
            // Nothing was moved yet: the caller frees every entry.
            for (group, 0..) |first, i| {
                if (first != i) return error.DuplicateKey;
            }
        }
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

/// Whether `text` is one JSON number and nothing else.
fn isNumber(allocator: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!bool {
    if (text.len == 0 or !std.ascii.isDigit(text[text.len - 1])) return false;
    if (text[0] != '-' and !std.ascii.isDigit(text[0])) return false;
    return std.json.Scanner.validate(allocator, text);
}

/// The integer that a JSON number is, such as 100 for `1e2` and `100.0`, with
/// no rounding. Null when it is none, or beyond `i128`.
fn decimalInteger(text: []const u8) ?i128 {
    const exponent_at = std.mem.findAny(u8, text, "eE") orelse text.len;
    const negative = text[0] == '-';
    const mantissa = text[@intFromBool(negative)..exponent_at];
    // A zero is 0 with any exponent, also one that no number holds.
    if (std.mem.findNone(u8, mantissa, "0.") == null) return 0;
    const exponent: i64 = if (exponent_at == text.len) 0 else go_number.parseInt(i32, text[exponent_at + 1 ..]) catch return null;
    const point = std.mem.findScalar(u8, mantissa, '.') orelse mantissa.len;
    const fraction = mantissa[@min(point + 1, mantissa.len)..];
    // The digits beyond the point after the exponent moved it have to be zero.
    var scale = exponent - @as(i64, @intCast(fraction.len));
    var out: i128 = 0;
    var remaining = point + fraction.len;
    for ([_][]const u8{ mantissa[0..point], fraction }) |part| {
        for (part) |digit| {
            if (scale < 0 and remaining <= -scale) {
                if (digit != '0') return null;
            } else {
                out = std.math.add(i128, std.math.mul(i128, out, 10) catch return null, digit - '0') catch return null;
            }
            remaining -= 1;
        }
    }
    while (scale > 0) : (scale -= 1) out = std.math.mul(i128, out, 10) catch return null;
    return if (negative) -out else out;
}

/// A timestamp as cel-go reads it from a string: RFC 3339, or seconds since
/// the epoch.
fn timestampOf(gpa: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!?cel_time.Timestamp {
    const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
    if (cel_time.parseTimestamp(trimmed)) |parsed| return parsed else |_| {}
    if (go_number.parseInt(i64, trimmed)) |seconds| {
        return cel_time.Timestamp.fromComponents(seconds, 0) catch null;
    } else |_| {}
    const number = try go_number.parseFloat(gpa, trimmed) orelse return null;
    const limit: f64 = @floatFromInt(cel_time.timestamp_max_seconds);
    if (!(@abs(number) <= limit)) return null;
    const seconds: i64 = @intFromFloat(number);
    const nanos: i64 = @intFromFloat((number - @as(f64, @floatFromInt(seconds))) * cel_time.nanos_per_second);
    return cel_time.Timestamp.fromComponents(seconds, nanos) catch null;
}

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
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        error.UnsupportedJsonValue => return value.RuntimeError.TypeMismatch,
    };

    return .{ .string = try writer.toOwnedSlice() };
}

/// `json.encode`: JSON as cel-go writes it.
fn evalJsonEncode(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 1) return value.RuntimeError.TypeMismatch;
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    encode(allocator, &writer.writer, args[0], 0) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        error.CostBudgetExceeded, error.DeadlineExceeded, error.Cancelled => |e| return e,
        error.UnsupportedJsonValue => return value.RuntimeError.TypeMismatch,
    };
    return .{ .string = try writer.toOwnedSlice() };
}

fn encode(
    allocator: std.mem.Allocator,
    out: *std.Io.Writer,
    v: value.Value,
    depth: u32,
) (JsonStringifyError || limits.Error)!void {
    if (depth >= max_json_depth and (v == .list or v == .map or v == .message)) return error.UnsupportedJsonValue;
    switch (v) {
        .null => try out.writeAll("null"),
        .bool => |b| try out.writeAll(if (b) "true" else "false"),
        // Beyond the integers that a double holds, a number is a string.
        .int => |i| if (i >= -max_safe_integer and i <= max_safe_integer)
            try out.print("{d}", .{i})
        else
            try out.print("\"{d}\"", .{i}),
        .uint => |u| if (u <= max_safe_integer) try out.print("{d}", .{u}) else try out.print("\"{d}\"", .{u}),
        .double => |d| try encodeDouble(out, d),
        .string => |s| try encodeString(out, s),
        .bytes => |data| {
            try out.writeByte('"');
            try std.base64.standard.Encoder.encodeWriter(out, data);
            try out.writeByte('"');
        },
        .timestamp => |ts| {
            const fields = cel_time.timestampFields(ts, null) catch return error.UnsupportedJsonValue;
            try out.print("\"{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{
                @as(u32, @intCast(fields.year)),
                fields.month,
                fields.day,
                fields.hour,
                fields.minute,
                fields.second,
            });
            try encodeFraction(out, ts.nanos);
            try out.writeAll("Z\"");
        },
        .duration => |dur| {
            const negative = dur.seconds < 0 or dur.nanos < 0;
            try out.print("\"{s}{d}", .{ if (negative) "-" else "", @abs(dur.seconds) });
            try encodeFraction(out, @abs(dur.nanos));
            try out.writeAll("s\"");
        },
        .enum_value => |enum_value| try out.print("{d}", .{enum_value.value}),
        .optional => |opt| if (opt.value) |inner| try encode(allocator, out, inner.*, depth) else try out.writeAll("null"),
        .list => |items| {
            try out.writeByte('[');
            for (items.items, 0..) |item, i| {
                if (i != 0) try out.writeByte(',');
                try encode(allocator, out, item, depth + 1);
            }
            try out.writeByte(']');
        },
        .map => |entries| {
            try checkMemberNames(allocator, entries.items);
            try out.writeByte('{');
            for (entries.items, 0..) |entry, i| {
                if (i != 0) try out.writeByte(',');
                switch (entry.key) {
                    .string => |s| try encodeString(out, s),
                    .int => |n| try out.print("\"{d}\"", .{n}),
                    .uint => |n| try out.print("\"{d}\"", .{n}),
                    .bool => |b| try out.writeAll(if (b) "\"true\"" else "\"false\""),
                    else => return error.UnsupportedJsonValue,
                }
                try out.writeByte(':');
                try encode(allocator, out, entry.value, depth + 1);
            }
            try out.writeByte('}');
        },
        .message => |msg| {
            try out.writeByte('{');
            var separator: []const u8 = "";
            for (msg.fields.items) |field| {
                if (field.isUnknownFields()) continue;
                try out.writeAll(separator);
                separator = ",";
                try encodeString(out, field.name);
                try out.writeByte(':');
                try encode(allocator, out, field.value, depth + 1);
            }
            try out.writeByte('}');
        },
        .host, .unknown, .type_name => return error.UnsupportedJsonValue,
    }
}

/// Fails when two keys of a map are written as one name, such as `1` and
/// `'1'`. Keys that are all strings differ.
fn checkMemberNames(allocator: std.mem.Allocator, entries: []const value.MapEntry) (JsonStringifyError || limits.Error)!void {
    for (entries) |entry| {
        if (entry.key != .string) break;
    } else return;

    var arena = std.heap.ArenaAllocator.init(limits.arenaChild(allocator));
    defer arena.deinit();
    const names = try arena.allocator().alloc([]const u8, entries.len);
    for (names, entries) |*name, entry| name.* = switch (entry.key) {
        .string => |s| s,
        .int => |n| try std.fmt.allocPrint(arena.allocator(), "{d}", .{n}),
        .uint => |n| try std.fmt.allocPrint(arena.allocator(), "{d}", .{n}),
        .bool => |b| if (b) "true" else "false",
        else => return error.UnsupportedJsonValue,
    };
    const same = struct {
        fn name(text: []const u8) []const u8 {
            return text;
        }
    };
    const group = try value.firstOfEachKey([]const u8, allocator, names, same.name);
    defer allocator.free(group);
    for (group, 0..) |first, i| {
        if (first != i) return error.UnsupportedJsonValue;
    }
}

/// A double as Go's `encoding/json` writes it, and NaN and the infinities as
/// the strings of the protobuf JSON mapping.
fn encodeDouble(out: *std.Io.Writer, d: f64) std.Io.Writer.Error!void {
    if (std.math.isNan(d)) return out.writeAll("\"NaN\"");
    if (std.math.isInf(d)) return out.writeAll(if (d > 0) "\"Infinity\"" else "\"-Infinity\"");
    const magnitude = @abs(d);
    if (magnitude == 0 or (magnitude >= 1e-6 and magnitude < 1e21)) return out.print("{d}", .{d});
    var buffer: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{e}", .{d}) catch unreachable;
    const exponent = std.mem.findScalar(u8, text, 'e').? + 1;
    try out.writeAll(text[0..exponent]);
    if (text[exponent] != '-') try out.writeByte('+');
    try out.writeAll(text[exponent..]);
}

/// A string as Go's `encoding/json` writes it, which also escapes what HTML
/// and JavaScript read.
fn encodeString(out: *std.Io.Writer, text: []const u8) JsonStringifyError!void {
    if (!std.unicode.utf8ValidateSlice(text)) return error.UnsupportedJsonValue;
    try out.writeByte('"');
    var written: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const byte = text[i];
        var length: usize = 1;
        const escape: []const u8 = switch (byte) {
            '"' => "\\\"",
            '\\' => "\\\\",
            0x08 => "\\b",
            0x0c => "\\f",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            '<' => "\\u003c",
            '>' => "\\u003e",
            '&' => "\\u0026",
            0...0x07, 0x0b, 0x0e...0x1f => "",
            // U+2028 and U+2029.
            0xe2 => if (text[i + 1] == 0x80 and (text[i + 2] == 0xa8 or text[i + 2] == 0xa9)) blk: {
                length = 3;
                break :blk if (text[i + 2] == 0xa8) "\\u2028" else "\\u2029";
            } else continue,
            else => continue,
        };
        try out.writeAll(text[written..i]);
        if (escape.len == 0) try out.print("\\u00{x:0>2}", .{byte}) else try out.writeAll(escape);
        i += length - 1;
        written = i + 1;
    }
    try out.writeAll(text[written..]);
    try out.writeByte('"');
}

/// The fraction of a second in 3, 6 or 9 digits, as the protobuf JSON mapping
/// writes it.
fn encodeFraction(out: *std.Io.Writer, nanos: u32) std.Io.Writer.Error!void {
    if (nanos == 0) return;
    if (nanos % 1_000_000 == 0) return out.print(".{d:0>3}", .{nanos / 1_000_000});
    if (nanos % 1_000 == 0) return out.print(".{d:0>6}", .{nanos / 1_000});
    try out.print(".{d:0>9}", .{nanos});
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
                if (field.isUnknownFields()) continue;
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

test "a zero with any exponent is the integer 0, as in cel-go" {
    try @import("../util/eval_check.zig").expectAllTrue(json_library, &.{
        "json.parse('0e99999999999', uint) == optional.of(0u)",
        "json.parseStrict('-0.00e-99999999999', uint) == optional.of(0u)",
        "json.parse('\"0E+99999999999\"', uint) == optional.of(0u)",
        "json.parseStrict('0e99999999999', int) == optional.of(0)",
        "json.parse('1e99999999999', uint) == optional.none()",
        "json.parse('0e', uint) == optional.none()",
    });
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

        const deep = try nestedText(std.testing.allocator, shape[0], shape[1], max_json_depth + 1);
        defer std.testing.allocator.free(deep);
        try std.testing.expectError(value.RuntimeError.TypeMismatch, evalJsonUnmarshal(std.testing.allocator, &.{.{ .string = deep }}));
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
