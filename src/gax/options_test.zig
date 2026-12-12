const std = @import("std");
const testing = std.testing;
const RetryPolicy = @import("options.zig").RetryPolicy;

test "backoff grows by the multiplier, is capped, and scales with the random fraction" {
    const policy: RetryPolicy = .{
        .max_attempts = 5,
        .initial_backoff = .fromSeconds(2),
        .max_backoff = .fromSeconds(10),
        .multiplier = 2.0,
    };
    try testing.expectEqual(0, policy.backoff(1, 0).toMilliseconds());
    try testing.expectEqual(1000, policy.backoff(1, 0.5).toMilliseconds());
    try testing.expectEqual(2000, policy.backoff(2, 0.5).toMilliseconds());
    try testing.expectEqual(4000, policy.backoff(3, 0.5).toMilliseconds());
    try testing.expectEqual(5000, policy.backoff(4, 0.5).toMilliseconds());
    try testing.expectEqual(5000, policy.backoff(1000, 0.5).toMilliseconds());
}

test "a zero initial backoff never waits, however many attempts were made" {
    const policy: RetryPolicy = .{ .initial_backoff = .zero };
    for ([_]u32{ 1, 2, 2000, std.math.maxInt(u32) }) |attempt| {
        try testing.expectEqual(0, policy.backoff(attempt, 0.5).nanoseconds);
    }
}

test "only listed codes are retryable" {
    const policy: RetryPolicy = .{ .max_attempts = 2, .retryable = &.{.unavailable} };
    try testing.expect(policy.allows(.unavailable));
    try testing.expect(!policy.allows(.internal));
    try testing.expect(!RetryPolicy.none.allows(.unavailable));
}
