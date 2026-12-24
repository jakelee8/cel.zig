//! Numbers as Go's `strconv` reads them in text, which cel-go uses. The
//! grammar is written here. `std.fmt`, whose grammar is wider, converts only
//! decimal text that it accepted, without its underscores, with which
//! `std.fmt.parseFloat` can round a long number down. A hexadecimal number is
//! converted here, because it rounds a long one of those down as well.

const std = @import("std");

/// An integer in base 10, as `ParseInt` and `ParseUint` read it: digits, and
/// for a signed type a sign before them.
pub fn parseInt(comptime T: type, text: []const u8) std.fmt.ParseIntError!T {
    var digits = text;
    if (@typeInfo(T).int.signedness == .signed) digits = text[signLength(text)..];
    if (digits.len == 0) return error.InvalidCharacter;
    for (digits) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidCharacter;
    }
    return std.fmt.parseInt(T, text, 10);
}

/// A double, as `ParseFloat` reads it. Null when the text is none, and when
/// it is a number beyond the range of a double. `gpa` holds no memory after
/// the call.
pub fn parseFloat(gpa: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!?f64 {
    switch (scanFloat(text) orelse return null) {
        .word => return std.fmt.parseFloat(f64, text) catch null,
        .decimal => {
            const joined: ?[]u8 = if (std.mem.findScalar(u8, text, '_') != null)
                try std.mem.replaceOwned(u8, gpa, text, "_", "")
            else
                null;
            defer if (joined) |bytes| gpa.free(bytes);
            const value = std.fmt.parseFloat(f64, joined orelse text) catch return null;
            return if (std.math.isFinite(value)) value else null;
        },
        .hex => |hex| return hex.value(),
    }
}

/// The longest text of `formatFloat`.
pub const max_float_len = 32;

/// A double as `%g` of Go writes it, which cel-go does and `parseFloat` reads
/// back: the shortest digits, with an exponent below 1e-4 and from 1e6 on, and
/// `NaN`, `+Inf` and `-Inf`.
pub fn formatFloat(buffer: *[max_float_len]u8, number: f64) []const u8 {
    if (std.math.isNan(number)) return "NaN";
    if (std.math.isInf(number)) return if (number > 0) "+Inf" else "-Inf";
    var scientific_buffer: [max_float_len]u8 = undefined;
    const scientific = std.fmt.bufPrint(&scientific_buffer, "{e}", .{number}) catch unreachable;
    const e = std.mem.lastIndexOfScalar(u8, scientific, 'e').?;
    const exponent = std.fmt.parseInt(i16, scientific[e + 1 ..], 10) catch unreachable;
    if (exponent >= -4 and exponent < 6) {
        return std.fmt.bufPrint(buffer, "{d}", .{number}) catch unreachable;
    }
    const sign: u8 = if (exponent < 0) '-' else '+';
    return std.fmt.bufPrint(buffer, "{s}e{c}{d:0>2}", .{ scientific[0..e], sign, @abs(exponent) }) catch unreachable;
}

const Float = union(enum) {
    /// `inf`, `infinity` or `nan`.
    word,
    /// Decimal digits, which stand for a finite value.
    decimal,
    hex: Hex,
};

/// A hexadecimal number: `mantissa * 2^exponent`, and a little more when
/// `truncated`.
const Hex = struct {
    negative: bool,
    mantissa: u64 = 0,
    exponent: i64 = 0,
    truncated: bool = false,

    /// Adds the next digit of the mantissa. The first 16 that count are kept.
    fn push(hex: *Hex, digit: u8, after_point: bool) void {
        if (hex.mantissa >> 60 == 0) {
            const nibble = std.fmt.charToDigit(digit, 16) catch unreachable;
            hex.mantissa = hex.mantissa << 4 | nibble;
            if (after_point) hex.exponent -= 4;
        } else {
            if (digit != '0') hex.truncated = true;
            if (!after_point) hex.exponent += 4;
        }
    }

    /// The nearest double, or the even one of two, as `atofHex` of Go rounds.
    /// Null beyond the range of a double.
    fn value(hex: Hex) ?f64 {
        const mantissa_bits = std.math.floatMantissaBits(f64);
        const sign = @as(u64, @intFromBool(hex.negative)) << 63;
        if (hex.mantissa == 0) return @bitCast(sign);
        // The top bit of the mantissa goes two places above that of a double,
        // for the two bits that decide the rounding.
        const top: i64 = 63 - @clz(hex.mantissa);
        const shift = top - (mantissa_bits + 2);
        var mantissa = if (shift > 0)
            hex.mantissa >> @intCast(shift) | @intFromBool(hex.mantissa & (@as(u64, 1) << @intCast(shift)) - 1 != 0)
        else
            hex.mantissa << @intCast(-shift);
        mantissa |= @intFromBool(hex.truncated);
        var exponent = hex.exponent + top;
        // A subnormal number has fewer bits.
        const min_exponent = std.math.floatExponentMin(f64);
        while (mantissa > 1 and exponent < min_exponent) : (exponent += 1) {
            mantissa = mantissa >> 1 | (mantissa & 1);
        }
        var rounding = mantissa & 3;
        mantissa >>= 2;
        rounding |= mantissa & 1;
        if (rounding == 3) mantissa += 1;
        if (mantissa >> (mantissa_bits + 1) != 0) {
            mantissa >>= 1;
            exponent += 1;
        }
        if (exponent > std.math.floatExponentMax(f64)) return null;
        const biased: u64 = if (mantissa >> mantissa_bits == 0)
            0
        else
            @intCast(exponent + std.math.floatExponentMax(f64));
        return @bitCast(sign | biased << mantissa_bits | (mantissa & (@as(u64, 1) << mantissa_bits) - 1));
    }
};

/// What `text` spells, by `special`, `readFloat` and `underscoreOK` of Go.
fn scanFloat(text: []const u8) ?Float {
    const sign = signLength(text);
    var rest = text[sign..];
    const eql = std.ascii.eqlIgnoreCase;
    if (eql(rest, "inf") or eql(rest, "infinity") or (sign == 0 and eql(rest, "nan"))) return .word;

    const is_hex = rest.len > 2 and rest[0] == '0' and std.ascii.toLower(rest[1]) == 'x';
    if (is_hex) rest = rest[2..];
    var hex: Hex = .{ .negative = sign != 0 and text[0] == '-' };
    // The mantissa: digits, with one point among them or at an end. An
    // underscore stands between two digits, or between `0x` and a digit.
    var digits = false;
    var point = false;
    var after_digit = is_hex;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (isDigit(rest[i], is_hex)) {
            digits = true;
            after_digit = true;
            if (is_hex) hex.push(rest[i], point);
        } else if (rest[i] == '_') {
            if (!after_digit or i + 1 == rest.len or !isDigit(rest[i + 1], is_hex)) return null;
            after_digit = false;
        } else if (rest[i] == '.' and !point) {
            point = true;
            after_digit = false;
        } else break;
    }
    if (!digits) return null;
    rest = rest[i..];

    // The exponent, which a hexadecimal number needs. Its digits are decimal.
    if (rest.len == 0) return if (is_hex) null else .decimal;
    if (std.ascii.toLower(rest[0]) != @as(u8, if (is_hex) 'p' else 'e')) return null;
    rest = rest[1..];
    const negative = rest.len != 0 and rest[0] == '-';
    rest = rest[signLength(rest)..];
    if (rest.len == 0) return null;
    var exponent: i64 = 0;
    for (rest, 0..) |byte, at| {
        if (std.ascii.isDigit(byte)) {
            // Far beyond each double, as Go bounds it.
            if (exponent < 10000) exponent = exponent * 10 + (byte - '0');
        } else if (byte != '_' or at == 0 or rest[at - 1] == '_' or
            at + 1 == rest.len or !std.ascii.isDigit(rest[at + 1])) return null;
    }
    if (!is_hex) return .decimal;
    hex.exponent += if (negative) -exponent else exponent;
    return .{ .hex = hex };
}

