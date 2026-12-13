const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const fake = @import("fake_server");
const wkt = @import("google_cloud_wkt");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const gpa = testing.allocator;
const io = testing.io;

const Request = struct { name: []const u8 = "" };
const Reply = struct { name: []const u8 = "", list: []const i32 = &.{} };
const Stream = gax.Stream(Reply);

const watch: gax.Method = .{
    .name = "Watch",
    .http_method = .POST,
    .bindings = &.{.{ .path = "/v1/{name=things/*}:watch", .body = .all }},
    .timeout = .fromSeconds(60),
};
const request: Request = .{ .name = "things/t" };

const fast_retry: gax.RetryPolicy = .{
    .max_attempts = 3,
    .initial_backoff = .fromMilliseconds(1),
    .max_backoff = .fromMilliseconds(2),
    .retryable = &.{.unavailable},
};

/// A server that gives each request the next reply, and a transport pointed at it.
const Fixture = struct {
    server: *fake.FakeServer,
    transport: gax.Transport,
    diagnostics: gax.Diagnostics,

    /// "replies" must outlive the fixture. The last one is repeated.
    fn init(allocator: Allocator, replies: *const []const fake.Reply) !Fixture {
        const server = try fake.FakeServer.create(gpa, io, @ptrCast(@constCast(replies)), nextReply);
        errdefer server.destroy();
        return .{
            .server = server,
            .transport = try .init(.{
                .gpa = allocator,
                .io = io,
                .credentials = auth.anonymous,
                .endpoint = try server.url(""),
            }, "https://unused.example.com"),
            .diagnostics = .init(gpa),
        };
    }

    fn deinit(f: *Fixture) void {
        f.diagnostics.deinit();
        f.transport.deinit();
        f.server.destroy();
    }

    fn nextReply(context: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
        const replies: *const []const fake.Reply = @ptrCast(@alignCast(context.?));
        return replies.*[@min(index, replies.len - 1)];
    }

    fn start(f: *Fixture, options: gax.CallOptions) gax.Error!Stream {
        var with_diagnostics = options;
        with_diagnostics.diagnostics = &f.diagnostics;
        return .start(&f.transport, watch, request, with_diagnostics);
    }

    fn idleConnections(f: *Fixture) usize {
        return f.transport.http_client.current.?.client.connection_pool.free_len;
    }
};

fn expectNext(stream: *Stream, name: []const u8) !void {
    const reply = try stream.next() orelse return error.TestUnexpectedEnd;
    try testing.expectEqualStrings(name, reply.name);
}

test "yields each response, wherever the stream is cut into pieces" {
    const body =
        \\[{"name": "a", "list": [1, 2]}
        \\,
        \\{"name": "}]\\\"{[\\\\", "future": {"x": [{}]}},{} , {"name":"\/"}]
        \\
    ;
    for ([_]usize{ 1, 2, 3, 7, body.len }) |size| {
        var pieces: std.ArrayList([]const u8) = .empty;
        defer pieces.deinit(gpa);
        var rest: []const u8 = body;
        while (rest.len > 0) {
            const len = @min(size, rest.len);
            try pieces.append(gpa, rest[0..len]);
            rest = rest[len..];
        }
        const replies: []const fake.Reply = &.{.{ .pieces = pieces.items }};
        var f = try Fixture.init(gpa, &replies);
        defer f.deinit();
        {
            var stream = try f.start(.{});
            defer stream.deinit();
            const first = (try stream.next()).?;
            try testing.expectEqualStrings("a", first.name);
            try testing.expectEqualSlices(i32, &.{ 1, 2 }, first.list);
            try expectNext(&stream, "}]\\\"{[\\\\");
            try expectNext(&stream, "");
            try expectNext(&stream, "/");
            try testing.expectEqual(null, try stream.next());
            try testing.expectEqual(null, try stream.next());
        }
        try testing.expectEqual(200, f.diagnostics.http_status);
        // Having been read to its end, the connection can be used again.
        try testing.expectEqual(1, f.idleConnections());
        const sent = f.server.request(0);
        try testing.expectEqualStrings("/v1/things/t:watch?%24alt=json%3Benum-encoding%3Dint", sent.target);
    }
}

test "a stream may have no responses" {
    for ([_][]const u8{ "[]", " [ ]\n", "" }) |body| {
        const replies: []const fake.Reply = &.{.{ .body = body }};
        var f = try Fixture.init(gpa, &replies);
        defer f.deinit();
        var stream = try f.start(.{});
        defer stream.deinit();
        try testing.expectEqual(null, try stream.next());
        try testing.expectEqual(null, try stream.next());
    }
}

