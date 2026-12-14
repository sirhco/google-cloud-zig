const std = @import("std");
const builtin = @import("builtin");
const fake = @import("fake_server");
const auth = @import("google_cloud_auth");
const testing = std.testing;
const Io = std.Io;
const Client = auth.internal.http.Client;
const gpa = testing.allocator;
const io = testing.io;

/// A server for https URLs that never completes a TLS handshake: it closes
/// each connection, except that it can hold on to the first one.
const ClosingServer = struct {
    listener: Io.net.Server,
    hold_first: bool,
    first_accepted: Io.Event = .unset,
    url_buffer: [64]u8 = undefined,

    fn init(hold_first: bool) !ClosingServer {
        const address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
        return .{ .listener = try address.listen(io, .{}), .hold_first = hold_first };
    }

    fn url(server: *ClosingServer) ![]const u8 {
        return std.fmt.bufPrint(&server.url_buffer, "https://127.0.0.1:{d}/", .{server.listener.socket.address.getPort()});
    }

    fn run(server: *ClosingServer) void {
        const first = server.listener.accept(io) catch return;
        defer if (server.hold_first) first.close(io);
        if (!server.hold_first) first.close(io);
        server.first_accepted.set(io);
        while (server.listener.accept(io)) |stream| stream.close(io) else |_| {}
    }
};

var clock: Io.Timestamp = .zero;

fn readClock(_: Io) Io.Timestamp {
    return clock;
}

fn get(client: *Client, url: []const u8) auth.internal.http.Error!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = try auth.internal.http.send(client, arena.allocator(), .{ .method = .GET, .url = url, .max_response_bytes = 1024 });
}

test "certificates are checked against a time at most an hour from the clock" {
    var server: ClosingServer = try .init(false);
    defer server.listener.deinit(io);
    var accepting = try io.concurrent(ClosingServer.run, .{&server});
    defer accepting.cancel(io);
    const url = try server.url();
    const start = Io.Clock.real.now(io);
    clock = start;
    var client: Client = .{ .allocator = gpa, .io = io, .now = readClock };
    defer client.deinit();

    const hour = 3600;
    // When each request is made, and the time it must use, in seconds from the start.
    const steps = [_][2]i64{
        .{ 0, 0 },
        .{ hour, 0 },
        .{ hour + 1, hour + 1 },
        .{ 1, hour + 1 },
        .{ 0, 0 },
        .{ 1000 * hour, 1000 * hour },
    };
    for (steps) |step| {
        clock = start.addDuration(.fromSeconds(step[0]));
        try testing.expectError(error.RequestFailed, get(&client, url));
        const used = client.current.?.client.now.?;
        try testing.expectEqual(step[1], start.durationTo(used).toSeconds());
    }
}

test "a stalled connection keeps its certificate time and delays no other request" {
    var server: ClosingServer = try .init(true);
    defer server.listener.deinit(io);
    var accepting = try io.concurrent(ClosingServer.run, .{&server});
    defer accepting.cancel(io);
    const url = try server.url();
    const start = Io.Clock.real.now(io);
    clock = start;
    // The cancellation below could otherwise get lost in an allocation.
    var safe: auth.internal.CancelSafeAllocator = .{ .child = gpa, .io = auth.internal.cancelSafeIo(io) };
    var client: Client = .{ .allocator = safe.allocator(), .io = safe.io, .now = readClock };
    defer client.deinit();

    var stalled = try io.concurrent(get, .{ &client, url });
    defer stalled.cancel(io) catch {};
    try server.first_accepted.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
    const used_by_stalled = client.current.?;

    const later = start.addDuration(.fromSeconds(7200));
    clock = later;
    const limit: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } };
    try testing.expectError(error.RequestFailed, try auth.internal.callWithTimeout(io, limit, get, .{ &client, url }));
    try testing.expectEqual(later, client.current.?.client.now.?);
    try testing.expectEqual(start, used_by_stalled.client.now.?);
    try testing.expectEqual(1, used_by_stalled.users);
    // testing.allocator checks that this frees the replaced client.
    try testing.expectError(error.Canceled, stalled.cancel(io));
}

test "concurrent first requests share one client" {
    var server: ClosingServer = try .init(false);
    defer server.listener.deinit(io);
    var accepting = try io.concurrent(ClosingServer.run, .{&server});
    defer accepting.cancel(io);
    const url = try server.url();
    var client: Client = .{ .allocator = gpa, .io = io, .now = struct {
        /// Each reading is a little later, so replacing a client would show.
        fn now(_: Io) Io.Timestamp {
            return clock.addDuration(.fromSeconds(readings.fetchAdd(1, .monotonic)));
        }
    }.now };
    defer client.deinit();
    clock = Io.Clock.real.now(io);
    readings.store(0, .monotonic);
    var group: Io.Group = .init;
    defer group.cancel(io);
    for (0..16) |_| {
        try group.concurrent(io, struct {
            fn run(c: *Client, u: []const u8) Io.Cancelable!void {
                get(c, u) catch |err| if (err == error.Canceled) return error.Canceled;
            }
        }.run, .{ &client, url });
    }
    try group.await(io);
    try testing.expectEqual(16, readings.load(.monotonic));
    try testing.expectEqual(clock, client.current.?.client.now.?);
}

