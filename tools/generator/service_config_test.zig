const std = @import("std");
const service_config = @import("service_config.zig");
const ServiceConfig = service_config.ServiceConfig;
const Settings = service_config.Settings;

test "the most specific entry wins" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config: ServiceConfig = try .parse(arena.allocator(),
        \\{"methodConfig":[
        \\  {"name":[{"service":"s","method":"M"}],"timeout":"0.5s","retryPolicy":{"maxAttempts":5,
        \\   "initialBackoff":"2s","maxBackoff":"60s","backoffMultiplier":2.0,"retryableStatusCodes":["UNAVAILABLE"]}},
        \\  {"name":[{"service":"s"}],"timeout":"30s"},
        \\  {"name":[{}],"timeout":"10s"}
        \\]}
    );
    const method = try config.lookup("s", "M");
    try std.testing.expectEqual(500, method.timeout_ms);
    try std.testing.expectEqual(2000, method.retry.?.initial_backoff_ms);
    try std.testing.expectEqualStrings("UNAVAILABLE", method.retry.?.codes[0]);
    try std.testing.expectEqual(30_000, (try config.lookup("s", "Other")).timeout_ms);
    try std.testing.expectEqual(null, (try config.lookup("s", "Other")).retry);
    try std.testing.expectEqual(10_000, (try config.lookup("t", "M")).timeout_ms);
}

test "a method without an entry gets 60 seconds and no retries" {
    const config: ServiceConfig = .{ .json = .{} };
    try std.testing.expectEqual(Settings{}, try config.lookup("s", "M"));
}

test "malformed durations are rejected" {
    for ([_][]const u8{ "", "60", "xs", "-1s", "nans" }) |text| {
        try std.testing.expectError(error.InvalidServiceConfig, service_config.parseMilliseconds(text));
    }
}
