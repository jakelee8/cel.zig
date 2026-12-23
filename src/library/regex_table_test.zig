//! Expectations of the regex engine for each construct. Go's regexp package
//! generated every table here but the invalid patterns that Go accepts: each
//! result is `MatchString`, and `FindAllStringIndex` after `Longest`.

const std = @import("std");
const cel_regex = @import("cel_regex.zig");

const Span = [2]usize;

/// `all` is null for a pattern with a lazy quantifier.
const Case = struct { pattern: []const u8, text: []const u8, match: bool, all: ?[]const Span };

fn check(cases: []const Case) !void {
    const gpa = std.testing.allocator;
    for (cases) |case| {
        errdefer std.debug.print("pattern {s} text {s}\n", .{ case.pattern, case.text });
        try std.testing.expectEqual(case.match, try cel_regex.matches(gpa, case.text, case.pattern));
        const expected = case.all orelse {
            try std.testing.expectError(error.InvalidPattern, cel_regex.findAll(gpa, case.text, case.pattern));
            try std.testing.expectError(error.InvalidPattern, cel_regex.findFirst(gpa, case.text, case.pattern));
            continue;
        };
        const all = try cel_regex.findAll(gpa, case.text, case.pattern);
        defer gpa.free(all);
        // Go leaves out an empty match that follows a match directly.
        var spans: std.ArrayList(Span) = .empty;
        defer spans.deinit(gpa);
        for (all, 0..) |m, i| {
            if (i != 0 and m.start == m.end and m.start == all[i - 1].end) continue;
            try spans.append(gpa, .{ m.start, m.end });
        }
        try std.testing.expectEqualSlices(Span, expected, spans.items);
        const first = try cel_regex.findFirst(gpa, case.text, case.pattern);
        try std.testing.expectEqual(expected.len != 0, first != null);
        if (first) |m| try std.testing.expectEqual(expected[0], Span{ m.start, m.end });
    }
}

test "regex literals and dot" {
    try check(&.{
        .{ .pattern = "abc", .text = "xabcy", .match = true, .all = &.{.{ 1, 4 }} },
        .{ .pattern = "abc", .text = "ab", .match = false, .all = &.{} },
        .{ .pattern = "", .text = "", .match = true, .all = &.{.{ 0, 0 }} },
        .{ .pattern = "", .text = "ab", .match = true, .all = &.{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 2 } } },
        .{ .pattern = "a.c", .text = "abc a\nc", .match = true, .all = &.{.{ 0, 3 }} },
        .{ .pattern = ".+", .text = "ab\ncd", .match = true, .all = &.{ .{ 0, 2 }, .{ 3, 5 } } },
        .{ .pattern = "日.語", .text = "日本語", .match = true, .all = &.{.{ 0, 9 }} },
        .{ .pattern = "a]", .text = "a]", .match = true, .all = &.{.{ 0, 2 }} },
        .{ .pattern = "}", .text = "a}", .match = true, .all = &.{.{ 1, 2 }} },
        .{ .pattern = "ñ+", .text = "añño", .match = true, .all = &.{.{ 1, 5 }} },
    });
}

