//! Expectations of the small regex engine for each construct. Go's regexp
//! package generated every table here but the invalid patterns that Go
//! accepts: each result is `MatchString`.

const std = @import("std");
const cel_regex = @import("cel_regex.zig");

const Case = struct { pattern: []const u8, text: []const u8, match: bool };

fn check(cases: []const Case) !void {
    const gpa = std.testing.allocator;
    for (cases) |case| {
        errdefer std.debug.print("pattern {s} text {s}\n", .{ case.pattern, case.text });
        try std.testing.expectEqual(case.match, try cel_regex.matches(gpa, case.text, case.pattern));
    }
}

test "regex literals and dot" {
    try check(&.{
        .{ .pattern = "abc", .text = "xabcy", .match = true },
        .{ .pattern = "abc", .text = "ab", .match = false },
        .{ .pattern = "", .text = "", .match = true },
        .{ .pattern = "", .text = "ab", .match = true },
        .{ .pattern = "a.c", .text = "abc a\nc", .match = true },
        .{ .pattern = ".+", .text = "ab\ncd", .match = true },
        .{ .pattern = "日.語", .text = "日本語", .match = true },
        .{ .pattern = "a]", .text = "a]", .match = true },
        .{ .pattern = "}", .text = "a}", .match = true },
        .{ .pattern = "ñ+", .text = "añño", .match = true },
    });
}

test "regex anchors" {
    try check(&.{
        .{ .pattern = "^ab", .text = "abab", .match = true },
        .{ .pattern = "ab$", .text = "abab", .match = true },
        .{ .pattern = "^(admin|root)$", .text = "admin", .match = true },
        .{ .pattern = "^(admin|root)$", .text = "administrator", .match = false },
        .{ .pattern = "^$", .text = "", .match = true },
        .{ .pattern = "^$", .text = "a", .match = false },
        .{ .pattern = "a$", .text = "a\n", .match = false },
        .{ .pattern = "^b", .text = "a\nb", .match = false },
        .{ .pattern = "\\Aa", .text = "aa", .match = true },
        .{ .pattern = "a\\z", .text = "aa", .match = true },
        .{ .pattern = "a\\z", .text = "a\n", .match = false },
        .{ .pattern = "x^", .text = "x", .match = false },
        .{ .pattern = "$x", .text = "x", .match = false },
        .{ .pattern = "(^|,)a", .text = "a,a,ba", .match = true },
        .{ .pattern = "a*$", .text = "baa", .match = true },
        .{ .pattern = "^*a", .text = "a", .match = true },
    });
}

test "regex word boundaries" {
    try check(&.{
        .{ .pattern = "\\bfoo\\b", .text = "foo foobar afoo foo_ foo.", .match = true },
        .{ .pattern = "\\Bfoo", .text = "foo afoo", .match = true },
        .{ .pattern = "\\b", .text = "ab cd", .match = true },
        .{ .pattern = "\\B", .text = "ab cd", .match = true },
        .{ .pattern = "\\b", .text = "", .match = false },
        .{ .pattern = "\\B", .text = "", .match = true },
        .{ .pattern = "\\bé", .text = "é aé", .match = true },
        .{ .pattern = "a\\b", .text = "aé a_ a", .match = true },
    });
}

