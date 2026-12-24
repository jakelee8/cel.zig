const std = @import("std");
const cel_env = @import("../env/env.zig");
const value = @import("../env/value.zig");
const network_ext = @import("network_ext.zig");

pub const urls_library = cel_env.Library{
    .name = "cel.lib.ext.urls",
    .install = installUrlsLibrary,
};

const url_vtable = value.HostValueVTable{
    .type_name = "cel.URL",
    .clone = cloneUrlValue,
    .deinit = deinitUrlValue,
    .eql = eqlUrlValue,
    .size = sizeUrlValue,
};

/// A URL, parsed once: the text, then the parts that the getters give which the
/// text does not hold in that form.
const UrlValue = struct {
    /// The text, the scheme in lower case, the host and the escaped path, one
    /// after the other.
    buffer: []u8,
    text_len: usize,
    scheme_end: usize,
    host_end: usize,
    /// What follows the `?`, in the text.
    query_start: usize,
    query_end: usize,

    fn text(self: UrlValue) []const u8 {
        return self.buffer[0..self.text_len];
    }
    fn scheme(self: UrlValue) []const u8 {
        return self.buffer[self.text_len..self.scheme_end];
    }
    /// The host with its port, decoded, an IPv6 address in brackets.
    fn host(self: UrlValue) []const u8 {
        return self.buffer[self.scheme_end..self.host_end];
    }
    fn escapedPath(self: UrlValue) []const u8 {
        return self.buffer[self.host_end..];
    }
    fn query(self: UrlValue) []const u8 {
        return self.buffer[self.query_start..self.query_end];
    }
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
    return wrapUrl(allocator, try parseUrl(allocator, args[0].string));
}

fn evalIsUrl(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    if (args.len != 1 or args[0] != .string) return value.RuntimeError.TypeMismatch;
    return .{ .bool = try isUrl(allocator, args[0].string) };
}

/// What `isURL` says of `text`. `gpa` holds no memory after the call.
pub fn isUrl(gpa: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!bool {
    const parsed = readUrl(gpa, text, .request) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TypeMismatch => return false,
    };
    gpa.free(parsed.buffer);
    return true;
}

fn evalUrlGetScheme(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    return value.string(allocator, (try extractUrl(args)).scheme());
}

fn evalUrlGetHost(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    return value.string(allocator, (try extractUrl(args)).host());
}

fn evalUrlGetHostname(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    return value.string(allocator, splitHostPort((try extractUrl(args)).host()).hostname);
}

fn evalUrlGetPort(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    return value.string(allocator, splitHostPort((try extractUrl(args)).host()).port);
}

fn evalUrlGetEscapedPath(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    return value.string(allocator, (try extractUrl(args)).escapedPath());
}

/// `url.Hostname` and `url.Port` of Go.
fn splitHostPort(host: []const u8) struct { hostname: []const u8, port: []const u8 } {
    var hostname = host;
    var port: []const u8 = "";
    if (std.mem.lastIndexOfScalar(u8, host, ':')) |colon| {
        if (isOptionalPort(host[colon..])) {
            hostname = host[0..colon];
            port = host[colon + 1 ..];
        }
    }
    if (std.mem.startsWith(u8, hostname, "[") and std.mem.endsWith(u8, hostname, "]")) {
        hostname = hostname[1 .. hostname.len - 1];
    }
    return .{ .hostname = hostname, .port = port };
}

/// Nothing, or a colon and digits.
fn isOptionalPort(port: []const u8) bool {
    if (port.len == 0) return true;
    if (port[0] != ':') return false;
    for (port[1..]) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }
    return true;
}

fn evalUrlGetQuery(allocator: std.mem.Allocator, args: []const value.Value) cel_env.EvalError!value.Value {
    const url = try extractUrl(args);
    var out: value.Value = .{ .map = .empty };
    errdefer out.deinit(allocator);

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
    var it = std.mem.splitScalar(u8, url.query(), '&');
    while (it.next()) |segment| {
        // As Go, which drops a segment with a semicolon.
        if (segment.len == 0 or std.mem.indexOfScalar(u8, segment, ';') != null) continue;
        const eq_idx = std.mem.indexOfScalar(u8, segment, '=') orelse segment.len;
        const raw_value = if (eq_idx < segment.len) segment[eq_idx + 1 ..] else "";
        try pairs.ensureUnusedCapacity(allocator, 1);
        const pair = pairs.addOneAssumeCapacity();
        pair.* = .{ .key = null, .text = null };
        pair.key = try decodeQueryText(allocator, segment[0..eq_idx]);
        pair.text = try decodeQueryText(allocator, raw_value);
    }

    const group = try value.firstOfEachKey(QueryPair, allocator, pairs.items, QueryPair.keyText);
    defer allocator.free(group);

    // In the order of the pairs, so the first pair of a key comes before the
    // others. Its `group` then holds the place of the key in `out`.
    for (pairs.items, 0..) |*pair, i| {
        const entry = if (group[i] == i) first: {
            try out.map.ensureUnusedCapacity(allocator, 1);
            group[i] = @intCast(out.map.items.len);
            out.map.appendAssumeCapacity(.{ .key = .{ .string = pair.key.? }, .value = .{ .list = .empty } });
            pair.key = null;
            break :first group[i];
        } else group[group[i]];
        try out.map.items[entry].value.list.append(allocator, .{ .string = pair.text.? });
        pair.text = null;
    }

    return out;
}

