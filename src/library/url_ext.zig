const std = @import("std");
const cel_env = @import("../env/env.zig");
const value = @import("../env/value.zig");
const limits = @import("../eval/limits.zig");
const mergeSort = @import("../util/sort.zig").mergeSort;
const compile_mod = @import("../compiler/compile.zig");
const eval_impl = @import("../eval/eval.zig");
const Activation = @import("../eval/activation.zig").Activation;

pub const urls_library = cel_env.Library{
    .name = "cel.lib.ext.urls",
    .install = installUrlsLibrary,
};

const url_vtable = value.HostValueVTable{
    .type_name = "cel.URL",
    .clone = cloneUrlValue,
    .deinit = deinitUrlValue,
    .eql = eqlUrlValue,
};

const UrlValue = struct {
    raw: []u8,
    uri: std.Uri,
};

fn installUrlsLibrary(environment: *cel_env.Env) !void {
    const t = environment.types.builtins;
    const url_ty = try environment.addHostTypeFromVTable(&url_vtable);
    const list_string = try environment.types.listOf(t.string_type);
    const query_ty = try environment.types.mapOf(t.string_type, list_string);
    _ = try environment.addFunction("url", false, &.{t.string_type}, url_ty, evalUrl);
    _ = try environment.addFunction("isURL", false, &.{t.string_type}, t.bool_type, evalIsUrl);
    _ = try environment.addFunction("getScheme", true, &.{url_ty}, t.string_type, evalUrlGetScheme);
    _ = try environment.addFunction("getHost", true, &.{url_ty}, t.string_type, evalUrlGetHost);
    _ = try environment.addFunction("getHostname", true, &.{url_ty}, t.string_type, evalUrlGetHostname);
    _ = try environment.addFunction("getPort", true, &.{url_ty}, t.string_type, evalUrlGetPort);
    _ = try environment.addFunction("getEscapedPath", true, &.{url_ty}, t.string_type, evalUrlGetEscapedPath);
    _ = try environment.addFunction("getQuery", true, &.{url_ty}, query_ty, evalUrlGetQuery);
}

fn evalUrl(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 1 or args[0] != .string) return value.RuntimeError.TypeMismatch;
    return wrapUrl(allocator, try parseUrlText(allocator, args[0].string));
}

fn evalIsUrl(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 1 or args[0] != .string) return value.RuntimeError.TypeMismatch;
    const parsed = parseUrlText(allocator, args[0].string) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .bool = false },
    };
    allocator.free(parsed.raw);
    return .{ .bool = true };
}

fn evalUrlGetScheme(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    const url = try extractUrl(args);
    return value.string(allocator, url.uri.scheme);
}

fn evalUrlGetHost(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    const url = try extractUrl(args);
    if (url.uri.host) |component| {
        if (url.uri.port) |port| {
            return .{ .string = try std.fmt.allocPrint(allocator, "{f}:{d}", .{
                std.fmt.alt(component, .formatRaw),
                port,
            }) };
        }
        return .{ .string = try std.fmt.allocPrint(allocator, "{f}", .{std.fmt.alt(component, .formatRaw)}) };
    }
    return value.string(allocator, "");
}

fn evalUrlGetHostname(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    const url = try extractUrl(args);
    if (url.uri.host) |component| {
        const host = try std.fmt.allocPrint(allocator, "{f}", .{std.fmt.alt(component, .formatRaw)});
        if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') {
            defer allocator.free(host);
            return value.string(allocator, host[1 .. host.len - 1]);
        }
        return .{ .string = host };
    }
    return value.string(allocator, "");
}

fn evalUrlGetPort(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    const url = try extractUrl(args);
    if (url.uri.port) |port| return .{ .string = try std.fmt.allocPrint(allocator, "{d}", .{port}) };
    return value.string(allocator, "");
}

fn evalUrlGetEscapedPath(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    const url = try extractUrl(args);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    writeEscapedPath(&out.writer, encodedText(url.uri.path)) catch return error.OutOfMemory;
    return .{ .string = try out.toOwnedSlice() };
}

