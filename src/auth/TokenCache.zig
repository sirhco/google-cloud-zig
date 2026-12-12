//! Caches one access token and refreshes it shortly before it expires.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const credentials = @import("credentials.zig");
const Diagnostics = credentials.Diagnostics;
const Error = credentials.Error;
const callWithTimeout = @import("timeout.zig").callWithTimeout;
const cancelSafeIo = @import("cancel_safe.zig").cancelSafeIo;
const TokenCache = @This();

/// Tokens with less validity than this are refreshed before use.
pub const refresh_margin: Io.Duration = .fromSeconds(225);
/// After a refresh fails, the cached token is used this long, while it is
/// valid, before another refresh is tried.
pub const retry_pause: Io.Duration = .fromSeconds(10);

gpa: Allocator,
io: Io,
/// Reads the clock. Replaced in tests.
now: *const fn (Io) Io.Timestamp = bootNow,
/// Limits a refresh while the cached token can still be used instead.
/// Replaced in tests.
refresh_limit: Io.Duration = .fromSeconds(5),
/// Held during a refresh, so callers without a valid token wait for it and
/// reuse its result.
refreshing: Io.Mutex = .init,
/// Protects the fields below. Never held while waiting for the token server.
mutex: Io.Mutex = .init,
token: ?[]u8 = null,
expires_at: Io.Timestamp = .zero,
/// No refresh starts before this while the cached token is valid.
retry_at: Io.Timestamp = .zero,

pub const Token = struct { access_token: []const u8, expires_in: i64 };

/// Requests a new token, allocated from "arena".
pub const Source = struct {
    context: *anyopaque,
    fetch: *const fn (context: *anyopaque, arena: Allocator, diagnostics: ?*Diagnostics) Error!Token,
};

pub fn deinit(cache: *TokenCache) void {
    if (cache.token) |token| cache.gpa.free(token);
    cache.* = undefined;
}

/// Returns a valid access token, allocated from "arena".
pub fn get(cache: *TokenCache, arena: Allocator, source: Source, diagnostics: ?*Diagnostics) Error![]const u8 {
    switch (try cache.lookUp(arena)) {
        .usable => |token| return token,
        // Another caller is refreshing it; there is no need to wait for that.
        .expiring => |token| if (!cache.refreshing.tryLock()) return token,
        .none => try cache.refreshing.lock(cache.io),
    }
    defer cache.refreshing.unlock(cache.io);

    // Another caller may have finished a refresh in the meantime.
    const fallback = switch (try cache.lookUp(arena)) {
        .usable => |token| return token,
        .expiring => |token| token,
        .none => null,
    };
    return cache.refresh(arena, source, diagnostics) catch |err| {
        // This must be recorded even if the caller was cancelled, or a time
        // limit shorter than refresh_limit would make every call fail.
        cache.mutex.lockUncancelable(cache.io);
        defer cache.mutex.unlock(cache.io);
        cache.retry_at = cache.now(cache.io).addDuration(retry_pause);
        if (err == error.Canceled or err == error.OutOfMemory) return err;
        if (fallback) |token| {
            // The cached token may have expired during the refresh.
            if (cache.validity().nanoseconds > 0) return token;
        }
        return err;
    };
}

const Cached = union(enum) {
    /// Can be used without a refresh.
    usable: []const u8,
    /// Is valid, but should be refreshed.
    expiring: []const u8,
    none,
};

fn lookUp(cache: *TokenCache, arena: Allocator) error{ OutOfMemory, Canceled }!Cached {
    try cache.mutex.lock(cache.io);
    defer cache.mutex.unlock(cache.io);
    const validity_left = cache.validity();
    if (validity_left.nanoseconds <= 0) return .none;
    const copy = try arena.dupe(u8, cache.token.?);
    const paused = cache.now(cache.io).nanoseconds < cache.retry_at.nanoseconds;
    return if (paused or validity_left.nanoseconds >= refresh_margin.nanoseconds) .{ .usable = copy } else .{ .expiring = copy };
}

/// How long the cached token remains valid; not positive without one.
fn validity(cache: *const TokenCache) Io.Duration {
    if (cache.token == null) return .zero;
    return cache.now(cache.io).durationTo(cache.expires_at);
}

/// Stores and returns a new token. Only called while holding "refreshing".
fn refresh(cache: *TokenCache, arena: Allocator, source: Source, diagnostics: ?*Diagnostics) Error![]const u8 {
    // Measured before the request, so network delay never extends the token's life.
    const started = cache.now(cache.io);
    // A limit is of no use if the cached token will have expired by then.
    const fresh = if (cache.validity().nanoseconds <= cache.refresh_limit.nanoseconds)
        try fetch(source, arena, diagnostics)
    else result: {
        const limit: Io.Timeout = .{ .duration = .{ .raw = cache.refresh_limit, .clock = .awake } };
        break :result try (callWithTimeout(cancelSafeIo(cache.io), limit, fetch, .{ source, arena, diagnostics }) catch |err| switch (err) {
            error.Timeout => {
                credentials.report(diagnostics, "the token server did not answer in time", .{});
                return error.TokenRefreshFailed;
            },
            error.ConcurrencyUnavailable, error.Canceled => |e| return e,
        });
    };
    const expires_at = started.addDuration(.fromSeconds(fresh.expires_in));
    if (cache.now(cache.io).nanoseconds >= expires_at.nanoseconds) {
        credentials.report(diagnostics, "the token server sent a token that has already expired", .{});
        return error.TokenRefreshFailed;
    }
    const copy = try cache.gpa.dupe(u8, fresh.access_token);
    cache.mutex.lockUncancelable(cache.io);
    defer cache.mutex.unlock(cache.io);
    if (cache.token) |old| cache.gpa.free(old);
    cache.token = copy;
    cache.expires_at = expires_at;
    cache.retry_at = .zero;
    return fresh.access_token;
}

fn fetch(source: Source, arena: Allocator, diagnostics: ?*Diagnostics) Error!Token {
    return source.fetch(source.context, arena, diagnostics);
}

fn bootNow(io: Io) Io.Timestamp {
    return Io.Clock.boot.now(io);
}
