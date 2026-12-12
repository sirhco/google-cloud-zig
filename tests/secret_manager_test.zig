const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const iam = @import("google_iam_v1");
const secretmanager = @import("google_cloud_secretmanager_v1");
const fake = @import("fake_server");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const gpa = testing.allocator;
const io = testing.io;
const Client = secretmanager.SecretManagerService;

const alt = "%24alt=json%3Benum-encoding%3Dint";

fn connect(server: *fake.FakeServer) !Client {
    return .init(.{ .gpa = gpa, .io = io, .credentials = auth.anonymous, .endpoint = try server.url("") });
}

fn emptyReply(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
    return .{};
}

/// Calls a method, frees the response, and checks what the server received.
fn check(
    client: *Client,
    server: *fake.FakeServer,
    comptime method: []const u8,
    request: anytype,
    http_method: std.http.Method,
    target: []const u8,
    body: []const u8,
) !void {
    const index = server.requestCount();
    const result = try @field(Client, method)(client, request, .{});
    if (@TypeOf(result) != void) {
        var response = result;
        response.deinit();
    }
    const sent = server.request(index);
    errdefer std.debug.print("method {s} sent {s}\n", .{ method, sent.target });
    try testing.expectEqual(http_method, sent.method);
    try testing.expectEqualStrings(target, sent.target);
    try testing.expectEqualStrings(body, sent.body);
    if (body.len > 0) try testing.expectEqualStrings("application/json", sent.header("content-type").?);
}

test "all 17 methods send the documented request" {
    const server = try fake.FakeServer.create(gpa, io, null, emptyReply);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    const secret = "projects/p/secrets/s";
    const version = secret ++ "/versions/1";

    try check(&client, server, "listSecrets", secretmanager.ListSecretsRequest{ .parent = "projects/p", .page_size = 5, .filter = "labels.a=b" }, .GET, "/v1/projects/p/secrets?pageSize=5&filter=labels.a%3Db&" ++ alt, "");
    try check(&client, server, "createSecret", secretmanager.CreateSecretRequest{
        .parent = "projects/p",
        .secret_id = "s",
        .secret = .{ .replication = .{ .replication = .{ .automatic = .{} } }, .expiration = .{ .ttl = .{ .seconds = 60 } } },
    }, .POST, "/v1/projects/p/secrets?secretId=s&" ++ alt, "{\"replication\":{\"automatic\":{}},\"ttl\":\"60s\"}");
    try check(&client, server, "addSecretVersion", secretmanager.AddSecretVersionRequest{
        .parent = secret,
        .payload = .{ .data = "hi", .data_crc32c = 7 },
    }, .POST, "/v1/" ++ secret ++ ":addVersion?" ++ alt, "{\"payload\":{\"data\":\"aGk=\",\"dataCrc32c\":\"7\"}}");
    try check(&client, server, "getSecret", secretmanager.GetSecretRequest{ .name = secret }, .GET, "/v1/" ++ secret ++ "?" ++ alt, "");
    try check(&client, server, "updateSecret", secretmanager.UpdateSecretRequest{
        .secret = .{ .name = secret, .labels = .{ .entries = &.{.{ .key = "a", .value = "b" }} } },
        .update_mask = .{ .paths = &.{ "labels", "topics" } },
    }, .PATCH, "/v1/" ++ secret ++ "?updateMask=labels%2Ctopics&" ++ alt, "{\"name\":\"" ++ secret ++ "\",\"labels\":{\"a\":\"b\"}}");
    try check(&client, server, "deleteSecret", secretmanager.DeleteSecretRequest{ .name = secret, .etag = "\"e\"" }, .DELETE, "/v1/" ++ secret ++ "?etag=%22e%22&" ++ alt, "");
    try check(&client, server, "listSecretVersions", secretmanager.ListSecretVersionsRequest{ .parent = secret }, .GET, "/v1/" ++ secret ++ "/versions?" ++ alt, "");
    try check(&client, server, "getSecretVersion", secretmanager.GetSecretVersionRequest{ .name = secret ++ "/versions/latest" }, .GET, "/v1/" ++ secret ++ "/versions/latest?" ++ alt, "");
    try check(&client, server, "accessSecretVersion", secretmanager.AccessSecretVersionRequest{ .name = version }, .GET, "/v1/" ++ version ++ ":access?" ++ alt, "");
    try check(&client, server, "disableSecretVersion", secretmanager.DisableSecretVersionRequest{ .name = version }, .POST, "/v1/" ++ version ++ ":disable?" ++ alt, "{}");
    try check(&client, server, "enableSecretVersion", secretmanager.EnableSecretVersionRequest{ .name = version, .etag = "e" }, .POST, "/v1/" ++ version ++ ":enable?" ++ alt, "{\"etag\":\"e\"}");
    try check(&client, server, "destroySecretVersion", secretmanager.DestroySecretVersionRequest{ .name = version }, .POST, "/v1/" ++ version ++ ":destroy?" ++ alt, "{}");
    try check(&client, server, "setIamPolicy", iam.SetIamPolicyRequest{
        .resource = secret,
        .policy = .{ .version = 3, .etag = "\x01", .bindings = &.{.{ .role = "roles/viewer", .members = &.{"user:a@example.com"} }} },
    }, .POST, "/v1/" ++ secret ++ ":setIamPolicy?" ++ alt, "{\"policy\":{\"version\":3,\"bindings\":[{\"role\":\"roles/viewer\",\"members\":[\"user:a@example.com\"]}],\"etag\":\"AQ==\"}}");
    try check(&client, server, "getIamPolicy", iam.GetIamPolicyRequest{ .resource = secret, .options = .{ .requested_policy_version = 3 } }, .GET, "/v1/" ++ secret ++ ":getIamPolicy?options.requestedPolicyVersion=3&" ++ alt, "");
    try check(&client, server, "testIamPermissions", iam.TestIamPermissionsRequest{ .resource = secret, .permissions = &.{"secretmanager.secrets.get"} }, .POST, "/v1/" ++ secret ++ ":testIamPermissions?" ++ alt, "{\"permissions\":[\"secretmanager.secrets.get\"]}");
    try check(&client, server, "enableManagedRotation", secretmanager.EnableManagedRotationRequest{
        .parent = secret,
        .credential = .{ .cloud_sql_single_user_credentials = .{ .instance_id = "i", .username = "u" } },
    }, .POST, "/v1/" ++ secret ++ ":enableManagedRotation?" ++ alt, "{\"cloudSqlSingleUserCredentials\":{\"instanceId\":\"i\",\"username\":\"u\"}}");
    try check(&client, server, "rotateSecret", secretmanager.RotateSecretRequest{ .parent = secret }, .POST, "/v1/" ++ secret ++ ":rotateSecret?" ++ alt, "{}");
    try testing.expectEqual(17, server.requestCount());
}