/// Writes `path` as the URL spells it: each `%XX` stays, so that `%2F` does not
/// become a separator. Bytes that a path cannot hold are escaped.
fn writeEscapedPath(writer: *std.Io.Writer, path: []const u8) std.Io.Writer.Error!void {
    var start: usize = 0;
    var i: usize = 0;
    while (i + 2 < path.len) : (i += 1) {
        if (path[i] != '%' or !std.ascii.isHex(path[i + 1]) or !std.ascii.isHex(path[i + 2])) continue;
        try (std.Uri.Component{ .raw = path[start..i] }).formatPath(writer);
        try writer.writeAll(path[i..][0..3]);
        start = i + 3;
        i += 2;
    }
    try (std.Uri.Component{ .raw = path[start..] }).formatPath(writer);
}

/// The text of a component as it stands in the URL. `parseUri` leaves every
/// component encoded.
fn encodedText(component: std.Uri.Component) []const u8 {
    return switch (component) {
        .raw, .percent_encoded => |text| text,
    };
}

fn evalUrlGetQuery(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    const url = try extractUrl(args);
    var out: std.ArrayListUnmanaged(value.MapEntry) = .empty;
    errdefer {
        for (out.items) |*entry| {
            entry.key.deinit(allocator);
            entry.value.deinit(allocator);
        }
        out.deinit(allocator);
    }

    const query_component = url.uri.query orelse return .{ .map = out };

    // Split the encoded text, then decode each part: an escaped `&` or `=` is
    // part of a key or a value.
    var pairs: std.ArrayListUnmanaged(QueryPair) = .empty;
    defer {
        for (pairs.items) |pair| {
            if (pair.key) |key| allocator.free(key);
            if (pair.text) |text| allocator.free(text);
        }
        pairs.deinit(allocator);
    }
    var it = std.mem.splitScalar(u8, encodedText(query_component), '&');
    while (it.next()) |segment| {
        if (segment.len == 0) continue;
        const eq_idx = std.mem.indexOfScalar(u8, segment, '=') orelse segment.len;
        const raw_value = if (eq_idx < segment.len) segment[eq_idx + 1 ..] else "";
        try pairs.ensureUnusedCapacity(allocator, 1);
        const pair = pairs.addOneAssumeCapacity();
        pair.* = .{ .key = null, .text = null };
        pair.key = try decodeQueryText(allocator, segment[0..eq_idx]);
        pair.text = try decodeQueryText(allocator, raw_value);
    }

    // A sort by key puts the pairs of one key next to each other, the first
    // one in front. `group[i]` is then the first pair with the key of pair i.
    const order = try allocator.alloc(u32, pairs.items.len);
    defer allocator.free(order);
    for (order, 0..) |*index, i| index.* = @intCast(i);
    const context: QueryKeys = .{ .pairs = pairs.items, .allocator = allocator };
    try mergeSort(u32, limits.Error, allocator, order, context, QueryKeys.before);
    const group = try allocator.alloc(u32, pairs.items.len);
    defer allocator.free(group);
    var first: u32 = 0;
    for (order, 0..) |index, i| {
        if (i == 0 or try value.orderBytes(allocator, pairs.items[first].key.?, pairs.items[index].key.?) != .eq) first = index;
        group[index] = first;
    }

    // In the order of the pairs, so the first pair of a key comes before the
    // others. Its `group` then holds the place of the key in `out`.
    for (pairs.items, 0..) |*pair, i| {
        if (group[i] == i) {
            try out.ensureUnusedCapacity(allocator, 1);
            group[i] = @intCast(out.items.len);
            out.appendAssumeCapacity(.{ .key = .{ .string = pair.key.? }, .value = .{ .list = .empty } });
            pair.key = null;
        }
        const entry = if (pair.key == null) group[i] else group[group[i]];
        try out.items[entry].value.list.append(allocator, .{ .string = pair.text.? });
        pair.text = null;
    }

    return .{ .map = out };
}

/// One `key=value` of a query, decoded. A part that moved to the result is
/// null.
const QueryPair = struct {
    key: ?[]u8,
    text: ?[]u8,
};

const QueryKeys = struct {
    pairs: []const QueryPair,
    allocator: std.mem.Allocator,

    fn before(self: QueryKeys, a: u32, b: u32) limits.Error!bool {
        return try value.orderBytes(self.allocator, self.pairs[a].key.?, self.pairs[b].key.?) == .lt;
    }
};

pub fn parseUrlText(allocator: std.mem.Allocator, text: []const u8) cel_env.EvalError!UrlValue {
    if (text.len == 0) return value.RuntimeError.TypeMismatch;
    const raw = try allocator.dupe(u8, text);
    errdefer allocator.free(raw);
    return .{ .raw = raw, .uri = try parseUri(raw) };
}