var readings: std.atomic.Value(i64) = .init(0);

test "replacing a client keeps the root certificates, and survives running out of memory" {
    var server: ClosingServer = try .init(false);
    defer server.listener.deinit(io);
    var accepting = try io.concurrent(ClosingServer.run, .{&server});
    defer accepting.cancel(io);
    const url = try server.url();
    clock = Io.Clock.real.now(io);
    var failing: testing.FailingAllocator = .init(gpa, .{});
    var client: Client = .{ .allocator = failing.allocator(), .io = io, .now = readClock };
    defer client.deinit();
    try testing.expectError(error.RequestFailed, get(&client, url));
    const before = &client.current.?.client.ca_bundle;
    const bytes = try gpa.dupe(u8, before.bytes.items);
    defer gpa.free(bytes);
    const count = before.map.count();

    clock = clock.addDuration(.fromSeconds(7200));
    var allowed: usize = 0;
    while (true) : (allowed += 1) {
        failing.fail_index = failing.alloc_index + allowed;
        get(&client, url) catch |err| if (err != error.OutOfMemory) break;
    }
    try testing.expect(allowed > 0);
    const after = &client.current.?.client.ca_bundle;
    try testing.expectEqual(clock, client.current.?.client.now.?);
    try testing.expectEqualSlices(u8, bytes, after.bytes.items);
    try testing.expectEqual(count, after.map.count());
    var offsets = after.map.iterator();
    while (offsets.next()) |entry| {
        const subject = after.bytes.items[entry.key_ptr.start..entry.key_ptr.end];
        try testing.expectEqual(entry.value_ptr.*, after.find(subject).?);
    }
}

/// Reads slowly, but without stopping, and then replies with one byte.
const SlowReader = struct {
    const total = 3 * 1024 * 1024;
    /// How long it is slow. Much of the data is then still waiting to be sent.
    const slow_for: Io.Duration = .fromMilliseconds(1500);

    fn run(listener: *Io.net.Server) !void {
        const stream = try listener.accept(io);
        defer stream.close(io);
        var buffer: [16 * 1024]u8 = undefined;
        var reader = stream.reader(io, &buffer);
        const start = Io.Clock.awake.now(io);
        var left: usize = total;
        while (left > 0) {
            if (start.durationTo(Io.Clock.awake.now(io)).nanoseconds < slow_for.nanoseconds) try io.sleep(.fromMilliseconds(15), .awake);
            left -= try reader.interface.discard(.limited(@min(left, buffer.len)));
        }
        var writer = stream.writer(io, &.{});
        try writer.interface.writeByte('x');
    }

    fn exchange(watch: *auth.internal.Watch, stream: Io.net.Stream, data: []const u8) !void {
        watch.follow(stream.socket.handle);
        var writer = stream.writer(io, &.{});
        try writer.interface.writeAll(data);
        watch.touch();
        var buffer: [1]u8 = undefined;
        var reader = stream.reader(io, &buffer);
        _ = try reader.interface.takeByte();
    }
};

test "data that leaves slowly counts as progress" {
    const loopback: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var listener = try loopback.listen(io, .{});
    defer listener.deinit(io);
    var serving = try io.concurrent(SlowReader.run, .{&listener});
    defer serving.cancel(io) catch {};
    const stream = try listener.socket.address.connect(auth.internal.cancelSafeIo(io), .{ .mode = .stream });
    defer stream.close(io);
    // Makes the system accept everything at once. Linux does so by itself.
    if (builtin.os.tag.isDarwin()) {
        try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDBUF, &std.mem.toBytes(@as(c_int, SlowReader.total)));
    }
    const data = try gpa.alloc(u8, SlowReader.total);
    defer gpa.free(data);
    @memset(data, 'a');
    var watch: auth.internal.Watch = .{ .io = io, .limit = .fromMilliseconds(750) };
    try try auth.internal.callWatched(&watch, SlowReader.exchange, .{ &watch, stream, data });
}

test "a request is watched until the response begins" {
    const server = try fake.FakeServer.create(gpa, io, null, hang);
    defer server.destroy();
    var client: Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var watch: auth.internal.Watch = .{ .io = io, .limit = .fromSeconds(60) };
    var sending = try io.concurrent(auth.internal.http.send, .{ &client, arena.allocator(), auth.internal.http.Request{
        .method = .POST,
        .url = try server.url("/"),
        .parts = &.{ "a", "b" },
        .watch = &watch,
        .max_response_bytes = 10,
    } });
    while (server.requestCount() == 0) try io.sleep(.fromMilliseconds(1), .awake);
    const during = watch.socket.load(.monotonic);
    try testing.expectError(error.Canceled, sending.cancel(io));
    try testing.expect(during >= 0);
    try testing.expectEqual(-1, watch.socket.load(.monotonic));
}

fn hang(_: ?*anyopaque, _: std.mem.Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
    return .{ .hang = true };
}