test "responses arrive while the stream is open, and deinit closes it" {
    const replies: []const fake.Reply = &.{.{ .pieces = &.{ "[{\"name\":\"a\"}", ",{\"name\":\"b\"}" }, .hang = true }};
    var f = try Fixture.init(gpa, &replies);
    defer f.deinit();
    {
        var stream = try f.start(.{});
        defer stream.deinit();
        try expectNext(&stream, "a");
        try expectNext(&stream, "b");
        try testing.expect(!f.server.disconnected.isSet());
    }
    try f.server.disconnected.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
    try testing.expectEqual(0, f.idleConnections());
}

test "the time limit applies to each wait, not to the stream" {
    // 1.5 seconds in total.
    const pieces: []const []const u8 = &.{ "[{\"name\":\"a\"}", ",{\"name\":\"b\"}", ",{\"name\":\"c\"}", ",{\"name\":\"d\"}", "]" };
    const replies: []const fake.Reply = &.{.{ .pieces = pieces, .pause = .fromMilliseconds(300) }};
    var f = try Fixture.init(gpa, &replies);
    defer f.deinit();
    var stream = try f.start(.{ .timeout = .fromMilliseconds(1200) });
    defer stream.deinit();
    for ([_][]const u8{ "a", "b", "c", "d" }) |name| try expectNext(&stream, name);
    try testing.expectEqual(null, try stream.next());
}

test "waiting too long for a response ends the stream" {
    const replies: []const fake.Reply = &.{.{ .pieces = &.{"[{\"name\":\"a\"},{\"na"}, .hang = true }};
    var f = try Fixture.init(gpa, &replies);
    defer f.deinit();
    var stream = try f.start(.{ .timeout = .fromMilliseconds(500) });
    defer stream.deinit();
    try expectNext(&stream, "a");
    try testing.expectError(error.DeadlineExceeded, stream.next());
    try testing.expect(f.diagnostics.message.len > 0);
    try testing.expectError(error.DeadlineExceeded, stream.next());
}

test "waiting too long for the first response fails the call" {
    const cases = [_]fake.Reply{ .{ .hang = true }, .{ .pieces = &.{}, .hang = true }, .{ .pieces = &.{"[{"}, .hang = true } };
    for (cases) |reply| {
        const replies: []const fake.Reply = &.{reply};
        var f = try Fixture.init(gpa, &replies);
        defer f.deinit();
        try testing.expectError(error.DeadlineExceeded, f.start(.{ .timeout = .fromMilliseconds(200), .retry = fast_retry }));
        try testing.expectEqual(0, f.idleConnections());
    }
}

const not_found =
    \\{"error": {"code": 404, "message": "no such thing", "status": "NOT_FOUND",
    \\  "details": [{"@type": "type.googleapis.com/google.rpc.ErrorInfo", "reason": "GONE"}]}}
;
const unavailable = "{\"error\":{\"code\":503,\"message\":\"busy\",\"status\":\"UNAVAILABLE\"}}";

test "an error response fails the call, as an object or in an array" {
    for ([_][]const u8{ not_found, "[" ++ not_found ++ "\n]\n" }) |body| {
        const replies: []const fake.Reply = &.{.{ .status = .not_found, .body = body }};
        var f = try Fixture.init(gpa, &replies);
        defer f.deinit();
        try testing.expectError(error.NotFound, f.start(.{}));
        try testing.expectEqualStrings("no such thing", f.diagnostics.message);
        try testing.expectEqual(404, f.diagnostics.http_status);
        try testing.expectEqual(1, f.diagnostics.details.len);
    }
}

test "failures before the first response are retried" {
    const replies: []const fake.Reply = &.{
        .{ .status = .service_unavailable, .body = "[" ++ unavailable ++ "]" },
        // The status line was sent before the service failed.
        .{ .body = "[" ++ unavailable ++ "]" },
        .{ .body = "[{\"name\":\"a\"}]" },
    };
    var f = try Fixture.init(gpa, &replies);
    defer f.deinit();
    var stream = try f.start(.{ .retry = fast_retry });
    defer stream.deinit();
    try testing.expectEqual(3, f.diagnostics.attempts);
    try expectNext(&stream, "a");
    try testing.expectEqual(null, try stream.next());
}

test "a failure after the first response ends the stream and is not retried" {
    const replies: []const fake.Reply = &.{.{ .body = "[{\"name\":\"a\"}," ++ unavailable ++ "]" }};
    var f = try Fixture.init(gpa, &replies);
    defer f.deinit();
    var stream = try f.start(.{ .retry = fast_retry });
    defer stream.deinit();
    try expectNext(&stream, "a");
    for (0..2) |_| {
        try testing.expectError(error.Unavailable, stream.next());
        try testing.expectEqualStrings("busy", f.diagnostics.message);
    }
    try testing.expectEqual(1, f.server.requestCount());
}

