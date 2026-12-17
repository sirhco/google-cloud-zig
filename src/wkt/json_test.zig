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
    failures: types.MapOf(i32, Child) = .{},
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

test "integers in float notation are exact" {
    const Ints = struct { small: i32 = 0, signed: i64 = 0, unsigned: u64 = 0 };
    const max = std.math.maxInt(i64);
    const min = std.math.minInt(i64);
    const signed_cases = [_]struct { []const u8, ?i64 }{
        .{ "1.0", 1 },
        .{ "1e3", 1000 },
        .{ "1E+3", 1000 },
        .{ "1e18", 1_000_000_000_000_000_000 },
        .{ "9007199254740993.0", 9007199254740993 },
        .{ "1.5e1", 15 },
        .{ "100e-2", 1 },
        .{ "0.001e3", 1 },
        .{ "-2.50e1", -25 },
        .{ "-0.0", 0 },
        .{ "-0", 0 },
        .{ "0e999999999", 0 },
        .{ "0e-99999999999999999999999", 0 },
        .{ "9223372036854775807.0", max },
        .{ "-9223372036854775808.0", min },
        .{ "-9.223372036854775808e18", min },
        .{ "1.5", null },
        .{ "1e-1", null },
        .{ "9007199254740993.5", null },
        .{ "9223372036854775808.0", null },
        .{ "9223372036854775808", null },
        .{ "-9223372036854775809.0", null },
        .{ "18446744073709551616", null },
        .{ "1e19", null },
        .{ "1e400", null },
        .{ "1e999999999", null },
        .{ "1e-999999999", null },
        .{ "1e99999999999999999999999", null },
        .{ "", null },
        .{ "-", null },
        .{ "1.", null },
        .{ ".5", null },
        .{ "1.e1", null },
        .{ "1e", null },
        .{ "1e+", null },
        .{ "--1", null },
        .{ "+1", null },
        .{ "01", null },
        .{ "1_0", null },
        .{ "0x1", null },
        .{ "1 2", null },
        .{ "NaN", null },
        .{ "Infinity", null },
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (signed_cases) |case| {
        errdefer std.debug.print("input: {s}\n", .{case[0]});
        for ([_][]const u8{ "", "\"" }) |quote| {
            const text = try std.fmt.allocPrint(arena, "{{\"signed\":{s}{s}{s}}}", .{ quote, case[0], quote });
            if (case[1]) |expected| {
                try testing.expectEqual(expected, (try json.decode(Ints, arena, text)).signed);
            } else {
                try testing.expectError(error.InvalidProtoJson, json.decode(Ints, arena, text));
            }
        }
    }
    const unsigned = try json.decode(Ints, arena, "{\"unsigned\":18446744073709551615.0}");
    try testing.expectEqual(std.math.maxInt(u64), unsigned.unsigned);
    for ([_][]const u8{
        "{\"unsigned\":18446744073709551616.0}", "{\"unsigned\":-1.0}",
        "{\"small\":2147483648.0}",              "{\"small\":\" 1\"}",
    }) |text| try testing.expectError(error.InvalidProtoJson, json.decode(Ints, arena, text));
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
    // Very large and very small numbers in exponent form, not hundreds of digits.
    try expectRoundTrip("{\"ratio\":-1.5e300}", .{ .ratio = -1.5e300 });
    try expectRoundTrip("{\"ratio\":5e-324}", .{ .ratio = 5e-324 });
    try expectRoundTrip("{\"ratio\":1e21}", .{ .ratio = 1e21 });
    try expectRoundTrip("{\"ratio\":1e-7}", .{ .ratio = 1e-7 });
    try expectRoundTrip("{\"ratio\":123456789012345680000}", .{ .ratio = 123456789012345680000.0 });
    try expectRoundTrip("{\"ratio\":0.000001}", .{ .ratio = 0.000001 });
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

test "an enum that sends names is written as its name in capitals, or as a number if unknown" {
    const Direction = enum(i32) {
        undefined_direction = 0,
        ingress = 516931221,
        _,
        pub const send_names = true;
    };
    const Rule = struct { direction: Direction = .undefined_direction, directions: []const Direction = &.{} };
    const text = try json.encodeAlloc(testing.allocator, Rule{ .direction = .ingress, .directions = &.{ .ingress, @fromBackingInt(7) } });
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("{\"direction\":\"INGRESS\",\"directions\":[\"INGRESS\",7]}", text);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(Direction.ingress, (try json.decode(Rule, arena.allocator(), text)).direction);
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

test "integer map keys are written as strings" {
    try expectRoundTrip(
        \\{"failures":{"-2147483648":{},"0":{"name":"a"},"2147483647":{"name":"b"}}}
    , .{ .failures = .{ .entries = &.{
        .{ .key = std.math.minInt(i32), .value = .{} },
        .{ .key = 0, .value = .{ .name = "a" } },
        .{ .key = std.math.maxInt(i32), .value = .{ .name = "b" } },
    } } });

    const Wider = struct {
        signed: types.MapOf(i64, bool) = .{},
        unsigned: types.MapOf(u64, []const u8) = .{},
        small: types.MapOf(u32, i64) = .{},

        pub const proto_meta: json.Meta = .{ .bytes = &.{"unsigned"} };
    };
    const message: Wider = .{
        .signed = .{ .entries = &.{.{ .key = std.math.minInt(i64), .value = true }} },
        .unsigned = .{ .entries = &.{.{ .key = std.math.maxInt(u64), .value = "\x02" }} },
        .small = .{ .entries = &.{.{ .key = std.math.maxInt(u32), .value = -1 }} },
    };
    try testing.expectEqual(null, json.findInvalid(message));
    const expected =
        \\{"signed":{"-9223372036854775808":true},"unsigned":{"18446744073709551615":"Ag=="},"small":{"4294967295":"-1"}}
    ;
    const text = try json.encodeAlloc(testing.allocator, message);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualDeep(message, try json.decode(Wider, arena.allocator(), expected));
}

test "integer map keys may use float notation, as integers may" {
    var decoded = try Decoded.init("{\"failures\":{\"1.0\":{\"name\":\"a\"},\"2e2\":{\"name\":\"b\"}}}");
    defer decoded.deinit();
    try testing.expectEqualStrings("a", decoded.value.failures.get(1).?.name);
    try testing.expectEqualStrings("b", decoded.value.failures.get(200).?.name);
}

test "bad integer map keys are rejected" {
    for ([_][]const u8{ "", "a", "1a", " 1", "1.5", "+1", "01", "1_0", "0x1", "2147483648", "-2147483649", "true" }) |key| {
        var buffer: [64]u8 = undefined;
        errdefer std.debug.print("key: {s}\n", .{key});
        try expectInvalid(try std.fmt.bufPrint(&buffer, "{{\"failures\":{{\"{s}\":{{}}}}}}", .{key}));
    }
    const Unsigned = struct { counts: types.MapOf(u64, i32) = .{} };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "-1", "18446744073709551616" }) |key| {
        const text = try std.fmt.allocPrint(arena.allocator(), "{{\"counts\":{{\"{s}\":1}}}}", .{key});
        try testing.expectError(error.InvalidProtoJson, json.decode(Unsigned, arena.allocator(), text));
    }
}

const Freeform = struct {
    object: ?types.Struct = null,
    value: ?types.Value = null,
    list: ?types.ListValue = null,
    objects: []const types.Struct = &.{},
    values: []const types.Value = &.{},
    lists: []const types.ListValue = &.{},
    value_map: types.Map(types.Value) = .{},
    object_map: types.Map(types.Struct) = .{},
    nothing: types.NullValue = .null_value,
    choice: ?ChoiceOneof = null,

    const ChoiceOneof = union(enum) { pick_null: types.NullValue, pick_value: types.Value, pick_text: []const u8 };
};

/// Encodes to exactly "text", and "text" decodes to an equal message.
fn expectFreeform(text: []const u8, message: Freeform) !void {
    try testing.expectEqual(null, json.findInvalid(message));
    const encoded = try json.encodeAlloc(testing.allocator, message);
    defer testing.allocator.free(encoded);
    try testing.expectEqualStrings(text, encoded);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualDeep(message, try json.decode(Freeform, arena.allocator(), text));
}

test "free-form values of every kind, at any depth" {
    try expectFreeform(
        \\{"object":{"none":null,"n":-1.5,"s":"a\"b","yes":true,"no":false,"list":[1,[],{}],"nested":{"k":{"deep":"er"}}}}
    , .{ .object = .{ .entries = &.{
        .{ .key = "none", .value = .null },
        .{ .key = "n", .value = .{ .number = -1.5 } },
        .{ .key = "s", .value = .{ .string = "a\"b" } },
        .{ .key = "yes", .value = .{ .bool = true } },
        .{ .key = "no", .value = .{ .bool = false } },
        .{ .key = "list", .value = .{ .list = &.{ .{ .number = 1 }, .{ .list = &.{} }, .{ .object = .{} } } } },
        .{ .key = "nested", .value = .{ .object = .{ .entries = &.{
            .{ .key = "k", .value = .{ .object = .{ .entries = &.{.{ .key = "deep", .value = .{ .string = "er" } }} } } },
        } } } },
    } } });
}

test "free-form fields can be repeated, in maps and in oneofs" {
    try expectFreeform(
        \\{"objects":[{},{"a":1}],"values":[null,"x"],"lists":[[],[null]],"valueMap":{"v":null},"objectMap":{"o":{}},"pickValue":false}
    , .{
        .objects = &.{ .{}, .{ .entries = &.{.{ .key = "a", .value = .{ .number = 1 } }} } },
        .values = &.{ .null, .{ .string = "x" } },
        .lists = &.{ &.{}, &.{.null} },
        .value_map = .{ .entries = &.{.{ .key = "v", .value = .null }} },
        .object_map = .{ .entries = &.{.{ .key = "o", .value = .{} }} },
        .choice = .{ .pick_value = .{ .bool = false } },
    });
}

test "an unset free-form field differs from an empty or null one" {
    try expectFreeform("{}", .{});
    try expectFreeform(
        \\{"object":{},"value":null,"list":[]}
    , .{ .object = .{}, .value = .null, .list = &.{} });
    try expectFreeform("{\"pickNull\":null}", .{ .choice = .{ .pick_null = .null_value } });
    try expectFreeform("{\"pickValue\":null}", .{ .choice = .{ .pick_value = .null } });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Null is a value only for Value and NullValue.
    try testing.expectEqualDeep(Freeform{}, try json.decode(Freeform, arena.allocator(),
        \\{"object":null,"list":null,"objects":null,"nothing":null,"pickText":null}
    ));
    for ([_][]const u8{ "null", "\"NULL_VALUE\"", "0" }) |text| {
        const message = try std.fmt.allocPrint(arena.allocator(), "{{\"pickNull\":{s}}}", .{text});
        try testing.expectEqual(.null_value, (try json.decode(Freeform, arena.allocator(), message)).choice.?.pick_null);
    }
}

test "bad free-form values are rejected" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "{\"object\":[]}",   "{\"object\":1}",       "{\"list\":{}}",                          "{\"list\":null,\"lists\":[null]}",
        "{\"value\":1e999}", "{\"objects\":[null]}", "{\"pickNull\":\"null\"}",                "{\"pickNull\":1}",
        "{\"pickNull\":{}}", "{\"value\":}",         "{\"pickNull\":null,\"pickText\":\"a\"}",
    }) |text| {
        errdefer std.debug.print("input: {s}\n", .{text});
        try testing.expectError(error.InvalidProtoJson, json.decode(Freeform, arena.allocator(), text));
    }
}

