const std = @import("std");
const wkt = @import("google_cloud_wkt");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Everything a client call can return.
pub const Error = error{
    // Canonical status codes.
    InvalidArgument,
    DeadlineExceeded,
    NotFound,
    AlreadyExists,
    PermissionDenied,
    ResourceExhausted,
    FailedPrecondition,
    Aborted,
    OutOfRange,
    Unimplemented,
    Internal,
    Unavailable,
    DataLoss,
    Unauthenticated,
    Unknown,
    /// The service reported CANCELLED. Compare Canceled, which means that the
    /// calling task was cancelled.
    RpcCancelled,

    /// The request matches no URL or holds a value JSON cannot represent;
    /// nothing was sent.
    InvalidRequest,
    /// The service sent a success response that could not be decoded.
    InvalidResponse,
    ResponseTooLarge,
    /// The Io implementation cannot run the concurrent task a time limit needs.
    ConcurrencyUnavailable,
    OutOfMemory,
    Canceled,
};

/// Canonical status codes other than OK.
pub const Code = enum {
    cancelled,
    unknown,
    invalid_argument,
    deadline_exceeded,
    not_found,
    already_exists,
    permission_denied,
    resource_exhausted,
    failed_precondition,
    aborted,
    out_of_range,
    unimplemented,
    internal,
    unavailable,
    data_loss,
    unauthenticated,

    pub fn toError(code: Code) Error {
        return switch (code) {
            .cancelled => error.RpcCancelled,
            .unknown => error.Unknown,
            .invalid_argument => error.InvalidArgument,
            .deadline_exceeded => error.DeadlineExceeded,
            .not_found => error.NotFound,
            .already_exists => error.AlreadyExists,
            .permission_denied => error.PermissionDenied,
            .resource_exhausted => error.ResourceExhausted,
            .failed_precondition => error.FailedPrecondition,
            .aborted => error.Aborted,
            .out_of_range => error.OutOfRange,
            .unimplemented => error.Unimplemented,
            .internal => error.Internal,
            .unavailable => error.Unavailable,
            .data_loss => error.DataLoss,
            .unauthenticated => error.Unauthenticated,
        };
    }

    /// Parses a name such as "NOT_FOUND".
    pub fn fromName(name: []const u8) ?Code {
        inline for (@typeInfo(Code).@"enum".field_names) |field| {
            if (std.ascii.eqlIgnoreCase(field, name)) return @field(Code, field);
        }
        return null;
    }

    /// The code that google.rpc.Status gives as "number".
    pub fn fromNumber(number: i32) Code {
        // The fields are declared in the order of their numbers, from 1.
        const count = @typeInfo(Code).@"enum".field_names.len;
        return if (number >= 1 and number <= count) @fromBackingInt(@intCast(number - 1)) else .unknown;
    }

    /// The code for a response that does not name one.
    pub fn fromHttpStatus(status: u16) Code {
        return switch (status) {
            400 => .invalid_argument,
            401 => .unauthenticated,
            403 => .permission_denied,
            404 => .not_found,
            // Sent by APIs with a discovery document.
            408 => .unavailable,
            409 => .aborted,
            412 => .failed_precondition,
            416 => .out_of_range,
            429 => .resource_exhausted,
            499 => .cancelled,
            500 => .internal,
            501 => .unimplemented,
            502, 503 => .unavailable,
            504 => .deadline_exceeded,
            else => .unknown,
        };
    }
};

