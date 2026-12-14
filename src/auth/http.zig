//! One HTTP request and its full response, over std.http.Client.

const std = @import("std");
const builtin = @import("builtin");
const http = std.http;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bundle = std.crypto.Certificate.Bundle;
const Watch = @import("timeout.zig").Watch;

pub const user_agent = "google-cloud-zig/0.1.0 zig/" ++ builtin.zig_version_string;

pub const Request = struct {
    method: http.Method,
    url: []const u8,
    headers: []const http.Header = &.{},
    content_type: []const u8 = "application/json",
    /// Overwritten while it is sent.
    body: ?[]u8 = null,
    /// Replaces "body": the parts of one that must stay intact, in order.
    parts: ?[]const []const u8 = null,
    accept_encoding: []const u8 = "identity",
    /// Accepts a response however its body is encoded, and leaves it so.
    /// Otherwise an encoding that std does not know is an error.
    any_content_encoding: bool = false,
    /// Response headers to keep. With "any_content_encoding", Content-Encoding
    /// arrives as "xontent-encoding".
    captures: []Capture = &.{},
    /// Receives a copy of every response header.
    keep_headers: ?*KeptHeaders = null,
    /// Told about progress in sending "parts".
    watch: ?*Watch = null,
    max_response_bytes: usize,
    /// Whether the connection may be reused. std.http.Client does not notice
    /// that a server has closed an idle connection, so a later request on it fails.
    keep_alive: bool = true,
};

/// Keeps the value of a response header.
pub const Capture = struct {
    name: []const u8,
    buffer: []u8,
    state: union(enum) { missing, found: usize, too_long } = .missing,

    /// Returns null if the header is missing, or too long for "buffer". The
    /// values of a repeated header are separated by commas.
    pub fn value(capture: *const Capture) ?[]const u8 {
        return switch (capture.state) {
            .found => |len| capture.buffer[0..len],
            .missing, .too_long => null,
        };
    }

    fn add(capture: *Capture, text: []const u8) void {
        var w: Io.Writer = .fixed(capture.buffer);
        switch (capture.state) {
            .missing => {},
            .found => |len| {
                w.end = len;
                w.writeByte(',') catch {
                    capture.state = .too_long;
                    return;
                };
            },
            .too_long => return,
        }
        w.writeAll(text) catch {
            capture.state = .too_long;
            return;
        };
        capture.state = .{ .found = w.end };
    }
};

/// The headers of a response, with the names that the server gave them.
pub const KeptHeaders = struct {
    /// Must outlive the list.
    arena: Allocator,
    list: []const http.Header = &.{},

    fn copy(kept: *KeptHeaders, head: http.Client.Response.Head) Allocator.Error!void {
        var list: std.ArrayList(http.Header) = .empty;
        var headers = head.iterateHeaders();
        while (headers.next()) |header| {
            // See receiveHead.
            const name = if (std.ascii.eqlIgnoreCase(header.name, "xontent-encoding")) "content-encoding" else header.name;
            try list.append(kept.arena, .{
                .name = try kept.arena.dupe(u8, name),
                .value = try kept.arena.dupe(u8, header.value),
            });
        }
        kept.list = list.items;
    }
};

pub const Response = struct {
    status: http.Status,
    /// Null when the body is larger than max_response_bytes.
    body: ?[]const u8,
    /// Whether the body ended where the server said it would. Otherwise the
    /// connection closed, so some of it may be missing.
    is_complete: bool,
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
            .client = .{
                .allocator = client.allocator,
                .io = client.io,
                .now = now,
                .ca_bundle = roots,
                // Limits the size of all response headers together. An object in
                // Cloud Storage may have 8 KiB of metadata alone.
                .read_buffer_size = 32 * 1024,
            },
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
    var exchange: Exchange = undefined;
    try exchange.open(client, request);
    defer exchange.close();
    errdefer exchange.abandon();
    const body = try exchange.readBody(arena, request.max_response_bytes);
    return .{
        .status = exchange.status,
        .body = body,
        .is_complete = exchange.request.reader.state == .ready,
        .from_metadata_server = exchange.from_metadata_server,
    };
}

