const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const fake = @import("fake_server");
const lossy = @import("lossy_allocator");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const gpa = testing.allocator;
const io = testing.io;

const Request = struct { name: []const u8 = "" };
const Reply = struct { name: []const u8 = "" };

const get: gax.Method = .{
    .name = "Get",
    .http_method = .GET,
    .bindings = &.{.{ .path = "/v1/{name=things/*}" }},
    .timeout = .fromSeconds(60),
};
const post: gax.Method = .{
    .name = "Post",
    .http_method = .POST,
    .bindings = &.{.{ .path = "/v1/things", .body = .all }},
    .timeout = .fromSeconds(60),
};
const list: gax.Method = .{
    .name = "List",
    .http_method = .GET,
    .bindings = &.{.{ .path = "/v1/things" }},
    .timeout = .fromSeconds(60),
};
const request: Request = .{ .name = "things/t" };

const fast_retry: gax.RetryPolicy = .{
    .max_attempts = 3,
    .initial_backoff = .fromMilliseconds(1),
    .max_backoff = .fromMilliseconds(2),
    .retryable = &.{.unavailable},
};

/// A server that always gives the same reply, and a transport pointed at it.
const Fixture = struct {
    reply: *fake.Reply,
    server: *fake.FakeServer,
    transport: gax.Transport,
    diagnostics: gax.Diagnostics,

    const Overrides = struct {
        credentials: auth.Credentials = auth.anonymous,
        timeout: ?Io.Duration = null,
        retry: ?gax.RetryPolicy = null,
    };

    fn init(reply: fake.Reply, overrides: Overrides) !Fixture {
        const stored = try gpa.create(fake.Reply);
        errdefer gpa.destroy(stored);
        stored.* = reply;
        const server = try fake.FakeServer.create(gpa, io, stored, sameReply);
        errdefer server.destroy();
        return .{
            .reply = stored,
            .server = server,
            .transport = try .init(.{
                .gpa = gpa,
                .io = io,
                .credentials = overrides.credentials,
                .endpoint = try server.url("/"),
                .timeout = overrides.timeout,
                .retry = overrides.retry,
            }, "https://unused.example.com"),
            .diagnostics = .init(gpa),
        };
    }

    fn deinit(f: *Fixture) void {
        f.diagnostics.deinit();
        f.transport.deinit();
        f.server.destroy();
        gpa.destroy(f.reply);
    }

    fn sameReply(context: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
        const reply: *fake.Reply = @ptrCast(@alignCast(context.?));
        return reply.*;
    }

    fn call(f: *Fixture, options: gax.CallOptions) gax.Error!gax.Response(Reply) {
        var with_diagnostics = options;
        with_diagnostics.diagnostics = &f.diagnostics;
        return f.transport.call(Reply, get, request, with_diagnostics);
    }
};

test "a response owns its memory, and standard headers are sent" {
    var f = try Fixture.init(.{ .body = "{\"name\":\"things/t\",\"future\":1}" }, .{});
    defer f.deinit();
    var response = try f.call(.{});
    defer response.deinit();
    try testing.expectEqualStrings("things/t", response.value.name);
    try testing.expectEqual(1, f.diagnostics.attempts);
    try testing.expectEqual(200, f.diagnostics.http_status);
    const sent = f.server.request(0);
    try testing.expectEqualStrings("/v1/things/t?%24alt=json%3Benum-encoding%3Dint", sent.target);
    try testing.expect(std.mem.startsWith(u8, sent.header("user-agent").?, "google-cloud-zig/0.1.0 zig/"));
    try testing.expectEqualStrings("identity", sent.header("accept-encoding").?);
    try testing.expectEqual(null, sent.header("authorization"));
    try testing.expectEqual(null, sent.header("content-type"));
}

test "a request is sent with the verb of the binding that fits it" {
    var f = try Fixture.init(.{}, .{});
    defer f.deinit();
    const move: gax.Method = comptime .{
        .name = "Move",
        .http_method = .POST,
        .bindings = &.{
            .{ .path = "/v1/{name=things/*}:move", .body = .all },
            .{ .http_method = .GET, .path = "/v1/{name=boxes/*/things/*}:move" },
        },
        .timeout = .fromSeconds(60),
    };
    for ([_][]const u8{ "things/t", "boxes/b/things/t" }, [_]std.http.Method{ .POST, .GET }, 0..) |name, verb, i| {
        var response = try f.transport.call(Reply, move, Request{ .name = name }, .{ .diagnostics = &f.diagnostics });
        defer response.deinit();
        try testing.expectEqual(verb, f.server.request(i).method);
    }
}