/// One `key=value` of a query, decoded. A part that moved to the result is
/// null.
const QueryPair = struct {
    key: ?[]u8,
    text: ?[]u8,

    fn keyText(self: QueryPair) []const u8 {
        return self.key.?;
    }
};

const ParseError = std.mem.Allocator.Error || error{TypeMismatch};

/// A URL as Kubernetes reads it: `url.ParseRequestURI` of Go says whether the
/// text is one, and `url.Parse`, which takes a fragment off, reads its parts.
fn parseUrl(allocator: std.mem.Allocator, text: []const u8) ParseError!UrlValue {
    if (!try isUrl(allocator, text)) return error.TypeMismatch;
    return readUrl(allocator, text, .reference);
}

/// The function of Go that reads a text.
const Reading = enum {
    /// `url.ParseRequestURI`: an absolute URL, a path that starts with `/`,
    /// or `*`. A `#` is part of the path or the query.
    request,
    /// `url.Parse`, here only of a text that `request` accepts: what follows a
    /// `#` is a fragment, and `//` without a scheme starts a host.
    reference,
};

fn readUrl(allocator: std.mem.Allocator, text: []const u8, reading: Reading) ParseError!UrlValue {
    if (text.len == 0) return error.TypeMismatch;
    for (text) |byte| {
        if (byte < ' ' or byte == 0x7f) return error.TypeMismatch;
    }
    const end = switch (reading) {
        .request => text.len,
        .reference => std.mem.indexOfScalar(u8, text, '#') orelse text.len,
    };
    // No getter gives the fragment, but an escape in it must be one.
    var fragment = end;
    while (std.mem.indexOfScalarPos(u8, text, fragment, '%')) |percent| : (fragment = percent + 1) {
        if (escapedByte(text[percent..]) == null) return error.TypeMismatch;
    }
    const scheme_len = try schemeLength(text[0..end]);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, text);
    _ = std.ascii.lowerString(try out.addManyAsSlice(allocator, scheme_len), text[0..scheme_len]);
    const scheme_end = out.items.len;

    const after_scheme = if (scheme_len == 0) 0 else scheme_len + 1;
    const query_mark = std.mem.indexOfScalarPos(u8, text[0..end], after_scheme, '?');
    const rest = text[after_scheme .. query_mark orelse end];

    var path: []const u8 = rest;
    if (!std.mem.startsWith(u8, rest, "/")) {
        // Without a slash, what follows a scheme is opaque: no host, no path.
        if (scheme_len == 0 and !std.mem.eql(u8, text, "*")) return error.TypeMismatch;
        if (scheme_len != 0) path = "";
    } else if (std.mem.startsWith(u8, rest, "//") and
        (scheme_len != 0 or (reading == .reference and !std.mem.startsWith(u8, rest, "///"))))
    {
        const authority_end = std.mem.indexOfScalarPos(u8, rest, 2, '/') orelse rest.len;
        path = rest[authority_end..];
        const authority = rest[2..authority_end];
        const at = std.mem.lastIndexOfScalar(u8, authority, '@');
        const lower = out.items[text.len..scheme_end];
        const strict = std.mem.eql(u8, lower, "http") or std.mem.eql(u8, lower, "https");
        try appendHost(allocator, &out, if (at) |i| authority[i + 1 ..] else authority, strict);
        if (at) |i| try checkUserinfo(authority[0..i]);
    }
    const host_end = out.items.len;
    try appendEscapedPath(allocator, &out, path);

    return .{
        .buffer = try out.toOwnedSlice(allocator),
        .text_len = text.len,
        .scheme_end = scheme_end,
        .host_end = host_end,
        .query_start = if (query_mark) |i| i + 1 else end,
        .query_end = end,
    };
}

/// The length of the scheme before the first `:`, or 0 when there is none.
fn schemeLength(text: []const u8) error{TypeMismatch}!usize {
    for (text, 0..) |byte, i| {
        switch (byte) {
            'a'...'z', 'A'...'Z' => {},
            '0'...'9', '+', '-', '.' => if (i == 0) return 0,
            ':' => return if (i == 0) error.TypeMismatch else i,
            else => return 0,
        }
    }
    return 0;
}