/// Returns a number inside "levels" lists or objects.
fn nestedValue(arena: std.mem.Allocator, levels: usize, kind: enum { list, object }) !types.Value {
    var value: types.Value = .{ .number = 1 };
    for (0..levels) |_| switch (kind) {
        .list => {
            const items = try arena.alloc(types.Value, 1);
            items[0] = value;
            value = .{ .list = items };
        },
        .object => {
            const entries = try arena.alloc(types.Struct.Entry, 1);
            entries[0] = .{ .key = "k", .value = value };
            value = .{ .object = .{ .entries = entries } };
        },
    };
    return value;
}

test "free-form values that JSON cannot represent are found" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]types.Value{
        .{ .number = std.math.nan(f64) },
        .{ .number = std.math.inf(f64) },
        .{ .number = -std.math.inf(f64) },
        .{ .string = "\xff" },
        .{ .object = .{ .entries = &.{.{ .key = "\xff", .value = .null }} } },
        .{ .object = .{ .entries = &.{.{ .key = "k", .value = .{ .string = "\xff" } }} } },
        try nestedValue(arena.allocator(), 100, .list),
        try nestedValue(arena.allocator(), 100, .object),
        try nestedValue(arena.allocator(), 100_000, .list),
        try nestedValue(arena.allocator(), 100_000, .object),
    }) |bad| {
        try testing.expectEqualStrings("value", json.findInvalid(Freeform{ .value = bad }).?);
        try testing.expectEqualStrings("list", json.findInvalid(Freeform{ .list = &.{ .null, bad } }).?);
        try testing.expectEqualStrings("object", json.findInvalid(Freeform{ .object = .{ .entries = &.{.{ .key = "k", .value = bad }} } }).?);
    }
}

