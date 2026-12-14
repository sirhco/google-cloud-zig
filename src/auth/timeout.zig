const std = @import("std");
const builtin = @import("builtin");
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

/// Notices when work stops making progress.
pub const Watch = struct {
    io: Io,
    /// The longest time without progress.
    limit: Io.Duration,
    /// When there last was any, in nanoseconds.
    last: std.atomic.Value(i64) = .init(0),
    /// The socket that data is being sent on, or -1. The system accepts data
    /// long before it has left, so that it leaves counts as progress too.
    socket: std.atomic.Value(i32) = .init(-1),
    /// Replaced in tests.
    unsent: *const fn (socket: i32) ?c_int = systemUnsent,

    /// Sets the socket, or forgets it if null. Has no effect where the system
    /// cannot say how much data is waiting.
    pub fn follow(watch: *Watch, handle: ?Io.net.Socket.Handle) void {
        if (comptime builtin.os.tag != .linux and !builtin.os.tag.isDarwin()) return;
        watch.socket.store(handle orelse -1, .monotonic);
    }

    /// Reports progress. Safe to call from the watched task.
    pub fn touch(watch: *Watch) void {
        watch.last.store(now(watch.io), .monotonic);
    }

    fn now(io: Io) i64 {
        return @intCast(Io.Clock.awake.now(io).nanoseconds);
    }

    /// Returns once there has been no progress for too long.
    fn wait(watch: *Watch) Io.Cancelable!void {
        var queued: ?c_int = null;
        while (true) {
            const before = queued;
            queued = watch.unsent(watch.socket.load(.monotonic));
            if (before != null and queued != null and before.? != queued.?) watch.touch();
            const idle = now(watch.io) -| watch.last.load(.monotonic);
            if (idle >= watch.limit.nanoseconds) return;
            // Often enough to see the queue change within the limit.
            const step = @divTrunc(watch.limit.nanoseconds, 4) + 1;
            try watch.io.sleep(.fromNanoseconds(@min(watch.limit.nanoseconds - idle, step)), .awake);
        }
    }

    /// How many bytes the other side has not confirmed yet. The socket may have
    /// been closed meanwhile, which does no harm.
    pub fn systemUnsent(socket: i32) ?c_int {
        if (socket < 0) return null;
        var count: c_int = 0;
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            if (linux.errno(linux.ioctl(socket, linux.T.IOCOUTQ, @intFromPtr(&count))) != .SUCCESS) return null;
        } else if (comptime builtin.os.tag.isDarwin()) {
            var len: std.c.socklen_t = @sizeOf(c_int);
            if (std.c.getsockopt(socket, std.c.SOL.SOCKET, std.c.SO.NWRITE, &count, &len) != 0) return null;
        } else return null;
        return count;
    }
};

/// Like callWithTimeout, but without a limit on the whole call: it only ends the
/// call once there has been no progress for "watch.limit": no call of
/// watch.touch, and no data that left through watch.socket.
pub fn callWatched(
    watch: *Watch,
    function: anytype,
    args: std.meta.ArgsTuple(@TypeOf(function)),
) TimeoutError!@typeInfo(@TypeOf(function)).@"fn".return_type.? {
    const Outcome = union(enum) {
        finished: @typeInfo(@TypeOf(function)).@"fn".return_type.?,
        stalled: Io.Cancelable!void,
    };
    watch.touch();
    var buffer: [2]Outcome = undefined;
    var select: Io.Select(Outcome) = .init(watch.io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.finished, function, args);
    try select.concurrent(.stalled, Watch.wait, .{watch});
    return switch (try select.await()) {
        .finished => |result| result,
        .stalled => error.Timeout,
    };
}