/// Where a byte or an escape stands, which decides what is allowed.
const Part = enum { host, zone };

/// The bytes that a host may hold as they are.
fn isHostByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "!$&'()*+,;=:[]<>\"-_.~", byte) != null;
}

/// The byte of the escape `%XX` at the start of `text`.
fn escapedByte(text: []const u8) ?u8 {
    if (text.len < 3 or !std.ascii.isHex(text[1]) or !std.ascii.isHex(text[2])) return null;
    return (std.fmt.charToDigit(text[1], 16) catch unreachable) << 4 |
        (std.fmt.charToDigit(text[2], 16) catch unreachable);
}

/// Appends a part of a host, decoded. An ASCII byte of a name may not be
/// escaped, except `%25`. A zone may hold escapes of the bytes that it could
/// hold as they are, and of a space.
fn appendDecoded(
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    text: []const u8,
    part: Part,
) ParseError!void {
    var i: usize = 0;
    while (i < text.len) {
        var byte = text[i];
        if (byte == '%') {
            byte = escapedByte(text[i..]) orelse return error.TypeMismatch;
            const is_percent = std.mem.eql(u8, text[i..][0..3], "%25");
            switch (part) {
                .host => if (byte < 0x80 and !is_percent) return error.TypeMismatch,
                .zone => if (!is_percent and byte != ' ' and !isHostByte(byte)) return error.TypeMismatch,
            }
            i += 3;
        } else {
            if (byte < 0x80 and !isHostByte(byte)) return error.TypeMismatch;
            i += 1;
        }
        try out.append(allocator, byte);
    }
}

/// Appends `host[:port]`, decoded, as `parseHost` of Go checks it. With
/// `strict`, as for http, a name holds one colon at most.
fn appendHost(
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    host: []const u8,
    strict: bool,
) ParseError!void {
    const open = std.mem.lastIndexOfScalar(u8, host, '[') orelse {
        if (std.mem.indexOfScalar(u8, host, ':')) |first| {
            const last = std.mem.lastIndexOfScalar(u8, host, ':').?;
            if (!isOptionalPort(host[if (strict) first else last..])) return error.TypeMismatch;
        }
        return appendDecoded(allocator, out, host, .host);
    };
    // Brackets hold an IPv6 address, with a zone after `%25`.
    if (open != 0) return error.TypeMismatch;
    const close = std.mem.lastIndexOfScalar(u8, host, ']') orelse return error.TypeMismatch;
    const port = host[close + 1 ..];
    if (!isOptionalPort(port)) return error.TypeMismatch;
    const literal = host[1..close];
    const zone = std.mem.indexOf(u8, literal, "%25") orelse literal.len;

    try out.append(allocator, '[');
    const start = out.items.len;
    try appendDecoded(allocator, out, literal[0..zone], .host);
    try appendDecoded(allocator, out, literal[zone..], .zone);
    var address: []const u8 = out.items[start..];
    if (std.mem.indexOfScalar(u8, address, '%')) |percent| {
        if (percent + 1 == address.len) return error.TypeMismatch;
        address = address[0..percent];
    }
    if (network_ext.parseIPv6(address) == null) return error.TypeMismatch;
    try out.append(allocator, ']');
    try out.appendSlice(allocator, port);
}

/// The user and password, which no getter gives.
fn checkUserinfo(userinfo: []const u8) error{TypeMismatch}!void {
    for (userinfo, 0..) |byte, i| {
        if (byte == '%') {
            if (escapedByte(userinfo[i..]) == null) return error.TypeMismatch;
        } else if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "-._:~!$&'()*+,;=@", byte) == null) {
            return error.TypeMismatch;
        }
    }
}

/// Appends `path` as the URL spells it: each `%XX` stays, so that `%2F` does
/// not become a separator, and each byte that a path cannot hold is escaped. A
/// `%` that starts no escape is an error, as in Go.
fn appendEscapedPath(
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    path: []const u8,
) ParseError!void {
    for (path, 0..) |byte, i| {
        if (byte == '%') {
            if (escapedByte(path[i..]) == null) return error.TypeMismatch;
        } else if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "-_.~$&+,/:;=@!'()*[]", byte) == null) {
            const hex = "0123456789ABCDEF";
            try out.appendSlice(allocator, &.{ '%', hex[byte >> 4], hex[byte & 0xf] });
            continue;
        }
        try out.append(allocator, byte);
    }
}

/// Takes ownership of `url.buffer`, also when it fails.
fn wrapUrl(allocator: std.mem.Allocator, url: UrlValue) std.mem.Allocator.Error!value.Value {
    errdefer allocator.free(url.buffer);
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
    out.* = typed.*;
    out.buffer = try allocator.dupe(u8, typed.buffer);
    return out;
}

fn deinitUrlValue(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const typed: *UrlValue = @ptrCast(@alignCast(ptr));
    allocator.free(typed.buffer);
    allocator.destroy(typed);
}

