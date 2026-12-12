//! One HTTP request and its full response, over std.http.Client.

const std = @import("std");
const builtin = @import("builtin");
const http = std.http;
const Allocator = std.mem.Allocator;

pub const user_agent = "google-cloud-zig/0.1.0 zig/" ++ builtin.zig_version_string;

pub const Request = struct {
    method: http.Method,
    url: []const u8,
    headers: []const http.Header = &.{},
    content_type: []const u8 = "application/json",
    body: ?[]u8 = null,
    max_response_bytes: usize,
    /// Whether the connection may be reused. std.http.Client does not notice
    /// that a server has closed an idle connection, so a later request on it fails.
    keep_alive: bool = true,
};

pub const Response = struct {
    status: http.Status,
    /// Null when the body is larger than max_response_bytes.
    body: ?[]const u8,
    /// Whether the response carried "Metadata-Flavor: Google".
    from_metadata_server: bool,
};

pub const Error = error{
    /// The connection, TLS session or HTTP exchange failed.
    RequestFailed,
    OutOfMemory,
    Canceled,
};

/// Sends "request" and reads the whole response into "arena". Redirects are
/// returned to the caller, not followed.
pub fn send(client: *http.Client, arena: Allocator, request: Request) Error!Response {
    const uri = std.Uri.parse(request.url) catch return error.RequestFailed;
    var req = client.request(request.method, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = request.keep_alive,
        .headers = .{
            .user_agent = .{ .override = user_agent },
            .accept_encoding = .{ .override = "identity" },
            .content_type = if (request.body != null) .{ .override = request.content_type } else .omit,
        },
        .extra_headers = request.headers,
    }) catch |err| return mapError(err);
    defer req.deinit();
    // std.http.Client would reuse the connection after a failed or cancelled send.
    errdefer if (req.connection) |connection| {
        connection.closing = true;
    };

    if (request.body) |body| {
        req.sendBodyComplete(body) catch |err| return mapRequestError(&req, err);
    } else {
        req.sendBodiless() catch |err| return mapRequestError(&req, err);
    }
    var response = req.receiveHead(&.{}) catch |err| return mapRequestError(&req, err);

    const status = response.head.status;
    var from_metadata_server = false;
    var headers = response.head.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "metadata-flavor") and std.mem.eql(u8, header.value, "Google")) {
            from_metadata_server = true;
        }
    }
    // Reading the body invalidates response.head.
    var transfer_buffer: [4096]u8 = undefined;
    const body: ?[]const u8 = response.reader(&transfer_buffer).allocRemaining(arena, .limited(request.max_response_bytes)) catch |err| switch (err) {
        error.StreamTooLong => null,
        else => |e| return mapRequestError(&req, e),
    };
    return .{ .status = status, .body = body, .from_metadata_server = from_metadata_server };
}

/// std.http reports a cancelled read or write as ReadFailed or WriteFailed and
/// keeps the cause in the connection. Missing it would let work continue after
/// a time limit or cancellation.
fn mapRequestError(req: *const http.Client.Request, err: anyerror) Error {
    if (req.connection) |connection| {
        if (connection.stream_reader.err) |cause| if (cause == error.Canceled) return error.Canceled;
        if (connection.stream_writer.err) |cause| if (cause == error.Canceled) return error.Canceled;
    }
    return mapError(err);
}

fn mapError(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => error.RequestFailed,
    };
}
