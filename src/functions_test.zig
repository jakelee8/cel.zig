//! The functions of the standard library and of the extension libraries, by
//! the examples of cel-go.

const std = @import("std");
const cel = @import("cel.zig");

const gpa = std.testing.allocator;

fn testEnv() !cel.Env {
    return cel.Env.init(gpa, &.{
        cel.withLibrary(cel.json),
        cel.withLibrary(cel.lists),
        cel.withLibrary(cel.network),
        cel.withLibrary(cel.strings),
    });
}

fn expectAllTrue(environment: *cel.Env, sources: []const []const u8) !void {
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    for (sources) |source| {
        errdefer std.debug.print("{s}\n", .{source});
        var program = try cel.compile(gpa, environment, source);
        defer program.deinit();
        var result = try cel.evaluate(gpa, &program, &activation, .{});
        defer result.deinit(gpa);
        try std.testing.expect(result.bool);
    }
}

fn expectEvalError(expected: anyerror, environment: *cel.Env, source: []const u8) !void {
    errdefer std.debug.print("{s}\n", .{source});
    var program = try cel.compile(gpa, environment, source);
    defer program.deinit();
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try std.testing.expectError(expected, cel.evaluate(gpa, &program, &activation, .{}));
}

fn expectCompileError(expected: anyerror, environment: *cel.Env, source: []const u8) !void {
    if (cel.compile(gpa, environment, source)) |compiled| {
        var program = compiled;
        program.deinit();
        std.debug.print("compiled: {s}\n", .{source});
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(expected, err);
}

/// The JSON cases of cel-go's `ext/encoders_test.go`, without those of
/// messages and of `type(optional.none())`.
const json_cases = [_][]const u8{
    "json.encode('hello') == '\"hello\"'",
    "json.encode(123) == '123'",
    "json.encode(-42) == '-42'",
    "json.encode(0) == '0'",
    "json.encode(true) == 'true'",
    "json.encode(false) == 'false'",
    "json.encode(null) == 'null'",
    "json.encode(timestamp('2023-01-01T00:00:00+05:30')) == '\"2022-12-31T18:30:00Z\"'",
    "json.encode([]) == '[]'",
    "json.encode({}) == '{}'",
    "json.parse(json.encode([1, 'two', true])) == optional.of([1, 'two', true])",
    "json.parse(json.encode({'items': [1, 'two', false]})) == optional.of({'items': [1, 'two', false]})",
    "json.parse(json.encode({'a': 1, 'b': 2})) == optional.of({'a': 1, 'b': 2})",
    "json.parse(json.encode('hello\\nworld\\t\"')) == optional.of(\"hello\\nworld\\t\\\"\")",
    "json.parse('\"hello\"') == optional.of('hello')",
    "json.parse('123') == optional.of(123)",
    "json.parse('-42') == optional.of(-42)",
    "json.parse('0') == optional.of(0)",
    "json.parse('123.5') == optional.of(123.5)",
    "json.parse('-3.14') == optional.of(-3.14)",
    "json.parse('1e2') == optional.of(100.0)",
    "json.parse('1.25e2') == optional.of(125.0)",
    "json.parse('true') == optional.of(true)",
    "json.parse('false') == optional.of(false)",
    "json.parse('null') == optional.of(null)",
    "json.parse('[]') == optional.of([])",
    "json.parse('{}') == optional.of({})",
    "json.parse('[1, \"two\", true]') == optional.of([1, 'two', true])",
    "json.parse('{\"items\":[1,\"two\",false]}') == optional.of({'items': [1, 'two', false]})",
    "json.parse('{\"a\": [1, {\"b\": true}, \"three\"]}') == optional.of({'a': [1, {'b': true}, 'three']})",
    "json.parse('\"hello\\\\nworld\\\\t\\\\\\\"\"') == optional.of(\"hello\\nworld\\t\\\"\")",
    "json.parse('\"\\\\u003chello\\\\u003e\"') == optional.of('<hello>')",
    "json.parse('\"🚀\"') == optional.of('🚀')",
    "json.parse('  \\n\\t {\"a\": 1} \\r\\n ') == optional.of({'a': 1})",
    "json.parse('  \\t 42 \\n ') == optional.of(42)",
    "json.parse('123', int) == optional.of(123)",
    "json.parse('-100', int) == optional.of(-100)",
    "json.parse('0', int) == optional.of(0)",
    "json.parse('9223372036854775807', int) == optional.of(9223372036854775807)",
    "json.parse('-9223372036854775808', int) == optional.of(-9223372036854775808)",
    "json.parse('123', uint) == optional.of(123u)",
    "json.parse('0', uint) == optional.of(0u)",
    "json.parse('18446744073709551615', uint) == optional.of(18446744073709551615u)",
    "json.parse('1.5', double) == optional.of(1.5)",
    "json.parse('-2.5', double) == optional.of(-2.5)",
    "json.parse('42', double) == optional.of(42.0)",
    "json.parse('true', bool) == optional.of(true)",
    "json.parse('false', bool) == optional.of(false)",
    "json.parse('\"hello\"', string) == optional.of('hello')",
    "json.parse('\"\"', string) == optional.of('')",
    "json.parse('\"aGVsbG8=\"', bytes) == optional.of(b'hello')",
    "json.parse('\"AQID\"', bytes) == optional.of(b'\\x01\\x02\\x03')",
    "json.parse('\"\"', bytes) == optional.of(b'')",
    "json.parse('null', null_type) == optional.of(null)",
    "json.parse('\"2023-01-01T00:00:00Z\"', type(timestamp('2023-01-01T00:00:00Z'))) == optional.of(timestamp('2023-01-01T00:00:00Z'))",
    "json.parse('\"5s\"', type(duration('5s'))) == optional.of(duration('5s'))",
    "json.parse('\"1h30m\"', type(duration('5s'))) == optional.of(duration('1h30m'))",
    "json.parse('[1, 2, 3]', type([1])) == optional.of([1, 2, 3])",
    "json.parse('[]', type([1])) == optional.of([])",
    "json.parse('{\"a\": 1}', type({'': 1})) == optional.of({'a': 1})",
    "json.parse('{}', type({'': 1})) == optional.of({})",
    "json.parse('  \\t 42 \\n ', int) == optional.of(42)",
    "json.parse('invalid') == optional.none()",
    "json.parse('') == optional.none()",
    "json.parse('   ') == optional.none()",
    "json.parse('{') == optional.none()",
    "json.parse('[1, 2') == optional.none()",
    "json.parse('\"unterminated') == optional.none()",
    "json.parse('{key: \"value\"}') == optional.none()",
    "json.parse(\"'single_quote'\") == optional.none()",
    "json.parse('[1, 2,]') == optional.none()",
    "json.parse('{\"a\": 1,}') == optional.none()",
    "json.parse('123 abc') == optional.none()",
    "json.parse('{\"a\": 1} {\"b\": 2}') == optional.none()",
    "json.parse('true false') == optional.none()",
    "json.parse('\"a\", \"b\"') == optional.none()",
    "json.parse('\"a\", \"b\"', string) == optional.none()",
    "json.parse('\"a\\tb\"') == optional.none()",
    "json.parse('0123') == optional.none()",
    "json.parse('[0123]') == optional.none()",
    "json.parse('0x1p4') == optional.none()",
    "json.parse('1_0') == optional.none()",
    "json.parse('+1') == optional.none()",
    "json.parse('.5') == optional.none()",
    "json.parse('1.') == optional.none()",
    "json.parse('1e') == optional.none()",
    "json.parse('-') == optional.none()",
    "json.parse('Infinity') == optional.none()",
    "json.parse('NaN') == optional.none()",
    "json.parse('+1', int) == optional.none()",
    "json.parse('0123', int) == optional.none()",
    "json.parse('1_0', int) == optional.none()",
    "json.parse('+1', uint) == optional.none()",
    "json.parse('0123', uint) == optional.none()",
    "json.parse('0x1p4', double) == optional.none()",
    "json.parse('0123', double) == optional.none()",
    "json.parse('1_0', double) == optional.none()",
    "json.parse('+1.5', double) == optional.none()",
    "json.parse('NaN', double) == optional.none()",
    "json.parse('Inf', double) == optional.none()",
    "json.parse('-0', int) == optional.of(0)",
    "json.parse('0.5') == optional.of(0.5)",
    "json.parse('-1.25e+2') == optional.of(-125.0)",
    "json.parse('1E2', double) == optional.of(100.0)",
    "json.parse(' 42 ', int) == optional.of(42)",
    "json.parse('\"a\\\\\"b\"') == optional.of('a\"b')",
    "json.parse('\"9223372036854775807\"', int) == optional.of(9223372036854775807)",
    "json.parse('\"-9223372036854775808\"', int) == optional.of(-9223372036854775808)",
    "json.parse('\"18446744073709551615\"', uint) == optional.of(18446744073709551615u)",
    "json.parse('\"9223372036854775808\"', int) == optional.none()",
    "json.parse('\"0123\"', int) == optional.none()",
    "json.parse('\" 1\"', int) == optional.none()",
    "json.parse('\"abc\"', int) == optional.none()",
    "json.parse('\"-1\"', uint) == optional.none()",
    // `string` writes a NaN as `nan`, so the value is compared.
    "json.parse('\"NaN\"', double).value() != json.parse('\"NaN\"', double).value()",
    "json.parse('\"Infinity\"', double) == optional.of(double('Infinity'))",
    "json.parse('\"-Infinity\"', double) == optional.of(double('-Infinity'))",
    "json.parse('\"inf\"', double) == optional.none()",
    "json.parse('\"NaN\"') == optional.of('NaN')",
    "json.encode(double('NaN')) == '\"NaN\"'",
    "json.encode(double('Infinity')) == '\"Infinity\"'",
    "json.encode(double('-Infinity')) == '\"-Infinity\"'",
    "json.encode([1.5, double('NaN')]) == '[1.5,\"NaN\"]'",
    "json.encode({'a': double('-Infinity')}) == '{\"a\":\"-Infinity\"}'",
    "json.parse(json.encode(double('NaN')), double).value() != 0.0",
    "json.parse(json.encode(double('-Infinity')), double) == optional.of(double('-Infinity'))",
    "json.parse(json.encode(9223372036854775807), int) == optional.of(9223372036854775807)",
    "json.parse(json.encode(-9223372036854775808), int) == optional.of(-9223372036854775808)",
    "json.parse(json.encode(18446744073709551615u), uint) == optional.of(18446744073709551615u)",
    "json.encode(optional.of(1)) == '1'",
    "json.encode(optional.none()) == 'null'",
    "json.encode([optional.of('a'), optional.none()]) == '[\"a\",null]'",
    "json.encode({9223372036854775807: 'a'}) == '{\"9223372036854775807\":\"a\"}'",
    "json.encode({18446744073709551615u: 'a'}) == '{\"18446744073709551615\":\"a\"}'",
    "json.encode({true: 1}) == '{\"true\":1}'",
    "json.encode('\\x7f') == '\"\\x7f\"'",
    "json.encode('a\\u2028b') == '\"a\\\\u2028b\"'",
    "json.encode('<a&b>') == '\"\\\\u003ca\\\\u0026b\\\\u003e\"'",
    "json.parse(json.encode('\\x7f\\u00ad\\U0001F600')) == optional.of('\\x7f\\u00ad\\U0001F600')",
    "json.parse(json.encode({'b': 1, 'a': 2, 'c': {'z': 1, 'y': 2}})) == optional.of({'a': 2, 'b': 1, 'c': {'y': 2, 'z': 1}})",
    "json.parse(json.encode({1: 'a', 2: 'b', 10: 'c'})) == optional.of({'1': 'a', '2': 'b', '10': 'c'})",
    "json.parse('\"not_an_int\"', int) == optional.none()",
    "json.parse('1.5', int) == optional.none()",
    "json.parse('\"123\"', int) == optional.of(123)",
    "json.parse('true', int) == optional.none()",
    "json.parse('null', int) == optional.none()",
    "json.parse('{\"a\": 1}', int) == optional.none()",
    "json.parse('-1', uint) == optional.none()",
    "json.parse('1.5', uint) == optional.none()",
    "json.parse('\"123\"', uint) == optional.of(123u)",
    "json.parse('null', uint) == optional.none()",
    "json.parse('\"1.5\"', double) == optional.of(1.5)",
    "json.parse('true', double) == optional.none()",
    "json.parse('null', double) == optional.none()",
    "json.parse('123', bool) == optional.none()",
    "json.parse('\"true\"', bool) == optional.none()",
    "json.parse('null', bool) == optional.none()",
    "json.parse('123', string) == optional.none()",
    "json.parse('true', string) == optional.none()",
    "json.parse('null', string) == optional.none()",
    "json.parse('123', bytes) == optional.none()",
    "json.parse('\"not valid base64 %%%\"', bytes) == optional.none()",
    "json.parse('123', null_type) == optional.none()",
    "json.parse('\"null\"', null_type) == optional.none()",
    "json.parse('123', type(timestamp('2023-01-01T00:00:00Z'))) == optional.none()",
    "json.parse('\"invalid-time\"', type(timestamp('2023-01-01T00:00:00Z'))) == optional.none()",
    "json.parse('123', type(duration('5s'))) == optional.none()",
    "json.parse('\"10x\"', type(duration('5s'))) == optional.none()",
    "json.parse('123', type([1])) == optional.none()",
    "json.parse('{\"a\": 1}', type([1])) == optional.none()",
    "json.parse('123', type({'': 1})) == optional.none()",
    "json.parse('[1, 2]', type({'': 1})) == optional.none()",
    "json.parse(json.encode('hello world')) == optional.of('hello world')",
    "json.parse(json.encode(\"hello\\n\\t\\\"\\\\world\")) == optional.of(\"hello\\n\\t\\\"\\\\world\")",
    "json.parse(json.encode('<hello>&\"world\"')) == optional.of('<hello>&\"world\"')",
    "json.parse(json.encode('🎉 🚀 CEL')) == optional.of('🎉 🚀 CEL')",
    "json.parse(json.encode('')) == optional.of('')",
    "json.parse(json.encode(0)) == optional.of(0)",
    "json.parse(json.encode(42)) == optional.of(42)",
    "json.parse(json.encode(-42)) == optional.of(-42)",
    "json.parse(json.encode(9007199254740991)) == optional.of(9007199254740991)",
    "json.parse(json.encode(-9007199254740991)) == optional.of(-9007199254740991)",
    "json.encode(9223372036854775807) == '\"9223372036854775807\"' && int(json.parse(json.encode(9223372036854775807)).value()) == 9223372036854775807",
    "json.parse(json.encode(0u), uint) == optional.of(0u)",
    "json.parse(json.encode(42u), uint) == optional.of(42u)",
    "json.parse(json.encode(9007199254740991u), uint) == optional.of(9007199254740991u)",
    "json.encode(18446744073709551615u) == '\"18446744073709551615\"' && uint(json.parse(json.encode(18446744073709551615u)).value()) == 18446744073709551615u",
    "json.parse(json.encode(0.0), double) == optional.of(0.0)",
    "json.parse(json.encode(1.5), double) == optional.of(1.5)",
    "json.parse(json.encode(-3.14), double) == optional.of(-3.14)",
    "json.parse(json.encode(true)) == optional.of(true)",
    "json.parse(json.encode(false)) == optional.of(false)",
    "json.parse(json.encode(null)) == optional.of(null)",
    "json.parse(json.encode(b''), bytes) == optional.of(b'')",
    "json.parse(json.encode(b'hello'), bytes) == optional.of(b'hello')",
    "json.parse(json.encode(b'\\x00\\x01\\x02\\xff'), bytes) == optional.of(b'\\x00\\x01\\x02\\xff')",
    "json.parse(json.encode(timestamp('2023-01-01T00:00:00Z')), type(timestamp('2023-01-01T00:00:00Z'))) == optional.of(timestamp('2023-01-01T00:00:00Z'))",
    "json.parse(json.encode(duration('5s')), type(duration('5s'))) == optional.of(duration('5s'))",
    "json.parse(json.encode([])) == optional.of([])",
    "json.parse(json.encode([1, 2, 3])) == optional.of([1, 2, 3])",
    "json.parse(json.encode([1, 'two', true, null])) == optional.of([1, 'two', true, null])",
    "json.parse(json.encode([[1, 2], [3, 4]])) == optional.of([[1, 2], [3, 4]])",
    "json.parse(json.encode({})) == optional.of({})",
    "json.parse(json.encode({'items': [1, {'nested': true}], 'count': 42})) == optional.of({'items': [1, {'nested': true}], 'count': 42})",
    "json.parse('\"hello \\\\\"world\\\\\"\"') == optional.of('hello \"world\"')",
    "json.parse('\"hello\\\\\\\\world\"') == optional.of('hello\\\\world')",
    "json.parse('\"hello\\\\/world\"') == optional.of('hello/world')",
    "json.parse('\"hello\\\\bworld\"') == optional.of(\"hello\\bworld\")",
    "json.parse('\"hello\\\\fworld\"') == optional.of(\"hello\\fworld\")",
    "json.parse('\"hello\\\\nworld\"') == optional.of(\"hello\\nworld\")",
    "json.parse('\"hello\\\\rworld\"') == optional.of(\"hello\\rworld\")",
    "json.parse('\"hello\\\\tworld\"') == optional.of(\"hello\\tworld\")",
    "json.parse('\"\\\\u0041\\\\u0042\\\\u0043\"') == optional.of('ABC')",
    "json.parse('\"\\\\u4e16\\\\u754c\"') == optional.of('世界')",
    "json.parse('\"\\\\ud83d\\\\ude80\"') == optional.of('🚀')",
    "json.parse('\"hello\\\\u0000world\"') == optional.of(\"hello\\x00world\")",
    "json.parse('\"hello \\\\\"world\\\\\"\"', string) == optional.of('hello \"world\"')",
    "json.parse('\"\\\\u4e16\\\\u754c\"', string) == optional.of('世界')",
    "json.parse('\"\\\\ud83d\\\\ude80\"', string) == optional.of('🚀')",
    "json.parse(json.encode('\"hello\"')) == optional.of('\"hello\"')",
    "json.parse(json.encode('a\\\\b\\\\c')) == optional.of('a\\\\b\\\\c')",
    "json.parse(json.encode(\"line1\\nline2\\ttab\")) == optional.of(\"line1\\nline2\\ttab\")",
    "json.parse(json.encode('你好世界')) == optional.of('你好世界')",
    "json.parse(json.encode('👋 🌍 🚀')) == optional.of('👋 🌍 🚀')",
    "json.parse('\"\\\\x41\"') == optional.none()",
    "json.parse('\"\\\\a\"') == optional.none()",
    "json.parse('\"\\\\v\"') == optional.none()",
    "json.parse('\"\\\\u123\"') == optional.none()",
    "json.parse('\"unclosed') == optional.none()",
    "json.parse('\"valid\" trailing') == optional.none()",
};

test "json.encode and json.parse as cel-go" {
    var environment = try testEnv();
    defer environment.deinit();
    try expectAllTrue(&environment, &json_cases);
}

test "json.encode writes numbers, keys and strings as cel-go" {
    var environment = try testEnv();
    defer environment.deinit();
    try expectAllTrue(&environment, &.{
        "json.encode(9007199254740992) == '\"9007199254740992\"' && json.marshal(9007199254740992) == '9007199254740992'",
        "json.encode(1.0) == '1' && json.encode(-0.0) == '-0' && json.encode(100000000000000000000.0) == '100000000000000000000'",
        "json.encode(1e21) == '1e+21' && json.encode(0.000001) == '0.000001' && json.encode(1.5e-7) == '1.5e-7'",
        "json.encode({1: 2u, false: 'a'}) == '{\"1\":2,\"false\":\"a\"}'",
        "json.encode('a\\u2029b\\x08\\x0c\\x01<>&') == r'\"a\\u2029b\\b\\f\\u0001\\u003c\\u003e\\u0026\"'",
        "json.encode(duration('-1.5s')) == '\"-1.500s\"' && json.encode(duration('1us')) == '\"0.000001s\"'",
        "json.encode(timestamp('2023-01-01T00:00:00.5Z')) == '\"2023-01-01T00:00:00.500Z\"'",
        "json.encode(timestamp('2023-01-01T00:00:00.000000001Z')) == '\"2023-01-01T00:00:00.000000001Z\"'",
    });
    for ([_][]const u8{
        "json.encode(int)",
        "json.encode([int])",
        "json.encode({'a': int})",
        "json.encode({1: 'a', '1': 'b'})",
        "json.encode({true: 'a', 'true': 'b'})",
    }) |source| try expectEvalError(error.TypeMismatch, &environment, source);
}

test "json.parse converts by the name of the type" {
    var environment = try testEnv();
    defer environment.deinit();
    try expectAllTrue(&environment, &.{
        // An integer beyond `int` is a double, and not a uint.
        "type(json.parse('9223372036854775808').value()) == double",
        "type(json.unmarshal('9223372036854775808')) == uint",
        "json.parse('1e400') == optional.of(double('Infinity')) && json.parse('1e400', double) == optional.none()",
        "json.parse('1e2', int) == optional.of(100) && json.parse('\"2.50e1\"', uint) == optional.of(25u)",
        "json.parse('9223372036854775807.0', int) == optional.of(9223372036854775807)",
        "json.parse('1e-1', int) == optional.none() && json.parse('1e100', int) == optional.none()",
        "json.parse('0.000e999999999', int) == optional.of(0)",
        "json.parse(r'\"\\ud800x\"') == optional.of('\\uFFFDx') && json.parseStrict(r'\"\\ud800x\"') == optional.none()",
        "json.parse(r'\"\\udc00\"', string) == optional.of('\\uFFFD')",
        "json.parse(b'\\xff') == optional.none() && json.parseStrict(b'\\xff', string) == optional.none()",
        "json.parse('{\"a\":1,\"a\":2}') == optional.of({'a': 2})",
        "json.parseStrict('{\"a\":1,\"a\":2}') == optional.none() && json.parseStrict('[{\"a\":{\"b\":1,\"b\":1}}]', list) == optional.none()",
        "json.parseStrict('{\"a\": 1, \"b\": 2}') == optional.of({'a': 1, 'b': 2})",
        "json.parse('\"1700000000\"', type(timestamp(0))) == optional.of(timestamp(1700000000))",
        "json.parse(dyn('[1]'), list).value()[0] + 1 == 2",
        "json.parse('-0', uint) == optional.of(0u) && json.parse('\"-0\"', uint) == optional.of(0u)",
        "json.parse('-0.0', uint) == optional.of(0u) && json.parse('-1', uint) == optional.none()",
        // Line breaks and the unread bits of the last character, as in Go.
        "json.parse('\"aR\"', bytes) == optional.of(b'i')",
        // Go reads a hexadecimal float with its exponent only.
        "json.parse('\"0x10\"', type(timestamp(0))) == optional.none()",
        "json.parse('\"0x10p0\"', type(timestamp(0))) == optional.of(timestamp(16))",
        "json.parse('\"1__0\"', type(timestamp(0))) == optional.none()",
        "json.parse('\"aR=\"', bytes) == optional.none()",
        "uint('18') == 18u && int('+18') == 18 && double('0x1p4') == 16.0",
        "double('Infinity') > 0.0 && double('+inf') > 0.0 && double('-inf') < 0.0 && double('-INFINITY') < 0.0",
        "double('nan') != double('NaN') && double('1e-900') == 0.0",
        "double('0x_1p1') == 2.0 && double('0x1.000000000000081p0') > 1.0",
    });
    for ([_][]const u8{ "double('9e900')", "double('-9e900')", "double('0x1p9999')", "double('+nan')", "double('-NaN')" }) |source| {
        try expectEvalError(error.TypeMismatch, &environment, source);
    }
    for ([_][]const u8{
        "int('1_0')",          "int('1__0')",          "uint('1_0')",             "uint('+1')",              "uint('-0')",
        "double('0x10')",      "base64.decode('aR=')", "base64.decodeUrl('aR=')", "base64.decode('a\\na=')", "cidr('1.0.0.0/08')",
        "cidr('1.0.0.0/1_6')", "cidr('1.0.0.0/+8')",
    }) |source| {
        try expectEvalError(error.TypeMismatch, &environment, source);
    }
    // No function reaches the fields of a message, and only these names convert.
    for ([_][]const u8{
        "json.parse('1', type)",
        "json.parse('1', google.protobuf.Empty)",
        "json.parse('null', type(optional.none()))",
        "json.parse('1', dyn(1))",
    }) |source| try expectEvalError(error.TypeMismatch, &environment, source);

    // As for every function of a namespace that no overload takes.
    try expectCompileError(error.UndefinedIdentifier, &environment, "json.parse('1', 1)");
    try expectCompileError(error.UndefinedIdentifier, &environment, "json.parse(1)");
    try expectCompileError(error.InvalidBinaryOperand, &environment, "json.parse('1', int).value() + 'a'");

    // Depth 250 is the limit, as for `json.unmarshal`.
    var text: [502]u8 = undefined;
    for ([_]struct { depth: usize, found: bool }{ .{ .depth = 250, .found = true }, .{ .depth = 251, .found = false } }) |case| {
        @memset(text[0..case.depth], '[');
        @memset(text[case.depth..][0..case.depth], ']');
        var program_env = try environment.extend(gpa);
        defer program_env.deinit();
        try program_env.addVar("s", cel.StringType);
        var parsed = try cel.compile(gpa, &program_env, "json.parse(s).hasValue()");
        defer parsed.deinit();
        var result = try parsed.evaluate(gpa, .{ .s = @as([]const u8, text[0 .. 2 * case.depth]) }, .{});
        defer result.deinit(gpa);
        try std.testing.expectEqual(case.found, result.bool);
    }
}

test "an unchecked compile parses JSON by the name of the type" {
    var environment = try testEnv();
    defer environment.deinit();
    var program = try cel.compileUnchecked(gpa, &environment, "[json.parse(string(2), type(1)), json.parse(b'[true]')]");
    defer program.deinit();
    var result = try program.evaluate(gpa, .{}, .{});
    defer result.deinit(gpa);
    try std.testing.expectEqual(@as(i64, 2), result.list.items[0].optional.value.?.int);
    try std.testing.expect(result.list.items[1].optional.value.?.list.items[0].bool);
}

test "optional lists, hasValue of a value and base64url" {
    var environment = try testEnv();
    defer environment.deinit();
    try expectAllTrue(&environment, &.{
        "optional.unwrap([optional.of(1), optional.none()]) == [1]",
        "[optional.of(42), optional.none()].unwrapOpt() == [42]",
        "optional.unwrap([]) == [] && [optional.of(1)].unwrapOpt()[0] + 1 == 2",
        "optional.of(42).hasValue(42) && !optional.of(42).hasValue(21) && !optional.none().hasValue(42)",
        "optional.of({1: 2}).hasValue() && optional.of(optional.of(42)).hasValue(optional.of(42))",
        "!optional.of(42).hasValue(dyn(optional.of(42))) && optional.of(42).hasValue(dyn(42))",
        "base64.decodeUrl('aGVsbG8=') == b'hello' && base64.decodeUrl('aGVsbG8') == b'hello'",
        "base64.decodeUrl('____') == b'\\xff\\xff\\xff' && base64.encodeUrl(b'\\xff\\xff\\xff') == '____'",
        "base64.encodeUrl(b'hello') == 'aGVsbG8=' && base64.encode(b'\\xff\\xff\\xff') == '////'",
        "base64.decode('aR') == b'i' && base64.decodeUrl('aR==') == b'i' && base64.decode('aGV=') == b'he'",
        "base64.decode('aGVs\\nbG8=') == b'hello' && base64.decodeUrl('aGVs\\r\\nbG8') == b'hello'",
    });
    try expectEvalError(error.TypeMismatch, &environment, "base64.decode('a')");
    try expectEvalError(error.TypeMismatch, &environment, "base64.decode('aG=V')");
    try expectCompileError(error.InvalidCall, &environment, "optional.of(1).hasValue('a')");
    try expectEvalError(error.TypeMismatch, &environment, "base64.decodeUrl('////')");
    try expectEvalError(error.TypeMismatch, &environment, "base64.decode('____')");
    try expectEvalError(error.NoMatchingOverload, &environment, "optional.unwrap(dyn([1]))");
}

test "isMask and the comparisons of two lists" {
    var environment = try testEnv();
    defer environment.deinit();
    try expectAllTrue(&environment, &.{
        "cidr('192.168.1.0/24').isMask() && !cidr('192.168.1.5/24').isMask()",
        "cidr('::/0').isMask() && !cidr('2001:db8::1/32').isMask()",
        "[].hasOnly([1, 2]) && [1, 1, 2].hasOnly([1, 2, 3]) && [1, 2.0, 3u].hasOnly([1.0, 2u, 3])",
        "![1, 4].hasOnly([1, 2, 3]) && ![1].hasOnly([])",
        "[1, 2, 3].hasAny([3, 4]) && [[1], [2, 3]].hasAny([[1, 2], [2, 3.0]])",
        "![1, 2].hasAny([3, 4]) && ![1].hasAny([])",
        "[1, 2, 3].hasAll([]) && [1, 2, 3, 4].hasAll([2, 3]) && [1, 2.0, 3u].hasAll([1.0, 2u, 3])",
        "![1, 2, 3].hasAll([2, 4])",
        "[].hasExactly([]) && [1].hasExactly([1, 1]) && [1].hasExactly([1u, 1.0])",
        "[1, 2, 3].hasExactly([3u, 2.0, 1]) && ![1, 2].hasExactly([1, 2, 3])",
    });
}

test "the comparisons of two lists are charged" {
    var environment = try testEnv();
    defer environment.deinit();
    for ([_][]const u8{
        "lists.range(1000).hasAll(lists.range(1000))",
        "lists.range(1000).hasExactly(lists.range(1000))",
        "lists.range(1000).hasOnly(lists.range(1000))",
        "lists.range(1000).hasAny(lists.range(1000).map(x, x + 1000))",
    }) |source| {
        errdefer std.debug.print("{s}\n", .{source});
        var program = try cel.compile(gpa, &environment, source);
        defer program.deinit();
        var activation = cel.Activation.init(gpa);
        defer activation.deinit();
        try std.testing.expectError(error.CostBudgetExceeded, cel.evaluate(gpa, &program, &activation, .{ .budget = 10_000 }));
    }
}

test "lists.range up to the cap of its library" {
    var environment = try cel.Env.init(gpa, &.{cel.withLibrary(cel.listsWith(.{ .max_range = 3 }))});
    defer environment.deinit();
    try expectAllTrue(&environment, &.{ "lists.range(3) == [0, 1, 2]", "list.range(0) == []" });
    try expectEvalError(error.InvalidIndex, &environment, "lists.range(4)");
    try expectEvalError(error.InvalidIndex, &environment, "list.range(4)");

    // The same library again is no conflict, another cap under its name is.
    try environment.addLibrary(cel.listsWith(.{ .max_range = 3 }));
    try std.testing.expectError(error.LibraryExists, environment.addLibrary(cel.lists));
    // Without a cap the call gets to its list, which the budget refuses.
    var uncapped = try cel.Env.init(gpa, &.{cel.withLibrary(cel.lists)});
    defer uncapped.deinit();
    var program = try cel.compile(gpa, &uncapped, "lists.range(1099511627776)");
    defer program.deinit();
    var activation = cel.Activation.init(gpa);
    defer activation.deinit();
    try std.testing.expectError(error.CostBudgetExceeded, cel.evaluate(gpa, &program, &activation, .{ .budget = 1000 }));
    try std.testing.expectError(error.LibraryExists, uncapped.addLibrary(cel.listsWith(.{ .max_range = 3 })));
    var child = try uncapped.extend(gpa);
    defer child.deinit();
    try std.testing.expectError(error.LibraryExists, child.addLibrary(cel.listsWith(.{ .max_range = 3 })));
    try child.addLibrary(cel.lists);
}

/// Gives each block of an alignment below 16 at 8 modulo 16.
const OffsetAllocator = struct {
    child: std.mem.Allocator,

    fn allocator(self: *OffsetAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *OffsetAllocator = @ptrCast(@alignCast(ctx));
        if (alignment.toByteUnits() >= 16) return self.child.rawAlloc(len, alignment, ret_addr);
        const block = self.child.rawAlloc(len + 8, .@"16", ret_addr) orelse return null;
        return block + 8;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *OffsetAllocator = @ptrCast(@alignCast(ctx));
        if (alignment.toByteUnits() >= 16) return self.child.rawFree(memory, alignment, ret_addr);
        self.child.rawFree((memory.ptr - 8)[0 .. memory.len + 8], .@"16", ret_addr);
    }
};

test "the arenas of the library cost the same wherever their blocks are" {
    const sources = [_][]const u8{
        "'id:1 id:2'.matches(p)",
        "json.encode({1: 2, 3: 4}) != ''",
    };
    const engine_sources = [_][]const u8{
        "regex.extractAll('id:1 id:2', p).size() == 2",
        "regex.extract('id:1 id:2', p).hasValue()",
        "regex.replace('id:1 id:2', p, 'x') != ''",
        "'id:1 id:2'.find(p) != ''",
        "'id:1 id:2'.findAll(p).size() == 2",
    };
    for ([_]struct { library: cel.Library, sources: []const []const u8 }{
        .{ .library = cel.json, .sources = &sources },
        .{ .library = cel.regex, .sources = &(sources[0..1].* ++ engine_sources) },
    }) |case| {
        var environment = try cel.Env.init(gpa, &.{ cel.withLibrary(case.library), cel.variable("p", cel.StringType) });
        defer environment.deinit();
        var activation = cel.Activation.init(gpa);
        defer activation.deinit();
        var pattern = "id:([0-9])".*;
        try activation.put("p", .{ .string = &pattern });
        for (case.sources) |source| {
            errdefer std.debug.print("{s}\n", .{source});
            var program = try cel.compile(gpa, &environment, source);
            defer program.deinit();
            var expected: u64 = 0;
            var direct = try cel.evaluate(std.heap.c_allocator, &program, &activation, .{ .cost = &expected });
            direct.deinit(std.heap.c_allocator);
            var offset: OffsetAllocator = .{ .child = gpa };
            var cost: u64 = 0;
            var shifted = try cel.evaluate(offset.allocator(), &program, &activation, .{ .cost = &cost });
            shifted.deinit(offset.allocator());
            try std.testing.expectEqual(expected, cost);
            var scratch = cel.EvalScratch.init(std.heap.c_allocator);
            defer scratch.deinit();
            var scratched = try cel.evaluateWithScratchOptions(&scratch, &program, &activation, .{ .cost = &cost, .budget = expected });
            scratched.deinit(std.heap.c_allocator);
            try std.testing.expectEqual(expected, cost);
        }
    }
}

test "an evaluation costs the same on each allocator and entry point" {
    var environment = try testEnv();
    defer environment.deinit();
    var debug: std.heap.DebugAllocator(.{}) = .init;
    defer std.testing.expectEqual(.ok, debug.deinit()) catch @panic("leak");
    for ([_][]const u8{
        "json.parse(json.encode(lists.range(3000))).hasValue()",
        "lists.range(3000).map(x, string(x)).filter(s, s.size() > 1).size()",
    }) |source| {
        errdefer std.debug.print("{s}\n", .{source});
        var program = try cel.compile(gpa, &environment, source);
        defer program.deinit();
        var activation = cel.Activation.init(gpa);
        defer activation.deinit();
        var expected: ?u64 = null;
        for ([_]std.mem.Allocator{ std.heap.c_allocator, debug.allocator(), std.heap.smp_allocator, gpa }) |allocator| {
            var cost: u64 = 0;
            var direct = try cel.evaluate(allocator, &program, &activation, .{ .cost = &cost });
            direct.deinit(allocator);
            if (expected) |units| try std.testing.expectEqual(units, cost);
            expected = cost;

            var scratch = cel.EvalScratch.init(allocator);
            defer scratch.deinit();
            // Twice: the second one finds the memory of the first.
            for (0..2) |_| {
                // The cost is enough as a budget.
                var scratched = try cel.evaluateWithScratchOptions(&scratch, &program, &activation, .{ .cost = &cost, .budget = expected });
                scratched.deinit(allocator);
                try std.testing.expectEqual(expected.?, cost);
            }
        }
    }
}