test "regex classes" {
    try check(&.{
        .{ .pattern = "[abc]+", .text = "xxbacz", .match = true },
        .{ .pattern = "[^abc]+", .text = "abxyzc", .match = true },
        .{ .pattern = "[a-cx-z]+", .text = "-abcdwxyz-", .match = true },
        .{ .pattern = "[]a]+", .text = "b]a]", .match = true },
        .{ .pattern = "[^]a]+", .text = "]abc]", .match = true },
        .{ .pattern = "[-a]+", .text = "b-a-", .match = true },
        .{ .pattern = "[a-]+", .text = "b-a-", .match = true },
        .{ .pattern = "[a-c-e]+", .text = "d-abce", .match = true },
        .{ .pattern = "[\\]\\-\\^\\\\]+", .text = "a]-^\\b", .match = true },
        .{ .pattern = "[\\n\\t]+", .text = "a\n\tb", .match = true },
        .{ .pattern = "[\\x41-\\x{43}]+", .text = "xABCD", .match = true },
        .{ .pattern = "[é-ü]+", .text = "aéöüz", .match = true },
        .{ .pattern = "[^a]", .text = "a\n", .match = true },
        .{ .pattern = "[.]", .text = "a.", .match = true },
        .{ .pattern = "[[]", .text = "a[", .match = true },
        .{ .pattern = "[a^]+", .text = "b^a", .match = true },
        .{ .pattern = "[\\d-z]+", .text = "a1-z2", .match = true },
        .{ .pattern = "[^\\x00-\\x{10FFFF}]", .text = "a", .match = false },
        .{ .pattern = "[[:alpha]+", .text = "x:[ahpl", .match = true },
    });
}

test "regex perl classes" {
    try check(&.{
        .{ .pattern = "\\d+", .text = "ab12cd3 ٣", .match = true },
        .{ .pattern = "\\D+", .text = "12ab34", .match = true },
        .{ .pattern = "\\w+", .text = "foo_1 é-bar", .match = true },
        .{ .pattern = "\\W+", .text = "foo é!bar", .match = true },
        .{ .pattern = "\\s+", .text = "a \t\n\x0c\rb\x0bc", .match = true },
        .{ .pattern = "\\S+", .text = " a\x0bb ", .match = true },
        .{ .pattern = "[\\d_]+", .text = "a1_2b", .match = true },
        .{ .pattern = "[^\\d\\s]+", .text = "1 ab 2", .match = true },
        .{ .pattern = "[\\W\\d]+", .text = "ab1!é2c", .match = true },
        .{ .pattern = "^\\d{3}-\\d{4}$", .text = "555-1234", .match = true },
    });
}

test "regex posix classes" {
    try check(&.{
        .{ .pattern = "[[:alnum:]]+", .text = "-aZ09_", .match = true },
        .{ .pattern = "[[:alpha:]]+", .text = "1aZ2", .match = true },
        .{ .pattern = "[[:ascii:]]+", .text = "é\x00a\x7fé", .match = true },
        .{ .pattern = "[[:blank:]]+", .text = "a \t\nb", .match = true },
        .{ .pattern = "[[:cntrl:]]+", .text = "a\x01\x1f\x7f b", .match = true },
        .{ .pattern = "[[:digit:]]+", .text = "a09b", .match = true },
        .{ .pattern = "[[:graph:]]+", .text = " !a~ ", .match = true },
        .{ .pattern = "[[:lower:]]+", .text = "AbcD", .match = true },
        .{ .pattern = "[[:print:]]+", .text = "\ta ~\n", .match = true },
        .{ .pattern = "[[:punct:]]+", .text = "a!/:@[`{~z0", .match = true },
        .{ .pattern = "[[:space:]]+", .text = "a \t\n\x0b\x0c\rb", .match = true },
        .{ .pattern = "[[:upper:]]+", .text = "aBCd", .match = true },
        .{ .pattern = "[[:word:]]+", .text = "-a_1-", .match = true },
        .{ .pattern = "[[:xdigit:]]+", .text = "xg09afAFG", .match = true },
        .{ .pattern = "[[:^alpha:]]+", .text = "ab12é cd", .match = true },
        .{ .pattern = "[^[:^digit:]]+", .text = "a12b", .match = true },
        .{ .pattern = "[^[:digit:][:space:]]+", .text = "1 ab 2", .match = true },
        .{ .pattern = "[:alpha:]+", .text = "x:alph:", .match = true },
    });
}

