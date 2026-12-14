//! What uploads and downloads share: attempts, time limits and checksums. One
//! transfer makes several requests, so it counts attempts by itself.

const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const http = auth.internal.http;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Call = @This();

pub const Failure = gax.internal.Failure;
/// The checksum that Cloud Storage keeps of each object.
pub const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

transport: *gax.Transport,
retry: gax.RetryPolicy,
report: gax.internal.Reporter,
watch: auth.internal.Watch,
/// How many attempts have failed since the last progress.
failures: u32 = 0,

/// For requests that are safe to repeat. The codes stand for a lost connection
/// and the HTTP statuses 408, 429 and 5xx.
pub const safe_retry: gax.RetryPolicy = .{
    .max_attempts = 5,
    .initial_backoff = .fromSeconds(1),
    .max_backoff = .fromSeconds(32),
    .multiplier = 2.0,
    .retryable = &.{ .unavailable, .resource_exhausted, .internal, .deadline_exceeded },
};

const default_timeout: Io.Duration = .fromSeconds(60);

pub fn init(transport: *gax.Transport, timeout: ?Io.Duration, retry: gax.RetryPolicy, diagnostics: ?*gax.Diagnostics) Call {
    const io = transport.http_client.io;
    const call: Call = .{
        .transport = transport,
        .retry = retry,
        .report = .{ .io = io, .diagnostics = diagnostics },
        .watch = .{ .io = io, .limit = timeout orelse transport.timeout orelse default_timeout },
    };
    call.report.reset();
    return call;
}

/// Survives a cancellation that arrives while it works. See cancel_safe.zig.
pub fn allocator(call: *const Call) Allocator {
    return call.transport.safe.allocator();
}

pub fn progress(call: *Call) void {
    call.failures = 0;
}

/// Waits before another attempt, or returns the error for "failure" if there
/// must not be one.
pub fn recover(call: *Call, failure: Failure) gax.Error!void {
    call.report.record(failure);
    call.failures += 1;
    if (call.failures >= call.retry.max_attempts or !call.retry.allows(failure.code)) return failure.code.toError();
    const wait = call.retry.backoff(call.failures, gax.internal.randomFraction(call.watch.io));
    try call.watch.io.sleep(wait, .awake);
}

pub fn invalidRequest(call: *const Call, message: []const u8) error{InvalidRequest} {
    call.report.record(.{ .code = .invalid_argument, .message = message });
    return error.InvalidRequest;
}

pub fn invalidResponse(call: *const Call, http_status: u16, message: []const u8) error{InvalidResponse} {
    call.report.record(.{ .code = .internal, .http_status = http_status, .message = message });
    return error.InvalidResponse;
}

pub fn dataLoss(call: *const Call, message: []const u8) error{DataLoss} {
    call.report.record(.{ .code = .data_loss, .message = message });
    return error.DataLoss;
}

/// Returns the address of a request and its body, from "arena".
pub fn bind(call: *const Call, arena: Allocator, comptime method: gax.Method, request: anytype) gax.Error!struct { url: []const u8, body: []const u8 } {
    return switch (try gax.internal.bind(arena, method, call.transport.endpoint, request)) {
        .bound => |bound| .{ .url = bound.url, .body = bound.body orelse "" },
        .invalid => |message| call.invalidRequest(message),
    };
}

pub fn countAttempt(call: *const Call) void {
    if (call.report.diagnostics) |d| d.attempts += 1;
}

/// Runs "function" until it ends or stops making progress.
pub fn watched(call: *Call, function: anytype, args: anytype) gax.Error!?@typeInfo(@TypeOf(function)).@"fn".return_type.? {
    return auth.internal.callWatched(&call.watch, function, args) catch |err| switch (err) {
        error.Timeout => null,
        error.ConcurrencyUnavailable, error.Canceled => |e| e,
    };
}

pub const stalled: Failure = .{ .code = .deadline_exceeded, .message = "the transfer made no progress within the time limit" };
pub const disconnected: Failure = .{ .code = .unavailable, .message = "the connection failed" };

pub const Reply = union(enum) {
    received: struct { http_status: u16, body: []const u8 },
    /// There was no reply.
    failure: Failure,
};

/// Sends one request and receives the whole reply, without trying again. Unless
/// "with_credentials", the request does not say who the caller is.
pub fn send(call: *Call, arena: Allocator, request: http.Request, with_credentials: bool) gax.Error!Reply {
    call.countAttempt();
    var watched_request = request;
    watched_request.watch = &call.watch;
    const result = try call.watched(sendNow, .{ call.transport, arena, watched_request, with_credentials }) orelse return .{ .failure = stalled };
    return result;
}

fn sendNow(t: *gax.Transport, arena: Allocator, request: http.Request, with_credentials: bool) gax.Error!Reply {
    var complete = request;
    if (with_credentials) switch (t.authorize(arena)) {
        .headers => |headers| complete.headers = try std.mem.concat(arena, std.http.Header, &.{ headers, request.headers }),
        .failed => |outcome| switch (outcome) {
            .failure => |failure| return .{ .failure = failure },
            .fatal => |err| return err,
            .success, .too_large, .malformed => unreachable,
        },
    };
    const response = http.send(&t.http_client, arena, complete) catch |err| switch (err) {
        error.RequestFailed => return .{ .failure = disconnected },
        error.OutOfMemory, error.Canceled => |e| return e,
    };
    return .{ .received = .{
        .http_status = @backingInt(response.status),
        .body = response.body orelse return error.ResponseTooLarge,
    } };
}

pub const encoded_crc_len = std.base64.standard.Encoder.calcSize(4);

/// Returns a checksum the way Cloud Storage writes it.
pub fn encodeCrc(crc: u32) [encoded_crc_len]u8 {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, crc, .big);
    var out: [encoded_crc_len]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &bytes);
    return out;
}