test "an error without a known status name gives the error for its number" {
    const replies: []const fake.Reply = &.{.{ .body = "[{\"error\":{\"code\":403,\"message\":\"no\"}}]" }};
    var f = try Fixture.init(gpa, &replies);
    defer f.deinit();
    try testing.expectError(error.PermissionDenied, f.start(.{}));
}

test "a response may have a field named error" {
    const Status = struct { code: i32 = 0, message: []const u8 = "" };
    const Plain = struct { @"error": ?Status = null };
    const Chosen = struct { result: ?union(enum) { @"error": Status, text: []const u8 } = null };
    const replies: []const fake.Reply = &.{.{ .body = "[{\"error\":{\"code\":5,\"message\":\"m\"}}," ++ unavailable ++ "]" }};
    var f = try Fixture.init(gpa, &replies);
    defer f.deinit();

    var plain: gax.Stream(Plain) = try .start(&f.transport, watch, request, .{});
    defer plain.deinit();
    try testing.expectEqual(5, (try plain.next()).?.@"error".?.code);
    try testing.expectError(error.Unavailable, plain.next());

    var chosen: gax.Stream(Chosen) = try .start(&f.transport, watch, request, .{});
    defer chosen.deinit();
    try testing.expectEqual(5, (try chosen.next()).?.result.?.@"error".code);
    try testing.expectError(error.Unavailable, chosen.next());
}

test "a connection that breaks is not mistaken for the end" {
    for ([_]@FieldType(fake.Reply, "framing"){ .chunked, .{ .content_length = 100 } }) |framing| {
        errdefer std.debug.print("framing: {t}\n", .{framing});
        for ([_][]const u8{ "", "[", "[{\"na" }) |piece| {
            const replies: []const fake.Reply = &.{.{ .pieces = &.{piece}, .disconnect = true, .framing = framing }};
            var f = try Fixture.init(gpa, &replies);
            defer f.deinit();
            try testing.expectError(error.Unavailable, f.start(.{ .retry = fast_retry }));
            try testing.expectEqual(3, f.server.requestCount());
        }
        for ([_][]const u8{ "[{\"name\":\"a\"}", "[{\"name\":\"a\"},{\"na", "[{\"name\":\"a\"}]" }) |piece| {
            const replies: []const fake.Reply = &.{.{ .pieces = &.{piece}, .disconnect = true, .framing = framing }};
            var f = try Fixture.init(gpa, &replies);
            defer f.deinit();
            var stream = try f.start(.{});
            defer stream.deinit();
            try expectNext(&stream, "a");
            try testing.expectError(error.Unavailable, stream.next());
            try testing.expectError(error.Unavailable, stream.next());
        }
    }
}

test "without a length, only the end of the array ends the stream" {
    for ([_][]const u8{ "", "[" }) |piece| {
        const replies: []const fake.Reply = &.{.{ .pieces = &.{piece}, .disconnect = true, .framing = .close }};
        var f = try Fixture.init(gpa, &replies);
        defer f.deinit();
        try testing.expectError(error.InvalidResponse, f.start(.{}));
    }
    for ([_][]const u8{ "[{\"name\":\"a\"}", "[{\"name\":\"a\"}]" }, [_]bool{ false, true }) |piece, complete| {
        const replies: []const fake.Reply = &.{.{ .pieces = &.{piece}, .disconnect = true, .framing = .close }};
        var f = try Fixture.init(gpa, &replies);
        defer f.deinit();
        var stream = try f.start(.{});
        defer stream.deinit();
        try expectNext(&stream, "a");
        if (complete) {
            try testing.expectEqual(null, try stream.next());
        } else {
            try testing.expectError(error.InvalidResponse, stream.next());
        }
    }
}

test "an error in an unexpected form is still an error" {
    for ([_]struct { []const u8, gax.Error }{
        .{ "{\"error\":\"boom\"}", error.Unknown },
        .{ "{\"error\":{\"status\":14}}", error.Unknown },
        .{ "{\"error\":{\"status\":\"UNAVAILABLE\",\"code\":\"oops\"}}", error.Unavailable },
        .{ "{\"error\":{\"status\":\"NOT_FOUND\",\"details\":[\"text\"]}}", error.NotFound },
        .{ "{\"x\":1, \"error\":{\"status\":\"NOT_FOUND\"}}", error.NotFound },
    }) |case| {
        const text, const expected = case;
        errdefer std.debug.print("text: {s}\n", .{text});
        const body = try std.mem.concat(gpa, u8, &.{ "[{\"name\":\"a\"},", text, "]" });
        defer gpa.free(body);
        const replies: []const fake.Reply = &.{.{ .body = body }};
        var f = try Fixture.init(gpa, &replies);
        defer f.deinit();
        var stream = try f.start(.{});
        defer stream.deinit();
        try expectNext(&stream, "a");
        try testing.expectError(expected, stream.next());
    }
}