test "regex anchors" {
    try check(&.{
        .{ .pattern = "^ab", .text = "abab", .match = true, .all = &.{.{ 0, 2 }} },
        .{ .pattern = "ab$", .text = "abab", .match = true, .all = &.{.{ 2, 4 }} },
        .{ .pattern = "^(admin|root)$", .text = "admin", .match = true, .all = &.{.{ 0, 5 }} },
        .{ .pattern = "^(admin|root)$", .text = "administrator", .match = false, .all = &.{} },
        .{ .pattern = "^$", .text = "", .match = true, .all = &.{.{ 0, 0 }} },
        .{ .pattern = "^$", .text = "a", .match = false, .all = &.{} },
        .{ .pattern = "a$", .text = "a\n", .match = false, .all = &.{} },
        .{ .pattern = "^b", .text = "a\nb", .match = false, .all = &.{} },
        .{ .pattern = "\\Aa", .text = "aa", .match = true, .all = &.{.{ 0, 1 }} },
        .{ .pattern = "a\\z", .text = "aa", .match = true, .all = &.{.{ 1, 2 }} },
        .{ .pattern = "a\\z", .text = "a\n", .match = false, .all = &.{} },
        .{ .pattern = "x^", .text = "x", .match = false, .all = &.{} },
        .{ .pattern = "$x", .text = "x", .match = false, .all = &.{} },
        .{ .pattern = "(^|,)a", .text = "a,a,ba", .match = true, .all = &.{ .{ 0, 1 }, .{ 1, 3 } } },
        .{ .pattern = "a*$", .text = "baa", .match = true, .all = &.{.{ 1, 3 }} },
        .{ .pattern = "^*a", .text = "a", .match = true, .all = &.{.{ 0, 1 }} },
    });
}

test "regex word boundaries" {
    try check(&.{
        .{ .pattern = "\\bfoo\\b", .text = "foo foobar afoo foo_ foo.", .match = true, .all = &.{ .{ 0, 3 }, .{ 21, 24 } } },
        .{ .pattern = "\\Bfoo", .text = "foo afoo", .match = true, .all = &.{.{ 5, 8 }} },
        .{ .pattern = "\\b", .text = "ab cd", .match = true, .all = &.{ .{ 0, 0 }, .{ 2, 2 }, .{ 3, 3 }, .{ 5, 5 } } },
        .{ .pattern = "\\B", .text = "ab cd", .match = true, .all = &.{ .{ 1, 1 }, .{ 4, 4 } } },
        .{ .pattern = "\\b", .text = "", .match = false, .all = &.{} },
        .{ .pattern = "\\B", .text = "", .match = true, .all = &.{.{ 0, 0 }} },
        .{ .pattern = "\\bé", .text = "é aé", .match = true, .all = &.{.{ 4, 6 }} },
        .{ .pattern = "a\\b", .text = "aé a_ a", .match = true, .all = &.{ .{ 0, 1 }, .{ 7, 8 } } },
    });
}

test "regex classes" {
    try check(&.{
        .{ .pattern = "[abc]+", .text = "xxbacz", .match = true, .all = &.{.{ 2, 5 }} },
        .{ .pattern = "[^abc]+", .text = "abxyzc", .match = true, .all = &.{.{ 2, 5 }} },
        .{ .pattern = "[a-cx-z]+", .text = "-abcdwxyz-", .match = true, .all = &.{ .{ 1, 4 }, .{ 6, 9 } } },
        .{ .pattern = "[]a]+", .text = "b]a]", .match = true, .all = &.{.{ 1, 4 }} },
        .{ .pattern = "[^]a]+", .text = "]abc]", .match = true, .all = &.{.{ 2, 4 }} },
        .{ .pattern = "[-a]+", .text = "b-a-", .match = true, .all = &.{.{ 1, 4 }} },
        .{ .pattern = "[a-]+", .text = "b-a-", .match = true, .all = &.{.{ 1, 4 }} },
        .{ .pattern = "[a-c-e]+", .text = "d-abce", .match = true, .all = &.{.{ 1, 6 }} },
        .{ .pattern = "[\\]\\-\\^\\\\]+", .text = "a]-^\\b", .match = true, .all = &.{.{ 1, 5 }} },
        .{ .pattern = "[\\n\\t]+", .text = "a\n\tb", .match = true, .all = &.{.{ 1, 3 }} },
        .{ .pattern = "[\\x41-\\x{43}]+", .text = "xABCD", .match = true, .all = &.{.{ 1, 4 }} },
        .{ .pattern = "[é-ü]+", .text = "aéöüz", .match = true, .all = &.{.{ 1, 7 }} },
        .{ .pattern = "[^a]", .text = "a\n", .match = true, .all = &.{.{ 1, 2 }} },
        .{ .pattern = "[.]", .text = "a.", .match = true, .all = &.{.{ 1, 2 }} },
        .{ .pattern = "[[]", .text = "a[", .match = true, .all = &.{.{ 1, 2 }} },
        .{ .pattern = "[a^]+", .text = "b^a", .match = true, .all = &.{.{ 1, 3 }} },
        .{ .pattern = "[\\d-z]+", .text = "a1-z2", .match = true, .all = &.{.{ 1, 5 }} },
        .{ .pattern = "[^\\x00-\\x{10FFFF}]", .text = "a", .match = false, .all = &.{} },
        .{ .pattern = "[[:alpha]+", .text = "x:[ahpl", .match = true, .all = &.{.{ 1, 7 }} },
    });
}