/// Checks that findInvalid accepts exactly the messages that decode accepts.
fn expectNesting(comptime T: type, arena: std.mem.Allocator, message: T, accepted: bool) !void {
    try testing.expectEqual(accepted, json.findInvalid(message) == null);
    if (!accepted) return;
    _ = try json.decode(T, arena, try json.encodeAlloc(arena, message));
}

test "free-form values outside a message can be checked too" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectNesting(types.Value, arena, .null, true);
    try expectNesting(types.Value, arena, try nestedValue(arena, 100, .object), true);
    try expectNesting(types.Value, arena, try nestedValue(arena, 101, .object), false);
    try expectNesting(types.ListValue, arena, &.{.{ .number = std.math.nan(f64) }}, false);
    try expectNesting(types.Struct, arena, .{ .entries = &.{.{ .key = "\xff", .value = .null }} }, false);
}

test "a message may nest as deep as decoding accepts, counting every level" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The message itself is the first level.
    inline for (.{ .list, .object }) |kind| {
        try expectNesting(Freeform, arena, .{ .value = try nestedValue(arena, 99, kind) }, true);
        try expectNesting(Freeform, arena, .{ .value = try nestedValue(arena, 100, kind) }, false);
        try expectNesting(Freeform, arena, .{ .list = &.{try nestedValue(arena, 98, kind)} }, true);
        try expectNesting(Freeform, arena, .{ .list = &.{try nestedValue(arena, 99, kind)} }, false);
        try expectNesting(Freeform, arena, .{ .value_map = .{ .entries = &.{.{ .key = "k", .value = try nestedValue(arena, 98, kind) }} } }, true);
        try expectNesting(Freeform, arena, .{ .value_map = .{ .entries = &.{.{ .key = "k", .value = try nestedValue(arena, 99, kind) }} } }, false);
    }
    const Node = struct { next: ?*const @This() = null, value: ?types.Value = null, unset: []const i32 = &.{} };
    for ([_]usize{ 99, 100, 300 }) |messages| {
        var node: Node = .{};
        for (1..messages) |_| {
            const next = try arena.create(Node);
            next.* = node;
            node = .{ .next = next };
        }
        try expectNesting(Node, arena, node, messages <= 100);
    }
    const Tree = struct { children: []const @This() = &.{} };
    for ([_]usize{ 50, 51 }) |messages| { // Each needs a level for itself and one for its list.
        var tree: Tree = .{};
        for (1..messages) |_| {
            const children = try arena.alloc(Tree, 1);
            children[0] = tree;
            tree = .{ .children = children };
        }
        try expectNesting(Tree, arena, tree, messages == 50);
    }
    const inner: Node = .{ .value = try nestedValue(arena, 98, .list) };
    try expectNesting(Node, arena, .{ .next = &inner }, true);
    const deeper: Node = .{ .next = &inner };
    try expectNesting(Node, arena, .{ .next = &deeper }, false);

    const accepted = try nestedText(arena, 100);
    const any = accepted["{\"details\":[".len .. accepted.len - "]}".len];
    try expectNesting(Sample, arena, .{ .details = &.{.{ .json = any }} }, true);
    try expectNesting(Sample, arena, .{ .details = &.{.{ .json = try std.fmt.allocPrint(arena, "{{\"b\":{s}}}", .{any}) }} }, false);
}