/// The result borrows `raw`.
fn parseUri(raw: []const u8) value.RuntimeError!std.Uri {
    if (std.mem.startsWith(u8, raw, "/") and !std.mem.startsWith(u8, raw, "//")) {
        var path_end = raw.len;
        var fragment: ?std.Uri.Component = null;
        if (std.mem.indexOfScalar(u8, raw, '#')) |fragment_idx| {
            fragment = .{ .percent_encoded = raw[fragment_idx + 1 ..] };
            path_end = fragment_idx;
        }

        var query: ?std.Uri.Component = null;
        if (std.mem.indexOfScalar(u8, raw[0..path_end], '?')) |query_idx| {
            query = .{ .percent_encoded = raw[query_idx + 1 .. path_end] };
            path_end = query_idx;
        }

        return .{
            .scheme = "",
            .path = .{ .percent_encoded = raw[0..path_end] },
            .query = query,
            .fragment = fragment,
        };
    }
    const uri = std.Uri.parse(raw) catch return value.RuntimeError.TypeMismatch;
    // A path without a scheme took the branch above.
    if (uri.scheme.len == 0) return value.RuntimeError.TypeMismatch;
    return uri;
}

/// Takes ownership of `url.raw`, also when it fails.
fn wrapUrl(allocator: std.mem.Allocator, url: UrlValue) std.mem.Allocator.Error!value.Value {
    errdefer allocator.free(url.raw);
    const ptr = try allocator.create(UrlValue);
    ptr.* = url;
    return value.hostValue(ptr, &url_vtable);
}

fn extractUrl(args: []const value.Value) value.RuntimeError!*const UrlValue {
    if (args.len != 1 or args[0] != .host or args[0].host.vtable != &url_vtable) return value.RuntimeError.TypeMismatch;
    return @ptrCast(@alignCast(args[0].host.ptr));
}

fn cloneUrlValue(allocator: std.mem.Allocator, ptr: *const anyopaque) std.mem.Allocator.Error!*anyopaque {
    const typed: *const UrlValue = @ptrCast(@alignCast(ptr));
    const out = try allocator.create(UrlValue);
    errdefer allocator.destroy(out);
    const raw = try allocator.dupe(u8, typed.raw);
    // `raw` is a copy of a URL that parsed.
    out.* = .{ .raw = raw, .uri = parseUri(raw) catch unreachable };
    return out;
}

fn deinitUrlValue(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const typed: *UrlValue = @ptrCast(@alignCast(ptr));
    allocator.free(typed.raw);
    allocator.destroy(typed);
}

fn eqlUrlValue(lhs: *const anyopaque, rhs: *const anyopaque) bool {
    const left: *const UrlValue = @ptrCast(@alignCast(lhs));
    const right: *const UrlValue = @ptrCast(@alignCast(rhs));
    return std.mem.eql(u8, left.raw, right.raw);
}

/// Decodes a query key or value: `+` is a space, and `%XX` is a byte.
fn decodeQueryText(allocator: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    const out = try allocator.dupe(u8, text);
    errdefer allocator.free(out);
    std.mem.replaceScalar(u8, out, '+', ' ');
    const decoded = std.Uri.percentDecodeInPlace(out);
    std.mem.copyForwards(u8, out, decoded);
    return allocator.realloc(out, decoded.len);
}

test "urls library exposes parsed components" {
    var environment = try cel_env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(urls_library);

    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_][]const u8{
        "isURL('https://example.com/path?k=a&k=b')",
        "url('https://[::1]:80/path?k=a&k=b').getHost() == '[::1]:80'",
        "url('https://[::1]:80/path?k=a&k=b').getHostname() == '::1'",
        "url('https://[::1]:80/path?k=a&k=b').getPort() == '80'",
        "url('https://example.com/path with spaces/').getEscapedPath() == '/path%20with%20spaces/'",
        "url('https://example.com/path?k=a&k=b').getQuery()['k'] == ['a', 'b']",
    };
    for (cases) |expr| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.bool);
    }
}

