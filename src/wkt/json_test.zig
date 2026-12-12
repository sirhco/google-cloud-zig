const std = @import("std");
const testing = std.testing;
const json = @import("json.zig");
const types = @import("types.zig");

const Color = enum(i32) { color_unspecified = 0, red = 1, blue = 2, _ };

const Child = struct { name: []const u8 = "", parent: ?*const Child = null };

const Sample = struct {
    text: []const u8 = "",
    data: []const u8 = "",
    chunks: []const []const u8 = &.{},
    small_int: i32 = 0,
    big_int: i64 = 0,
    big_uint: u64 = 0,
    maybe_int: ?i64 = null,
    ratio: f64 = 0,
    flag: bool = false,
    color: Color = .color_unspecified,
    colors: []const Color = &.{},
    child: ?Child = null,
    children: []const Child = &.{},
    labels: types.Map([]const u8) = .{},
    aliases: types.Map(i64) = .{},
    blobs: types.Map([]const u8) = .{},
    create_time: ?types.Timestamp = null,
    ttl: ?types.Duration = null,
    mask: ?types.FieldMask = null,
    details: []const types.Any = &.{},
    choice: ?ChoiceOneof = null,
    renamed: []const u8 = "",

    pub const ChoiceOneof = union(enum) {
        pick_text: []const u8,
        pick_data: []const u8,
        pick_child: Child,

        pub const proto_meta: json.Meta = .{ .bytes = &.{"pick_data"} };
    };

    pub const proto_meta: json.Meta = .{
        .bytes = &.{ "data", "chunks", "blobs" },
        .json_names = &.{.{ .field = "renamed", .json = "customName" }},
    };
};

