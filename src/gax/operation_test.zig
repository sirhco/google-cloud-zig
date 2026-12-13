const std = @import("std");
const operation = @import("operation.zig");
const testing = std.testing;

test "the pauses between checks grow by half up to the maximum" {
    const options: operation.WaitOptions = .{};
    var interval = operation.firstInterval(options);
    const milliseconds = [_]i64{ 1000, 1500, 2250, 3375, 5062, 7593, 11390, 17085, 20000, 20000 };
    for (milliseconds) |expected| {
        try testing.expectEqual(expected, interval.toMilliseconds());
        interval = operation.nextInterval(interval, options);
    }
}

test "the first pause is never longer than the maximum" {
    const interval = operation.firstInterval(.{ .initial_interval = .fromSeconds(5), .max_interval = .fromSeconds(2) });
    try testing.expectEqual(2, interval.toSeconds());
}