test "a response outlives its transport" {
    var f = try Fixture.init(.{ .body = "{\"name\":\"things/t\"}" }, .{});
    var response = response: {
        defer f.deinit();
        break :response try f.call(.{});
    };
    defer response.deinit();
    try testing.expectEqualStrings("things/t", response.value.name);
}

test "failed calls return the canonical error and fill in the diagnostics" {
    var f = try Fixture.init(.{
        .status = .not_found,
        .body = "{\"error\":{\"code\":404,\"message\":\"no such thing\",\"status\":\"NOT_FOUND\",\"details\":[{\"@type\":\"t\",\"reason\":\"R\"}]}}",
    }, .{});
    defer f.deinit();
    try testing.expectError(error.NotFound, f.call(.{}));
    try testing.expectEqual(404, f.diagnostics.http_status);
    try testing.expectEqualStrings("no such thing", f.diagnostics.message);
    try testing.expectEqualStrings("{\"@type\":\"t\",\"reason\":\"R\"}", f.diagnostics.details[0].json);
    try testing.expectEqual(1, f.diagnostics.attempts);
}

test "a response that breaks off is a lost connection, not an invalid response" {
    for ([_]@FieldType(fake.Reply, "framing"){ .chunked, .{ .content_length = 100 } }) |framing| {
        for ([_][]const u8{ "", "{}" }) |piece| {
            var f = try Fixture.init(.{ .pieces = &.{piece}, .framing = framing, .disconnect = true }, .{ .retry = fast_retry });
            defer f.deinit();
            try testing.expectError(error.Unavailable, f.call(.{}));
            try testing.expectEqual(3, f.server.requestCount());
        }
    }
}

test "a response without content ends at once, even without a length" {
    var f = try Fixture.init(.{ .raw = "HTTP/1.1 204 No Content\r\n\r\n" }, .{ .timeout = .fromSeconds(2) });
    defer f.deinit();
    for (0..2) |_| try f.transport.callEmpty(get, request, .{ .diagnostics = &f.diagnostics });
    try testing.expectEqual(204, f.diagnostics.http_status);
}

test "an unmodified response never has a body" {
    var f = try Fixture.init(.{ .raw = "HTTP/1.1 304 Not Modified\r\n\r\n" }, .{ .timeout = .fromSeconds(2) });
    defer f.deinit();
    try testing.expectError(error.Unknown, f.call(.{}));
}

test "a response that is not ProtoJSON is error.InvalidResponse" {
    var f = try Fixture.init(.{ .body = "{\"name\":1}" }, .{});
    defer f.deinit();
    try testing.expectError(error.InvalidResponse, f.call(.{}));
    try testing.expectEqual(200, f.diagnostics.http_status);
}

test "a response of 64 MiB is accepted, and a larger one is error.ResponseTooLarge" {
    const body = try gpa.alloc(u8, 64 * 1024 * 1024 + 1);
    defer gpa.free(body);
    @memset(body, ' ');
    body[0] = '{';
    body[1] = '}';
    var f = try Fixture.init(.{ .body = body[0 .. body.len - 1] }, .{});
    defer f.deinit();
    var response = try f.call(.{});
    response.deinit();
    f.reply.body = body;
    try testing.expectError(error.ResponseTooLarge, f.call(.{}));
    try testing.expectEqual(200, f.diagnostics.http_status);
    try testing.expect(f.diagnostics.message.len > 0);
}

test "a time limit during a token refresh ends the call without sending the RPC" {
    const tokens = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
            if (index > 0) return .{ .hang = true };
            return .{ .body = "{\"access_token\":\"t\",\"expires_in\":200}" };
        }
    }.handle);
    defer tokens.destroy();
    var user = try auth.AuthorizedUser.init(gpa, io, .{
        .client_id = "id",
        .client_secret = "s",
        .refresh_token = "r",
        .token_url = try tokens.url("/token"),
    });
    defer user.deinit();
    var credentials = user.credentials();
    credentials.allows_insecure_endpoint = true;
    var f = try Fixture.init(.{}, .{ .credentials = credentials });
    defer f.deinit();
    var response = try f.call(.{});
    response.deinit();
    try testing.expectError(error.DeadlineExceeded, f.call(.{ .timeout = .fromMilliseconds(200) }));
    try testing.expectEqual(2, tokens.requestCount());
    try testing.expectEqual(1, f.server.requestCount());

    // The first token is still valid, so the next call does without a refresh.
    var recovered = try f.call(.{ .timeout = .fromSeconds(10) });
    recovered.deinit();
    try testing.expectEqual(2, tokens.requestCount());
}

