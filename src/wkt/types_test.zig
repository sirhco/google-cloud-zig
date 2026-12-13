const std = @import("std");
const testing = std.testing;
const types = @import("types.zig");
const Duration = types.Duration;
const FieldMask = types.FieldMask;
const Timestamp = types.Timestamp;

test "Timestamp formats as RFC 3339 with 0, 3, 6 or 9 fractional digits" {
    try testing.expectFmt("1970-01-01T00:00:00Z", "{f}", .{Timestamp{}});
    try testing.expectFmt("2024-02-29T12:34:56.500Z", "{f}", .{Timestamp{ .seconds = 1709210096, .nanos = 500_000_000 }});
    try testing.expectFmt("1970-01-01T00:00:00.000001Z", "{f}", .{Timestamp{ .nanos = 1_000 }});
    try testing.expectFmt("1969-12-31T23:59:59.000000001Z", "{f}", .{Timestamp{ .seconds = -1, .nanos = 1 }});
    try testing.expectFmt("0001-01-01T00:00:00Z", "{f}", .{Timestamp{ .seconds = -62135596800 }});
    try testing.expectFmt("9999-12-31T23:59:59Z", "{f}", .{Timestamp{ .seconds = 253402300799 }});
}

test "Timestamp parses offsets and fractions" {
    try testing.expectEqual(Timestamp{ .seconds = 1709210096, .nanos = 500_000_000 }, try Timestamp.parse("2024-02-29T12:34:56.5Z"));
    try testing.expectEqual(Timestamp{ .seconds = 1709210096 }, try Timestamp.parse("2024-02-29T14:34:56+02:00"));
    try testing.expectEqual(Timestamp{ .seconds = 1709210096 }, try Timestamp.parse("2024-02-29T07:04:56-05:30"));
    try testing.expectEqual(Timestamp{ .seconds = -62135596800 }, try Timestamp.parse("0001-01-01T00:00:00Z"));
}

test "Timestamp rejects malformed text" {
    const bad = [_][]const u8{
        "",                        "2024-02-30T00:00:00Z", "2023-02-29T00:00:00Z",            "2024-13-01T00:00:00Z",
        "2024-01-01T24:00:00Z",    "2024-01-01 00:00:00Z", "2024-01-01T00:00:00",             "2024-01-01T00:00:00.Z",
        "2024-01-01T00:00:00+2:0", "0000-01-01T00:00:00Z", "2024-01-01T00:00:00.1234567890Z",
    };
    for (bad) |text| try testing.expectError(error.InvalidProtoJson, Timestamp.parse(text));
}

test "Duration formats and parses decimal seconds" {
    const cases = [_]struct { Duration, []const u8 }{
        .{ .{}, "0s" },
        .{ .{ .seconds = 3600 }, "3600s" },
        .{ .{ .seconds = 1, .nanos = 500_000_000 }, "1.500s" },
        .{ .{ .seconds = -1, .nanos = -500_000_000 }, "-1.500s" },
        .{ .{ .nanos = -1 }, "-0.000000001s" },
    };
    for (cases) |case| {
        try testing.expectFmt(case[1], "{f}", .{case[0]});
        try testing.expectEqual(case[0], try Duration.parse(case[1]));
    }
    for ([_][]const u8{ "", "s", "1", "1.s", "--1s", "1h", "315576000001s" }) |text| {
        try testing.expectError(error.InvalidProtoJson, Duration.parse(text));
    }
}

test "FieldMask converts between snake_case and lowerCamelCase" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const mask: FieldMask = .{ .paths = &.{ "labels", "version_aliases", "rotation.next_rotation_time" } };
    try testing.expectFmt("labels,versionAliases,rotation.nextRotationTime", "{f}", .{mask});
    const parsed = try FieldMask.parse(arena_state.allocator(), "labels,versionAliases,rotation.nextRotationTime");
    try testing.expectEqual(mask.paths.len, parsed.paths.len);
    for (mask.paths, parsed.paths) |a, b| try testing.expectEqualStrings(a, b);
    try testing.expectError(error.InvalidProtoJson, FieldMask.parse(arena_state.allocator(), "version_aliases"));
}

test "MapOf.get compares integer keys, and returns the last duplicate" {
    const map: types.MapOf(i32, []const u8) = .{ .entries = &.{
        .{ .key = -1, .value = "a" }, .{ .key = 7, .value = "b" }, .{ .key = -1, .value = "c" },
    } };
    try testing.expectEqualStrings("c", map.get(-1).?);
    try testing.expectEqualStrings("b", map.get(7).?);
    try testing.expectEqual(null, map.get(0));
}

test "Map.get returns the last duplicate" {
    const map: types.Map(i64) = .{ .entries = &.{
        .{ .key = "a", .value = 1 }, .{ .key = "b", .value = 2 }, .{ .key = "a", .value = 3 },
    } };
    try testing.expectEqual(3, map.get("a"));
    try testing.expectEqual(null, map.get("c"));
}
