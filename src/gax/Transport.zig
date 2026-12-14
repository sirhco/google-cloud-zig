//! Sends RPCs as HTTP/JSON requests, with a total time limit and retries.

const std = @import("std");
const auth = @import("google_cloud_auth");
const wkt = @import("google_cloud_wkt");
const binding = @import("binding.zig");
const bind = binding.bind;
const headers_ = @import("headers.zig");
const errors = @import("errors.zig");
const options_ = @import("options.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Error = errors.Error;
const Failure = errors.Failure;
const CallOptions = options_.CallOptions;
const Method = options_.Method;
const Response = options_.Response;
const Transport = @This();

pub const max_response_bytes = 64 * 1024 * 1024;

gpa: Allocator,
/// What calls allocate with. Heap-allocated so its address is stable.
safe: *auth.internal.CancelSafeAllocator,
credentials: auth.Credentials,
endpoint: []u8,
timeout: ?Io.Duration,
retry: ?options_.RetryPolicy,
http_client: auth.internal.http.Client,

pub const InitError = error{
    /// An "http://" endpoint was combined with credentials that must stay secret.
    InsecureEndpoint,
    /// The endpoint is not an http:// or https:// URL.
    InvalidEndpoint,
    OutOfMemory,
};

/// The result must not move after the first call.
pub fn init(options: options_.ClientOptions, default_endpoint: []const u8) InitError!Transport {
    const endpoint = std.mem.trimEnd(u8, options.endpoint orelse default_endpoint, "/");
    const uri = std.Uri.parse(endpoint) catch return error.InvalidEndpoint;
    if (uri.host == null) return error.InvalidEndpoint;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
        if (!options.credentials.allows_insecure_endpoint) return error.InsecureEndpoint;
    } else if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        return error.InvalidEndpoint;
    }
    const safe = try options.gpa.create(auth.internal.CancelSafeAllocator);
    errdefer options.gpa.destroy(safe);
    safe.* = .{ .child = options.gpa, .io = auth.internal.cancelSafeIo(options.io) };
    const owned = try options.gpa.dupe(u8, endpoint);
    // std.http.Client knows only lowercase schemes.
    for (owned[0..uri.scheme.len]) |*c| c.* = std.ascii.toLower(c.*);
    return .{
        .gpa = options.gpa,
        .safe = safe,
        .credentials = options.credentials,
        .endpoint = owned,
        .timeout = options.timeout,
        .retry = options.retry,
        .http_client = .{ .allocator = safe.allocator(), .io = safe.io },
    };
}

pub fn deinit(t: *Transport) void {
    t.http_client.deinit();
    t.gpa.free(t.endpoint);
    t.gpa.destroy(t.safe);
    t.* = undefined;
}

/// Performs an RPC and decodes its response. Safe to call concurrently.
pub fn call(t: *Transport, comptime T: type, comptime method: Method, request: anytype, options: CallOptions) Error!Response(T) {
    var arena: std.heap.ArenaAllocator = .init(t.safe.allocator());
    errdefer arena.deinit();
    const success = try t.execute(arena.allocator(), method, request, options, WholeBody{});
    const value = wkt.json.decode(T, arena.allocator(), success.body) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidProtoJson => {
            const report: errors.Reporter = .{ .io = t.http_client.io, .diagnostics = options.diagnostics };
            report.record(.{
                .code = .internal,
                .http_status = success.http_status,
                .message = "the response is not valid ProtoJSON for " ++ method.name,
            });
            return error.InvalidResponse;
        },
    };
    // The response may outlive the transport.
    arena.child_allocator = t.gpa;
    return .{ .value = value, .arena = arena };
}

/// Performs an RPC whose response is google.protobuf.Empty.
pub fn callEmpty(t: *Transport, comptime method: Method, request: anytype, options: CallOptions) Error!void {
    var arena: std.heap.ArenaAllocator = .init(t.safe.allocator());
    defer arena.deinit();
    _ = try t.execute(arena.allocator(), method, request, options, WholeBody{});
}

