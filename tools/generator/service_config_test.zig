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

test "a retry policy without maxAttempts allows five attempts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config: ServiceConfig = try .parse(arena.allocator(),
        \\{"methodConfig":[{"name":[{"service":"s"}],"timeout":"600s","retryPolicy":{
        \\  "initialBackoff":"0.1s","maxBackoff":"60s","backoffMultiplier":1.3,"retryableStatusCodes":["UNAVAILABLE"]}}]}
    );
    try std.testing.expectEqual(5, (try config.lookup("s", "M")).retry.?.max_attempts);
}

test "a method without an entry gets 60 seconds and no retries" {
    const config: ServiceConfig = .{ .json = .{} };
    try std.testing.expectEqual(Settings{}, try config.lookup("s", "M"));
}

test "malformed durations are rejected" {
    for ([_][]const u8{
        "",              "60",   "xs",   "-1s", "nans", "infs",
        // Zig's number syntax allows these; protobuf's does not.
        "1e3s",          "0x1s", "1_0s", "+1s", ".5s",  "1.s",
        "1.0000000001s",
    }) |text| {
        try std.testing.expectError(error.InvalidServiceConfig, service_config.parseMilliseconds(text));
    }
}

test "a duration may have up to nine decimals" {
    try std.testing.expectEqual(60_000, try service_config.parseMilliseconds("60s"));
    try std.testing.expectEqual(1_500, try service_config.parseMilliseconds("1.500000000s"));
}

test "an entry naming a method but no service is rejected" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidServiceConfig, ServiceConfig.parse(arena.allocator(),
        \\{"methodConfig":[{"name":[{"method":"M"}],"timeout":"10s"}]}
    ));
}