test "url parsing accepts absolute paths and rejects protocol-relative text" {
    const parsed = try parseUrlText(std.testing.allocator, "/apis/v1/widgets");
    defer std.testing.allocator.free(parsed.raw);
    try std.testing.expectEqual(@as(usize, 0), parsed.uri.scheme.len);
    try std.testing.expectError(value.RuntimeError.TypeMismatch, parseUrlText(std.testing.allocator, "//example.com"));
}

test "url helpers decode queries and expose empty hosts" {
    var path_only = try wrapUrl(std.testing.allocator, try parseUrlText(std.testing.allocator, "/namespaces/default"));
    defer path_only.deinit(std.testing.allocator);
    var host = try evalUrlGetHost(std.testing.allocator, &.{path_only});
    defer host.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("", host.string);

    var wrapped = try wrapUrl(std.testing.allocator, try parseUrlText(std.testing.allocator, "https://example.com/search?q=a+b&empty&k=1&k=2"));
    defer wrapped.deinit(std.testing.allocator);
    var query = try evalUrlGetQuery(std.testing.allocator, &.{wrapped});
    defer query.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), query.map.items.len);

    var saw_q = false;
    var saw_empty = false;
    var saw_k = false;
    for (query.map.items) |entry| {
        if (std.mem.eql(u8, entry.key.string, "q")) {
            saw_q = true;
            try std.testing.expectEqual(@as(usize, 1), entry.value.list.items.len);
            try std.testing.expectEqualStrings("a b", entry.value.list.items[0].string);
        } else if (std.mem.eql(u8, entry.key.string, "empty")) {
            saw_empty = true;
            try std.testing.expectEqual(@as(usize, 1), entry.value.list.items.len);
            try std.testing.expectEqualStrings("", entry.value.list.items[0].string);
        } else if (std.mem.eql(u8, entry.key.string, "k")) {
            saw_k = true;
            try std.testing.expectEqual(@as(usize, 2), entry.value.list.items.len);
            try std.testing.expectEqualStrings("1", entry.value.list.items[0].string);
            try std.testing.expectEqualStrings("2", entry.value.list.items[1].string);
        }
    }

    try std.testing.expect(saw_q);
    try std.testing.expect(saw_empty);
    try std.testing.expect(saw_k);
}

test "url-decode-before-split: escaped separators stay inside their part" {
    var environment = try cel_env.Env.initDefault(std.testing.allocator);
    defer environment.deinit();
    try environment.addLibrary(urls_library);
    var activation = Activation.init(std.testing.allocator);
    defer activation.deinit();

    const cases = [_][]const u8{
        "url('https://h/?x=1%26approved=true').getQuery() == {'x': ['1&approved=true']}",
        "url('/p?x=1%26approved=true').getQuery() == {'x': ['1&approved=true']}",
        "url('/p?role=%61dmin&a%3Db=c').getQuery() == {'role': ['admin'], 'a=b': ['c']}",
        "url('https://h/?q=a+b%2Bc&q=%zz').getQuery() == {'q': ['a b+c', '%zz']}",
        "url('https://h/a%2Fb/c d/%zz').getEscapedPath() == '/a%2Fb/c%20d/%25zz'",
        "url('/a%2Fb/c d/%zz?x=1#f').getEscapedPath() == '/a%2Fb/c%20d/%25zz'",
    };
    for (cases) |expr| {
        var program = try compile_mod.compile(std.testing.allocator, &environment, expr);
        defer program.deinit();
        var result = try eval_impl.evalWithOptions(std.testing.allocator, &program, &activation, .{});
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.bool);
    }
}

test "allocation-failure-double-free: url values report OutOfMemory" {
    var text = "https://[::1]:80/a%2Fb c?k=a&k=b&other=%61".*;
    const args: []const value.Value = &.{.{ .string = &text }};
    try std.testing.checkAllAllocationFailures(std.testing.allocator, callAndFree, .{ evalUrl, args });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, callAndFree, .{ evalIsUrl, args });

    var source = try evalUrl(std.testing.allocator, args);
    defer source.deinit(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, cloneAndFree, .{source});
    for ([_]*const fn (std.mem.Allocator, []const value.Value) cel_env.EvalError!value.Value{
        evalUrlGetHostname, evalUrlGetEscapedPath, evalUrlGetQuery,
    }) |getter| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, callAndFree, .{ getter, @as([]const value.Value, &.{source}) });
    }
}

const callAndFree = @import("../util/alloc_check.zig").callAndFree;
const cloneAndFree = @import("../util/alloc_check.zig").cloneAndFree;