test "an unmatched name is error.InvalidRequest and sends nothing" {
    var f = try Fixture.init(.{}, .{});
    defer f.deinit();
    try testing.expectError(error.InvalidRequest, f.transport.call(Reply, get, Request{ .name = "bad" }, .{ .diagnostics = &f.diagnostics }));
    try testing.expect(std.mem.find(u8, f.diagnostics.message, "name like \"things/*\"") != null);
    try testing.expectEqual(0, f.server.requestCount());
}

test "retries happen only when the policy allows the code, and per-call policies win" {
    var f = try Fixture.init(.{ .status = .service_unavailable }, .{ .retry = fast_retry });
    defer f.deinit();
    try testing.expectError(error.Unavailable, f.call(.{}));
    try testing.expectEqual(3, f.diagnostics.attempts);
    try testing.expectEqual(3, f.server.requestCount());

    try testing.expectError(error.Unavailable, f.call(.{ .retry = .none }));
    try testing.expectEqual(1, f.diagnostics.attempts);

    f.reply.status = .internal_server_error;
    try testing.expectError(error.Internal, f.call(.{}));
    try testing.expectEqual(1, f.diagnostics.attempts);
}

test "a method without a policy is tried once" {
    var f = try Fixture.init(.{ .status = .service_unavailable }, .{});
    defer f.deinit();
    try testing.expectError(error.Unavailable, f.call(.{}));
    try testing.expectEqual(1, f.server.requestCount());
}

test "a retry that would start after the deadline is not attempted" {
    var f = try Fixture.init(.{ .status = .service_unavailable }, .{});
    defer f.deinit();
    var slow = fast_retry;
    slow.initial_backoff = .fromSeconds(1_000_000_000);
    slow.max_backoff = slow.initial_backoff;
    try testing.expectError(error.Unavailable, f.call(.{ .retry = slow }));
    try testing.expectEqual(1, f.diagnostics.attempts);
}

test "a server that never answers gives error.DeadlineExceeded promptly" {
    var f = try Fixture.init(.{ .hang = true }, .{ .timeout = .fromSeconds(60) });
    defer f.deinit();
    const start = Io.Clock.awake.now(io);
    try testing.expectError(error.DeadlineExceeded, f.call(.{ .timeout = .fromMilliseconds(200) }));
    const elapsed = start.durationTo(Io.Clock.awake.now(io));
    try testing.expect(elapsed.toMilliseconds() >= 200);
    try testing.expect(elapsed.toMilliseconds() < 2000);
    try testing.expectEqual(null, f.diagnostics.http_status);
}

test "cancelling the caller stops the request" {
    var f = try Fixture.init(.{ .hang = true }, .{});
    defer f.deinit();
    var future = try io.concurrent(Fixture.call, .{ &f, .{} });
    while (f.server.requestCount() == 0) try io.sleep(.fromMilliseconds(5), .awake);
    try testing.expectError(error.Canceled, future.cancel(io));
    try f.server.disconnected.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
}

test "redirects are not followed" {
    const target = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{};
        }
    }.handle);
    defer target.destroy();
    var f = try Fixture.init(.{
        .status = .found,
        .headers = &.{.{ .name = "Location", .value = try target.url("/stolen") }},
    }, .{});
    defer f.deinit();
    try testing.expectError(error.Unknown, f.call(.{}));
    try testing.expectEqual(302, f.diagnostics.http_status);
    try testing.expectEqual(0, target.requestCount());
}

test "one transport serves 16 concurrent calls" {
    var f = try Fixture.init(.{ .body = "{\"name\":\"n\"}" }, .{});
    defer f.deinit();
    var succeeded: std.atomic.Value(u32) = .init(0);
    var group: Io.Group = .init;
    defer group.cancel(io);
    for (0..16) |_| {
        try group.concurrent(io, struct {
            fn run(transport: *gax.Transport, count: *std.atomic.Value(u32)) Io.Cancelable!void {
                var response = transport.call(Reply, get, request, .{}) catch return;
                defer response.deinit();
                _ = count.fetchAdd(1, .monotonic);
            }
        }.run, .{ &f.transport, &succeeded });
    }
    try group.await(io);
    try testing.expectEqual(16, succeeded.load(.monotonic));
}

