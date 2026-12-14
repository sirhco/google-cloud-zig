const std = @import("std");
const auth = @import("google_cloud_auth");
const fake = @import("fake_server");
const lossy = @import("lossy_allocator");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const gpa = testing.allocator;
const io = testing.io;

fn alwaysToken(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
    return .{ .body = "{\"access_token\":\"token-1\",\"expires_in\":3600,\"token_type\":\"Bearer\"}" };
}

test "AuthorizedUser exchanges its refresh token and sends bearer headers" {
    const server = try fake.FakeServer.create(gpa, io, null, alwaysToken);
    defer server.destroy();
    var user = try auth.AuthorizedUser.init(gpa, io, .{
        .client_id = "id",
        .client_secret = "s&cret",
        .refresh_token = "r/1",
        .quota_project = "quota",
        .token_url = try server.url("/token"),
    });
    defer user.deinit();
    try testing.expect(!user.credentials().allows_insecure_endpoint);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const headers = try user.credentials().getHeaders(arena.allocator(), null);
    try testing.expectEqual(2, headers.len);
    try testing.expectEqualStrings("Bearer token-1", headers[0].value);
    try testing.expectEqualStrings("x-goog-user-project", headers[1].name);
    try testing.expectEqualStrings("quota", headers[1].value);

    const request = server.request(0);
    try testing.expectEqual(.POST, request.method);
    try testing.expectEqualStrings("application/x-www-form-urlencoded", request.header("content-type").?);
    try testing.expectEqualStrings("grant_type=refresh_token&client_id=id&client_secret=s%26cret&refresh_token=r%2F1", request.body);

    _ = try user.credentials().getHeaders(arena.allocator(), null);
    try testing.expectEqual(1, server.requestCount());
}

fn shortTokenThenDisconnect(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
    return .{ .body = "{\"access_token\":\"token-1\",\"expires_in\":100}", .disconnect = true };
}

test "a refresh succeeds after the server closed the previous connection" {
    const server = try fake.FakeServer.create(gpa, io, null, shortTokenThenDisconnect);
    defer server.destroy();
    var user = try auth.AuthorizedUser.init(gpa, io, .{
        .client_id = "id",
        .client_secret = "s",
        .refresh_token = "r",
        .token_url = try server.url("/token"),
    });
    defer user.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // The token is always close to expiry, so every call refreshes it.
    for (0..3) |_| _ = try user.credentials().getHeaders(arena.allocator(), null);
    try testing.expectEqual(3, server.requestCount());
}

test "token server failures are classified and explained without leaking the body" {
    const cases = [_]struct { fake.Reply, auth.Error, []const u8 }{
        .{
            .{ .status = .bad_request, .body = "{\"error\":\"invalid_grant\",\"error_description\":\"expired\",\"hidden\":\"SECRET\"}" },
            error.TokenRefreshRejected,
            "invalid_grant expired",
        },
        .{ .{ .status = .internal_server_error, .body = "SECRET" }, error.TokenRefreshFailed, "HTTP 500" },
        .{ .{ .body = "{\"SECRET\":1}" }, error.TokenRefreshFailed, "malformed" },
        .{ .{ .body = "{\"access_token\":\"SECRET\\r\\nx-injected: 1\",\"expires_in\":3600}" }, error.TokenRefreshFailed, "malformed" },
        .{ .{ .body = "{\"access_token\":\"\",\"expires_in\":3600}" }, error.TokenRefreshFailed, "malformed" },
    };
    for (cases) |case| {
        var reply = case[0];
        const server = try fake.FakeServer.create(gpa, io, &reply, struct {
            fn handle(context: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
                const r: *fake.Reply = @ptrCast(@alignCast(context.?));
                return r.*;
            }
        }.handle);
        defer server.destroy();
        var user = try auth.AuthorizedUser.init(gpa, io, .{
            .client_id = "id",
            .client_secret = "s",
            .refresh_token = "refresh-1",
            .token_url = try server.url("/token"),
        });
        defer user.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var diagnostics: auth.Diagnostics = .{};
        try testing.expectError(case[1], user.credentials().getHeaders(arena.allocator(), &diagnostics));
        try testing.expect(std.mem.find(u8, diagnostics.message(), case[2]) != null);
        try testing.expect(std.mem.find(u8, diagnostics.message(), "SECRET") == null);
    }
}