/// Performs an RPC whose response is not JSON, and returns it as it is. Safe to
/// call concurrently.
pub fn callRaw(t: *Transport, comptime method: Method, request: anytype, options: CallOptions) Error!options_.RawResponse {
    var arena: std.heap.ArenaAllocator = .init(t.safe.allocator());
    errdefer arena.deinit();
    var kept: auth.internal.http.KeptHeaders = .{ .arena = arena.allocator() };
    const success = try t.execute(arena.allocator(), method, request, options, RawBody{ .headers = &kept });
    // The response may outlive the transport.
    arena.child_allocator = t.gpa;
    return .{
        .http_status = success.http_status,
        .content_type = headers_.find(kept.list, "content-type") orelse "",
        .data = success.body,
        .headers = kept.list,
        .arena = arena,
    };
}

/// A 2xx response.
pub const Success = struct { http_status: u16, body: []const u8 };

/// How one attempt ended.
pub const Outcome = union(enum) {
    success: Success,
    failure: Failure,
    /// The HTTP status of a response with an oversized body.
    too_large: u16,
    /// The service sent a success response that does not have the right form.
    malformed: u16,
    /// A local problem that no retry can fix.
    fatal: Error,

    /// For raw data.
    pub const unknown_end: Outcome = .{ .failure = .{
        .code = .unavailable,
        .message = "the connection closed, and the service had not said where the data ends",
    } };

    pub fn fromError(err: auth.internal.http.Error) Outcome {
        return switch (err) {
            error.RequestFailed => .{ .failure = .{ .code = .unavailable, .message = "the connection failed" } },
            error.OutOfMemory, error.Canceled => |e| .{ .fatal = e },
        };
    }

    /// Records everything but success. Failures may be worth another attempt.
    pub fn check(outcome: Outcome, report: errors.Reporter) Error!union(enum) { success: Success, failure: Failure } {
        switch (outcome) {
            .success => |success| {
                report.clear(success.http_status);
                return .{ .success = success };
            },
            .failure => |failure| {
                report.record(failure);
                return .{ .failure = failure };
            },
            .too_large => |http_status| {
                report.record(.{ .code = .internal, .http_status = http_status, .message = "the response is larger than 64 MiB" });
                return error.ResponseTooLarge;
            },
            .malformed => |http_status| {
                report.record(.{ .code = .internal, .http_status = http_status, .message = "the response is not a JSON array of objects" });
                return error.InvalidResponse;
            },
            .fatal => |err| return err,
        }
    }
};

/// Sends a request until it succeeds, as often as the retry policy allows.
/// For each attempt, calls "receiver.receive" with the transport, "arena" and
/// the HTTP request, which returns an Outcome. That call may be cancelled, and
/// its result lost, when the time is up.
pub fn execute(
    t: *Transport,
    arena: Allocator,
    comptime method: Method,
    request: anytype,
    options: CallOptions,
    receiver: anytype,
) Error!Success {
    const io = t.http_client.io;
    const timeout = options.timeout orelse t.timeout orelse method.timeout;
    const retry = options.retry orelse t.retry orelse method.retry;
    const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .raw = timeout, .clock = .awake });
    const report: errors.Reporter = .{ .io = io, .diagnostics = options.diagnostics };
    report.reset();

    const bound = bound: {
        const message = headers_.findProblem(options.headers) orelse switch (try bind(arena, method, t.endpoint, request)) {
            .bound => |bound| break :bound bound,
            .invalid => |message| message,
        };
        report.record(.{ .code = .invalid_argument, .message = message });
        return error.InvalidRequest;
    };
    const outgoing: Outgoing = .{
        .bound = bound,
        .url = try binding.addQuery(arena, bound.url, options.query),
        .headers = options.headers,
    };

    var attempt: u32 = 1;
    while (true) : (attempt += 1) {
        if (options.diagnostics) |d| d.attempts = attempt;
        const outcome = auth.internal.callWithTimeout(io, .{ .deadline = deadline }, Attempt(@TypeOf(receiver)).send, .{
            t, arena, receiver, outgoing,
        }) catch |err| switch (err) {
            error.Timeout => {
                report.record(.{ .code = .deadline_exceeded, .message = "the call exceeded its time limit" });
                return error.DeadlineExceeded;
            },
            error.ConcurrencyUnavailable, error.Canceled => |e| return e,
        };
        const failure = switch (try outcome.check(report)) {
            .success => |success| return success,
            .failure => |failure| failure,
        };
        if (attempt >= retry.max_attempts or !retry.allows(failure.code)) return failure.code.toError();
        const wait = retry.backoff(attempt, randomFraction(io));
        if (wait.nanoseconds >= deadline.durationFromNow(io).raw.nanoseconds) return failure.code.toError();
        try io.sleep(wait, .awake);
    }
}