/// A request whose response has begun to arrive. Must not move.
pub const Exchange = struct {
    client: *Client,
    generation: *Client.Generation,
    request: http.Client.Request,
    status: http.Status,
    from_metadata_server: bool,
    body: *Io.Reader,
    transfer_buffer: [4096]u8,

    /// Sends "request" and waits for the head of the response. The URL and the
    /// headers must outlive the exchange. On error there is nothing to close.
    pub fn open(exchange: *Exchange, client: *Client, request: Request) Error!void {
        const uri = std.Uri.parse(request.url) catch return error.RequestFailed;
        const protocol = http.Client.Protocol.fromUri(uri) orelse return error.RequestFailed;
        const generation = try client.acquire(protocol);
        errdefer client.release(generation);
        exchange.client = client;
        exchange.generation = generation;
        const req = &exchange.request;
        req.* = generation.client.request(request.method, uri, .{
            .redirect_behavior = .unhandled,
            .keep_alive = request.keep_alive,
            .headers = .{
                .user_agent = .{ .override = user_agent },
                .accept_encoding = .{ .override = request.accept_encoding },
                .content_type = if (request.body != null or request.parts != null) .{ .override = request.content_type } else .omit,
            },
            .extra_headers = request.headers,
        }) catch |err| return mapError(err);
        errdefer req.deinit();
        // std.http.Client would reuse the connection after a failed or cancelled send.
        errdefer exchange.abandon();

        for (request.captures) |*capture| capture.state = .missing;
        if (request.watch) |watch| watch.follow(req.connection.?.stream_writer.stream.socket.handle);
        defer if (request.watch) |watch| watch.follow(null);
        if (request.parts) |parts| {
            sendParts(req, parts, request.watch) catch |err| return mapRequestError(req, err);
        } else if (request.body) |body| {
            req.sendBodyComplete(body) catch |err| return mapRequestError(req, err);
        } else if (request.method.requestHasBody()) {
            // Google's servers refuse such a request without a Content-Length.
            req.sendBodyComplete(&.{}) catch |err| return mapRequestError(req, err);
        } else {
            req.sendBodiless() catch |err| return mapRequestError(req, err);
        }
        var response = (if (request.any_content_encoding) receiveHead(req) else req.receiveHead(&.{})) catch |err| return mapRequestError(req, err);

        exchange.status = response.head.status;
        exchange.from_metadata_server = false;
        var headers = response.head.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "metadata-flavor") and std.mem.eql(u8, header.value, "Google")) {
                exchange.from_metadata_server = true;
            }
            for (request.captures) |*capture| {
                if (std.ascii.eqlIgnoreCase(header.name, capture.name)) capture.add(header.value);
            }
        }
        if (request.keep_headers) |kept| try kept.copy(response.head);
        if (exchange.status == .no_content or exchange.status == .not_modified) {
            // These never have a body, but std would wait for one.
            req.reader.state = .ready;
            exchange.body = .ending;
            return;
        }
        // Reading the body invalidates response.head.
        exchange.body = response.reader(&exchange.transfer_buffer);
    }

    /// Like http.Client.Request.receiveHead, but does not look at
    /// Content-Encoding, and does not follow redirects.
    fn receiveHead(req: *http.Client.Request) !http.Client.Response {
        while (true) {
            const bytes = try req.reader.receiveHead();
            // The bytes are in the connection's buffer. Another name of the same
            // length hides the header from std.
            const hidden = "content-encoding:";
            var start: usize = 0;
            while (std.mem.findPos(u8, bytes, start, "\r\n")) |end| : (start = end + 2) {
                const line = bytes[start..end];
                if (std.ascii.startsWithIgnoreCase(line, hidden)) @constCast(line)[0] = 'x';
            }
            const head: http.Client.Response.Head = try .parse(bytes);
            if (head.status == .@"continue") continue;
            req.connection.?.closing = !head.keep_alive or !req.keep_alive;
            req.response_transfer_encoding = head.transfer_encoding;
            req.response_content_length = head.content_length;
            return .{ .request = req, .head = head };
        }
    }

    fn sendParts(req: *http.Client.Request, parts: []const []const u8, watch: ?*Watch) Io.Writer.Error!void {
        var length: u64 = 0;
        for (parts) |part| length += part.len;
        req.transfer_encoding = .{ .content_length = length };
        // Small enough to notice progress on a slow connection.
        var buffer: [16 * 1024]u8 = undefined;
        var body = try req.sendBodyUnflushed(&buffer);
        for (parts) |part| {
            var rest = part;
            while (rest.len > 0) {
                const step = rest[0..@min(rest.len, buffer.len)];
                try body.writer.writeAll(step);
                rest = rest[step.len..];
                if (watch) |w| w.touch();
            }
        }
        try body.end();
        try req.connection.?.flush();
        if (watch) |w| w.touch();
    }

    /// Reads the rest of the body, or returns null if it is larger than "limit".
    pub fn readBody(exchange: *Exchange, arena: Allocator, limit: usize) Error!?[]const u8 {
        const body = exchange.body.allocRemaining(arena, .limited(limit)) catch |err| switch (err) {
            error.StreamTooLong => return null,
            else => |e| return mapRequestError(&exchange.request, e),
        };
        return switch (exchange.request.reader.state) {
            .ready, .body_none => body,
            // std does not report that a body is shorter than its Content-Length.
            else => error.RequestFailed,
        };
    }

    pub const Progress = enum {
        /// "body" may have more bytes buffered.
        more,
        /// The body has ended where the server said it would.
        complete,
        /// The connection has closed, and the server had not said where the body
        /// ends, so some of it may be missing.
        closed,
    };

    /// Waits for more of the body, all of whose buffered bytes must be used up.
    pub fn waitForBody(exchange: *Exchange) Error!Progress {
        exchange.body.fillMore() catch |err| switch (err) {
            error.EndOfStream => return switch (exchange.request.reader.state) {
                .ready => .complete,
                .body_none => .closed,
                // std does not report that a body is shorter than its Content-Length.
                else => error.RequestFailed,
            },
            else => |e| return mapRequestError(&exchange.request, e),
        };
        return .more;
    }

    /// Keeps the connection from being used again. Call before close.
    pub fn abandon(exchange: *Exchange) void {
        if (exchange.request.connection) |connection| connection.closing = true;
    }

    /// Ends the exchange without waiting for the rest of the body.
    pub fn close(exchange: *Exchange) void {
        exchange.request.deinit();
        exchange.client.release(exchange.generation);
        exchange.* = undefined;
    }
};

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