test "running out of memory is not mistaken for a failed refresh" {
    const server = try fake.FakeServer.create(gpa, io, null, alwaysToken);
    defer server.destroy();
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var user = try auth.AuthorizedUser.init(gpa, io, .{
            .client_id = "id",
            .client_secret = "s",
            .refresh_token = "r",
            .token_url = try server.url("/token"),
        });
        defer user.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var failing: std.testing.FailingAllocator = .init(arena.allocator(), .{ .fail_index = fail_index });
        const result = user.credentials().getHeaders(failing.allocator(), null);
        if (!failing.has_induced_failure) {
            _ = try result;
            break;
        }
        try testing.expectError(error.OutOfMemory, result);
    }
    try testing.expect(fail_index > 0);
}

/// A token source that counts calls and can be told to fail.
const CountingSource = struct {
    calls: std.atomic.Value(u32) = .init(0),
    fail: bool = false,

    fn source(s: *CountingSource) auth.TokenCache.Source {
        return .{ .context = s, .fetch = fetch };
    }

    fn fetch(context: *anyopaque, arena: Allocator, _: ?*auth.Diagnostics) auth.Error!auth.TokenCache.Token {
        const s: *CountingSource = @ptrCast(@alignCast(context));
        const n = s.calls.fetchAdd(1, .monotonic) + 1;
        try io.sleep(.fromMilliseconds(20), .awake);
        if (s.fail) return error.TokenRefreshFailed;
        return .{ .access_token = try std.fmt.allocPrint(arena, "t{d}", .{n}), .expires_in = 3600 };
    }
};

var fake_now: Io.Timestamp = .zero;

fn readFakeNow(_: Io) Io.Timestamp {
    return fake_now;
}

test "TokenCache reuses, refreshes at the margin, and survives a failed refresh" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    fake_now = .zero;
    var cache: auth.TokenCache = .{ .gpa = gpa, .io = io, .now = readFakeNow };
    defer cache.deinit();
    var source: CountingSource = .{};

    try testing.expectEqualStrings("t1", try cache.get(a, source.source(), null));
    fake_now = fake_now.addDuration(.fromSeconds(3600 - 225));
    try testing.expectEqualStrings("t1", try cache.get(a, source.source(), null));
    fake_now = fake_now.addDuration(.fromSeconds(1));
    try testing.expectEqualStrings("t2", try cache.get(a, source.source(), null));

    source.fail = true;
    fake_now = fake_now.addDuration(.fromSeconds(3600 - 1));
    try testing.expectEqualStrings("t2", try cache.get(a, source.source(), null));
    fake_now = fake_now.addDuration(.fromSeconds(1));
    try testing.expectError(error.TokenRefreshFailed, cache.get(a, source.source(), null));
    try testing.expectEqual(4, source.calls.load(.monotonic));
}

test "TokenCache does not return a token that expired during a failed refresh" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    fake_now = .zero;
    var cache: auth.TokenCache = .{ .gpa = gpa, .io = io, .now = readFakeNow };
    defer cache.deinit();
    var source: CountingSource = .{};
    _ = try cache.get(arena.allocator(), source.source(), null);

    // One second of validity is left when the refresh starts, none when it fails.
    fake_now = fake_now.addDuration(.fromSeconds(3600 - 1));
    var unused: u8 = 0;
    const slow_failure: auth.TokenCache.Source = .{ .context = &unused, .fetch = struct {
        fn fetch(_: *anyopaque, _: Allocator, _: ?*auth.Diagnostics) auth.Error!auth.TokenCache.Token {
            fake_now = fake_now.addDuration(.fromSeconds(30));
            return error.TokenRefreshFailed;
        }
    }.fetch };
    try testing.expectError(error.TokenRefreshFailed, cache.get(arena.allocator(), slow_failure, null));
}

/// Its first token is close to expiry when it arrives. Later requests never end.
const StallingSource = struct {
    calls: std.atomic.Value(u32) = .init(0),
    running: std.atomic.Value(u32) = .init(0),
    stalled: Io.Event = .unset,

    fn source(s: *StallingSource) auth.TokenCache.Source {
        return .{ .context = s, .fetch = fetch };
    }

    fn fetch(context: *anyopaque, _: Allocator, _: ?*auth.Diagnostics) auth.Error!auth.TokenCache.Token {
        const s: *StallingSource = @ptrCast(@alignCast(context));
        if (s.calls.fetchAdd(1, .monotonic) == 0) return .{ .access_token = "t1", .expires_in = 200 };
        _ = s.running.fetchAdd(1, .monotonic);
        defer _ = s.running.fetchSub(1, .monotonic);
        s.stalled.set(io);
        try io.sleep(.fromSeconds(60), .awake);
        return error.TokenRefreshFailed;
    }
};