fn expectEncoded(expected: []const u8, message: Sample) !void {
    const text = try json.encodeAlloc(testing.allocator, message);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

const Decoded = struct {
    arena: std.heap.ArenaAllocator,
    value: Sample,

    fn init(text: []const u8) !Decoded {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena.deinit();
        const value = try json.decode(Sample, arena.allocator(), text);
        return .{ .arena = arena, .value = value };
    }

    fn deinit(d: *Decoded) void {
        d.arena.deinit();
    }
};

fn expectInvalid(text: []const u8) !void {
    try testing.expectError(error.InvalidProtoJson, Decoded.init(text));
}

/// Encodes to exactly "text", and "text" decodes to a message that encodes the same way.
fn expectRoundTrip(text: []const u8, message: Sample) !void {
    try expectEncoded(text, message);
    var decoded = try Decoded.init(text);
    defer decoded.deinit();
    try expectEncoded(text, decoded.value);
}

test "defaults and nulls are omitted, and null reads as the default" {
    try expectEncoded("{}", .{});
    var decoded = try Decoded.init(
        \\{"text":null,"bigInt":null,"child":null,"colors":null,"choice":null,"pickText":null}
    );
    defer decoded.deinit();
    try expectEncoded("{}", decoded.value);
}

test "an explicitly set optional zero is kept" {
    try expectRoundTrip(
        \\{"maybeInt":"0"}
    , .{ .maybe_int = 0 });
}

test "names are lowerCamelCase or overridden, and proto names are accepted" {
    try expectRoundTrip(
        \\{"smallInt":7,"customName":"x"}
    , .{ .small_int = 7, .renamed = "x" });
    var decoded = try Decoded.init(
        \\{"small_int":7,"renamed":"x"}
    );
    defer decoded.deinit();
    try testing.expectEqual(7, decoded.value.small_int);
    try testing.expectEqualStrings("x", decoded.value.renamed);
}

test "64-bit integers are strings, and both notations are accepted" {
    try expectRoundTrip(
        \\{"bigInt":"-9223372036854775808","bigUint":"18446744073709551615"}
    , .{ .big_int = std.math.minInt(i64), .big_uint = std.math.maxInt(u64) });
    var decoded = try Decoded.init(
        \\{"smallInt":"12","bigInt":34,"maybeInt":1e3,"bigUint":5.0}
    );
    defer decoded.deinit();
    try testing.expectEqual(12, decoded.value.small_int);
    try testing.expectEqual(34, decoded.value.big_int);
    try testing.expectEqual(1000, decoded.value.maybe_int);
    try testing.expectEqual(5, decoded.value.big_uint);
}

test "bad integers are rejected" {
    try expectInvalid("{\"smallInt\":2147483648}");
    try expectInvalid("{\"bigUint\":\"-1\"}");
    try expectInvalid("{\"smallInt\":1.5}");
    try expectInvalid("{\"smallInt\":\"abc\"}");
    try expectInvalid("{\"smallInt\":true}");
    try expectInvalid("{\"smallInt\":\"1_0\"}");
}

test "bytes are base64, and every alphabet and padding is accepted" {
    try expectRoundTrip(
        \\{"data":"+/8=","chunks":["AQ=="],"blobs":{"k":"Ag=="}}
    , .{ .data = "\xfb\xff", .chunks = &.{"\x01"}, .blobs = .{ .entries = &.{.{ .key = "k", .value = "\x02" }} } });
    for ([_][]const u8{ "+/8=", "+/8", "-_8=", "-_8" }) |text| {
        var buffer: [64]u8 = undefined;
        var decoded = try Decoded.init(try std.fmt.bufPrint(&buffer, "{{\"data\":\"{s}\"}}", .{text}));
        defer decoded.deinit();
        try testing.expectEqualStrings("\xfb\xff", decoded.value.data);
    }
    try expectInvalid("{\"data\":\"*\"}");
}

test "floats support non-finite values" {
    try expectEncoded("{\"ratio\":\"Infinity\"}", .{ .ratio = std.math.inf(f64) });
    try expectEncoded("{\"ratio\":\"-Infinity\"}", .{ .ratio = -std.math.inf(f64) });
    try expectEncoded("{\"ratio\":\"NaN\"}", .{ .ratio = std.math.nan(f64) });
    try expectRoundTrip("{\"ratio\":1.5}", .{ .ratio = 1.5 });
    var decoded = try Decoded.init("{\"ratio\":\"NaN\"}");
    defer decoded.deinit();
    try testing.expect(std.math.isNan(decoded.value.ratio));
    try expectInvalid("{\"ratio\":\"nan\"}");
}

test "enums are integers, unknown integers survive, unknown names read as zero" {
    try expectRoundTrip("{\"color\":9999,\"colors\":[1,2]}", .{ .color = @fromBackingInt(9999), .colors = &.{ .red, .blue } });
    var decoded = try Decoded.init("{\"color\":\"BLUE\",\"colors\":[\"NOT_A_COLOR\"]}");
    defer decoded.deinit();
    try testing.expectEqual(Color.blue, decoded.value.color);
    try testing.expectEqual(Color.color_unspecified, decoded.value.colors[0]);
}

test "messages, recursive messages, repeated messages and maps" {
    const leaf: Child = .{ .name = "leaf" };
    try expectRoundTrip(
        \\{"child":{"name":"a","parent":{"name":"leaf"}},"children":[{},{"name":"b"}],"labels":{"env":"prod"},"aliases":{"v1":"1"}}
    , .{
        .child = .{ .name = "a", .parent = &leaf },
        .children = &.{ .{}, .{ .name = "b" } },
        .labels = .{ .entries = &.{.{ .key = "env", .value = "prod" }} },
        .aliases = .{ .entries = &.{.{ .key = "v1", .value = 1 }} },
    });
}

test "well-known types" {
    try expectRoundTrip(
        \\{"createTime":"1970-01-01T00:00:01Z","ttl":"3600s","mask":"labels,versionAliases","details":[{"@type":"t","n":1}]}
    , .{
        .create_time = .{ .seconds = 1 },
        .ttl = .{ .seconds = 3600 },
        .mask = .{ .paths = &.{ "labels", "version_aliases" } },
        .details = &.{.{ .json = "{\"@type\":\"t\",\"n\":1}" }},
    });
    try expectInvalid("{\"createTime\":\"yesterday\"}");
}

test "oneof members are written flat, and setting two is an error" {
    try expectRoundTrip("{\"pickText\":\"\"}", .{ .choice = .{ .pick_text = "" } });
    try expectRoundTrip("{\"pickData\":\"AQ==\"}", .{ .choice = .{ .pick_data = "\x01" } });
    try expectRoundTrip("{\"pickChild\":{\"name\":\"c\"}}", .{ .choice = .{ .pick_child = .{ .name = "c" } } });
    try expectInvalid("{\"pickText\":\"a\",\"pickData\":\"AQ==\"}");
}

test "unknown fields are ignored, and wrong shapes are errors" {
    var decoded = try Decoded.init("{\"text\":\"a\",\"brandNew\":{\"x\":[1,2]},\"pickFuture\":{}}");
    defer decoded.deinit();
    try testing.expectEqualStrings("a", decoded.value.text);
    for ([_][]const u8{ "", "[]", "{", "{\"text\":1}", "{\"children\":{}}", "{\"labels\":[]}", "{\"flag\":\"true\"}" }) |text| {
        try expectInvalid(text);
    }
}

test "strings are escaped" {
    try expectRoundTrip("{\"text\":\"a\\\"b\\n\"}", .{ .text = "a\"b\n" });
}

test "encodeExcludingAlloc omits top-level fields" {
    const text = try json.encodeExcludingAlloc(testing.allocator, Sample{ .text = "a", .small_int = 1 }, &.{"text"});
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("{\"smallInt\":1}", text);
}

test "values that JSON cannot represent are found at any depth" {
    const bad_child: Child = .{ .name = "\xff" };
    const cases = [_]struct { Sample, ?[]const u8 }{
        .{ .{}, null },
        .{ .{ .data = "\xff", .text = "\u{e9}", .choice = .{ .pick_data = "\xff" } }, null },
        .{ .{ .text = "\xff" }, "text" },
        .{ .{ .choice = .{ .pick_text = "\xff" } }, "pick_text" },
        .{ .{ .child = .{ .parent = &bad_child } }, "name" },
        .{ .{ .children = &.{bad_child} }, "name" },
        .{ .{ .labels = .{ .entries = &.{.{ .key = "\xff", .value = "" }} } }, "labels" },
        .{ .{ .labels = .{ .entries = &.{.{ .key = "k", .value = "\xff" }} } }, "labels" },
        .{ .{ .create_time = .{ .nanos = -5 } }, "create_time" },
        .{ .{ .create_time = .{ .seconds = 253402300800 } }, "create_time" },
        .{ .{ .ttl = .{ .seconds = -1, .nanos = -5 } }, null },
        .{ .{ .ttl = .{ .seconds = 1, .nanos = -5 } }, "ttl" },
        .{ .{ .mask = .{ .paths = &.{ "a.b_c", "*" } } }, null },
        .{ .{ .mask = .{ .paths = &.{"a\"b"} } }, "mask" },
        .{ .{ .mask = .{ .paths = &.{"camelCase"} } }, "mask" },
        .{ .{ .mask = .{ .paths = &.{"a_1"} } }, "mask" },
    };
    for (cases) |case| try testing.expectEqualDeep(case[1], json.findInvalid(case[0]));
}
