// Changed for cel.zig, see CHANGES.md: searches go through `testing.zig`, and
// the tests of replacement and splitting are gone.
//! Behaviour tests for the public API, checking match results against the
//! semantics of Go's `regexp` package.

const std = @import("std");
const regex = @import("regexp.zig");
const testing = @import("testing.zig");

const ta = std.testing.allocator;

test "quoteMeta" {
    const q = try regex.quoteMeta(ta, "a.b*c");
    defer ta.free(q);
    try std.testing.expectEqualStrings("a\\.b\\*c", q);
}

test "invalid patterns fail with Go's error code" {
    // `code` is the syntax.ErrorCode Go 1.27.1's regexp.Compile reports.
    const bad = [_]struct { p: []const u8, code: []const u8, err: regex.ParseError }{
        .{ .p = "(", .code = "missing closing )", .err = error.MissingParen },
        .{ .p = "(abc", .code = "missing closing )", .err = error.MissingParen },
        .{ .p = ")", .code = "unexpected )", .err = error.UnexpectedParen },
        .{ .p = "a)", .code = "unexpected )", .err = error.UnexpectedParen },
        .{ .p = "[", .code = "missing closing ]", .err = error.MissingBracket },
        .{ .p = "[a-", .code = "missing closing ]", .err = error.MissingBracket },
        .{ .p = "a{2,1}", .code = "invalid repeat count", .err = error.InvalidRepeatSize },
        .{ .p = "a**", .code = "invalid nested repetition operator", .err = error.InvalidRepeatOp },
        .{ .p = "\\", .code = "trailing backslash at end of expression", .err = error.TrailingBackslash },
        .{ .p = "(?P<>x)", .code = "invalid named capture", .err = error.InvalidNamedCapture },
        .{ .p = "[z-a]", .code = "invalid character class range", .err = error.InvalidCharRange },
        .{ .p = "(?P<a)x)", .code = "invalid named capture", .err = error.InvalidNamedCapture },
        .{ .p = "x{1001}", .code = "invalid repeat count", .err = error.InvalidRepeatSize },
        .{ .p = "*", .code = "missing argument to repetition operator", .err = error.MissingRepeatArgument },
        .{ .p = "+", .code = "missing argument to repetition operator", .err = error.MissingRepeatArgument },
        .{ .p = "?", .code = "missing argument to repetition operator", .err = error.MissingRepeatArgument },
        .{ .p = "(?", .code = "invalid or unsupported Perl syntax", .err = error.InvalidPerlOp },
        .{ .p = "(?<", .code = "invalid or unsupported Perl syntax", .err = error.InvalidPerlOp },
        .{ .p = "\\x{110000}", .code = "invalid escape sequence", .err = error.InvalidEscape },
        .{ .p = "\\xG", .code = "invalid escape sequence", .err = error.InvalidEscape },
        .{ .p = "[[:bogus:]]", .code = "invalid character class range", .err = error.InvalidCharRange },
        .{ .p = "\\p{Nonexistent}", .code = "invalid character class range", .err = error.InvalidCharRange },
        .{ .p = "{2}", .code = "missing argument to repetition operator", .err = error.MissingRepeatArgument },
        .{ .p = "(?<\xff", .code = "invalid UTF-8", .err = error.InvalidUTF8 },
        .{ .p = "\\p{\xff}", .code = "invalid UTF-8", .err = error.InvalidUTF8 },
    };
    // No pattern of this table reaches these three.
    try std.testing.expectEqualStrings("invalid character class", regex.errorString(error.InvalidCharClass));
    try std.testing.expectEqualStrings("expression nests too deeply", regex.errorString(error.NestingDepth));
    try std.testing.expectEqualStrings("expression too large", regex.errorString(error.TooLarge));
    for (bad) |c| {
        try std.testing.expectEqualStrings(c.code, regex.errorString(c.err));
        if (regex.compile(ta, c.p)) |compiled| {
            var re = compiled;
            re.deinit();
            std.debug.print("expected error for pattern: /{s}/\n", .{c.p});
            return error.ShouldHaveErrored;
        } else |err| {
            try std.testing.expectEqual(c.err, err);
        }
    }
}

test "submatch padding for compiled-away group" {
    // (a){0} -> the group is simplified away, but the result must still be
    // padded to 2*(numSubexp+1). Go: FindStringSubmatchIndex("bc") == [0,0,-1,-1].
    var re = try regex.compile(ta, "(a){0}");
    defer re.deinit();
    try std.testing.expectEqual(@as(usize, 1), re.numSubexp());
    const idx = (try testing.findSubmatchIndex(re, ta, "bc")).?;
    defer ta.free(idx);
    try std.testing.expectEqualSlices(i64, &[_]i64{ 0, 0, -1, -1 }, idx);

    const subs = (try testing.findSubmatch(re, ta, "bc")).?;
    defer ta.free(subs);
    try std.testing.expectEqual(@as(usize, 2), subs.len);
    try std.testing.expectEqualStrings("", subs[0].?);
    try std.testing.expect(subs[1] == null);
}