test "regex perl classes" {
    try check(&.{
        .{ .pattern = "\\d+", .text = "ab12cd3 ٣", .match = true, .all = &.{ .{ 2, 4 }, .{ 6, 7 } } },
        .{ .pattern = "\\D+", .text = "12ab34", .match = true, .all = &.{.{ 2, 4 }} },
        .{ .pattern = "\\w+", .text = "foo_1 é-bar", .match = true, .all = &.{ .{ 0, 5 }, .{ 9, 12 } } },
        .{ .pattern = "\\W+", .text = "foo é!bar", .match = true, .all = &.{.{ 3, 7 }} },
        .{ .pattern = "\\s+", .text = "a \t\n\x0c\rb\x0bc", .match = true, .all = &.{.{ 1, 6 }} },
        .{ .pattern = "\\S+", .text = " a\x0bb ", .match = true, .all = &.{.{ 1, 4 }} },
        .{ .pattern = "[\\d_]+", .text = "a1_2b", .match = true, .all = &.{.{ 1, 4 }} },
        .{ .pattern = "[^\\d\\s]+", .text = "1 ab 2", .match = true, .all = &.{.{ 2, 4 }} },
        .{ .pattern = "[\\W\\d]+", .text = "ab1!é2c", .match = true, .all = &.{.{ 2, 7 }} },
        .{ .pattern = "^\\d{3}-\\d{4}$", .text = "555-1234", .match = true, .all = &.{.{ 0, 8 }} },
    });
}

test "regex posix classes" {
    try check(&.{
        .{ .pattern = "[[:alnum:]]+", .text = "-aZ09_", .match = true, .all = &.{.{ 1, 5 }} },
        .{ .pattern = "[[:alpha:]]+", .text = "1aZ2", .match = true, .all = &.{.{ 1, 3 }} },
        .{ .pattern = "[[:ascii:]]+", .text = "é\x00a\x7fé", .match = true, .all = &.{.{ 2, 5 }} },
        .{ .pattern = "[[:blank:]]+", .text = "a \t\nb", .match = true, .all = &.{.{ 1, 3 }} },
        .{ .pattern = "[[:cntrl:]]+", .text = "a\x01\x1f\x7f b", .match = true, .all = &.{.{ 1, 4 }} },
        .{ .pattern = "[[:digit:]]+", .text = "a09b", .match = true, .all = &.{.{ 1, 3 }} },
        .{ .pattern = "[[:graph:]]+", .text = " !a~ ", .match = true, .all = &.{.{ 1, 4 }} },
        .{ .pattern = "[[:lower:]]+", .text = "AbcD", .match = true, .all = &.{.{ 1, 3 }} },
        .{ .pattern = "[[:print:]]+", .text = "\ta ~\n", .match = true, .all = &.{.{ 1, 4 }} },
        .{ .pattern = "[[:punct:]]+", .text = "a!/:@[`{~z0", .match = true, .all = &.{.{ 1, 9 }} },
        .{ .pattern = "[[:space:]]+", .text = "a \t\n\x0b\x0c\rb", .match = true, .all = &.{.{ 1, 7 }} },
        .{ .pattern = "[[:upper:]]+", .text = "aBCd", .match = true, .all = &.{.{ 1, 3 }} },
        .{ .pattern = "[[:word:]]+", .text = "-a_1-", .match = true, .all = &.{.{ 1, 4 }} },
        .{ .pattern = "[[:xdigit:]]+", .text = "xg09afAFG", .match = true, .all = &.{.{ 2, 8 }} },
        .{ .pattern = "[[:^alpha:]]+", .text = "ab12é cd", .match = true, .all = &.{.{ 2, 7 }} },
        .{ .pattern = "[^[:^digit:]]+", .text = "a12b", .match = true, .all = &.{.{ 1, 3 }} },
        .{ .pattern = "[^[:digit:][:space:]]+", .text = "1 ab 2", .match = true, .all = &.{.{ 2, 4 }} },
        .{ .pattern = "[:alpha:]+", .text = "x:alph:", .match = true, .all = &.{.{ 1, 7 }} },
    });
}