pub const Authorization = union(enum) { headers: []const std.http.Header, failed: Outcome };

/// Returns the headers that identify the caller, allocated from "arena".
pub fn authorize(t: *Transport, arena: Allocator) Authorization {
    var diagnostics: auth.Diagnostics = .{};
    const headers = t.credentials.getHeaders(arena, &diagnostics) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled, error.ConcurrencyUnavailable => |e| return .{ .failed = .{ .fatal = e } },
        else => |e| return .{ .failed = .{ .failure = .{
            .code = if (e == error.TokenRefreshFailed) .unavailable else .unauthenticated,
            .message = arena.dupe(u8, diagnostics.message()) catch "",
        } } },
    };
    return .{ .headers = headers };
}

/// What every attempt sends, besides the headers that identify the caller.
const Outgoing = struct { bound: binding.Bound, url: []const u8, headers: []const std.http.Header };

fn Attempt(comptime Receiver: type) type {
    return struct {
        /// Results are allocated from "arena".
        fn send(t: *Transport, arena: Allocator, receiver: Receiver, outgoing: Outgoing) Outcome {
            const headers = switch (t.authorize(arena)) {
                .headers => |headers| headers,
                .failed => |outcome| return outcome,
            };
            var request: auth.internal.http.Request = .{
                .method = outgoing.bound.http_method,
                .url = outgoing.url,
                .headers = headers_.merge(arena, headers, outgoing.headers) catch |err| return .{ .fatal = err },
                .max_response_bytes = max_response_bytes,
            };
            if (outgoing.bound.raw) |raw| {
                request.content_type = raw.content_type;
                request.parts = arena.dupe([]const u8, &.{raw.data}) catch |err| return .{ .fatal = err };
            } else if (outgoing.bound.body) |original| {
                // Sending can overwrite the body, so a retry needs an intact original.
                request.body = arena.dupe(u8, original) catch |err| return .{ .fatal = err };
            }
            return receiver.receive(t, arena, request);
        }
    };
}

/// Receives a response as a whole.
const WholeBody = struct {
    fn receive(_: WholeBody, t: *Transport, arena: Allocator, request: auth.internal.http.Request) Outcome {
        const response = auth.internal.http.send(&t.http_client, arena, request) catch |err| return .fromError(err);
        const http_status: u16 = @backingInt(response.status);
        const body = response.body orelse return .{ .too_large = http_status };
        if (response.status.class() == .success) return .{ .success = .{ .http_status = http_status, .body = body } };
        return .{ .failure = .fromResponse(arena, http_status, body) };
    }
};

/// Receives a response as a whole, whatever it holds.
const RawBody = struct {
    headers: *auth.internal.http.KeptHeaders,

    fn receive(receiver: RawBody, t: *Transport, arena: Allocator, request: auth.internal.http.Request) Outcome {
        var any = request;
        any.any_content_encoding = true;
        any.keep_headers = receiver.headers;
        const response = auth.internal.http.send(&t.http_client, arena, any) catch |err| return .fromError(err);
        const http_status: u16 = @backingInt(response.status);
        const body = response.body orelse return .{ .too_large = http_status };
        if (response.status.class() == .success) {
            // Nothing in the data would show that some is missing.
            if (!response.is_complete) return .unknown_end;
            return .{ .success = .{ .http_status = http_status, .body = body } };
        }
        return .{ .failure = .fromRawResponse(arena, http_status, body) };
    }
};

/// Returns a random number in [0, 1).
pub fn randomFraction(io: Io) f64 {
    var bytes: [4]u8 = undefined;
    io.random(&bytes);
    return @as(f64, @floatFromInt(std.mem.readInt(u32, &bytes, .little))) / (1 << 32);
}
