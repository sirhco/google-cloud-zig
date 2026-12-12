const std = @import("std");
const http = @import("http.zig");
const Allocator = std.mem.Allocator;
const auth = @import("credentials.zig");
const Diagnostics = auth.Diagnostics;
const Error = auth.Error;
const TokenCache = @import("TokenCache.zig");

/// Sends a token request and reads an OAuth 2.0 token response.
pub fn requestToken(client: *std.http.Client, arena: Allocator, request: http.Request, diagnostics: ?*Diagnostics) Error!TokenCache.Token {
    // Refreshes are far apart, so the server may close an idle connection in between.
    var single_use = request;
    single_use.keep_alive = false;
    const response = http.send(client, arena, single_use) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        error.RequestFailed => {
            auth.report(diagnostics, "could not reach the token server", .{});
            return error.TokenRefreshFailed;
        },
    };
    const parse_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
    const body = response.body orelse "";
    if (response.status != .ok) {
        const Failure = struct { @"error": []const u8 = "", error_description: []const u8 = "" };
        const failure: Failure = std.json.parseFromSliceLeaky(Failure, arena, body, parse_options) catch .{};
        auth.report(diagnostics, "the token server returned HTTP {d}: {s} {s}", .{
            @backingInt(response.status), failure.@"error", failure.error_description,
        });
        return if (response.status.class() == .client_error) error.TokenRefreshRejected else error.TokenRefreshFailed;
    }
    const token = std.json.parseFromSliceLeaky(TokenCache.Token, arena, body, parse_options) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return malformedResponse(diagnostics),
    };
    if (!isHeaderSafe(token.access_token)) return malformedResponse(diagnostics);
    return token;
}

fn malformedResponse(diagnostics: ?*Diagnostics) Error {
    auth.report(diagnostics, "the token server sent a malformed response", .{});
    return error.TokenRefreshFailed;
}

/// Tokens are sent in a header, where a line break would start a new header.
fn isHeaderSafe(token: []const u8) bool {
    for (token) |c| if (!std.ascii.isPrint(c)) return false;
    return token.len > 0;
}
