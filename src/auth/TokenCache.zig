//! Caches one access token and refreshes it shortly before it expires.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const credentials = @import("credentials.zig");
const Diagnostics = credentials.Diagnostics;
const Error = credentials.Error;
const TokenCache = @This();

/// Tokens with less validity than this are refreshed before use.
pub const refresh_margin: Io.Duration = .fromSeconds(225);

gpa: Allocator,
io: Io,
/// Reads the clock. Replaced in tests.
now: *const fn (Io) Io.Timestamp = bootNow,
/// Held during a refresh, so concurrent callers wait for it and reuse its result.
mutex: Io.Mutex = .init,
token: ?[]u8 = null,
expires_at: Io.Timestamp = .zero,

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

/// Returns a valid access token, copied into "arena".
pub fn get(cache: *TokenCache, arena: Allocator, source: Source, diagnostics: ?*Diagnostics) Error![]const u8 {
    try cache.mutex.lock(cache.io);
    defer cache.mutex.unlock(cache.io);

    // Measured before the request, so network delay never extends the token's life.
    const started = cache.now(cache.io);
    const remaining = if (cache.token != null) started.durationTo(cache.expires_at) else Io.Duration.zero;
    if (remaining.nanoseconds < refresh_margin.nanoseconds) {
        if (source.fetch(source.context, arena, diagnostics)) |fresh| {
            const copy = try cache.gpa.dupe(u8, fresh.access_token);
            if (cache.token) |old| cache.gpa.free(old);
            cache.token = copy;
            cache.expires_at = started.addDuration(.fromSeconds(fresh.expires_in));
        } else |err| {
            // Read the clock again: the token may have expired during the request.
            const still_valid = cache.token != null and cache.now(cache.io).durationTo(cache.expires_at).nanoseconds > 0;
            if (!still_valid or err == error.Canceled or err == error.OutOfMemory) return err;
        }
    }
    return arena.dupe(u8, cache.token.?);
}

fn bootNow(io: Io) Io.Timestamp {
    return Io.Clock.boot.now(io);
}
