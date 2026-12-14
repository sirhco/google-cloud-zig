//! A scripted HTTP/1.1 server on loopback for tests.

const std = @import("std");
const http = std.http;
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Reply = struct {
    status: http.Status = .ok,
    body: []const u8 = "{}",
    headers: []const http.Header = &.{},
    /// Never answer; wait for the client to disconnect instead.
    hang: bool = false,
    /// Close the connection after replying, without announcing it in the reply.
    disconnect: bool = false,
    /// Replaces everything above: the exact bytes to send.
    raw: ?[]const u8 = null,
    /// Replaces "body": pieces to send one at a time. "hang" and "disconnect"
    /// then apply after the last one, with the reply left unfinished.
    pieces: ?[]const []const u8 = null,
    /// The pause before each piece.
    pause: Io.Duration = .zero,
    /// How the client can tell where the pieces end.
    framing: union(enum) {
        chunked,
        content_length: u64,
        /// The connection closes. Needs "disconnect".
        close,
    } = .chunked,
};

pub const Recorded = struct {
    method: http.Method,
    target: []const u8,
    headers: []const http.Header,
    body: []const u8,

    pub fn header(r: Recorded, name: []const u8) ?[]const u8 {
        for (r.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }
};

/// Called with the zero-based index of each request, in arrival order.
/// Calls are serialized. Memory from "arena" lives until the server is destroyed.
pub const Handler = *const fn (context: ?*anyopaque, arena: Allocator, index: usize, request: Recorded) anyerror!Reply;

pub const FakeServer = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    listener: Io.net.Server,
    tasks: Io.Group = .init,
    mutex: Io.Mutex = .init,
    context: ?*anyopaque,
    handler: Handler,
    requests: std.ArrayList(Recorded) = .empty,
    /// How many connections clients have made.
    connections: std.atomic.Value(usize) = .init(0),
    /// Set when a client disconnects from a hanging request.
    disconnected: Io.Event = .unset,

    pub fn create(gpa: Allocator, io: Io, context: ?*anyopaque, handler: Handler) !*FakeServer {
        const server = try gpa.create(FakeServer);
        errdefer gpa.destroy(server);
        const address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
        server.* = .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
            .listener = try address.listen(io, .{}),
            .context = context,
            .handler = handler,
        };
        errdefer server.listener.deinit(io);
        try server.tasks.concurrent(io, acceptLoop, .{server});
        return server;
    }

    pub fn destroy(server: *FakeServer) void {
        server.tasks.cancel(server.io);
        server.listener.deinit(server.io);
        server.arena.deinit();
        server.gpa.destroy(server);
    }

    /// Returns "127.0.0.1:<port>", allocated from the server's arena.
    pub fn host(server: *FakeServer) ![]const u8 {
        server.mutex.lockUncancelable(server.io);
        defer server.mutex.unlock(server.io);
        return std.fmt.allocPrint(server.arena.allocator(), "127.0.0.1:{d}", .{server.listener.socket.address.getPort()});
    }

    /// Returns "http://127.0.0.1:<port>" followed by "path".
    pub fn url(server: *FakeServer, path: []const u8) ![]const u8 {
        const authority = try server.host();
        server.mutex.lockUncancelable(server.io);
        defer server.mutex.unlock(server.io);
        return std.fmt.allocPrint(server.arena.allocator(), "http://{s}{s}", .{ authority, path });
    }

    pub fn requestCount(server: *FakeServer) usize {
        server.mutex.lockUncancelable(server.io);
        defer server.mutex.unlock(server.io);
        return server.requests.items.len;
    }

    pub fn request(server: *FakeServer, index: usize) Recorded {
        server.mutex.lockUncancelable(server.io);
        defer server.mutex.unlock(server.io);
        return server.requests.items[index];
    }

    fn acceptLoop(server: *FakeServer) Io.Cancelable!void {
        while (true) {
            const stream = server.listener.accept(server.io) catch |err| switch (err) {
                error.Canceled => |e| return e,
                else => return,
            };
            server.tasks.concurrent(server.io, serve, .{ server, stream }) catch {
                stream.close(server.io);
                return;
            };
        }
    }

    fn serve(server: *FakeServer, stream: Io.net.Stream) Io.Cancelable!void {
        defer stream.close(server.io);
        _ = server.connections.fetchAdd(1, .monotonic);
        var read_buffer: [16 * 1024]u8 = undefined;
        var write_buffer: [4 * 1024]u8 = undefined;
        var reader = stream.reader(server.io, &read_buffer);
        var writer = stream.writer(server.io, &write_buffer);
        var connection: http.Server = .init(&reader.interface, &writer.interface);
        while (true) {
            var incoming = connection.receiveHead() catch return;
            const reply = server.handle(&incoming) catch return;
            if (reply.raw) |bytes| {
                writer.interface.writeAll(bytes) catch return;
                writer.interface.flush() catch return;
                if (reply.disconnect) return;
                continue;
            }
            if (reply.pieces) |pieces| {
                server.sendPieces(&incoming, reply, pieces) catch return;
                if (!reply.hang and !reply.disconnect) continue;
            }
            if (reply.hang) {
                // Returns once the client closes the connection.
                _ = reader.interface.discardRemaining() catch {};
                server.disconnected.set(server.io);
                return;
            }
            if (reply.pieces == null) {
                incoming.respond(reply.body, .{ .status = reply.status, .extra_headers = reply.headers }) catch return;
            }
            if (reply.disconnect) return;
        }
    }

    fn sendPieces(server: *FakeServer, incoming: *http.Server.Request, reply: Reply, pieces: []const []const u8) !void {
        var buffer: [1024]u8 = undefined;
        var body = try incoming.respondStreaming(&buffer, .{
            .content_length = switch (reply.framing) {
                .content_length => |length| length,
                .chunked, .close => null,
            },
            .respond_options = .{
                .status = reply.status,
                .extra_headers = reply.headers,
                .transfer_encoding = if (reply.framing == .close) .none else null,
            },
        });
        try body.flush();
        for (pieces) |piece| {
            if (reply.pause.nanoseconds > 0) try server.io.sleep(reply.pause, .awake);
            try body.writer.writeAll(piece);
            // Each flushes a buffer of its own.
            try body.writer.flush();
            try body.flush();
        }
        if (!reply.hang and !reply.disconnect) try body.end();
    }

    fn handle(server: *FakeServer, incoming: *http.Server.Request) !Reply {
        // Reading the body invalidates the header memory, so copy headers first.
        var scratch: std.heap.ArenaAllocator = .init(server.gpa);
        defer scratch.deinit();
        var headers: std.ArrayList(http.Header) = .empty;
        var it = incoming.iterateHeaders();
        while (it.next()) |h| {
            try headers.append(scratch.allocator(), .{
                .name = try scratch.allocator().dupe(u8, h.name),
                .value = try scratch.allocator().dupe(u8, h.value),
            });
        }
        const method = incoming.head.method;
        const target = try scratch.allocator().dupe(u8, incoming.head.target);
        var body_buffer: [1024]u8 = undefined;
        const body = if (method.requestHasBody())
            try incoming.readerExpectNone(&body_buffer).allocRemaining(scratch.allocator(), .unlimited)
        else
            "";

        try server.mutex.lock(server.io);
        defer server.mutex.unlock(server.io);
        const arena = server.arena.allocator();
        for (headers.items) |*h| h.* = .{ .name = try arena.dupe(u8, h.name), .value = try arena.dupe(u8, h.value) };
        const recorded: Recorded = .{
            .method = method,
            .target = try arena.dupe(u8, target),
            .headers = try arena.dupe(http.Header, headers.items),
            .body = try arena.dupe(u8, body),
        };
        const index = server.requests.items.len;
        try server.requests.append(arena, recorded);
        return server.handler(server.context, arena, index, recorded);
    }
};
