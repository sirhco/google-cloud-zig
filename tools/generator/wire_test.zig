const std = @import("std");
const Reader = @import("wire.zig").Reader;

test "reads every wire type" {
    var r: Reader = .init("\x08\x96\x01" ++ "\x12\x02hi" ++ "\x1d\x01\x00\x00\x00" ++ "\x21\x02\x00\x00\x00\x00\x00\x00\x00");
    try std.testing.expectEqual(150, (try r.next()).?.value.varint);
    try std.testing.expectEqualStrings("hi", (try r.next()).?.value.bytes);
    try std.testing.expectEqual(1, (try r.next()).?.value.fixed32);
    const last = (try r.next()).?;
    try std.testing.expectEqual(4, last.number);
    try std.testing.expectEqual(2, last.value.fixed64);
    try std.testing.expectEqual(null, try r.next());
}

test "reads negative int32 values" {
    var r: Reader = .init("\x08\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01");
    try std.testing.expectEqual(-1, try (try r.next()).?.int());
}

test "rejects truncated and malformed input" {
    for ([_][]const u8{ "\x08", "\x08\x80", "\x12\x05hi", "\x0b", "\x00\x01", "\x08\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01" }) |bytes| {
        var r: Reader = .init(bytes);
        try std.testing.expectError(error.InvalidProtobuf, r.next());
    }
}