fn within(ms: i64) Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

test "TokenCache uses the cached token when a refresh stalls, and pauses before the next one" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    fake_now = .zero;
    var cache: auth.TokenCache = .{ .gpa = gpa, .io = io, .now = readFakeNow, .refresh_limit = .fromMilliseconds(200) };
    defer cache.deinit();
    var source: StallingSource = .{};
    _ = try cache.get(a, source.source(), null);

    const limit = within(10_000);
    for ([_]u32{ 2, 2, 3, 3 }, 0..) |expected_calls, i| {
        if (i == 2) fake_now = fake_now.addDuration(auth.TokenCache.retry_pause);
        try testing.expectEqualStrings("t1", try try auth.internal.callWithTimeout(io, limit, auth.TokenCache.get, .{ &cache, a, source.source(), null }));
        try testing.expectEqual(expected_calls, source.calls.load(.monotonic));
        try testing.expectEqual(0, source.running.load(.monotonic));
    }
    // The pause does not outlast the token.
    fake_now = fake_now.addDuration(.fromSeconds(200 - 10));
    try testing.expectError(error.Timeout, auth.internal.callWithTimeout(io, within(500), auth.TokenCache.get, .{ &cache, a, source.source(), null }));
    try testing.expectEqual(4, source.calls.load(.monotonic));
}

test "TokenCache uses the cached token after a caller gave up on a refresh" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    fake_now = .zero;
    var cache: auth.TokenCache = .{ .gpa = gpa, .io = io, .now = readFakeNow, .refresh_limit = .fromSeconds(60) };
    defer cache.deinit();
    var source: StallingSource = .{};
    _ = try cache.get(a, source.source(), null);

    try testing.expectError(error.Timeout, auth.internal.callWithTimeout(io, within(500), auth.TokenCache.get, .{ &cache, a, source.source(), null }));
    try testing.expectEqualStrings("t1", try try auth.internal.callWithTimeout(io, within(10_000), auth.TokenCache.get, .{ &cache, a, source.source(), null }));
    try testing.expectEqual(2, source.calls.load(.monotonic));

    fake_now = fake_now.addDuration(auth.TokenCache.retry_pause);
    source.stalled.reset();
    var future = try io.concurrent(auth.TokenCache.get, .{ &cache, a, source.source(), null });
    defer _ = future.cancel(io) catch {};
    try source.stalled.waitTimeout(io, within(10_000));
    try testing.expectError(error.Canceled, future.cancel(io));
    try testing.expectEqualStrings("t1", try try auth.internal.callWithTimeout(io, within(10_000), auth.TokenCache.get, .{ &cache, a, source.source(), null }));
    try testing.expectEqual(3, source.calls.load(.monotonic));
}

test "TokenCache callers with a valid token do not wait for another caller's refresh" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    fake_now = .zero;
    var cache: auth.TokenCache = .{ .gpa = gpa, .io = io, .now = readFakeNow, .refresh_limit = .fromSeconds(60) };
    defer cache.deinit();
    var source: StallingSource = .{};
    _ = try cache.get(arena.allocator(), source.source(), null);

    var other_arena: std.heap.ArenaAllocator = .init(gpa);
    defer other_arena.deinit();
    var refreshing = try io.concurrent(auth.TokenCache.get, .{ &cache, other_arena.allocator(), source.source(), null });
    defer _ = refreshing.cancel(io) catch {};
    try source.stalled.waitTimeout(io, within(10_000));
    try testing.expectEqualStrings("t1", try try auth.internal.callWithTimeout(io, within(10_000), auth.TokenCache.get, .{ &cache, arena.allocator(), source.source(), null }));
    try testing.expectEqual(2, source.calls.load(.monotonic));
    try testing.expectEqual(1, source.running.load(.monotonic));
}