test "regional names use the regional URL" {
    const server = try fake.FakeServer.create(gpa, io, null, emptyReply);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    const name = "projects/p/locations/us-east1/secrets/s";
    try check(&client, server, "getSecret", secretmanager.GetSecretRequest{ .name = name }, .GET, "/v1/" ++ name ++ "?" ++ alt, "");
}

test "responses decode every kind of field" {
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{ .body =
            \\{"name":"projects/1/secrets/s","createTime":"2024-02-29T12:34:56.5Z","labels":{"env":"prod"},
            \\ "replication":{"userManaged":{"replicas":[{"location":"us-east1"}]}},"expireTime":"2030-01-01T00:00:00Z",
            \\ "versionAliases":{"live":"3"},"state":77,"addedLater":true}
            };
        }
    }.handle);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    var response = try client.getSecret(.{ .name = "projects/p/secrets/s" }, .{});
    defer response.deinit();
    const secret = response.value;
    try testing.expectEqualStrings("projects/1/secrets/s", secret.name);
    try testing.expectEqual(1709210096, secret.create_time.?.seconds);
    try testing.expectEqualStrings("prod", secret.labels.get("env").?);
    try testing.expectEqualStrings("us-east1", secret.replication.?.replication.?.user_managed.replicas[0].location);
    try testing.expectEqual(1893456000, secret.expiration.?.expire_time.seconds);
    try testing.expectEqual(3, secret.version_aliases.get("live"));
    try testing.expectEqual(77, @backingInt(secret.state));
}

/// Serves three pages of secrets; the middle one is empty.
fn pages(_: ?*anyopaque, _: Allocator, _: usize, request: fake.Recorded) anyerror!fake.Reply {
    if (std.mem.find(u8, request.target, "pageToken=two") != null) return .{ .body = "{\"nextPageToken\":\"three\"}" };
    if (std.mem.find(u8, request.target, "pageToken=three") != null) return .{ .body = "{\"secrets\":[{\"name\":\"c\"}]}" };
    return .{ .body = "{\"secrets\":[{\"name\":\"a\"},{\"name\":\"b\"}],\"nextPageToken\":\"two\"}" };
}

test "nextItem walks every item across pages" {
    const server = try fake.FakeServer.create(gpa, io, null, pages);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    var pager = client.listSecretsPager(.{ .parent = "projects/p", .page_size = 2 }, .{});
    defer pager.deinit();
    for ([_][]const u8{ "a", "b", "c" }) |name| try testing.expectEqualStrings(name, (try pager.nextItem()).?.name);
    try testing.expectEqual(null, try pager.nextItem());
    try testing.expectEqual(null, try pager.nextItem());
    try testing.expectEqual(3, server.requestCount());
    try testing.expectEqualStrings("/v1/projects/p/secrets?pageSize=2&pageToken=three&" ++ alt, server.request(2).target);
}

