//! Credentials of the service account attached to a GCE, GKE or Cloud Run workload.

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
const callWithTimeout = @import("timeout.zig").callWithTimeout;
const MetadataServer = @This();

pub const default_host = "metadata.google.internal";
const token_path = "/computeMetadata/v1/instance/service-accounts/default/token";
const flavor: std.http.Header = .{ .name = "Metadata-Flavor", .value = "Google" };

arena: std.heap.ArenaAllocator,
options: Options,
http_client: http.Client,
cache: TokenCache,

pub const Options = struct {
    /// Host name or address, with an optional ":port".
    host: []const u8 = default_host,
    quota_project: ?[]const u8 = null,
};

/// Copies every option. The result must not move once credentials() is called.
pub fn init(gpa: Allocator, io: std.Io, options: Options) Allocator.Error!MetadataServer {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const copy: Options = .{
        .host = try arena.allocator().dupe(u8, options.host),
        .quota_project = if (options.quota_project) |project| try arena.allocator().dupe(u8, project) else null,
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

pub fn deinit(server: *MetadataServer) void {
    server.cache.deinit();
    server.http_client.deinit();
    server.arena.deinit();
    server.* = undefined;
}

pub fn credentials(server: *MetadataServer) Credentials {
    return .{ .context = server, .vtable = &.{ .getHeaders = getHeaders } };
}

/// Returns whether a metadata server answers at the configured host within "limit".
pub fn probe(server: *MetadataServer, limit: std.Io.Duration) Error!bool {
    if (!auth.isHostWithPort(server.options.host)) return error.InvalidCredentials;
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = limit, .clock = .awake } };
    const answered = callWithTimeout(server.http_client.io, timeout, probeOnce, .{server}) catch |err| switch (err) {
        error.Timeout => return false,
        error.ConcurrencyUnavailable, error.Canceled => |e| return e,
    };
    return answered;
}

fn probeOnce(server: *MetadataServer) error{ OutOfMemory, Canceled }!bool {
    var arena: std.heap.ArenaAllocator = .init(server.http_client.allocator);
    defer arena.deinit();
    const url = try std.fmt.allocPrint(arena.allocator(), "http://{s}/", .{server.options.host});
    const response = http.send(&server.http_client, arena.allocator(), .{
        .method = .GET,
        .url = url,
        .headers = &.{flavor},
        .max_response_bytes = 1024 * 1024,
        // The first token request may come much later, when the server has closed this connection.
        .keep_alive = false,
    }) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        error.RequestFailed => return false,
    };
    return response.from_metadata_server;
}

fn getHeaders(context: *anyopaque, arena: Allocator, diagnostics: ?*Diagnostics) Error![]const std.http.Header {
    const server: *MetadataServer = @ptrCast(@alignCast(context));
    const token = try server.cache.get(arena, .{ .context = server, .fetch = fetch }, diagnostics);
    return auth.bearerHeaders(arena, token, server.options.quota_project, diagnostics);
}

fn fetch(context: *anyopaque, arena: Allocator, diagnostics: ?*Diagnostics) Error!TokenCache.Token {
    const server: *MetadataServer = @ptrCast(@alignCast(context));
    if (!auth.isHostWithPort(server.options.host)) {
        auth.report(diagnostics, "the metadata server's host is not a host name or address", .{});
        return error.InvalidCredentials;
    }
    return requestToken(&server.http_client, arena, .{
        .method = .GET,
        .url = try std.fmt.allocPrint(arena, "http://{s}{s}", .{ server.options.host, token_path }),
        .headers = &.{flavor},
        .max_response_bytes = 1024 * 1024,
    }, "", diagnostics);
}