test "free-form numbers are exact up to 2^53, and strings are never numbers" {
    try expectFreeform(
        \\{"values":[0.1,9007199254740991,-9007199254740992,"NaN","5","null"]}
    , .{ .values = &.{
        .{ .number = 0.1 },
        .{ .number = 9007199254740991 },
        .{ .number = -9007199254740992 },
        .{ .string = "NaN" },
        .{ .string = "5" },
        .{ .string = "null" },
    } });
}

test "free-form values can be the whole text" {
    const object: types.Struct = .{ .entries = &.{.{ .key = "a", .value = .null }} };
    inline for (.{ object, types.Value{ .object = object }, types.Struct{}, @as(types.ListValue, &.{.null}) }, .{ "{\"a\":null}", "{\"a\":null}", "{}", "[null]" }) |value, text| {
        const encoded = try json.encodeAlloc(testing.allocator, value);
        defer testing.allocator.free(encoded);
        try testing.expectEqualStrings(text, encoded);
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expectEqualDeep(value, try json.decode(@TypeOf(value), arena.allocator(), text));
    }
}

test "decodeAny reads types with their own JSON form from the value member" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const object = try json.decodeAny(types.Struct, arena.allocator(), .{ .json =
        \\{"@type":"type.googleapis.com/google.protobuf.Struct","value":{"a":"b"}}
    });
    try testing.expectEqual(1, object.entries.len);
    try testing.expectEqualStrings("b", object.get("a").?.string);
    try testing.expectEqual(0, (try json.decodeAny(types.Struct, arena.allocator(), .{})).entries.len);
    const child = try json.decodeAny(Child, arena.allocator(), .{ .json = "{\"@type\":\"t\",\"name\":\"n\"}" });
    try testing.expectEqualStrings("n", child.name);
    try testing.expectEqual(.null, try json.decodeAny(types.Value, arena.allocator(), .{ .json = "{\"@type\":\"t\",\"value\":null}" }));
    try testing.expectEqual(1, (try json.decodeAny(types.ListValue, arena.allocator(), .{ .json = "{\"@type\":\"t\",\"value\":[1]}" })).len);
    try testing.expectEqual(3, (try json.decodeAny(types.Duration, arena.allocator(), .{ .json = "{\"@type\":\"t\",\"value\":\"3s\"}" })).seconds);
    try testing.expectError(error.InvalidProtoJson, json.decodeAny(types.Duration, arena.allocator(), .{}));
    const any = try json.decodeAny(types.Any, arena.allocator(), .{ .json = "{\"@type\":\"t\",\"value\":{\"@type\":\"u\"}}" });
    try testing.expectEqualStrings("{\"@type\":\"u\"}", any.json);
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