test "nextPage returns pages the caller owns" {
    const server = try fake.FakeServer.create(gpa, io, null, pages);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    var pager = client.listSecretsPager(.{ .parent = "projects/p" }, .{});
    defer pager.deinit();
    for ([_]usize{ 2, 0, 1 }) |count| {
        var page = (try pager.nextPage()).?;
        defer page.deinit();
        try testing.expectEqual(count, page.value.secrets.len);
    }
    try testing.expect(try pager.nextPage() == null);
    try testing.expectEqual(3, server.requestCount());
}

/// Like "pages", but the first request for the second page fails.
fn pagesWithOneFailure(context: ?*anyopaque, arena: Allocator, index: usize, request: fake.Recorded) anyerror!fake.Reply {
    if (index == 1) return .{ .status = .service_unavailable };
    return pages(context, arena, index, request);
}

/// Checks that the pager asked for the second page again after it failed.
fn expectSecondPageRepeated(server: *fake.FakeServer) !void {
    try testing.expectEqual(4, server.requestCount());
    const second = "/v1/projects/p/secrets?pageToken=two&" ++ alt;
    try testing.expectEqualStrings(second, server.request(1).target);
    try testing.expectEqualStrings(second, server.request(2).target);
    try testing.expectEqualStrings("/v1/projects/p/secrets?pageToken=three&" ++ alt, server.request(3).target);
}

test "nextItem resumes at the page that failed" {
    const server = try fake.FakeServer.create(gpa, io, null, pagesWithOneFailure);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    var pager = client.listSecretsPager(.{ .parent = "projects/p" }, .{});
    defer pager.deinit();
    for ([_][]const u8{ "a", "b" }) |name| try testing.expectEqualStrings(name, (try pager.nextItem()).?.name);
    try testing.expectError(error.Unavailable, pager.nextItem());
    try testing.expectEqualStrings("c", (try pager.nextItem()).?.name);
    try testing.expectEqual(null, try pager.nextItem());
    try expectSecondPageRepeated(server);
}

test "nextPage resumes at the page that failed" {
    const server = try fake.FakeServer.create(gpa, io, null, pagesWithOneFailure);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    var pager = client.listSecretsPager(.{ .parent = "projects/p" }, .{});
    defer pager.deinit();
    for ([_]?usize{ 2, null, 0, 1 }) |expected| {
        const count = expected orelse {
            try testing.expectError(error.Unavailable, pager.nextPage());
            continue;
        };
        var page = (try pager.nextPage()).?;
        defer page.deinit();
        try testing.expectEqual(count, page.value.secrets.len);
    }
    try testing.expect(try pager.nextPage() == null);
    try expectSecondPageRepeated(server);
}

test "listSecretVersionsPager walks versions" {
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{ .body = "{\"versions\":[{\"name\":\"v1\",\"state\":1}]}" };
        }
    }.handle);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    var pager = client.listSecretVersionsPager(.{ .parent = "projects/p/secrets/s" }, .{});
    defer pager.deinit();
    try testing.expectEqual(.enabled, (try pager.nextItem()).?.state);
    try testing.expectEqual(null, try pager.nextItem());
}

test "every method has a 60 second limit, and only accessSecretVersion retries" {
    const names = @typeInfo(Client.methods).@"struct".decl_names;
    try testing.expectEqual(17, names.len);
    inline for (names) |name| {
        const method: gax.Method = @field(Client.methods, name);
        try testing.expectEqual(60, method.timeout.toSeconds());
        if (comptime std.mem.eql(u8, name, "access_secret_version")) {
            try testing.expectEqual(5, method.retry.max_attempts);
            try testing.expectEqual(2, method.retry.initial_backoff.toSeconds());
            try testing.expectEqual(60, method.retry.max_backoff.toSeconds());
            try testing.expectEqual(2.0, method.retry.multiplier);
            try testing.expectEqualSlices(gax.Code, &.{ .unavailable, .resource_exhausted }, method.retry.retryable);
        } else {
            try testing.expectEqual(1, method.retry.max_attempts);
        }
    }
}

test "against a failing server accessSecretVersion makes 5 attempts and getSecret makes 1" {
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{ .status = .service_unavailable };
        }
    }.handle);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    // The default policy with its waits shortened.
    var retry = Client.methods.access_secret_version.retry;
    retry.initial_backoff = .fromMilliseconds(1);
    retry.max_backoff = .fromMilliseconds(1);
    try testing.expectError(error.Unavailable, client.accessSecretVersion(.{ .name = "projects/p/secrets/s/versions/1" }, .{ .retry = retry }));
    try testing.expectEqual(5, server.requestCount());
    try testing.expectError(error.Unavailable, client.getSecret(.{ .name = "projects/p/secrets/s" }, .{}));
    try testing.expectEqual(6, server.requestCount());
}
