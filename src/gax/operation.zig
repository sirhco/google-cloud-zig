const std = @import("std");
const wkt = @import("google_cloud_wkt");
const errors = @import("errors.zig");
const options_ = @import("options.zig");
const Transport = @import("Transport.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Error = errors.Error;

/// Settings for waiting until an operation is done.
pub const WaitOptions = struct {
    /// Limits the wait, not the operation, which continues on the server. Null
    /// waits until the operation is done, however long that takes.
    ///
    /// A check in progress can overrun it: see CallOptions.timeout. The last
    /// pause before the limit is not followed by a check, so an operation that
    /// finishes during it is still reported as running. Waiting again finds it.
    timeout: ?Io.Duration = null,
    /// The pause before the first check. Each later one is half as long again.
    /// An operation made from a name is first checked at once, without this
    /// pause. An interval of zero checks continuously.
    initial_interval: Io.Duration = .fromSeconds(1),
    max_interval: Io.Duration = .fromSeconds(20),
    diagnostics: ?*errors.Diagnostics = null,
};

/// The JSON form of google.longrunning.Operation.
const State = struct {
    name: []const u8 = "",
    metadata: ?wkt.Any = null,
    done: bool = false,
    result: ?ResultOneof = null,

    const ResultOneof = union(enum) { @"error": Status, response: wkt.Any };
    const Status = struct { code: i32 = 0, message: []const u8 = "", details: []const wkt.Any = &.{} };
};

/// Work that continues on the server after the call that started it. Client
/// methods return it. The client must outlive it and must not move. Do not use
/// one from several tasks at once.
pub fn Operation(
    comptime Result: type,
    comptime Metadata: type,
    /// GetOperation, with the service's own address.
    comptime get_method: options_.Method,
) type {
    return struct {
        /// Identifies the operation on the server. Save it to continue with the
        /// operation later. Valid until deinit.
        name: []const u8,
        /// What the server last said about progress, if anything. Valid until
        /// the next poll, wait or deinit.
        metadata: ?Metadata = null,
        transport: *Transport,
        /// Null before the first check of an operation made from a name.
        state: ?options_.Response(State) = null,

        const Self = @This();

        /// Sends the request that starts the operation. For generated code.
        pub fn start(transport: *Transport, comptime method: options_.Method, request: anytype, options: options_.CallOptions) Error!Self {
            var operation: Self = .{ .name = "", .transport = transport };
            errdefer operation.deinit();
            const report: errors.Reporter = .{ .io = transport.http_client.io, .diagnostics = options.diagnostics };
            try operation.update(try transport.call(State, method, request, options), report);
            const state = operation.state.?.value;
            if (!state.done and state.name.len == 0) return operation.invalid(report, "the started operation has no name");
            operation.name = try transport.safe.allocator().dupe(u8, state.name);
            return operation;
        }

        /// Continues an operation from its saved name, which is copied. Sends
        /// nothing: a wrong name is an error at the first check.
        pub fn fromName(transport: *Transport, name: []const u8) Allocator.Error!Self {
            return .{ .name = try transport.safe.allocator().dupe(u8, name), .transport = transport };
        }

        /// Frees the object. The operation itself continues on the server.
        pub fn deinit(operation: *Self) void {
            if (operation.state) |*state| state.deinit();
            operation.transport.safe.allocator().free(operation.name);
            operation.* = undefined;
        }

        /// Checks once, and returns whether the operation is done. A failed
        /// operation is done too; wait returns its error. Sends nothing if the
        /// operation is known to be done.
        pub fn poll(operation: *Self, options: options_.CallOptions) Error!bool {
            const report: errors.Reporter = .{ .io = operation.transport.http_client.io, .diagnostics = options.diagnostics };
            if (operation.isDone()) {
                report.reset();
                return true;
            }
            try operation.update(try operation.transport.call(State, get_method, .{ .name = operation.name }, options), report);
            return operation.isDone();
        }

        /// Waits until the operation is done and returns its result, which the
        /// caller must deinit, or nothing if the operation has none. A failed
        /// operation gives the error for its status code. After any error from
        /// a check, including a time limit, wait can be called again.
        ///
        /// An error such as DeadlineExceeded, NotFound or Unavailable can come
        /// from the operation, from a check or from the time limit. Call poll to
        /// tell: if the operation itself failed, it returns true without sending
        /// a request. Otherwise it checks again.
        pub fn wait(operation: *Self, options: WaitOptions) Error!(if (Result == wkt.Empty) void else options_.Response(Result)) {
            const io = operation.transport.http_client.io;
            const report: errors.Reporter = .{ .io = io, .diagnostics = options.diagnostics };
            report.reset();
            const deadline: ?Io.Clock.Timestamp = if (options.timeout) |timeout|
                .fromNow(io, .{ .raw = timeout, .clock = .awake })
            else
                null;

            if (operation.state == null) try operation.check(deadline, options);
            var interval = firstInterval(options);
            while (!operation.isDone()) : (interval = nextInterval(interval, options)) {
                const left = timeLeft(io, deadline);
                try io.sleep(if (left) |l| shorter(interval, l) else interval, .awake);
                try operation.check(deadline, options);
            }
            return operation.takeResult(report);
        }

        fn isDone(operation: *const Self) bool {
            return if (operation.state) |state| state.value.done else false;
        }

        /// Checks once on behalf of wait.
        fn check(operation: *Self, deadline: ?Io.Clock.Timestamp, options: WaitOptions) Error!void {
            const io = operation.transport.http_client.io;
            var limit = operation.transport.timeout orelse get_method.timeout;
            if (timeLeft(io, deadline)) |left| {
                if (left.nanoseconds <= 0) {
                    const report: errors.Reporter = .{ .io = io, .diagnostics = options.diagnostics };
                    report.record(.{ .code = .deadline_exceeded, .message = "the operation is still running" });
                    return error.DeadlineExceeded;
                }
                limit = shorter(limit, left);
            }
            _ = try operation.poll(.{ .timeout = limit, .diagnostics = options.diagnostics });
        }

        /// Replaces the state with "response", or leaves it alone on error.
        fn update(operation: *Self, response: options_.Response(State), report: errors.Reporter) Error!void {
            var next = response;
            // Transport.call gives the arena the caller's allocator, which can
            // lose a cancellation. See cancel_safe.zig.
            next.arena.child_allocator = operation.transport.safe.allocator();
            errdefer next.deinit();
            const metadata: ?Metadata = if (Metadata == wkt.Any)
                // The service says only that there is something.
                next.value.metadata
            else if (next.value.metadata) |any|
                wkt.json.decodeAny(Metadata, next.arena.allocator(), any) catch |err| switch (err) {
                    error.OutOfMemory => |e| return e,
                    error.InvalidProtoJson => return operation.invalid(report, "the operation's metadata is not valid ProtoJSON"),
                }
            else
                null;
            if (operation.state) |*old| old.deinit();
            operation.state = next;
            operation.metadata = metadata;
        }

        /// Returns the result of an operation that is done.
        fn takeResult(operation: *Self, report: errors.Reporter) Error!(if (Result == wkt.Empty) void else options_.Response(Result)) {
            const outcome = operation.state.?.value.result orelse {
                if (Result == wkt.Empty) return;
                return operation.invalid(report, "the operation is done but has no result");
            };
            const any = switch (outcome) {
                .@"error" => |status| {
                    const code: errors.Code = .fromNumber(status.code);
                    report.record(.{
                        .code = code,
                        .http_status = if (report.diagnostics) |d| d.http_status else null,
                        .message = status.message,
                        .details = status.details,
                    });
                    return code.toError();
                },
                .response => |any| any,
            };
            if (Result == wkt.Empty) return;
            var arena: std.heap.ArenaAllocator = .init(operation.transport.safe.allocator());
            errdefer arena.deinit();
            const value = wkt.json.decodeAny(Result, arena.allocator(), any) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.InvalidProtoJson => return operation.invalid(report, "the operation's result is not valid ProtoJSON"),
            };
            // The result may outlive the transport.
            arena.child_allocator = operation.transport.gpa;
            return .{ .value = value, .arena = arena };
        }

        fn invalid(_: *const Self, report: errors.Reporter, message: []const u8) Error {
            report.record(.{
                .code = .internal,
                .http_status = if (report.diagnostics) |d| d.http_status else null,
                .message = message,
            });
            return error.InvalidResponse;
        }
    };
}

fn timeLeft(io: Io, deadline: ?Io.Clock.Timestamp) ?Io.Duration {
    return if (deadline) |d| d.durationFromNow(io).raw else null;
}

fn shorter(a: Io.Duration, b: Io.Duration) Io.Duration {
    return if (a.nanoseconds < b.nanoseconds) a else b;
}

/// The pause before the first check.
pub fn firstInterval(options: WaitOptions) Io.Duration {
    return shorter(options.initial_interval, options.max_interval);
}

/// The pause after one of length "interval".
pub fn nextInterval(interval: Io.Duration, options: WaitOptions) Io.Duration {
    return shorter(.fromNanoseconds(interval.nanoseconds +| @divTrunc(interval.nanoseconds, 2)), options.max_interval);
}
