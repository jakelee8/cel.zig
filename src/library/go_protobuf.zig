//! What cel-go gives for messages on the wire.
//! Generated, do not edit:
//!
//!     cd tools/parser_corpus && go run . protobuf > ../../src/library/go_protobuf.zig

pub const trues = [_][]const u8{
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'\\x0a\\x04user\\x0a\\x05admin'}).role == 'admin'",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'\\x0a\\x04user\\x18\\x07\\x0a\\x05admin'}).role == 'admin'",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'\\x08\\x01'}).role == ''",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b';\\x08\\x01<\\x0a\\x01a'}).role == 'a'",
    "[has(dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'\\x12\\x02\\x08\\x01\\x12\\x02\\x10\\x02'}).inner), dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'\\x12\\x02\\x08\\x01\\x12\\x02\\x10\\x02'}).inner.a, dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'\\x12\\x02\\x08\\x01\\x12\\x02\\x10\\x02'}).inner.b] == [true, 1, 2]",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'\\x1a\\x09\\x0a\\x01k\\x12\\x04user\\x1a\\x0a\\x0a\\x01k\\x12\\x05admin'}).labels == {'k': 'admin'}",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'\\x1a\\x02\\x08\\x01'}).labels == {'': ''}",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'\"\\x02\\x01\\x02 \\x03'}).nums == [-1, 1, -2]",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'(\\x81\\x80\\x80\\x80\\x10'}).kind == 1",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'2\\x02\\x08\\x012\\x02\\x10\\x02'}).inners.map(i, [i.a, i.b]) == [[1, 0], [0, 2]]",
    "!(dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'8\\x01'}) == dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b''}))",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'8\\x01@\\x02'}) == dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'@\\x028\\x01'})",
    "!(dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'8\\x018\\x02'}) == dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'8\\x028\\x01'}))",
    "!(dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b';\\x08\\x01<'}) == dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b''}))",
    "!(dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'\\x08\\x01'}) == dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b''}))",
    "!(dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'2\\x028\\x01'}) == dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'2\\x00'}))",
    "!(dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.BoolValue', value: b'\\x08\\x01\\x08\\x00'}))",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.StringValue', value: b'\\x0a\\x04user\\x0a\\x05admin'}) == 'admin'",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.BytesValue', value: b'\\x08\\x01\\x0a\\x01\\xff'}) == b'\\xff'",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.Int32Value', value: b'\\x08\\x81\\x80\\x80\\x80\\x10'}) == 1",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.UInt32Value', value: b'\\x08\\xff\\xff\\xff\\xff\\xff\\x01'}) == 4294967295u",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.FloatValue', value: b'\\x0d\\x00\\x00\\xc0?'}) == 1.5",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.DoubleValue', value: b'\\x09\\x00\\x00\\x00\\x00\\x00\\x00\\xf8?'}) == 1.5",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.Value', value: b''}) == null",
    "!(dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.Value', value: b' \\x01 \\x00'}))",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.Value', value: b'*\\x00\\x1a\\x01a'}) == 'a'",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.Value', value: b'2\\x04\\x0a\\x02 \\x012\\x04\\x0a\\x02 \\x00'}) == [true, false]",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.Value', value: b'*\\x002\\x00'}) == []",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.Struct', value: b'\\x0a\\x0e\\x0a\\x04role\\x12\\x06\\x1a\\x04user\\x0a\\x0f\\x0a\\x04role\\x12\\x07\\x1a\\x05admin'}) == {'role': 'admin'}",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.Struct', value: b'\\x0a\\x03\\x0a\\x01k'}) == {'k': null}",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.ListValue', value: b'\\x0a\\x02 \\x01\\x10\\x05\\x0a\\x00'}) == [true, null]",
    "string(dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.Timestamp', value: b'\\x08\\x01\\x08d\\x10\\x05\\x18\\x01'})) == '1970-01-01T00:01:40.000000005Z'",
    "string(dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.Duration', value: b'\\x08\\x01\\x08d\\x10\\x05\\x18\\x01'})) == '100.000000005s'",
};

pub const errors = [_][]const u8{
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b';D'})",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'\"\\x01\\x80'})",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'\\x0a\\x01\\xff'})",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/t.User', value: b'\\x0a\\x05a'})",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.BoolValue', value: b'\\x08\\x01\\xff\\xff'})",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.Value', value: b'\\x1a\\x01a\\xff'})",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.Value', value: b'*\\x01\\x08\\x1a\\x01a'})",
    "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/google.protobuf.Any', value: b'\\x0a\\x01\\xff'})",
};
