//! One HTTP request and its full response, over std.http.Client.

const std = @import("std");
const builtin = @import("builtin");
const http = std.http;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bundle = std.crypto.Certificate.Bundle;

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

/// A std.http.Client that checks certificates against the current time.
///
/// std.http.Client reads the clock at its first https request and checks every
/// later certificate against that time. It reads the time without a lock while
/// connecting, so changing it is only safe when no request is connecting, and a
/// stalled one could prevent that for long. Instead, each std.http.Client
/// keeps its time for life. Once that is out of date, new requests get a
/// replacement, and the old client is freed when its last request ends. So the
/// limit on the age holds under any traffic, and no request waits for another
/// one's connection. The price is that idle connections are not carried over.
///
/// Must not move after the first request.
pub const Client = struct {
    /// Must be thread-safe.
    allocator: Allocator,
    io: Io,
    /// Reads the clock. Replaced in tests.
    now: *const fn (Io) Io.Timestamp = realNow,
    /// Protects "current" and the user counts. Never held while connecting.
    mutex: Io.Mutex = .init,
    /// Serves new requests.
    current: ?*Generation = null,

    /// How far the time used to check certificates may be from the real time.
    pub const max_clock_error: Io.Duration = .fromSeconds(3600);

    pub const Generation = struct {
        /// "now" is set before the first request and never changes.
        client: http.Client,
        /// Requests that are using the client.
        users: usize,

        fn destroy(generation: *Generation) void {
            const allocator = generation.client.allocator;
            generation.client.deinit();
            allocator.destroy(generation);
        }
    };

    /// All requests must have ended.
    pub fn deinit(client: *Client) void {
        if (client.current) |current| current.destroy();
        client.* = undefined;
    }

    /// Returns a client for one request, to be passed to release() afterwards.
    fn acquire(client: *Client, protocol: http.Client.Protocol) Error!*Generation {
        try client.mutex.lock(client.io);
        defer client.mutex.unlock(client.io);
        const now: ?Io.Timestamp = switch (protocol) {
            .plain => null,
            .tls => client.now(client.io),
        };
        if (client.current) |current| {
            if (now == null or isCurrent(current, now.?)) {
                current.users += 1;
                return current;
            }
        }
        const next = try client.createGeneration(now);
        if (client.current) |old| if (old.users == 0) old.destroy();
        client.current = next;
        return next;
    }

    fn release(client: *Client, generation: *Generation) void {
        client.mutex.lockUncancelable(client.io);
        defer client.mutex.unlock(client.io);
        generation.users -= 1;
        if (generation.users == 0 and generation != client.current) generation.destroy();
    }

    fn isCurrent(generation: *const Generation, now: Io.Timestamp) bool {
        const used = generation.client.now orelse return false;
        // The clock may also have been set back.
        return @abs(used.durationTo(now).nanoseconds) <= max_clock_error.nanoseconds;
    }

    /// With "now", loads the root certificates too, so std never does either.
    fn createGeneration(client: *Client, now: ?Io.Timestamp) Error!*Generation {
        const generation = try client.allocator.create(Generation);
        errdefer client.allocator.destroy(generation);
        var roots: Bundle = .empty;
        errdefer roots.deinit(client.allocator);
        if (now) |time| try client.loadRoots(&roots, time);
        generation.* = .{
            .client = .{ .allocator = client.allocator, .io = client.io, .now = now, .ca_bundle = roots },
            .users = 1,
        };
        return generation;
    }

    /// Reads the system's root certificates once. Later clients get a copy, so
    /// a process that can no longer read them keeps working.
    fn loadRoots(client: *Client, roots: *Bundle, now: Io.Timestamp) Error!void {
        if (client.current) |current| if (current.client.now != null) {
            const source = &current.client.ca_bundle;
            try roots.bytes.appendSlice(client.allocator, source.bytes.items);
            var entries = source.map.iterator();
            while (entries.next()) |entry| {
                try roots.map.putContext(client.allocator, entry.key_ptr.*, entry.value_ptr.*, .{ .cb = roots });
            }
            return;
        };
        roots.rescan(client.allocator, client.io, now) catch |err| return mapError(err);
    }
};

fn realNow(io: Io) Io.Timestamp {
    return Io.Clock.real.now(io);
}

/// Sends "request" and reads the whole response into "arena". Redirects are
/// returned to the caller, not followed.
pub fn send(client: *Client, arena: Allocator, request: Request) Error!Response {
    const uri = std.Uri.parse(request.url) catch return error.RequestFailed;
    const protocol = http.Client.Protocol.fromUri(uri) orelse return error.RequestFailed;
    const generation = try client.acquire(protocol);
    defer client.release(generation);
    var req = generation.client.request(request.method, uri, .{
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