fn signLength(text: []const u8) usize {
    return @intFromBool(text.len != 0 and (text[0] == '+' or text[0] == '-'));
}

fn isDigit(byte: u8, hex: bool) bool {
    return if (hex) std.ascii.isHex(byte) else std.ascii.isDigit(byte);
}

/// What `ParseFloat`, `ParseInt` and `ParseUint` of Go read in each text: the
/// bits of the double, the int64 and the uint64.
const go_results = [_]struct { []const u8, ?u64, ?i64, ?u64 }{
    .{ "", null, null, null },
    .{ "+", null, null, null },
    .{ ".", null, null, null },
    .{ "x", null, null, null },
    .{ "0", 0x0000000000000000, 0, 0 },
    .{ "1", 0x3ff0000000000000, 1, 1 },
    .{ "+1", 0x3ff0000000000000, 1, null },
    .{ "-1", 0xbff0000000000000, -1, null },
    .{ "-0", 0x8000000000000000, 0, null },
    .{ "+0", 0x0000000000000000, 0, null },
    .{ "08", 0x4020000000000000, 8, 8 },
    .{ "9_007199254740993.0001", 0x4340000000000001, null, null },
    .{ "3_0087093772191810.005", 0x435ab9035a276211, null, null },
    .{ "1_0", 0x4024000000000000, null, null },
    .{ "_1", null, null, null },
    .{ "1_", null, null, null },
    .{ "1__0", null, null, null },
    .{ "1.", 0x3ff0000000000000, null, null },
    .{ ".1", 0x3fb999999999999a, null, null },
    .{ "1.5", 0x3ff8000000000000, null, null },
    .{ "1..5", null, null, null },
    .{ "1._5", null, null, null },
    .{ "1_.5", null, null, null },
    .{ "1e", null, null, null },
    .{ "1e1", 0x4024000000000000, null, null },
    .{ "1E+1", 0x4024000000000000, null, null },
    .{ "1e-1", 0x3fb999999999999a, null, null },
    .{ "1e+", null, null, null },
    .{ "e1", null, null, null },
    .{ ".e1", null, null, null },
    .{ "1e1.0", null, null, null },
    .{ "1e1_0", 0x4202a05f20000000, null, null },
    .{ "1e_1", null, null, null },
    .{ "1e1_", null, null, null },
    .{ "0x", null, null, null },
    .{ "0x1", null, null, null },
    .{ "0X1P1", 0x4000000000000000, null, null },
    .{ "0x1p1", 0x4000000000000000, null, null },
    .{ "0x1.8p1", 0x4008000000000000, null, null },
    .{ "0x.8p1", 0x3ff0000000000000, null, null },
    .{ "0x.p1", null, null, null },
    .{ "0xp1", null, null, null },
    .{ "0x1p", null, null, null },
    .{ "0x1pa", null, null, null },
    .{ "0x1e1", null, null, null },
    .{ "0x_1p1", 0x4000000000000000, null, null },
    .{ "-0x_1p-1", 0xbfe0000000000000, null, null },
    .{ "0x__1p1", null, null, null },
    .{ "0x_.1p1", null, null, null },
    .{ "0x1_0p1", 0x4040000000000000, null, null },
    .{ "0x1_p1", null, null, null },
    .{ "0x1p1_0", 0x4090000000000000, null, null },
    .{ "1p1", null, null, null },
    .{ " 1", null, null, null },
    .{ "1 ", null, null, null },
    .{ "inf", 0x7ff0000000000000, null, null },
    .{ "INF", 0x7ff0000000000000, null, null },
    .{ "+inf", 0x7ff0000000000000, null, null },
    .{ "-Inf", 0xfff0000000000000, null, null },
    .{ "infinity", 0x7ff0000000000000, null, null },
    .{ "+Infinity", 0x7ff0000000000000, null, null },
    .{ "-INFINITY", 0xfff0000000000000, null, null },
    .{ "infinit", null, null, null },
    .{ "infinityy", null, null, null },
    .{ "nan", 0x7ff8000000000000, null, null },
    .{ "NaN", 0x7ff8000000000000, null, null },
    .{ "+nan", null, null, null },
    .{ "-nan", null, null, null },
    .{ "nana", null, null, null },
    .{ "1.7976931348623157e308", 0x7fefffffffffffff, null, null },
    .{ "1.7976931348623159e308", null, null, null },
    .{ "9e900", null, null, null },
    .{ "-9e900", null, null, null },
    .{ "5e-324", 0x0000000000000001, null, null },
    .{ "1e-400", 0x0000000000000000, null, null },
    .{ "1e0000000000000000000001", 0x4024000000000000, null, null },
    .{ "0x1p1023", 0x7fe0000000000000, null, null },
    .{ "0x1p1024", null, null, null },
    .{ "0x1.fffffffffffffp1023", 0x7fefffffffffffff, null, null },
    .{ "0x1.fffffffffffff8p1023", null, null, null },
    .{ "0x1p-1074", 0x0000000000000001, null, null },
    .{ "0x1p-1075", 0x0000000000000000, null, null },
    .{ "0x1.0000000000001p-1075", 0x0000000000000001, null, null },
    .{ "0x1.00000000000008p0", 0x3ff0000000000000, null, null },
    .{ "0x1.00000000000018p0", 0x3ff0000000000002, null, null },
    .{ "0x1.000000000000080000000001p0", 0x3ff0000000000001, null, null },
    .{ "0x123456789abcdef01p0", 0x43f23456789abcdf, null, null },
    .{ "9223372036854775807", 0x43e0000000000000, 9223372036854775807, 9223372036854775807 },
    .{ "9223372036854775808", 0x43e0000000000000, null, 9223372036854775808 },
    .{ "-9223372036854775808", 0xc3e0000000000000, -9223372036854775808, null },
    .{ "-9223372036854775809", 0xc3e0000000000000, null, null },
    .{ "18446744073709551615", 0x43f0000000000000, null, 18446744073709551615 },
    .{ "18446744073709551616", 0x43f0000000000000, null, null },
};