test "regex escapes" {
    try check(&.{
        .{ .pattern = "a\\nb", .text = "a\nb", .match = true, .all = &.{.{ 0, 3 }} },
        .{ .pattern = "\\t\\r\\f\\v\\a", .text = "\t\r\x0c\x0b\x07", .match = true, .all = &.{.{ 0, 5 }} },
        .{ .pattern = "\\x41\\x{1F600}\\x{e9}", .text = "A😀é", .match = true, .all = &.{.{ 0, 7 }} },
        .{ .pattern = "\\.\\*\\+\\?\\(\\)\\[\\]\\{\\}\\|\\^\\$\\\\", .text = ".*+?()[]{}|^$\\", .match = true, .all = &.{.{ 0, 14 }} },
        .{ .pattern = "\\-\\_\\<\\>\\/\\ \\#\\\"", .text = "-_<>/ #\"", .match = true, .all = &.{.{ 0, 8 }} },
        .{ .pattern = "\\Qa.b*\\E+", .text = "a.b** axb", .match = true, .all = &.{.{ 0, 5 }} },
        .{ .pattern = "\\Q(x|y)", .text = "(x|y)", .match = true, .all = &.{.{ 0, 5 }} },
        .{ .pattern = "x\\Q\\E*", .text = "xxx", .match = true, .all = &.{.{ 0, 3 }} },
        .{ .pattern = "\\Qab\\E{2}", .text = "abbab", .match = true, .all = &.{.{ 0, 3 }} },
    });
}

test "regex groups" {
    try check(&.{
        .{ .pattern = "(?:ab)+", .text = "ababx", .match = true, .all = &.{.{ 0, 4 }} },
        .{ .pattern = "(?P<user>a+)@(?<host>b+)", .text = "xaa@bbx", .match = true, .all = &.{.{ 1, 6 }} },
        .{ .pattern = "a(|b)c", .text = "ac abc", .match = true, .all = &.{ .{ 0, 2 }, .{ 3, 6 } } },
        .{ .pattern = "(a|ab)(c|bcd)", .text = "abcd", .match = true, .all = &.{.{ 0, 4 }} },
        .{ .pattern = "()", .text = "a", .match = true, .all = &.{ .{ 0, 0 }, .{ 1, 1 } } },
        .{ .pattern = "((a)b)+", .text = "ababab", .match = true, .all = &.{.{ 0, 6 }} },
        .{ .pattern = "a|ab|abc", .text = "abcd", .match = true, .all = &.{.{ 0, 3 }} },
        .{ .pattern = "x|", .text = "ax", .match = true, .all = &.{ .{ 0, 0 }, .{ 1, 2 } } },
    });
}

