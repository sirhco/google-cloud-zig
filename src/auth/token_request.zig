const std = @import("std");
const http = @import("http.zig");
const Allocator = std.mem.Allocator;
const auth = @import("credentials.zig");
const Diagnostics = auth.Diagnostics;
const Error = auth.Error;
const TokenCache = @import("TokenCache.zig");

/// Sends a token request and reads an OAuth 2.0 token response. "secret" is a
/// secret in the request, which diagnostics must not repeat.
pub fn requestToken(client: *http.Client, arena: Allocator, request: http.Request, secret: []const u8, diagnostics: ?*Diagnostics) Error!TokenCache.Token {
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
        const failure: Failure = std.json.parseFromSliceLeaky(Failure, arena, body, parse_options) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => .{},
        };
        auth.report(diagnostics, "the token server returned HTTP {d}: {s} {s}", .{
            @backingInt(response.status), withoutSecret(failure.@"error", secret), withoutSecret(failure.error_description, secret),
        });
        return if (response.status.class() == .client_error) error.TokenRefreshRejected else error.TokenRefreshFailed;
    }
    const token = std.json.parseFromSliceLeaky(TokenCache.Token, arena, body, parse_options) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return malformedResponse(diagnostics),
    };
    if (!auth.isHeaderSafe(token.access_token)) return malformedResponse(diagnostics);
    return token;
}

/// Returns a server's explanation, unless it repeats "secret".
pub fn withoutSecret(explanation: []const u8, secret: []const u8) []const u8 {
    if (secret.len == 0 or std.mem.find(u8, explanation, secret) == null) return explanation;
    return "(explanation withheld: it contains a secret)";
}

pub fn malformedResponse(diagnostics: ?*Diagnostics) Error {
    auth.report(diagnostics, "the token server sent a malformed response", .{});
    return error.TokenRefreshFailed;
}

/// Encodes a body of type application/x-www-form-urlencoded.
pub fn encodeForm(arena: Allocator, fields: []const [2][]const u8) Allocator.Error![]u8 {
    var form: std.Io.Writer.Allocating = .init(arena);
    writeForm(&form.writer, fields) catch return error.OutOfMemory;
    return form.written();
}

fn writeForm(w: *std.Io.Writer, fields: []const [2][]const u8) std.Io.Writer.Error!void {
    for (fields, 0..) |field, i| {
        if (i > 0) try w.writeByte('&');
        try w.print("{s}=", .{field[0]});
        try std.Uri.Component.percentEncode(w, field[1], isUnreserved);
    }
}

fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
}
