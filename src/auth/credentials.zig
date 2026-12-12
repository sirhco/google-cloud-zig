const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// No credentials were found.
    CredentialsUnavailable,
    /// The credential file has a type this library does not support.
    UnsupportedCredentialType,
    /// The credential file is missing, unreadable or malformed.
    InvalidCredentials,
    /// The token server refused to issue a token.
    TokenRefreshRejected,
    /// The token server could not be reached or failed.
    TokenRefreshFailed,
    /// The Io implementation cannot run the concurrent task a time limit needs.
    ConcurrencyUnavailable,
    OutOfMemory,
    Canceled,
};

/// Receives a human-readable explanation when an auth operation fails.
pub const Diagnostics = struct {
    buffer: [1024]u8 = undefined,
    len: usize = 0,

    pub fn message(d: *const Diagnostics) []const u8 {
        return d.buffer[0..d.len];
    }

    /// Replaces the message, truncating it if it is too long.
    pub fn set(d: *Diagnostics, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&d.buffer);
        w.print(fmt, args) catch {};
        d.len = w.buffered().len;
    }
};

pub fn report(diagnostics: ?*Diagnostics, comptime fmt: []const u8, args: anytype) void {
    if (diagnostics) |d| d.set(fmt, args);
}

/// Supplies the HTTP headers that authenticate a request.
pub const Credentials = struct {
    context: *anyopaque,
    vtable: *const VTable,
    /// Whether these credentials may be used with an "http://" endpoint. Only
    /// credentials that reveal nothing secret should set this.
    allows_insecure_endpoint: bool = false,

    pub const VTable = struct {
        getHeaders: *const fn (context: *anyopaque, arena: Allocator, diagnostics: ?*Diagnostics) Error![]const std.http.Header,
    };

    /// Returns headers allocated from "arena". May perform a token request.
    pub fn getHeaders(c: Credentials, arena: Allocator, diagnostics: ?*Diagnostics) Error![]const std.http.Header {
        return c.vtable.getHeaders(c.context, arena, diagnostics);
    }
};

/// Sends no authentication. Useful for emulators and tests.
pub const anonymous: Credentials = .{
    .context = undefined,
    .vtable = &.{ .getHeaders = noHeaders },
    .allows_insecure_endpoint = true,
};

fn noHeaders(_: *anyopaque, _: Allocator, _: ?*Diagnostics) Error![]const std.http.Header {
    return &.{};
}

/// Whether "value" can be sent as a header value. A line break would start a new header.
pub fn isHeaderSafe(value: []const u8) bool {
    for (value) |c| if (!std.ascii.isPrint(c)) return false;
    return value.len > 0;
}

/// Builds the headers for a bearer token and an optional quota project.
pub fn bearerHeaders(arena: Allocator, token: []const u8, quota_project: ?[]const u8) Allocator.Error![]const std.http.Header {
    var headers: std.ArrayList(std.http.Header) = try .initCapacity(arena, 2);
    headers.appendAssumeCapacity(.{ .name = "Authorization", .value = try std.mem.concat(arena, u8, &.{ "Bearer ", token }) });
    if (quota_project) |project| {
        headers.appendAssumeCapacity(.{ .name = "x-goog-user-project", .value = try arena.dupe(u8, project) });
    }
    return headers.items;
}