test "TokenCache does not limit a refresh that has no valid token to fall back on" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    fake_now = .zero;
    // CountingSource takes 20 ms.
    var cache: auth.TokenCache = .{ .gpa = gpa, .io = io, .now = readFakeNow, .refresh_limit = .fromMilliseconds(1) };
    defer cache.deinit();
    var source: CountingSource = .{};
    try testing.expectEqualStrings("t1", try cache.get(arena.allocator(), source.source(), null));
    fake_now = fake_now.addDuration(.fromSeconds(3600));
    try testing.expectEqualStrings("t2", try cache.get(arena.allocator(), source.source(), null));
}

test "TokenCache uses the cached token when a limited refresh cannot be started" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    fake_now = .zero;
    // This Io runs no concurrent tasks.
    var cache: auth.TokenCache = .{ .gpa = gpa, .io = Io.Threaded.global_single_threaded.io(), .now = readFakeNow };
    defer cache.deinit();
    var source: CountingSource = .{};
    _ = try cache.get(arena.allocator(), source.source(), null);
    fake_now = fake_now.addDuration(.fromSeconds(3500));
    try testing.expectEqualStrings("t1", try cache.get(arena.allocator(), source.source(), null));
    try testing.expectEqual(1, source.calls.load(.monotonic));
    fake_now = fake_now.addDuration(.fromSeconds(100));
    try testing.expectEqualStrings("t2", try cache.get(arena.allocator(), source.source(), null));
}

test "TokenCache does not return a new token that expired on the way" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    fake_now = .zero;
    var cache: auth.TokenCache = .{ .gpa = gpa, .io = io, .now = readFakeNow };
    defer cache.deinit();
    var unused: u8 = 0;
    const slow_success: auth.TokenCache.Source = .{ .context = &unused, .fetch = struct {
        fn fetch(_: *anyopaque, _: Allocator, _: ?*auth.Diagnostics) auth.Error!auth.TokenCache.Token {
            fake_now = fake_now.addDuration(.fromSeconds(30));
            return .{ .access_token = "late", .expires_in = 30 };
        }
    }.fetch };
    var diagnostics: auth.Diagnostics = .{};
    try testing.expectError(error.TokenRefreshFailed, cache.get(a, slow_success, &diagnostics));
    try testing.expect(std.mem.find(u8, diagnostics.message(), "already expired") != null);

    var source: CountingSource = .{};
    _ = try cache.get(a, source.source(), null);
    fake_now = fake_now.addDuration(.fromSeconds(3500));
    try testing.expectEqualStrings("t1", try cache.get(a, slow_success, null));
}

test "TokenCache makes one request for 16 concurrent callers" {
    var cache: auth.TokenCache = .{ .gpa = gpa, .io = io };
    defer cache.deinit();
    var source: CountingSource = .{};
    var failures: std.atomic.Value(u32) = .init(0);
    var group: Io.Group = .init;
    defer group.cancel(io);
    for (0..16) |_| {
        try group.concurrent(io, struct {
            fn run(c: *auth.TokenCache, s: *CountingSource, failed: *std.atomic.Value(u32)) Io.Cancelable!void {
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                const token = c.get(arena.allocator(), s.source(), null) catch "";
                if (!std.mem.eql(u8, token, "t1")) _ = failed.fetchAdd(1, .monotonic);
            }
        }.run, .{ &cache, &source, &failures });
    }
    try group.await(io);
    try testing.expectEqual(0, failures.load(.monotonic));
    try testing.expectEqual(1, source.calls.load(.monotonic));
}

test "anonymous credentials send nothing" {
    try testing.expectEqual(0, (try auth.anonymous.getHeaders(gpa, null)).len);
    try testing.expect(auth.anonymous.allows_insecure_endpoint);
}

fn expiringThenHang(_: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
    if (index > 0) return .{ .hang = true };
    return .{ .body = "{\"access_token\":\"token-1\",\"expires_in\":200}" };
}

test "cancelling a refresh is not mistaken for a failed refresh" {
    const server = try fake.FakeServer.create(gpa, io, null, expiringThenHang);
    defer server.destroy();
    var user = try auth.AuthorizedUser.init(gpa, io, .{
        .client_id = "id",
        .client_secret = "s",
        .refresh_token = "r",
        .token_url = try server.url("/token"),
    });
    defer user.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // This token is valid, but close enough to expiry that the next call refreshes it.
    _ = try user.credentials().getHeaders(arena.allocator(), null);
    var future = try io.concurrent(auth.Credentials.getHeaders, .{ user.credentials(), arena.allocator(), null });
    while (server.requestCount() < 2) try io.sleep(.fromMilliseconds(5), .awake);
    try testing.expectError(error.Canceled, future.cancel(io));
}

