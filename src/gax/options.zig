const std = @import("std");
const auth = @import("google_cloud_auth");
const errors = @import("errors.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// When and how to repeat a failed call.
///
/// A server may close an idle connection just as it is reused. That surfaces
/// as error.Unavailable, so callers who want it hidden should allow retries on
/// "unavailable" for calls that are safe to repeat.
pub const RetryPolicy = struct {
    /// Includes the first attempt; 1 disables retries.
    max_attempts: u32 = 1,
    initial_backoff: Io.Duration = .fromSeconds(1),
    max_backoff: Io.Duration = .fromSeconds(60),
    multiplier: f64 = 2.0,
    retryable: []const errors.Code = &.{},

    pub const none: RetryPolicy = .{};

    pub fn allows(policy: RetryPolicy, code: errors.Code) bool {
        return std.mem.findScalar(errors.Code, policy.retryable, code) != null;
    }

    /// The wait after attempt number "attempt" (from 1). "fraction" is random in [0, 1).
    pub fn backoff(policy: RetryPolicy, attempt: u32, fraction: f64) Io.Duration {
        const initial: f64 = @floatFromInt(policy.initial_backoff.nanoseconds);
        const max: f64 = @floatFromInt(policy.max_backoff.nanoseconds);
        const exponent: f64 = @floatFromInt(attempt - 1);
        // Kept finite because zero times infinity is not a number.
        const growth = @min(std.math.floatMax(f64), std.math.pow(f64, policy.multiplier, exponent));
        const cap = @min(max, initial * growth);
        return .fromNanoseconds(@intFromFloat(cap * fraction));
    }
};

/// Settings for one call. Null fields use the client's setting, or else the
/// method's default.
pub const CallOptions = struct {
    /// Limits the whole call: authentication, every attempt, and backoff. For a
    /// method that streams its responses, it limits the wait for the first one
    /// in this way, and then each wait for another one.
    ///
    /// Looking up a host name can overrun it by several seconds on macOS, and
    /// on Linux in programs that link libc: std then calls getaddrinfo, which
    /// cannot be cancelled, and the call returns only after that has ended.
    timeout: ?Io.Duration = null,
    retry: ?RetryPolicy = null,
    diagnostics: ?*errors.Diagnostics = null,
};

pub const ClientOptions = struct {
    gpa: Allocator,
    io: Io,
    /// Borrowed; whatever is behind it must outlive the client.
    credentials: auth.Credentials,
    /// Such as "https://secretmanager.googleapis.com", which is the default for
    /// Secret Manager. An "http://" endpoint needs anonymous credentials.
    endpoint: ?[]const u8 = null,
    /// Limits each call that does not set its own. CallOptions.timeout explains
    /// why looking up a host name can overrun it on macOS, and on Linux in
    /// programs that link libc.
    timeout: ?Io.Duration = null,
    retry: ?RetryPolicy = null,
};

/// Describes one RPC. Generated code declares one per method.
pub const Method = struct {
    name: []const u8,
    http_method: std.http.Method,
    bindings: []const Binding,
    timeout: Io.Duration,
    retry: RetryPolicy = .none,
    style: Style = .proto,

    /// Which rules the service's HTTP interface follows.
    pub const Style = enum {
        /// Those of google.api.http.
        proto,
        /// Those of a discovery document. A path variable without a pattern can
        /// hold anything, and "/" in it is sent as "%2F". A request with a body
        /// can have a field "clear", which names fields of the body to send as
        /// null.
        discovery,
    };

    pub const Binding = struct {
        /// Null means that of the method.
        http_method: ?std.http.Method = null,
        /// A google.api.http path template, such as "/v1/{name=projects/*/secrets/*}:enable".
        path: []const u8,
        body: Body = .none,
    };

    pub const Body = union(enum) {
        /// There is no body.
        none,
        /// Every field that is not in the path.
        all,
        /// The named field.
        field: []const u8,
    };
};

/// A decoded response that owns its memory.
pub fn Response(comptime T: type) type {
    return struct {
        value: T,
        arena: std.heap.ArenaAllocator,

        /// Frees everything reachable from "value".
        pub fn deinit(r: *@This()) void {
            r.arena.deinit();
            r.* = undefined;
        }
    };
}