/// An object holding one Any, nested "levels" deep in total.
fn nestedText(gpa: std.mem.Allocator, levels: usize) ![]u8 {
    const outer = "{\"details\":[{\"a\":";
    const arrays = levels - 3;
    const text = try gpa.alloc(u8, outer.len + 2 * arrays + "}]}".len);
    @memcpy(text[0..outer.len], outer);
    @memset(text[outer.len..][0..arrays], '[');
    @memset(text[outer.len + arrays ..][0..arrays], ']');
    @memcpy(text[outer.len + 2 * arrays ..], "}]}");
    return text;
}

test "nesting is limited to 100 levels" {
    const accepted = try nestedText(testing.allocator, 100);
    defer testing.allocator.free(accepted);
    var decoded = try Decoded.init(accepted);
    defer decoded.deinit();
    try expectEncoded(accepted, decoded.value);

    for ([_]usize{ 101, 300, 100_000 }) |levels| {
        const rejected = try nestedText(testing.allocator, levels);
        defer testing.allocator.free(rejected);
        try expectInvalid(rejected);
    }
}

test "nesting ignores brackets inside strings and closed values" {
    const brackets: [200]u8 = @splat('[');
    try expectRoundTrip("{\"text\":\"\\\"" ++ brackets ++ "\\\\\"}", .{ .text = "\"" ++ brackets ++ "\\" });
    const siblings: [200][3]u8 = @splat("{},".*);
    var decoded = try Decoded.init("{\"children\":[" ++ @as(*const [600]u8, @ptrCast(&siblings)) ++ "{}]}");
    defer decoded.deinit();
    try testing.expectEqual(201, decoded.value.children.len);
}

