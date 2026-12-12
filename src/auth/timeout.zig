const std = @import("std");
const Io = std.Io;

pub const TimeoutError = error{ Timeout, ConcurrencyUnavailable, Canceled };

/// Calls "function" with "args" and returns its result, or error.Timeout if it
/// does not finish in time. On every return path the call has ended: if it was
/// still running it is cancelled and waited for, and its result is discarded.
pub fn callWithTimeout(
    io: Io,
    timeout: Io.Timeout,
    function: anytype,
    args: std.meta.ArgsTuple(@TypeOf(function)),
) TimeoutError!@typeInfo(@TypeOf(function)).@"fn".return_type.? {
    const Outcome = union(enum) {
        finished: @typeInfo(@TypeOf(function)).@"fn".return_type.?,
        expired: Io.Cancelable!void,
    };
    var buffer: [2]Outcome = undefined;
    var select: Io.Select(Outcome) = .init(io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.finished, function, args);
    try select.concurrent(.expired, Io.Timeout.sleep, .{ timeout, io });
    return switch (try select.await()) {
        .finished => |result| result,
        .expired => error.Timeout,
    };
}