test "regex repeats" {
    try check(&.{
        .{ .pattern = "a*", .text = "baaa", .match = true, .all = &.{ .{ 0, 0 }, .{ 1, 4 } } },
        .{ .pattern = "a+", .text = "baaab", .match = true, .all = &.{.{ 1, 4 }} },
        .{ .pattern = "a?b", .text = "aab", .match = true, .all = &.{.{ 1, 3 }} },
        .{ .pattern = "a{3}", .text = "aaaaaaa", .match = true, .all = &.{ .{ 0, 3 }, .{ 3, 6 } } },
        .{ .pattern = "a{2,}", .text = "a aaaa", .match = true, .all = &.{.{ 2, 6 }} },
        .{ .pattern = "a{2,3}", .text = "aaaaaaaa", .match = true, .all = &.{ .{ 0, 3 }, .{ 3, 6 }, .{ 6, 8 } } },
        .{ .pattern = "a{0}", .text = "aa", .match = true, .all = &.{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 2 } } },
        .{ .pattern = "a{0,0}b", .text = "ab", .match = true, .all = &.{.{ 1, 2 }} },
        .{ .pattern = "a{0,2}", .text = "aaa", .match = true, .all = &.{ .{ 0, 2 }, .{ 2, 3 } } },
        .{ .pattern = "(ab){2}", .text = "ababab", .match = true, .all = &.{.{ 0, 4 }} },
        .{ .pattern = "(a{2}){3}", .text = "aaaaaaaaaaaa", .match = true, .all = &.{ .{ 0, 6 }, .{ 6, 12 } } },
        .{ .pattern = "(a|b){2,4}c", .text = "ababbac", .match = true, .all = &.{.{ 2, 7 }} },
        .{ .pattern = "(?:){1000}", .text = "a", .match = true, .all = &.{ .{ 0, 0 }, .{ 1, 1 } } },
        .{ .pattern = "((?:){100}){10}x", .text = "x", .match = true, .all = &.{.{ 0, 1 }} },
        .{ .pattern = "(a+)+b", .text = "aaab", .match = true, .all = &.{.{ 0, 4 }} },
        .{ .pattern = "(a*)*", .text = "baa", .match = true, .all = &.{ .{ 0, 0 }, .{ 1, 3 } } },
        .{ .pattern = "(a*)+b", .text = "aab", .match = true, .all = &.{.{ 0, 3 }} },
        .{ .pattern = "(a?){3,}", .text = "aaaaa", .match = true, .all = &.{.{ 0, 5 }} },
        .{ .pattern = "(^a?)*b", .text = "ab", .match = true, .all = &.{.{ 0, 2 }} },
        .{ .pattern = "(\\b)*a", .text = "a", .match = true, .all = &.{.{ 0, 1 }} },
        .{ .pattern = "(a|a)*b", .text = "aaab", .match = true, .all = &.{.{ 0, 4 }} },
        .{ .pattern = "a{1000}", .text = &@as([1001]u8, @splat('a')), .match = true, .all = &.{.{ 0, 1000 }} },
    });
}

test "regex literal braces" {
    try check(&.{
        .{ .pattern = "{", .text = "a{", .match = true, .all = &.{.{ 1, 2 }} },
        .{ .pattern = "{}", .text = "{}", .match = true, .all = &.{.{ 0, 2 }} },
        .{ .pattern = "{a}", .text = "x{a}", .match = true, .all = &.{.{ 1, 4 }} },
        .{ .pattern = "a|{,3}", .text = "{,3}", .match = true, .all = &.{.{ 0, 4 }} },
        .{ .pattern = "({x)", .text = "{x", .match = true, .all = &.{.{ 0, 2 }} },
        .{ .pattern = "\\{\"a\":1\\}", .text = "{\"a\":1}", .match = true, .all = &.{.{ 0, 7 }} },
    });
}

