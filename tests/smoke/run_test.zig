const std = @import("std");
const run = @import("run.zig");

const Output = struct { failed: bool, table: []const u8, report: []const u8 };

fn summarize(arena: std.mem.Allocator, inputs: []const run.Input) !Output {
    var table: std.Io.Writer.Allocating = .init(arena);
    var report: std.Io.Writer.Allocating = .init(arena);
    const failed = try run.summarize(arena, inputs, &table.writer, &report.writer);
    return .{ .failed = failed, .table = table.written(), .report = report.written() };
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, haystack, needle) != null;
}

test "a failure fails the run and is reported in full" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const out = try summarize(arena.allocator(), &.{
        .{ .key = "google/cloud/kms/v1", .text = "{\"result\":\"pass\",\"method\":\"ListKeyRings\"}\n" },
        .{ .key = "google/cloud/dns/v1", .text = "{\"result\":\"fail\",\"method\":\"ManagedZonesList\",\"code\":\"NotFound\",\"message\":\"boom\"}\n" },
    });
    try std.testing.expect(out.failed);
    try std.testing.expect(contains(out.table, "FAIL    google/cloud/dns/v1"));
    try std.testing.expect(contains(out.table, "FAIL 1"));
    try std.testing.expect(contains(out.table, "PASS 1"));
    try std.testing.expect(contains(out.report, "== google/cloud/dns/v1: FAIL"));
    try std.testing.expect(contains(out.report, "boom"));
    try std.testing.expect(!contains(out.report, "kms"));
}

test "passes, skips, warnings and modules without a call do not fail the run" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const out = try summarize(arena.allocator(), &.{
        .{ .key = "a/v1", .text = "{\"result\":\"pass\"}" },
        .{ .key = "b/v1", .text = "{\"result\":\"skip\",\"reason\":\"disabled\"}" },
        .{ .key = "c/v1", .text = "{\"result\":\"none\"}" },
        .{ .key = "d/v1", .text = "{\"result\":\"warn\",\"unknown\":[\"items[].foo\"]}" },
        .{ .key = "e/v1", .text = "{\"result\":\"reached\"}" },
    });
    try std.testing.expect(!out.failed);
    try std.testing.expect(contains(out.report, "items[].foo"));
    try std.testing.expect(contains(out.report, "== b/v1: SKIP"));
    try std.testing.expect(!contains(out.report, "a/v1"));
    try std.testing.expect(!contains(out.report, "c/v1"));
}

test "an output that is missing, empty or not a result counts as a failure" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]?[]const u8{ null, "", "\n", "not json" }) |text| {
        const out = try summarize(arena.allocator(), &.{.{ .key = "a/v1", .text = text }});
        try std.testing.expect(out.failed);
    }
}

test "rows are sorted by result, then module" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const out = try summarize(arena.allocator(), &.{
        .{ .key = "z/v1", .text = "{\"result\":\"pass\"}" },
        .{ .key = "b/v1", .text = "{\"result\":\"fail\"}" },
        .{ .key = "a/v1", .text = "{\"result\":\"pass\"}" },
    });
    const fail_at = std.mem.find(u8, out.table, "b/v1").?;
    const a_at = std.mem.find(u8, out.table, "a/v1").?;
    const z_at = std.mem.find(u8, out.table, "z/v1").?;
    try std.testing.expect(fail_at < a_at and a_at < z_at);
}
