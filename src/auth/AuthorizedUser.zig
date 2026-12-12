//! Credentials created by "gcloud auth application-default login".

const std = @import("std");
const cancel_safe = @import("cancel_safe.zig");
const http = @import("http.zig");
const Allocator = std.mem.Allocator;
const auth = @import("credentials.zig");
const Credentials = auth.Credentials;
const Diagnostics = auth.Diagnostics;
const Error = auth.Error;
const TokenCache = @import("TokenCache.zig");
const requestToken = @import("token_request.zig").requestToken;
const AuthorizedUser = @This();

pub const default_token_url = "https://oauth2.googleapis.com/token";

arena: std.heap.ArenaAllocator,
options: Options,
http_client: http.Client,
cache: TokenCache,

pub const Options = struct {
    client_id: []const u8,
    client_secret: []const u8,
    refresh_token: []const u8,
    quota_project: ?[]const u8 = null,
    /// Internal: replaced in tests.
    token_url: []const u8 = default_token_url,
};

/// Copies every option. The result must not move once credentials() is called.
pub fn init(gpa: Allocator, io: std.Io, options: Options) Allocator.Error!AuthorizedUser {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const copy: Options = .{
        .client_id = try a.dupe(u8, options.client_id),
        .client_secret = try a.dupe(u8, options.client_secret),
        .refresh_token = try a.dupe(u8, options.refresh_token),
        .quota_project = if (options.quota_project) |project| try a.dupe(u8, project) else null,
        .token_url = try a.dupe(u8, options.token_url),
    };
    const safe = try arena.allocator().create(cancel_safe.CancelSafeAllocator);
    safe.* = .{ .child = gpa, .io = cancel_safe.cancelSafeIo(io) };
    return .{
        .arena = arena,
        .options = copy,
        .http_client = .{ .allocator = safe.allocator(), .io = safe.io },
        .cache = .{ .gpa = safe.allocator(), .io = safe.io },
    };
}

pub fn deinit(user: *AuthorizedUser) void {
    user.cache.deinit();
    user.http_client.deinit();
    user.arena.deinit();
    user.* = undefined;
}

pub fn credentials(user: *AuthorizedUser) Credentials {
    return .{ .context = user, .vtable = &.{ .getHeaders = getHeaders } };
}

fn getHeaders(context: *anyopaque, arena: Allocator, diagnostics: ?*Diagnostics) Error![]const std.http.Header {
    const user: *AuthorizedUser = @ptrCast(@alignCast(context));
    const token = try user.cache.get(arena, .{ .context = user, .fetch = fetch }, diagnostics);
    return auth.bearerHeaders(arena, token, user.options.quota_project, diagnostics);
}

fn fetch(context: *anyopaque, arena: Allocator, diagnostics: ?*Diagnostics) Error!TokenCache.Token {
    const user: *AuthorizedUser = @ptrCast(@alignCast(context));
    var form: std.Io.Writer.Allocating = .init(arena);
    writeForm(&form.writer, &.{
        .{ "grant_type", "refresh_token" },
        .{ "client_id", user.options.client_id },
        .{ "client_secret", user.options.client_secret },
        .{ "refresh_token", user.options.refresh_token },
    }) catch return error.OutOfMemory;
    return requestToken(&user.http_client, arena, .{
        .method = .POST,
        .url = user.options.token_url,
        .content_type = "application/x-www-form-urlencoded",
        .body = form.written(),
        .max_response_bytes = 1024 * 1024,
    }, diagnostics);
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