fn eqlUrlValue(lhs: *const anyopaque, rhs: *const anyopaque) bool {
    const left: *const UrlValue = @ptrCast(@alignCast(lhs));
    const right: *const UrlValue = @ptrCast(@alignCast(rhs));
    return std.mem.eql(u8, left.text(), right.text());
}

fn sizeUrlValue(ptr: *const anyopaque) usize {
    const typed: *const UrlValue = @ptrCast(@alignCast(ptr));
    return typed.buffer.len;
}

/// Decodes a query key or value: `+` is a space, and `%XX` is a byte. A `%`
/// that starts no escape stays.
fn decodeQueryText(allocator: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    const out = try allocator.alloc(u8, text.len);
    errdefer allocator.free(out);
    var len: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        var byte = text[i];
        if (byte == '+') byte = ' ';
        if (byte == '%') {
            if (escapedByte(text[i..])) |escaped| {
                byte = escaped;
                i += 2;
            }
        }
        out[len] = byte;
        len += 1;
    }
    return allocator.realloc(out, len);
}

test "urls library exposes parsed components" {
    try expectAllTrue(urls_library, &.{
        "isURL('https://example.com/path?k=a&k=b')",
        "url('https://[::1]:80/path?k=a&k=b').getHost() == '[::1]:80'",
        "url('https://[::1]:80/path?k=a&k=b').getHostname() == '::1'",
        "url('https://[::1]:80/path?k=a&k=b').getPort() == '80'",
        "url('https://example.com/path with spaces/').getEscapedPath() == '/path%20with%20spaces/'",
        "url('https://example.com/path?k=a&k=b').getQuery()['k'] == ['a', 'b']",
    });
}

test "a host that no URL library reads is refused, and the scheme is lower case" {
    try expectAllTrue(urls_library, &.{
        "!isURL(r'http://evil.com\\.good.com/')",
        "!isURL('http://evil.com%2f.good.com/')",
        "!isURL('http://a.com:8:80/')",
        "!isURL('http://good.com:8_0/')",
        "!isURL('http://h:+80/')",
        "url('HTTP://H/').getScheme() == 'http'",
        "url('/?a=%-0').getQuery() == {'a': ['%-0']}",
        "url('//example.com').getHostname() == 'example.com'",
        "isURL('*') && url('*').getEscapedPath() == '*'",
    });
}

test "a fragment is no part of the path or the query" {
    try expectAllTrue(urls_library, &.{
        "url('http://good.com/a/b?x=1&y=2#f').getQuery() == {'x': ['1'], 'y': ['2']}",
        "url('/p?role=user#x').getQuery() == {'role': ['user']}",
        "url('http://h/a#b?role=admin').getEscapedPath() == '/a'",
        "url('http://h/a#b?role=admin').getQuery() == {}",
        "isURL('/p?x#%zz')",
    });
    try expectAllFail(urls_library, &.{"url('/p?x#%zz')"});
}

test "URLs are read as Go reads them" {
    try expectAllTrue(urls_library, &go_url.trues);
    try expectAllFail(urls_library, &go_url.errors);
}

test "url helpers decode queries and expose empty hosts" {
    var path_only = try wrapUrl(std.testing.allocator, try parseUrl(std.testing.allocator, "/namespaces/default"));
    defer path_only.deinit(std.testing.allocator);
    var host = try evalUrlGetHost(std.testing.allocator, &.{path_only});
    defer host.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("", host.string);

    var wrapped = try wrapUrl(std.testing.allocator, try parseUrl(std.testing.allocator, "https://example.com/search?q=a+b&empty&k=1&k=2"));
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
    try expectAllTrue(urls_library, &.{
        "url('https://h/?x=1%26approved=true').getQuery() == {'x': ['1&approved=true']}",
        "url('/p?x=1%26approved=true').getQuery() == {'x': ['1&approved=true']}",
        "url('/p?role=%61dmin&a%3Db=c').getQuery() == {'role': ['admin'], 'a=b': ['c']}",
        "url('https://h/?q=a+b%2Bc&q=%zz').getQuery() == {'q': ['a b+c', '%zz']}",
        "url('https://h/a%2Fb/c d').getEscapedPath() == '/a%2Fb/c%20d'",
        "url('/a%2Fb/c d?x=1#f').getEscapedPath() == '/a%2Fb/c%20d'",
        "!isURL('https://h/%zz')",
    });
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

const go_url = @import("go_url.zig");
const expectAllTrue = @import("../util/eval_check.zig").expectAllTrue;
const expectAllFail = @import("../util/eval_check.zig").expectAllFail;
const callAndFree = @import("../util/alloc_check.zig").callAndFree;
const cloneAndFree = @import("../util/alloc_check.zig").cloneAndFree;