/// Why one attempt failed.
pub const Failure = struct {
    code: Code,
    http_status: ?u16 = null,
    message: []const u8 = "",
    details: []const wkt.Any = &.{},

    /// Reads the JSON error envelope that Google APIs send, if there is one.
    /// Methods that stream their responses send it in an array.
    pub fn fromResponse(arena: Allocator, status: u16, body: []const u8) Failure {
        const fallback: Failure = .{ .code = .fromHttpStatus(status), .http_status = status };
        var text = std.mem.trim(u8, body, " \t\r\n");
        if (std.mem.startsWith(u8, text, "[") and std.mem.endsWith(u8, text, "]")) text = text[1 .. text.len - 1];
        const envelope = wkt.json.decode(Envelope, arena, text) catch return fallback;
        const status_info = envelope.@"error" orelse return fallback;
        return .{
            .code = Code.fromName(status_info.status) orelse fallback.code,
            .http_status = status,
            .message = status_info.message,
            .details = status_info.details,
        };
    }

    /// For methods that do not use JSON. Their services may describe an error in a
    /// form of their own, which then becomes the message.
    pub fn fromRawResponse(arena: Allocator, status: u16, body: []const u8) Failure {
        var failure = fromResponse(arena, status, body);
        if (failure.message.len == 0 and body.len <= 64 * 1024 and std.unicode.utf8ValidateSlice(body)) failure.message = body;
        return failure;
    }

    /// Returns the failure if "text", an object in a stream, is an error
    /// envelope and not a response. With "ambiguous", responses can have a field
    /// of the same name, and only the name of a known status marks a failure.
    pub fn fromStream(arena: Allocator, http_status: u16, text: []const u8, ambiguous: bool) Allocator.Error!?Failure {
        // Spares most responses from being decoded twice.
        if (std.mem.find(u8, text, "\"error\"") == null) return null;
        const envelope = try decodeOrNull(Envelope, arena, text) orelse
            // Keeps what it can of an error in an unexpected form.
            if (try decodeOrNull(BriefEnvelope, arena, text)) |brief|
                Envelope{ .@"error" = if (brief.@"error") |e| .{ .status = e.status, .message = e.message } else null }
            else if (ambiguous)
                return null
            else
                return .{ .code = .unknown, .http_status = http_status, .message = "the stream ended with an error that could not be read" };
        const status_info = envelope.@"error" orelse return null;
        const code = Code.fromName(status_info.status) orelse code: {
            if (ambiguous) return null;
            break :code Code.fromHttpStatus(std.math.cast(u16, status_info.code) orelse 0);
        };
        return .{ .code = code, .http_status = http_status, .message = status_info.message, .details = status_info.details };
    }

    fn decodeOrNull(comptime T: type, arena: Allocator, text: []const u8) Allocator.Error!?T {
        return wkt.json.decode(T, arena, text) catch |err| switch (err) {
            error.OutOfMemory => |e| e,
            error.InvalidProtoJson => null,
        };
    }

    const BriefEnvelope = struct { @"error": ?struct { status: []const u8 = "", message: []const u8 = "" } = null };
    const Envelope = struct { @"error": ?StatusInfo = null };
    const StatusInfo = struct {
        code: i32 = 0,
        status: []const u8 = "",
        message: []const u8 = "",
        details: []const wkt.Any = &.{},
    };
};

/// Receives details about a failed call through CallOptions.diagnostics. Reset
/// at the start of every call that uses it. Do not share one between
/// concurrent calls. A stream uses it until its deinit.
pub const Diagnostics = struct {
    arena: std.heap.ArenaAllocator,
    /// Null when no response was received.
    http_status: ?u16 = null,
    message: []const u8 = "",
    /// The service's structured error details, such as google.rpc.ErrorInfo.
    details: []const wkt.Any = &.{},
    /// How many times the request was attempted.
    attempts: u32 = 0,

    pub fn init(gpa: Allocator) Diagnostics {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(d: *Diagnostics) void {
        d.arena.deinit();
        d.* = undefined;
    }

    pub fn reset(d: *Diagnostics) void {
        _ = d.arena.reset(.retain_capacity);
        d.* = .{ .arena = d.arena };
    }

    /// Forgets an earlier attempt's failure, but keeps the attempt count.
    pub fn clear(d: *Diagnostics, http_status: ?u16) void {
        const attempts = d.attempts;
        d.reset();
        d.attempts = attempts;
        d.http_status = http_status;
    }

    /// Copies "failure". Details are dropped if memory runs out.
    pub fn record(d: *Diagnostics, failure: Failure) void {
        d.clear(failure.http_status);
        const arena = d.arena.allocator();
        d.message = arena.dupe(u8, failure.message) catch return;
        const details = arena.alloc(wkt.Any, failure.details.len) catch return;
        for (details, failure.details) |*copy, detail| copy.* = .{ .json = arena.dupe(u8, detail.json) catch return };
        d.details = details;
    }
};

/// Updates the caller's diagnostics, if there are any. Their memory comes from
/// the caller's allocator, which can lose a cancellation that arrives while it
/// works (see cancel_safe.zig), so every update is protected from that.
pub const Reporter = struct {
    io: Io,
    diagnostics: ?*Diagnostics,

    pub fn reset(r: Reporter) void {
        const d = r.diagnostics orelse return;
        const previous = r.io.swapCancelProtection(.blocked);
        defer _ = r.io.swapCancelProtection(previous);
        d.reset();
    }

    pub fn clear(r: Reporter, http_status: ?u16) void {
        const d = r.diagnostics orelse return;
        const previous = r.io.swapCancelProtection(.blocked);
        defer _ = r.io.swapCancelProtection(previous);
        d.clear(http_status);
    }

    pub fn record(r: Reporter, failure: Failure) void {
        const d = r.diagnostics orelse return;
        const previous = r.io.swapCancelProtection(.blocked);
        defer _ = r.io.swapCancelProtection(previous);
        d.record(failure);
    }
};