test "first-byte acceleration preserves semantics" {
    // Case-insensitive literal: no literal prefix, but first_bytes = {P, p}.
    {
        var re = try regex.compile(ta, "(?i)performance");
        defer re.deinit();
        try std.testing.expectEqual(@as(usize, 2), re.first_bytes.len);
        try std.testing.expect(try testing.match(re, ta, "mid-sentence PERFormance test"));
        try std.testing.expect(!try testing.match(re, ta, "no hit in here at all"));
        const m = (try testing.findIndex(re, ta, "___pErFoRmAnCe")).?;
        try std.testing.expectEqual(@as(usize, 3), m.start);
    }
    // Zero-width assertion before the first rune: the skip must recompute the
    // boundary context, or \b would be evaluated with a stale flag.
    {
        var re = try regex.compile(ta, "\\bfoo");
        defer re.deinit();
        try std.testing.expect(re.first_bytes.len > 0);
        try std.testing.expect(!try testing.match(re, ta, "xxfoo")); // no boundary at 'f'
        try std.testing.expect(try testing.match(re, ta, "xx foo"));
    }
    // A fold cycle that leaves ASCII must disable the acceleration entirely,
    // not silently miss the exotic fold: (?i)k also matches U+212A KELVIN SIGN.
    {
        var re = try regex.compile(ta, "(?i)kilo");
        defer re.deinit();
        try std.testing.expectEqual(@as(usize, 0), re.first_bytes.len);
        try std.testing.expect(try testing.match(re, ta, "\u{212A}ilo"));
    }
}

test "one-pass engine under flag i" {
    var re = try regex.compile(ta, "\\A(?i)performance\\z");
    defer re.deinit();
    try std.testing.expect(re.onepass != null);
    try std.testing.expect(try testing.match(re, ta, "PERFORMANCE"));
    try std.testing.expect(try testing.match(re, ta, "Performance"));
    try std.testing.expect(!try testing.match(re, ta, "performances"));
    try std.testing.expect(!try testing.match(re, ta, "xperformance"));
}

test "one-pass literal-prefix skip" {
    var re = try regex.compile(ta, "\\Afoobar(\\d+)\\z");
    defer re.deinit();
    try std.testing.expect(re.onepass != null);
    try std.testing.expectEqualStrings("foobar", re.literalPrefix().prefix);
    const subs = (try testing.findSubmatch(re, ta, "foobar123")).?;
    defer ta.free(subs);
    try std.testing.expectEqualStrings("123", subs[1].?);
    try std.testing.expect(!try testing.match(re, ta, "fooba_123"));
    try std.testing.expect(!try testing.match(re, ta, "xfoobar12"));
    try std.testing.expect(!try testing.match(re, ta, "foobar"));
}

test "mustCompilePOSIX" {
    // Go: MustCompilePOSIX("a|ab").FindString("xab") == "ab";
    // FindAllString("abab a", -1) == [ab ab a].
    var re = regex.mustCompilePOSIX(ta, "a|ab");
    defer re.deinit();
    try std.testing.expectEqualStrings("ab", (try testing.find(re, ta, "xab")).?);
    const all = (try testing.findAll(re, ta, "abab a", -1)).?;
    defer ta.free(all);
    try std.testing.expectEqual(@as(usize, 3), all.len);
    try std.testing.expectEqualStrings("ab", all[0]);
    try std.testing.expectEqualStrings("ab", all[1]);
    try std.testing.expectEqualStrings("a", all[2]);
}

test "literal fast paths agree with engine results without allocations" {
    const cases = [_]struct { pattern: []const u8, input: []const u8 }{
        .{ .pattern = "needle", .input = "a needle in text" },
        .{ .pattern = "needle", .input = "absent" },
        .{ .pattern = "", .input = "\xff" },
        .{ .pattern = "日", .input = "\xff日本" },
        .{ .pattern = "a", .input = "\xffa" },
        .{ .pattern = "�", .input = "\xff" },
        .{ .pattern = "^a$", .input = "ba" },
        .{ .pattern = "(a)", .input = "ba" },
    };
    for (cases) |c| {
        var re = try regex.compile(ta, c.pattern);
        defer re.deinit();
        const expected = try testing.findSubmatchIndex(re, ta, c.input);
        defer if (expected) |m| ta.free(m);
        const actual = try testing.findIndex(re, ta, c.input);
        try std.testing.expectEqual(expected != null, actual != null);
        if (actual) |m| {
            try std.testing.expectEqual(@as(usize, @intCast(expected.?[0])), m.start);
            try std.testing.expectEqual(@as(usize, @intCast(expected.?[1])), m.end);
        }
        try std.testing.expectEqual(expected != null, try testing.match(re, ta, c.input));
        var scratch = regex.Scratch.init(ta);
        defer scratch.deinit();
        try std.testing.expectEqual(actual, try re.findIndexScratch(&scratch, c.input));
        try std.testing.expectEqual(expected != null, try re.matchScratch(&scratch, c.input));
    }
    var re = try regex.compile(ta, "needle");
    defer re.deinit();
    var failing = std.testing.FailingAllocator.init(ta, .{ .fail_index = 0 });
    try std.testing.expect(try testing.match(re, failing.allocator(), "find needle"));
    try std.testing.expectEqual(regex.Match{ .start = 5, .end = 11 }, (try testing.findIndex(re, failing.allocator(), "find needle")).?);
}