test "regex escapes" {
    try check(&.{
        .{ .pattern = "a\\nb", .text = "a\nb", .match = true },
        .{ .pattern = "\\t\\r\\f\\v\\a", .text = "\t\r\x0c\x0b\x07", .match = true },
        .{ .pattern = "\\x41\\x{1F600}\\x{e9}", .text = "A😀é", .match = true },
        .{ .pattern = "\\.\\*\\+\\?\\(\\)\\[\\]\\{\\}\\|\\^\\$\\\\", .text = ".*+?()[]{}|^$\\", .match = true },
        .{ .pattern = "\\-\\_\\<\\>\\/\\ \\#\\\"", .text = "-_<>/ #\"", .match = true },
        .{ .pattern = "\\Qa.b*\\E+", .text = "a.b** axb", .match = true },
        .{ .pattern = "\\Q(x|y)", .text = "(x|y)", .match = true },
        .{ .pattern = "x\\Q\\E*", .text = "xxx", .match = true },
        .{ .pattern = "\\Qab\\E{2}", .text = "abbab", .match = true },
    });
}

test "regex groups" {
    try check(&.{
        .{ .pattern = "(?:ab)+", .text = "ababx", .match = true },
        .{ .pattern = "(?P<user>a+)@(?<host>b+)", .text = "xaa@bbx", .match = true },
        .{ .pattern = "a(|b)c", .text = "ac abc", .match = true },
        .{ .pattern = "(a|ab)(c|bcd)", .text = "abcd", .match = true },
        .{ .pattern = "()", .text = "a", .match = true },
        .{ .pattern = "((a)b)+", .text = "ababab", .match = true },
        .{ .pattern = "a|ab|abc", .text = "abcd", .match = true },
        .{ .pattern = "x|", .text = "ax", .match = true },
    });
}

test "regex repeats" {
    try check(&.{
        .{ .pattern = "a*", .text = "baaa", .match = true },
        .{ .pattern = "a+", .text = "baaab", .match = true },
        .{ .pattern = "a?b", .text = "aab", .match = true },
        .{ .pattern = "a{3}", .text = "aaaaaaa", .match = true },
        .{ .pattern = "a{2,}", .text = "a aaaa", .match = true },
        .{ .pattern = "a{2,3}", .text = "aaaaaaaa", .match = true },
        .{ .pattern = "a{0}", .text = "aa", .match = true },
        .{ .pattern = "a{0,0}b", .text = "ab", .match = true },
        .{ .pattern = "a{0,2}", .text = "aaa", .match = true },
        .{ .pattern = "(ab){2}", .text = "ababab", .match = true },
        .{ .pattern = "(a{2}){3}", .text = "aaaaaaaaaaaa", .match = true },
        .{ .pattern = "(a|b){2,4}c", .text = "ababbac", .match = true },
        .{ .pattern = "(?:){1000}", .text = "a", .match = true },
        .{ .pattern = "((?:){100}){10}x", .text = "x", .match = true },
        .{ .pattern = "(a+)+b", .text = "aaab", .match = true },
        .{ .pattern = "(a*)*", .text = "baa", .match = true },
        .{ .pattern = "(a*)+b", .text = "aab", .match = true },
        .{ .pattern = "(a?){3,}", .text = "aaaaa", .match = true },
        .{ .pattern = "(^a?)*b", .text = "ab", .match = true },
        .{ .pattern = "(\\b)*a", .text = "a", .match = true },
        .{ .pattern = "(a|a)*b", .text = "aaab", .match = true },
        .{ .pattern = "a{1000}", .text = &@as([1001]u8, @splat('a')), .match = true },
    });
}

test "regex literal braces" {
    try check(&.{
        .{ .pattern = "{", .text = "a{", .match = true },
        .{ .pattern = "{}", .text = "{}", .match = true },
        .{ .pattern = "{a}", .text = "x{a}", .match = true },
        .{ .pattern = "a|{,3}", .text = "{,3}", .match = true },
        .{ .pattern = "({x)", .text = "{x", .match = true },
        .{ .pattern = "\\{\"a\":1\\}", .text = "{\"a\":1}", .match = true },
    });
}