/// Serves two pages. The context tells whether the last one has an empty token
/// or none.
fn twoPages(context: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
    if (index == 0) return .{ .body = "{\"things\":[{\"name\":\"a\"}],\"nextPageToken\":\"two\"}" };
    const empty: *const bool = @ptrCast(@alignCast(context.?));
    return .{ .body = if (empty.*) "{\"things\":[{\"name\":\"b\"}],\"nextPageToken\":\"\"}" else "{\"things\":[{\"name\":\"b\"}]}" };
}

test "page tokens may be optional fields, as in Compute Engine" {
    const List = struct { max_results: ?u32 = null, page_token: ?[]const u8 = null };
    const Page = struct { things: []const Reply = &.{}, next_page_token: ?[]const u8 = null };
    for ([_]bool{ false, true }) |empty_token| {
        var empty = empty_token;
        const server = try fake.FakeServer.create(gpa, io, &empty, twoPages);
        defer server.destroy();
        var transport: gax.Transport = try .init(.{
            .gpa = gpa,
            .io = io,
            .credentials = auth.anonymous,
            .endpoint = try server.url(""),
        }, "https://unused.example.com");
        defer transport.deinit();
        var pager: gax.Pager(List, Page, list, "things") = .init(&transport, .{ .max_results = 1 }, .{});
        defer pager.deinit();
        for ([_][]const u8{ "a", "b" }) |name| try testing.expectEqualStrings(name, (try pager.nextItem()).?.name);
        try testing.expectEqual(null, try pager.nextItem());
        try testing.expectEqual(2, server.requestCount());
        const alt = "%24alt=json%3Benum-encoding%3Dint";
        try testing.expectEqualStrings("/v1/things?maxResults=1&" ++ alt, server.request(0).target);
        try testing.expectEqualStrings("/v1/things?maxResults=1&pageToken=two&" ++ alt, server.request(1).target);
    }
}

fn fixedHeaders(_: *anyopaque, _: Allocator, _: ?*auth.Diagnostics) auth.Error![]const std.http.Header {
    return &.{
        .{ .name = "Authorization", .value = "Bearer t" },
        .{ .name = "x-goog-user-project", .value = "quota" },
    };
}

test "credential headers are forwarded" {
    var f = try Fixture.init(.{}, .{ .credentials = .{
        .context = undefined,
        .vtable = &.{ .getHeaders = fixedHeaders },
        .allows_insecure_endpoint = true,
    } });
    defer f.deinit();
    var response = try f.call(.{});
    response.deinit();
    try testing.expectEqualStrings("Bearer t", f.server.request(0).header("authorization").?);
    try testing.expectEqualStrings("quota", f.server.request(0).header("x-goog-user-project").?);
}

fn rejected(_: *anyopaque, _: Allocator, diagnostics: ?*auth.Diagnostics) auth.Error![]const std.http.Header {
    diagnostics.?.set("login expired", .{});
    return error.TokenRefreshRejected;
}

fn unreachableServer(_: *anyopaque, _: Allocator, _: ?*auth.Diagnostics) auth.Error![]const std.http.Header {
    return error.TokenRefreshFailed;
}

test "auth failures become Unauthenticated or Unavailable" {
    var f = try Fixture.init(.{}, .{ .credentials = .{
        .context = undefined,
        .vtable = &.{ .getHeaders = rejected },
        .allows_insecure_endpoint = true,
    } });
    defer f.deinit();
    try testing.expectError(error.Unauthenticated, f.call(.{}));
    try testing.expectEqualStrings("login expired", f.diagnostics.message);
    f.transport.credentials.vtable = &.{ .getHeaders = unreachableServer };
    try testing.expectError(error.Unavailable, f.call(.{}));
    try testing.expectEqual(0, f.server.requestCount());
}

test "http endpoints need credentials that allow them" {
    const secret: auth.Credentials = .{ .context = undefined, .vtable = &.{ .getHeaders = fixedHeaders } };
    const cases = [_]struct { []const u8, auth.Credentials, ?gax.InitError }{
        .{ "http://localhost:1", secret, error.InsecureEndpoint },
        .{ "HTTP://localhost:1", secret, error.InsecureEndpoint },
        .{ "http://localhost:1", auth.anonymous, null },
        .{ "https://example.com/", secret, null },
        .{ "ftp://example.com", secret, error.InvalidEndpoint },
        .{ "example.com", secret, error.InvalidEndpoint },
    };
    for (cases) |case| {
        const options: gax.ClientOptions = .{ .gpa = gpa, .io = io, .credentials = case[1], .endpoint = case[0] };
        if (case[2]) |expected| {
            try testing.expectError(expected, gax.Transport.init(options, "https://unused.example.com"));
        } else {
            var transport = try gax.Transport.init(options, "https://unused.example.com");
            transport.deinit();
        }
    }
}