test "numbers are read as Go reads them" {
    for (go_results) |result| {
        const text, const double, const int, const uint = result;
        errdefer std.debug.print("text: '{s}'\n", .{text});
        const got: ?u64 = if (try parseFloat(std.testing.allocator, text)) |number|
            @bitCast(if (std.math.isNan(number)) std.math.nan(f64) else number)
        else
            null;
        try std.testing.expectEqual(double, got);
        try std.testing.expectEqual(int, parseInt(i64, text) catch null);
        try std.testing.expectEqual(uint, parseInt(u64, text) catch null);
    }
}

test "a written double reads back" {
    var random: std.Random.DefaultPrng = .init(7);
    for (0..10_000) |i| {
        const number: f64 = switch (i) {
            0 => std.math.inf(f64),
            1 => -std.math.inf(f64),
            2 => -0.0,
            3 => std.math.floatTrueMin(f64),
            4 => -std.math.floatMax(f64),
            else => @bitCast(random.random().int(u64)),
        };
        var buffer: [max_float_len]u8 = undefined;
        const read = (try parseFloat(std.testing.allocator, formatFloat(&buffer, number))).?;
        if (std.math.isNan(number)) {
            try std.testing.expect(std.math.isNan(read));
        } else {
            try std.testing.expectEqual(@as(u64, @bitCast(number)), @as(u64, @bitCast(read)));
        }
    }
}