test "strings are escaped" {
    try expectRoundTrip("{\"text\":\"a\\\"b\\n\"}", .{ .text = "a\"b\n" });
}

test "encodeExcludingAlloc omits top-level fields" {
    const text = try json.encodeExcludingAlloc(testing.allocator, Sample{ .text = "a", .small_int = 1 }, &.{"text"});
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("{\"smallInt\":1}", text);
}

test "encodeExcludingAlloc omits nested fields by dotted path" {
    const grandparent: Child = .{ .name = "c" };
    const parent: Child = .{ .name = "b", .parent = &grandparent };
    const message: Sample = .{
        .text = "t",
        .child = .{ .name = "a", .parent = &parent },
        .children = &.{.{ .name = "d" }},
        .choice = .{ .pick_child = .{ .name = "e", .parent = &grandparent } },
    };
    const cases = [_]struct { []const []const u8, []const u8 }{
        // Only the field at the exact path goes; "name" fields elsewhere stay.
        .{
            &.{"child.name"},
            \\{"text":"t","child":{"parent":{"name":"b","parent":{"name":"c"}}},"children":[{"name":"d"}],"pickChild":{"name":"e","parent":{"name":"c"}}}
        },
        .{
            &.{ "child.parent.name", "pick_child.name" },
            \\{"text":"t","child":{"name":"a","parent":{"parent":{"name":"c"}}},"children":[{"name":"d"}],"pickChild":{"parent":{"name":"c"}}}
        },
        // A message stays when all its fields are omitted.
        .{
            &.{ "text", "child.name", "child.parent", "pick_child.parent.name" },
            \\{"child":{},"children":[{"name":"d"}],"pickChild":{"name":"e","parent":{}}}
        },
        // Paths that are not exactly a field's, or that lead into a list, omit nothing.
        .{
            &.{ "name", "parent.name", "d.name", "xchild.name", "child.xname", ".text", "children.name", "choice.pick_child" },
            \\{"text":"t","child":{"name":"a","parent":{"name":"b","parent":{"name":"c"}}},"children":[{"name":"d"}],"pickChild":{"name":"e","parent":{"name":"c"}}}
        },
    };
    for (cases) |case| {
        const text = try json.encodeExcludingAlloc(testing.allocator, message, case[0]);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings(case[1], text);
    }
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
        .{ .{ .failures = .{ .entries = &.{.{ .key = 1, .value = .{ .name = "ok" } }} } }, null },
        .{ .{ .failures = .{ .entries = &.{.{ .key = 1, .value = bad_child }} } }, "name" },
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

/// Enough long names and metadata to exhaust the default comptime branch quota.
const Wide = struct {
    wide_message_field_number_00_x: []const u8 = "",
    wide_message_field_number_01_x: []const u8 = "",
    wide_message_field_number_02_x: []const u8 = "",
    wide_message_field_number_03_x: []const u8 = "",
    wide_message_field_number_04_x: []const u8 = "",
    wide_message_field_number_05_x: []const u8 = "",
    wide_message_field_number_06_x: []const u8 = "",
    wide_message_field_number_07_x: []const u8 = "",
    wide_message_field_number_08_x: []const u8 = "",
    wide_message_field_number_09_x: []const u8 = "",
    wide_message_field_number_10_x: []const u8 = "",
    wide_message_field_number_11_x: []const u8 = "",
    wide_message_field_number_12_x: []const u8 = "",
    wide_message_field_number_13_x: []const u8 = "",
    wide_message_field_number_14_x: []const u8 = "",
    wide_message_field_number_15_x: []const u8 = "",
    wide_message_field_number_16_x: []const u8 = "",
    wide_message_field_number_17_x: []const u8 = "",
    wide_message_field_number_18_x: []const u8 = "",
    wide_message_field_number_19_x: []const u8 = "",
    wide_message_field_number_20_x: []const u8 = "",
    wide_message_field_number_21_x: []const u8 = "",
    wide_message_field_number_22_x: []const u8 = "",
    wide_message_field_number_23_x: []const u8 = "",
    wide_message_field_number_24_x: []const u8 = "",
    wide_message_field_number_25_x: []const u8 = "",
    wide_message_field_number_26_x: []const u8 = "",
    wide_message_field_number_27_x: []const u8 = "",
    wide_message_field_number_28_x: []const u8 = "",
    wide_message_field_number_29_x: []const u8 = "",
    wide_message_field_number_30_x: []const u8 = "",
    wide_message_field_number_31_x: []const u8 = "",
    wide_message_field_number_32_x: []const u8 = "",
    wide_message_field_number_33_x: []const u8 = "",
    wide_message_field_number_34_x: []const u8 = "",
    wide_message_field_number_35_x: []const u8 = "",
    wide_message_field_number_36_x: []const u8 = "",
    wide_message_field_number_37_x: []const u8 = "",
    wide_message_field_number_38_x: []const u8 = "",
    wide_message_field_number_39_x: []const u8 = "",
    wide_message_field_number_40_x: []const u8 = "",
    wide_message_field_number_41_x: []const u8 = "",
    wide_message_field_number_42_x: []const u8 = "",
    wide_message_field_number_43_x: []const u8 = "",
    wide_message_field_number_44_x: []const u8 = "",
    wide_message_field_number_45_x: []const u8 = "",
    wide_message_field_number_46_x: []const u8 = "",
    wide_message_field_number_47_x: []const u8 = "",
    wide_message_field_number_48_x: []const u8 = "",
    wide_message_field_number_49_x: []const u8 = "",
    wide_message_field_number_50_x: []const u8 = "",
    wide_message_field_number_51_x: []const u8 = "",
    wide_message_field_number_52_x: []const u8 = "",
    wide_message_field_number_53_x: []const u8 = "",
    wide_message_field_number_54_x: []const u8 = "",
    wide_message_field_number_55_x: []const u8 = "",
    wide_message_field_number_56_x: []const u8 = "",
    wide_message_field_number_57_x: []const u8 = "",
    wide_message_field_number_58_x: []const u8 = "",
    wide_message_field_number_59_x: []const u8 = "",
    choice: ?ChoiceOneof = null,

    pub const ChoiceOneof = union(enum) {
        wide_oneof_member_number_00_xx: []const u8,
        wide_oneof_member_number_01_xx: []const u8,
        wide_oneof_member_number_02_xx: []const u8,
        wide_oneof_member_number_03_xx: []const u8,
        wide_oneof_member_number_04_xx: []const u8,
        wide_oneof_member_number_05_xx: []const u8,
        wide_oneof_member_number_06_xx: []const u8,
        wide_oneof_member_number_07_xx: []const u8,
        wide_oneof_member_number_08_xx: []const u8,
        wide_oneof_member_number_09_xx: []const u8,
        wide_oneof_member_number_10_xx: []const u8,
        wide_oneof_member_number_11_xx: []const u8,
        wide_oneof_member_number_12_xx: []const u8,
        wide_oneof_member_number_13_xx: []const u8,
        wide_oneof_member_number_14_xx: []const u8,
        wide_oneof_member_number_15_xx: []const u8,
        wide_oneof_member_number_16_xx: []const u8,
        wide_oneof_member_number_17_xx: []const u8,
        wide_oneof_member_number_18_xx: []const u8,
        wide_oneof_member_number_19_xx: []const u8,

        pub const proto_meta: json.Meta = .{
            .bytes = &.{
                "wide_oneof_member_number_01_xx",
                "wide_oneof_member_number_03_xx",
                "wide_oneof_member_number_05_xx",
                "wide_oneof_member_number_07_xx",
                "wide_oneof_member_number_09_xx",
                "wide_oneof_member_number_11_xx",
                "wide_oneof_member_number_13_xx",
                "wide_oneof_member_number_15_xx",
                "wide_oneof_member_number_17_xx",
                "wide_oneof_member_number_19_xx",
            },
        };
    };

    pub const proto_meta: json.Meta = .{
        .bytes = &.{
            "wide_message_field_number_01_x",
            "wide_message_field_number_04_x",
            "wide_message_field_number_07_x",
            "wide_message_field_number_10_x",
            "wide_message_field_number_13_x",
            "wide_message_field_number_16_x",
            "wide_message_field_number_19_x",
            "wide_message_field_number_22_x",
            "wide_message_field_number_25_x",
            "wide_message_field_number_28_x",
            "wide_message_field_number_31_x",
            "wide_message_field_number_34_x",
            "wide_message_field_number_37_x",
            "wide_message_field_number_40_x",
            "wide_message_field_number_43_x",
            "wide_message_field_number_46_x",
            "wide_message_field_number_49_x",
            "wide_message_field_number_52_x",
            "wide_message_field_number_55_x",
            "wide_message_field_number_58_x",
        },
        .json_names = &.{
            .{ .field = "wide_message_field_number_00_x", .json = "renamed00" },
            .{ .field = "wide_message_field_number_03_x", .json = "renamed03" },
            .{ .field = "wide_message_field_number_06_x", .json = "renamed06" },
            .{ .field = "wide_message_field_number_09_x", .json = "renamed09" },
            .{ .field = "wide_message_field_number_12_x", .json = "renamed12" },
            .{ .field = "wide_message_field_number_15_x", .json = "renamed15" },
            .{ .field = "wide_message_field_number_18_x", .json = "renamed18" },
            .{ .field = "wide_message_field_number_21_x", .json = "renamed21" },
            .{ .field = "wide_message_field_number_24_x", .json = "renamed24" },
            .{ .field = "wide_message_field_number_27_x", .json = "renamed27" },
            .{ .field = "wide_message_field_number_30_x", .json = "renamed30" },
            .{ .field = "wide_message_field_number_33_x", .json = "renamed33" },
            .{ .field = "wide_message_field_number_36_x", .json = "renamed36" },
            .{ .field = "wide_message_field_number_39_x", .json = "renamed39" },
            .{ .field = "wide_message_field_number_42_x", .json = "renamed42" },
            .{ .field = "wide_message_field_number_45_x", .json = "renamed45" },
            .{ .field = "wide_message_field_number_48_x", .json = "renamed48" },
            .{ .field = "wide_message_field_number_51_x", .json = "renamed51" },
            .{ .field = "wide_message_field_number_54_x", .json = "renamed54" },
            .{ .field = "wide_message_field_number_57_x", .json = "renamed57" },
        },
    };
};

test "wide messages compile and round-trip" {
    const message: Wide = .{
        .wide_message_field_number_57_x = "renamed",
        .wide_message_field_number_58_x = "\xff",
        .wide_message_field_number_59_x = "plain",
        .choice = .{ .wide_oneof_member_number_19_xx = "\xff" },
    };
    try testing.expectEqual(null, json.findInvalid(message));
    try testing.expectEqualStrings("wide_message_field_number_59_x", json.findInvalid(Wide{ .wide_message_field_number_59_x = "\xff" }).?);

    const expected =
        \\{"renamed57":"renamed","wideMessageFieldNumber58X":"/w==","wideMessageFieldNumber59X":"plain","wideOneofMemberNumber19Xx":"/w=="}
    ;
    const text = try json.encodeAlloc(testing.allocator, message);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualDeep(message, try json.decode(Wide, arena.allocator(), expected));
}

test "comptime helpers need no branch quota from their caller" {
    var renamed: usize = 0;
    var bytes: usize = 0;
    inline for (@typeInfo(Wide).@"struct".field_names) |name| {
        const json_name = comptime json.jsonName(Wide, name);
        if (std.mem.startsWith(u8, json_name, "renamed")) renamed += 1;
        if (comptime json.isBytes(Wide, name)) bytes += 1;
    }
    try testing.expectEqual(20, renamed);
    try testing.expectEqual(20, bytes);
}