test "free-form responses may have a key named error" {
    const replies: []const fake.Reply = &.{.{ .body = "[{\"error\":{\"rate\":1}},{\"error\":\"text\"}," ++ unavailable ++ "]" }};
    var f = try Fixture.init(gpa, &replies);
    defer f.deinit();
    var stream: gax.Stream(wkt.Struct) = try .start(&f.transport, watch, request, .{});
    defer stream.deinit();
    for (0..2) |_| try testing.expect((try stream.next()).?.get("error") != null);
    try testing.expectError(error.Unavailable, stream.next());
}

test "a body that is not an array of objects is invalid" {
    // Each first response is fine.
    for ([_][]const u8{ "", ",", ",]", ",1]", "{}]", "]x", "}]", ",{\"na", ",{\"name\":1}]", ",{]]" }) |rest| {
        errdefer std.debug.print("rest: {s}\n", .{rest});
        const body = try std.mem.concat(gpa, u8, &.{ "[{\"name\":\"a\"}", rest });
        defer gpa.free(body);
        const replies: []const fake.Reply = &.{.{ .body = body }};
        var f = try Fixture.init(gpa, &replies);
        defer f.deinit();
        var stream = try f.start(.{});
        defer stream.deinit();
        try expectNext(&stream, "a");
        try testing.expectError(error.InvalidResponse, stream.next());
        try testing.expect(f.diagnostics.message.len > 0);
        try testing.expectError(error.InvalidResponse, stream.next());
    }
    for ([_][]const u8{ "{\"name\":\"a\"}", "<html>", "[", "[1]", "[,{}]", " [" }) |body| {
        errdefer std.debug.print("body: {s}\n", .{body});
        const replies: []const fake.Reply = &.{.{ .body = body }};
        var f = try Fixture.init(gpa, &replies);
        defer f.deinit();
        try testing.expectError(error.InvalidResponse, f.start(.{ .retry = fast_retry }));
        try testing.expect(f.diagnostics.message.len > 0);
        try testing.expectEqual(1, f.server.requestCount());
    }
}

test "the size limit applies to each response, not to the stream" {
    const large = try gpa.alloc(u8, 40 * 1024 * 1024);
    defer gpa.free(large);
    @memset(large, 'a');
    const replies: []const fake.Reply = &.{.{ .pieces = &.{
        "[{\"name\":\"", large, "\"},{\"name\":\"", large, "\"},{\"name\":\"", large, large, "\"}]",
    } }};
    var f = try Fixture.init(gpa, &replies);
    defer f.deinit();
    var stream = try f.start(.{});
    defer stream.deinit();
    for (0..2) |_| try testing.expectEqual(large.len, (try stream.next()).?.name.len);
    try testing.expectError(error.ResponseTooLarge, stream.next());
    try testing.expectError(error.ResponseTooLarge, stream.next());
}

test "cancelling the caller ends a wait" {
    const replies: []const fake.Reply = &.{.{ .pieces = &.{"[{\"name\":\"a\"}"}, .hang = true }};
    var f = try Fixture.init(gpa, &replies);
    defer f.deinit();
    var stream = try f.start(.{});
    defer stream.deinit();
    try expectNext(&stream, "a");
    var waiting = try io.concurrent(Stream.next, .{&stream});
    try io.sleep(.fromMilliseconds(100), .awake);
    try testing.expectError(error.Canceled, waiting.cancel(io));
}

test "running out of memory leaks nothing" {
    const replies: []const fake.Reply = &.{.{ .body = "[{\"name\":\"a\"},{\"name\":\"b\"}]" }};
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
        if (readAll(failing.allocator(), &replies)) {
            if (!failing.has_induced_failure) break;
        } else |err| if (err != error.OutOfMemory and err != error.Unavailable) return err;
    }
    try testing.expect(fail_index > 5);
}

fn readAll(allocator: Allocator, replies: *const []const fake.Reply) !void {
    var f = try Fixture.init(allocator, replies);
    defer f.deinit();
    var stream = try f.start(.{});
    defer stream.deinit();
    try expectNext(&stream, "a");
    try expectNext(&stream, "b");
    try testing.expectEqual(null, try stream.next());
}