test "regex flag i" {
    try check(&.{
        .{ .pattern = "(?i)abc", .text = "xAbCx", .match = true },
        .{ .pattern = "(?i)[a-c]+", .text = "AbCd", .match = true },
        .{ .pattern = "(?i)[^a]+", .text = "aAbB", .match = true },
        .{ .pattern = "(?i)k+", .text = "kK\u{212a}", .match = true },
        .{ .pattern = "(?i)s+", .text = "sS\u{17f}", .match = true },
        .{ .pattern = "(?i)\\x{212a}", .text = "k", .match = true },
        .{ .pattern = "(?i)\u{17f}", .text = "S", .match = true },
        .{ .pattern = "(?i)[j-l]+", .text = "JKL\u{212a}", .match = true },
        .{ .pattern = "(?i)\\w+", .text = "a\u{17f}\u{212a} é", .match = true },
        .{ .pattern = "(?i)\\W+", .text = "a\u{17f}\u{212a} é", .match = true },
        .{ .pattern = "(?i)[^\\W]+", .text = "-\u{17f}-", .match = true },
        .{ .pattern = "(?i)[[:upper:]]+", .text = "1ab\u{17f}", .match = true },
        .{ .pattern = "(?i)[[:^lower:]]+", .text = "aZ\u{17f}1", .match = true },
        .{ .pattern = "(?i)\\D+", .text = "1k\u{212a}2", .match = true },
        .{ .pattern = "(?i)日本+", .text = "日本本", .match = true },
        .{ .pattern = "(?i)😀a", .text = "😀A", .match = true },
        .{ .pattern = "a(?i)b", .text = "aB AB", .match = true },
        .{ .pattern = "a(?i:b)c", .text = "aBc aBC", .match = true },
        .{ .pattern = "(?i)a(?-i)b", .text = "Ab AB", .match = true },
        .{ .pattern = "((?i)a|b)c", .text = "Bc bC", .match = true },
        .{ .pattern = "(?i)\\Qab\\E", .text = "AB", .match = true },
    });
}

test "regex flags m and s" {
    try check(&.{
        .{ .pattern = "(?m)^b$", .text = "a\nb\nc", .match = true },
        .{ .pattern = "(?m)a$", .text = "a\na", .match = true },
        .{ .pattern = "(?m)^", .text = "a\nb\n", .match = true },
        .{ .pattern = "(?m)\\Ab", .text = "a\nb", .match = false },
        .{ .pattern = "(?m)a\\z", .text = "a\nb", .match = false },
        .{ .pattern = "(?s)a.b", .text = "a\nb", .match = true },
        .{ .pattern = "(?-s)a.b", .text = "a\nb", .match = false },
        .{ .pattern = "(?ms)^a.+c$", .text = "x\na\nb\nc\nd", .match = true },
        .{ .pattern = "(?s:.)+", .text = "a\nb", .match = true },
        .{ .pattern = "(?m-s)a.$", .text = "ab\nac\n", .match = true },
        .{ .pattern = "(?)a", .text = "a", .match = true },
        .{ .pattern = "(?U)ab", .text = "ab", .match = true },
    });
}

test "regex lazy" {
    try check(&.{
        .{ .pattern = "a*?", .text = "aaa", .match = true },
        .{ .pattern = "a+?b", .text = "aaab", .match = true },
        .{ .pattern = "a??b", .text = "ab", .match = true },
        .{ .pattern = "a{2}?", .text = "aaa", .match = true },
        .{ .pattern = "a{1,3}?c", .text = "aaac", .match = true },
        .{ .pattern = "<.*?>", .text = "<a><b>", .match = true },
        .{ .pattern = "(?U)a+", .text = "aaa", .match = true },
        .{ .pattern = "(?U)a{2,}b", .text = "aaab", .match = true },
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
