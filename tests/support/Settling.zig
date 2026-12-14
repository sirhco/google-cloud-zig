//! Limits the time live tests spend waiting for eventually consistent results.

const std = @import("std");
const Io = std.Io;
const Settling = @This();

const default_limit: Io.Duration = .fromSeconds(180);
const interval: Io.Duration = .fromSeconds(2);

io: Io,
limit: Io.Duration,
deadline: Io.Clock.Timestamp,

pub fn init(io: Io) Settling {
    return .initLimit(io, default_limit);
}

/// "limit" is the total wait, counted from now.
pub fn initLimit(io: Io, limit: Io.Duration) Settling {
    return .{ .io = io, .limit = limit, .deadline = .fromNow(io, .{ .raw = limit, .clock = .awake }) };
}

/// Pauses before another attempt, or returns false if none is left.
pub fn pause(settling: Settling) Io.Cancelable!bool {
    if (settling.deadline.durationFromNow(settling.io).raw.nanoseconds <= interval.nanoseconds) {
        std.debug.print("   still out of date after {d} s\n", .{settling.limit.toSeconds()});
        return false;
    }
    std.debug.print("   not up to date yet, trying again\n", .{});
    try settling.io.sleep(interval, .awake);
    return true;
}