fn slow(reached_end: *bool) void {
    io.sleep(.fromSeconds(60), .awake) catch return;
    reached_end.* = true;
}

fn quick(value: u32) u32 {
    return value + 1;
}

test "callWithTimeout returns results, and cancels calls that take too long" {
    const limit: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } };
    try testing.expectEqual(42, try auth.internal.callWithTimeout(io, limit, quick, .{41}));
    var reached_end = false;
    const start = Io.Clock.awake.now(io);
    try testing.expectError(error.Timeout, auth.internal.callWithTimeout(io, limit, slow, .{&reached_end}));
    try testing.expect(start.durationTo(Io.Clock.awake.now(io)).toSeconds() < 5);
    try testing.expect(!reached_end);
}

test "token requests can be cancelled when the allocator loses cancellations" {
    var threaded: Io.Threaded = .init(lossy.allocator, .{});
    defer threaded.deinit();
    // Connections are accepted by the system, but never answered.
    const address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var rescue = try io.concurrent(lossy.disconnectLate, .{&listener});
    defer rescue.cancel(io);
    var host_buffer: [64]u8 = undefined;
    const host = try std.fmt.bufPrint(&host_buffer, "127.0.0.1:{d}", .{listener.socket.address.getPort()});
    var url_buffer: [64]u8 = undefined;

    var user = try auth.AuthorizedUser.init(lossy.allocator, threaded.io(), .{
        .client_id = "id",
        .client_secret = "s",
        .refresh_token = "r",
        .token_url = try std.fmt.bufPrint(&url_buffer, "http://{s}/token", .{host}),
    });
    defer user.deinit();
    var metadata = try auth.MetadataServer.init(lossy.allocator, threaded.io(), .{ .host = host });
    defer metadata.deinit();
    var external = try auth.ExternalAccount.init(lossy.allocator, threaded.io(), .{
        .audience = "//iam.googleapis.com/projects/1/locations/global/workloadIdentityPools/p/providers/x",
        .subject_token_type = "urn:ietf:params:oauth:token-type:jwt",
        .subject_token = .{ .source = .{ .url = .{ .url = user.options.token_url } } },
    });
    defer external.deinit();

    for ([_]auth.Credentials{ user.credentials(), metadata.credentials(), external.credentials() }) |credentials| {
        // Lets the limit expire at different points of the request.
        for (0..15) |i| {
            // Does not lose cancellations, so only the credentials' own allocations can.
            var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer arena.deinit();
            const start = Io.Clock.awake.now(io);
            const limit = within(@intCast(1 + 4 * i));
            try testing.expectError(error.Timeout, auth.internal.callWithTimeout(
                auth.internal.cancelSafeIo(threaded.io()),
                limit,
                auth.Credentials.getHeaders,
                .{ credentials, arena.allocator(), null },
            ));
            try testing.expect(start.durationTo(Io.Clock.awake.now(io)).toSeconds() < 5);
        }
    }
}

/// Reads "file" as Io.Dir.readFileAlloc does, with a cancellation pending.
fn readWhileCanceled(safe_io: Io, file: Io.File, buffer: []u8) !void {
    // Taking the request and handing it back leaves it pending for certain.
    if (io.sleep(.fromSeconds(60), .awake)) |_| return error.NotCanceled else |_| io.recancel();
    var fixed: std.heap.FixedBufferAllocator = .init(buffer);
    var reader = file.reader(safe_io, &.{});
    // Asking for the size comes first, then the read, which must be cancelled.
    try testing.expectError(error.ReadFailed, reader.interface.allocRemaining(fixed.allocator(), .unlimited));
    try testing.expectEqual(error.Canceled, reader.err.?);
}

test "cancelSafeIo keeps a cancellation that arrives before a file's size is read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "contents" });
    const file = try tmp.dir.openFile(io, "file", .{});
    defer file.close(io);
    var buffer: [1024]u8 = undefined;
    var future = try io.concurrent(readWhileCanceled, .{ auth.internal.cancelSafeIo(io), file, &buffer });
    try future.cancel(io);
}
