const std = @import("std");
const builtin = @import("builtin");
const auth = @import("google_cloud_auth");
const testing = std.testing;
const Io = std.Io;
const io = testing.io;
const IpAddress = Io.net.IpAddress;

fn closeAccepted(listener: *Io.net.Server) void {
    while (true) {
        const stream = listener.accept(io) catch return;
        stream.close(io);
    }
}

const Interrupted = struct {
    address: IpAddress,
    thread: std.c.pthread_t = undefined,
    started: Io.Event = .unset,
    finished: std.atomic.Value(bool) = .init(false),
    /// Set when no more signals will be sent, so the thread may end.
    released: Io.Event = .unset,

    fn run(interrupted: *Interrupted) !void {
        interrupted.thread = std.c.pthread_self();
        interrupted.started.set(io);
        defer interrupted.released.waitUncancelable(io);
        defer interrupted.finished.store(true, .release);
        for (0..100) |_| {
            const stream = try interrupted.address.connect(auth.internal.cancelSafeIo(io), .{ .mode = .stream });
            stream.close(io);
        }
    }
};

test "connections survive signals that arrive while connecting" {
    // Elsewhere std handles these signals itself.
    if (!builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const loopback: IpAddress = try .parse("127.0.0.1", 0);
    var listener = try loopback.listen(io, .{});
    defer listener.deinit(io);
    var accepting = try io.concurrent(closeAccepted, .{&listener});
    defer accepting.cancel(io);

    var interrupted: Interrupted = .{ .address = listener.socket.address };
    var connecting = try io.concurrent(Interrupted.run, .{&interrupted});
    interrupted.started.waitUncancelable(io);
    // Io.Threaded cancels tasks with this signal, and its handler does nothing.
    while (!interrupted.finished.load(.acquire)) _ = std.c.pthread_kill(interrupted.thread, .IO);
    interrupted.released.set(io);
    try connecting.await(io);
}

test "a connection carries data both ways and has a local address" {
    const loopback: IpAddress = try .parse("127.0.0.1", 0);
    var listener = try loopback.listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(auth.internal.cancelSafeIo(io), .{ .mode = .stream });
    defer client.close(io);
    try testing.expect(client.socket.address.getPort() != 0);
    const server = try listener.accept(io);
    defer server.close(io);

    var buffer: [1]u8 = undefined;
    var reader = client.reader(io, &buffer);
    var reading = try io.concurrent(Io.Reader.takeByte, .{&reader.interface});
    defer _ = reading.cancel(io) catch {};
    // The read must wait for the data, so the socket has to block.
    try io.sleep(.fromMilliseconds(20), .awake);
    var writer = server.writer(io, &.{});
    try writer.interface.writeAll("a");
    try testing.expectEqual('a', try reading.await(io));
}

test "a refused connection gives ConnectionRefused" {
    const loopback: IpAddress = try .parse("127.0.0.1", 0);
    var listener = try loopback.listen(io, .{});
    const address = listener.socket.address;
    listener.deinit(io);
    try testing.expectError(error.ConnectionRefused, address.connect(auth.internal.cancelSafeIo(io), .{ .mode = .stream }));
}

fn connectWhileCanceled(address: IpAddress) !void {
    // Taking the request and handing it back leaves it pending for certain.
    if (io.sleep(.fromSeconds(60), .awake)) |_| return error.NotCanceled else |_| io.recancel();
    const stream = address.connect(auth.internal.cancelSafeIo(io), .{ .mode = .stream }) catch |err|
        return testing.expectEqual(error.Canceled, err);
    stream.close(io);
    return error.NotCanceled;
}

test "a pending cancellation stops a connection" {
    const loopback: IpAddress = try .parse("127.0.0.1", 0);
    var listener = try loopback.listen(io, .{});
    defer listener.deinit(io);
    var connecting = try io.concurrent(connectWhileCanceled, .{listener.socket.address});
    try connecting.cancel(io);
}

test "waiting for a connection can be cancelled" {
    if (!builtin.os.tag.isDarwin()) return error.SkipZigTest;
    // A full pipe, like a connection in progress, is not writable.
    var pipe: [2]std.c.fd_t = undefined;
    try testing.expectEqual(0, std.c.pipe(&pipe));
    defer for (pipe) |fd| Io.Threaded.closeFd(fd);
    const nonblocking: u32 = @bitCast(std.c.O{ .ACCMODE = .WRONLY, .NONBLOCK = true });
    try testing.expectEqual(0, std.c.fcntl(pipe[1], std.c.F.SETFL, @as(usize, nonblocking)));
    const chunk: [4096]u8 = @splat(0);
    while (std.c.write(pipe[1], &chunk, chunk.len) > 0) {}

    var waiting = try io.concurrent(auth.internal.waitUntilWritable, .{ io, pipe[1] });
    try io.sleep(.fromMilliseconds(50), .awake);
    const start = Io.Clock.awake.now(io);
    try testing.expectError(error.Canceled, waiting.cancel(io));
    try testing.expect(start.durationTo(Io.Clock.awake.now(io)).toSeconds() < 5);
}