test "the endpoint's scheme is case-insensitive" {
    var f = try Fixture.init(.{}, .{});
    defer f.deinit();
    var buffer: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&buffer, "HTTP://{s}", .{try f.server.host()});
    var transport: gax.Transport = try .init(.{
        .gpa = gpa,
        .io = io,
        .credentials = auth.anonymous,
        .endpoint = endpoint,
    }, "https://unused.example.com");
    defer transport.deinit();
    var response = try transport.call(Reply, get, request, .{});
    response.deinit();
}

/// Like testing.io, but each network write sends at most 1000 bytes, which
/// sockets and TLS connections may do at any time.
fn shortWrites(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
    var short = operation;
    switch (short) {
        .net_write => |*write| {
            const first = if (write.header.len > 0) write.header else write.data[0];
            if (first.len > 0 and (write.data.len > 1 or write.splat > 0)) {
                write.header = first[0..@min(first.len, 1000)];
                write.data = &.{""};
                write.splat = 1;
            }
        },
        else => {},
    }
    return io.vtable.operate(userdata, short);
}

test "a retry sends the same body as the first attempt" {
    var vtable = io.vtable.*;
    vtable.operate = shortWrites;
    var f = try Fixture.init(.{ .status = .service_unavailable }, .{ .retry = fast_retry });
    defer f.deinit();
    f.transport.http_client.io = .{ .userdata = io.userdata, .vtable = &vtable };

    var name: [8000]u8 = undefined;
    for (&name, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i / 1000));
    try testing.expectError(error.Unavailable, f.transport.call(Reply, post, Request{ .name = &name }, .{}));
    try testing.expectEqual(3, f.server.requestCount());
    for (0..3) |i| try testing.expectEqualStrings("{\"name\":\"" ++ name ++ "\"}", f.server.request(i).body);
}

/// Larger than the socket buffers, so sending it takes several writes.
const large_body_len = 4 * 1024 * 1024;

test "calls recover after the server closes a pooled connection" {
    var f = try Fixture.init(.{ .disconnect = true }, .{});
    defer f.deinit();
    var first = try f.call(.{});
    first.deinit();
    f.reply.disconnect = false;
    // Give the close time to arrive.
    try io.sleep(.fromMilliseconds(50), .awake);

    const name = try gpa.alloc(u8, large_body_len);
    defer gpa.free(name);
    @memset(name, 'a');
    // The call that reuses the dead connection may fail, but only that one.
    if (f.transport.call(Reply, post, Request{ .name = name }, .{})) |response| {
        var stale = response;
        stale.deinit();
    } else |err| try testing.expectEqual(error.Unavailable, err);
    var recovered = try f.transport.call(Reply, post, Request{ .name = name }, .{});
    recovered.deinit();
}

test "an upload that times out does not leave its connection in the pool" {
    // Nothing reads from this server, so the upload blocks.
    const address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var buffer: [64]u8 = undefined;
    var transport: gax.Transport = try .init(.{
        .gpa = gpa,
        .io = io,
        .credentials = auth.anonymous,
        .endpoint = try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()}),
    }, "https://unused.example.com");
    defer transport.deinit();

    const name = try gpa.alloc(u8, large_body_len);
    defer gpa.free(name);
    @memset(name, 'a');
    try testing.expectError(error.DeadlineExceeded, transport.call(Reply, post, Request{ .name = name }, .{ .timeout = .fromMilliseconds(200) }));
    try testing.expectEqual(0, transport.http_client.current.?.client.connection_pool.free_len);
}

test "a time limit holds when the allocator loses cancellations" {
    var threaded: Io.Threaded = .init(lossy.allocator, .{});
    defer threaded.deinit();
    // Connections are accepted by the system, but never answered.
    const address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var rescue = try io.concurrent(lossy.disconnectLate, .{&listener});
    defer rescue.cancel(io);

    var buffer: [64]u8 = undefined;
    var transport: gax.Transport = try .init(.{
        .gpa = lossy.allocator,
        .io = threaded.io(),
        .credentials = auth.anonymous,
        .endpoint = try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()}),
    }, "https://unused.example.com");
    defer transport.deinit();

    // Lets the limit expire at different points of the call.
    for (0..20) |i| {
        const start = Io.Clock.awake.now(io);
        const limit: Io.Duration = .fromMilliseconds(@intCast(1 + 4 * i));
        try testing.expectError(error.DeadlineExceeded, transport.call(Reply, get, request, .{ .timeout = limit }));
        try testing.expect(start.durationTo(Io.Clock.awake.now(io)).toSeconds() < 5);
    }
}