test "regex flag i" {
    try check(&.{
        .{ .pattern = "(?i)abc", .text = "xAbCx", .match = true, .all = &.{.{ 1, 4 }} },
        .{ .pattern = "(?i)[a-c]+", .text = "AbCd", .match = true, .all = &.{.{ 0, 3 }} },
        .{ .pattern = "(?i)[^a]+", .text = "aAbB", .match = true, .all = &.{.{ 2, 4 }} },
        .{ .pattern = "(?i)k+", .text = "kK\u{212a}", .match = true, .all = &.{.{ 0, 5 }} },
        .{ .pattern = "(?i)s+", .text = "sS\u{17f}", .match = true, .all = &.{.{ 0, 4 }} },
        .{ .pattern = "(?i)\\x{212a}", .text = "k", .match = true, .all = &.{.{ 0, 1 }} },
        .{ .pattern = "(?i)\u{17f}", .text = "S", .match = true, .all = &.{.{ 0, 1 }} },
        .{ .pattern = "(?i)[j-l]+", .text = "JKL\u{212a}", .match = true, .all = &.{.{ 0, 6 }} },
        .{ .pattern = "(?i)\\w+", .text = "a\u{17f}\u{212a} é", .match = true, .all = &.{.{ 0, 6 }} },
        .{ .pattern = "(?i)\\W+", .text = "a\u{17f}\u{212a} é", .match = true, .all = &.{.{ 6, 9 }} },
        .{ .pattern = "(?i)[^\\W]+", .text = "-\u{17f}-", .match = true, .all = &.{.{ 1, 3 }} },
        .{ .pattern = "(?i)[[:upper:]]+", .text = "1ab\u{17f}", .match = true, .all = &.{.{ 1, 5 }} },
        .{ .pattern = "(?i)[[:^lower:]]+", .text = "aZ\u{17f}1", .match = true, .all = &.{.{ 4, 5 }} },
        .{ .pattern = "(?i)\\D+", .text = "1k\u{212a}2", .match = true, .all = &.{.{ 1, 5 }} },
        .{ .pattern = "(?i)日本+", .text = "日本本", .match = true, .all = &.{.{ 0, 9 }} },
        .{ .pattern = "(?i)😀a", .text = "😀A", .match = true, .all = &.{.{ 0, 5 }} },
        .{ .pattern = "a(?i)b", .text = "aB AB", .match = true, .all = &.{.{ 0, 2 }} },
        .{ .pattern = "a(?i:b)c", .text = "aBc aBC", .match = true, .all = &.{.{ 0, 3 }} },
        .{ .pattern = "(?i)a(?-i)b", .text = "Ab AB", .match = true, .all = &.{.{ 0, 2 }} },
        .{ .pattern = "((?i)a|b)c", .text = "Bc bC", .match = true, .all = &.{.{ 0, 2 }} },
        .{ .pattern = "(?i)\\Qab\\E", .text = "AB", .match = true, .all = &.{.{ 0, 2 }} },
    });
}

test "regex flags m and s" {
    try check(&.{
        .{ .pattern = "(?m)^b$", .text = "a\nb\nc", .match = true, .all = &.{.{ 2, 3 }} },
        .{ .pattern = "(?m)a$", .text = "a\na", .match = true, .all = &.{ .{ 0, 1 }, .{ 2, 3 } } },
        .{ .pattern = "(?m)^", .text = "a\nb\n", .match = true, .all = &.{ .{ 0, 0 }, .{ 2, 2 }, .{ 4, 4 } } },
        .{ .pattern = "(?m)\\Ab", .text = "a\nb", .match = false, .all = &.{} },
        .{ .pattern = "(?m)a\\z", .text = "a\nb", .match = false, .all = &.{} },
        .{ .pattern = "(?s)a.b", .text = "a\nb", .match = true, .all = &.{.{ 0, 3 }} },
        .{ .pattern = "(?-s)a.b", .text = "a\nb", .match = false, .all = &.{} },
        .{ .pattern = "(?ms)^a.+c$", .text = "x\na\nb\nc\nd", .match = true, .all = &.{.{ 2, 7 }} },
        .{ .pattern = "(?s:.)+", .text = "a\nb", .match = true, .all = &.{.{ 0, 3 }} },
        .{ .pattern = "(?m-s)a.$", .text = "ab\nac\n", .match = true, .all = &.{ .{ 0, 2 }, .{ 3, 5 } } },
        .{ .pattern = "(?)a", .text = "a", .match = true, .all = &.{.{ 0, 1 }} },
        .{ .pattern = "(?U)ab", .text = "ab", .match = true, .all = &.{.{ 0, 2 }} },
    });
}

