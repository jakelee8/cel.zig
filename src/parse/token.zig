const std = @import("std");
const span = @import("span.zig");
const strings = @import("string_table.zig");

pub const Tag = enum {
    eof,
    identifier,
    int_lit,
    uint_lit,
    float_lit,
    string_lit,
    bytes_lit,
    bool_true,
    bool_false,
    null_lit,
    in_kw,
    l_paren,
    r_paren,
    l_bracket,
    r_bracket,
    l_brace,
    r_brace,
    comma,
    dot,
    question,
    colon,
    plus,
    minus,
    star,
    slash,
    percent,
    bang,
    logical_and,
    logical_or,
    equal_equal,
    bang_equal,
    less,
    less_equal,
    greater,
    greater_equal,
};

pub const Data = union(enum) {
    none,
    string_id: strings.StringTable.Id,
    int_value: i64,
    uint_value: u64,
    float_value: f64,
};

pub const Token = struct {
    tag: Tag,
    where: span.Span,
    data: Data = .none,
};

pub fn isReservedWord(text: []const u8) bool {
    return std.mem.eql(u8, text, "as") or
        std.mem.eql(u8, text, "break") or
        std.mem.eql(u8, text, "const") or
        std.mem.eql(u8, text, "continue") or
        std.mem.eql(u8, text, "else") or
        std.mem.eql(u8, text, "for") or
        std.mem.eql(u8, text, "function") or
        std.mem.eql(u8, text, "if") or
        std.mem.eql(u8, text, "import") or
        std.mem.eql(u8, text, "let") or
        std.mem.eql(u8, text, "loop") or
        std.mem.eql(u8, text, "package") or
        std.mem.eql(u8, text, "namespace") or
        std.mem.eql(u8, text, "return") or
        std.mem.eql(u8, text, "var") or
        std.mem.eql(u8, text, "void") or
        std.mem.eql(u8, text, "while");
}

pub fn tagName(tag: Tag) []const u8 {
    return switch (tag) {
        .eof => "eof",
        .identifier => "identifier",
        .int_lit => "int",
        .uint_lit => "uint",
        .float_lit => "double",
        .string_lit => "string",
        .bytes_lit => "bytes",
        .bool_true => "true",
        .bool_false => "false",
        .null_lit => "null",
        .in_kw => "in",
        .l_paren => "(",
        .r_paren => ")",
        .l_bracket => "[",
        .r_bracket => "]",
        .l_brace => "{",
        .r_brace => "}",
        .comma => ",",
        .dot => ".",
        .question => "?",
        .colon => ":",
        .plus => "+",
        .minus => "-",
        .star => "*",
        .slash => "/",
        .percent => "%",
        .bang => "!",
        .logical_and => "&&",
        .logical_or => "||",
        .equal_equal => "==",
        .bang_equal => "!=",
        .less => "<",
        .less_equal => "<=",
        .greater => ">",
        .greater_equal => ">=",
    };
}

test "isReservedWord takes the reserved words and no other text" {
    const reserved = [_][]const u8{
        "as",  "break",  "const", "continue", "else",    "for",       "function",
        "if",  "import", "let",   "loop",     "package", "namespace", "return",
        "var", "void",   "while",
    };
    for (reserved) |word| try std.testing.expect(isReservedWord(word));
    for ([_][]const u8{ "foo", "bar", "true", "false", "null", "in", "", "IF", "PACKAGE" }) |word| {
        try std.testing.expect(!isReservedWord(word));
    }
}