test "a request that could have a body gives its length, even without one" {
    inline for (.{ .POST, .PUT, .PATCH, .GET, .DELETE }) |name| {
        const http_method: std.http.Method = name;
        const method: gax.Method = comptime .{
            .name = "Detach",
            .http_method = http_method,
            .bindings = &.{.{ .path = "/v1/{name=things/*}:detach" }},
            .timeout = .fromSeconds(60),
        };
        var f = try Fixture.init(.{}, .{});
        defer f.deinit();
        var response = try f.transport.call(Reply, method, request, .{});
        response.deinit();
        const sent = f.server.request(0);
        try testing.expectEqual(http_method, sent.method);
        try testing.expectEqualStrings("", sent.body);
        try testing.expectEqual(null, sent.header("content-type"));
        // Google refuses a POST without a length, with HTTP status 411.
        if (http_method.requestHasBody()) {
            try testing.expectEqualStrings("0", sent.header("content-length") orelse "none");
        } else {
            try testing.expectEqual(null, sent.header("content-length"));
        }
    }
}

/// Loses a cancellation that arrives during one chosen operation.
const PausingAllocator = struct {
    /// Counts down to the operation to pause in; null never pauses.
    remaining: ?usize = null,
    paused: Io.Event = .unset,

    fn allocator(p: *PausingAllocator) Allocator {
        return .{ .ptr = p, .vtable = &.{ .alloc = alloc, .resize = Allocator.noResize, .remap = Allocator.noRemap, .free = free } };
    }

    fn step(p: *PausingAllocator) void {
        const remaining = p.remaining orelse return;
        p.remaining = if (remaining > 0) remaining - 1 else null;
        if (remaining > 0) return;
        p.paused.set(io);
        const previous = io.swapCancelProtection(.blocked);
        io.sleep(.fromMilliseconds(100), .awake) catch unreachable;
        _ = io.swapCancelProtection(previous);
        io.checkCancel() catch {};
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        step(@ptrCast(@alignCast(context)));
        return std.heap.page_allocator.rawAlloc(len, alignment, ret_addr);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        step(@ptrCast(@alignCast(context)));
        std.heap.page_allocator.rawFree(memory, alignment, ret_addr);
    }
};

/// Returns early only if a call fails.
fn callRepeatedly(transport: *gax.Transport, diagnostics: *gax.Diagnostics) gax.Error!void {
    for (0..100) |_| {
        var response = try transport.call(Reply, get, request, .{ .retry = fast_retry, .diagnostics = diagnostics });
        response.deinit();
    }
}

test "a cancellation that arrives while diagnostics are written is kept" {
    const Server = struct {
        /// Alternates between "busy", with ever longer messages, and success.
        fn handle(_: ?*anyopaque, arena: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
            if (index % 2 == 1) return .{};
            const message = try arena.alloc(u8, 5000 * (index + 1));
            @memset(message, 'x');
            return .{
                .status = .service_unavailable,
                .body = try std.fmt.allocPrint(arena, "{{\"error\":{{\"message\":\"{s}\",\"details\":[{{\"a\":\"{s}\"}}]}}}}", .{ message, message }),
            };
        }
    };
    for (0..12) |i| {
        const server = try fake.FakeServer.create(gpa, io, null, Server.handle);
        defer server.destroy();
        var transport: gax.Transport = try .init(.{
            // Frees the responses. testing.allocator could lose the cancellation.
            .gpa = std.heap.page_allocator,
            .io = io,
            .credentials = auth.anonymous,
            .endpoint = try server.url(""),
        }, "https://unused.example.com");
        defer transport.deinit();
        var pausing: PausingAllocator = .{};
        var diagnostics: gax.Diagnostics = .init(pausing.allocator());
        defer diagnostics.deinit();
        // Gives the first reset something to free.
        for (0..2) |_| _ = try diagnostics.arena.allocator().alloc(u8, 20_000);

        pausing.remaining = i;
        var task = try io.concurrent(callRepeatedly, .{ &transport, &diagnostics });
        pausing.paused.waitUncancelable(io);
        try testing.expectError(error.Canceled, task.cancel(io));
    }
}