test "regex lazy" {
    try check(&.{
        .{ .pattern = "a*?", .text = "aaa", .match = true, .all = null },
        .{ .pattern = "a+?b", .text = "aaab", .match = true, .all = null },
        .{ .pattern = "a??b", .text = "ab", .match = true, .all = null },
        .{ .pattern = "a{2}?", .text = "aaa", .match = true, .all = null },
        .{ .pattern = "a{1,3}?c", .text = "aaac", .match = true, .all = null },
        .{ .pattern = "<.*?>", .text = "<a><b>", .match = true, .all = null },
        .{ .pattern = "(?U)a+", .text = "aaa", .match = true, .all = null },
        .{ .pattern = "(?U)a{2,}b", .text = "aaab", .match = true, .all = null },
    });
}

test "regex rejects what Go rejects" {
    for ([_][]const u8{
        "(abc",
        "abc)",
        "\\",
        "a{3,1}",
        "*a",
        "+",
        "?",
        "a|*",
        "(*)",
        "{2}",
        "a**",
        "a*+",
        "a++",
        "a{2}*",
        "a*{2}",
        "a???",
        "a{1001}",
        "a{1,1001}",
        "[",
        "[a",
        "[]",
        "[^]",
        "[z-a]",
        "[a-\\d]",
        "[\\b]",
        "[\\Q]",
        "[[:nope:]]",
        "[\\",
        "[a-",
        "\\1",
        "\\8",
        "\\Z",
        "\\C",
        "\\G",
        "\\E",
        "\\y",
        "\\é",
        "\\c",
        "\\u0041",
        "\\k<n>",
        "\\x",
        "\\x4",
        "\\xZZ",
        "\\x{}",
        "\\x{41",
        "\\x{110000}",
        "(?=a)",
        "(?!a)",
        "(?<=a)",
        "(?<!a)",
        "(?>a)",
        "(?x)a",
        "(?i",
        "(?-)a",
        "(?i-)a",
        "(?--i)a",
        "(?#c)",
        "(?P=n)",
        "(?P<>a)",
        "(?<a-b>c)",
        "(?P<a",
        "(?",
    }) |pattern| {
        errdefer std.debug.print("pattern {s}\n", .{pattern});
        try std.testing.expectError(error.InvalidPattern, cel_regex.matches(std.testing.allocator, "a", pattern));
    }
}

test "regex rejects constructs that Go accepts" {
    for ([_][]const u8{
        "a{",
        "a{}",
        "a{,3}",
        "a{x",
        "\\pL",
        "\\PL",
        "\\p{Greek}",
        "[\\pL]",
        "\\0",
        "\\012",
        "\\123",
        "[\\0]",
        "(?i)é",
        "(?i)É+",
        "(?i)[é]",
        "(?i)[^é]",
        "(?i)[a-é]",
        "(?i)σ",
        "(?i)\\x{e9}",
        "(?i)µ",
        "(?i)Ａ",
        "(?i)[\\x00-\\x{10FFFF}]",
        "(?i)\\Qé\\E",
    }) |pattern| {
        errdefer std.debug.print("pattern {s}\n", .{pattern});
        try std.testing.expectError(error.InvalidPattern, cel_regex.matches(std.testing.allocator, "a", pattern));
    }
}
