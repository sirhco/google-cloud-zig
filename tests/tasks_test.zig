const std = @import("std");
const auth = @import("google_cloud_auth");
const fake = @import("fake_server");
const gax = @import("google_cloud_gax");
const iam = @import("google_iam_v1");
const tasks = @import("google_cloud_tasks_v2");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const gpa = testing.allocator;
const io = testing.io;
const Client = tasks.CloudTasks;

const alt = "%24alt=json%3Benum-encoding%3Dint";
const parent = "projects/p/locations/us-east1";
const queue = parent ++ "/queues/q";
const name = queue ++ "/tasks/t";
const config = parent ++ "/cmekConfig";
const operation_name = parent ++ "/operations/o";

fn connect(server: *fake.FakeServer) !Client {
    return .init(.{ .gpa = gpa, .io = io, .credentials = auth.anonymous, .endpoint = try server.url("") });
}

/// Calls a method, frees what it returns, and checks what the server received.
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
}

test "all 20 methods send the documented request" {
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{ .body = "{\"name\":\"" ++ operation_name ++ "\"}" };
        }
    }.handle);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();

    try check(&client, server, "listQueues", tasks.ListQueuesRequest{ .parent = parent, .filter = "state: PAUSED" }, .GET, "/v2/" ++ parent ++ "/queues?filter=state%3A%20PAUSED&" ++ alt, "");
    try check(&client, server, "getQueue", tasks.GetQueueRequest{ .name = queue }, .GET, "/v2/" ++ queue ++ "?" ++ alt, "");
    try check(&client, server, "createQueue", tasks.CreateQueueRequest{
        .parent = parent,
        .queue = .{ .name = queue, .rate_limits = .{ .max_dispatches_per_second = 1.5 }, .retry_config = .{ .max_attempts = -1 } },
    }, .POST, "/v2/" ++ parent ++ "/queues?" ++ alt, "{\"name\":\"" ++ queue ++ "\",\"rateLimits\":{\"maxDispatchesPerSecond\":1.5},\"retryConfig\":{\"maxAttempts\":-1}}");
    // The name comes from inside the queue, which is also the body.
    try check(&client, server, "updateQueue", tasks.UpdateQueueRequest{
        .queue = .{ .name = queue, .rate_limits = .{ .max_concurrent_dispatches = 2 } },
        .update_mask = .{ .paths = &.{"rate_limits.max_concurrent_dispatches"} },
    }, .PATCH, "/v2/" ++ queue ++ "?updateMask=rateLimits.maxConcurrentDispatches&" ++ alt, "{\"name\":\"" ++ queue ++ "\",\"rateLimits\":{\"maxConcurrentDispatches\":2}}");
    try check(&client, server, "deleteQueue", tasks.DeleteQueueRequest{ .name = queue }, .DELETE, "/v2/" ++ queue ++ "?" ++ alt, "");
    try check(&client, server, "purgeQueue", tasks.PurgeQueueRequest{ .name = queue }, .POST, "/v2/" ++ queue ++ ":purge?" ++ alt, "{}");
    try check(&client, server, "pauseQueue", tasks.PauseQueueRequest{ .name = queue }, .POST, "/v2/" ++ queue ++ ":pause?" ++ alt, "{}");
    try check(&client, server, "resumeQueue", tasks.ResumeQueueRequest{ .name = queue }, .POST, "/v2/" ++ queue ++ ":resume?" ++ alt, "{}");
    try check(&client, server, "getIamPolicy", iam.GetIamPolicyRequest{ .resource = queue }, .POST, "/v2/" ++ queue ++ ":getIamPolicy?" ++ alt, "{}");
    try check(&client, server, "setIamPolicy", iam.SetIamPolicyRequest{ .resource = queue, .policy = .{ .version = 3 } }, .POST, "/v2/" ++ queue ++ ":setIamPolicy?" ++ alt, "{\"policy\":{\"version\":3}}");
    try check(&client, server, "testIamPermissions", iam.TestIamPermissionsRequest{ .resource = queue, .permissions = &.{"cloudtasks.tasks.create"} }, .POST, "/v2/" ++ queue ++ ":testIamPermissions?" ++ alt, "{\"permissions\":[\"cloudtasks.tasks.create\"]}");
    try check(&client, server, "listTasks", tasks.ListTasksRequest{ .parent = queue, .response_view = .full, .page_size = 5 }, .GET, "/v2/" ++ queue ++ "/tasks?responseView=2&pageSize=5&" ++ alt, "");
    try check(&client, server, "getTask", tasks.GetTaskRequest{ .name = name }, .GET, "/v2/" ++ name ++ "?" ++ alt, "");
    try check(&client, server, "createTask", tasks.CreateTaskRequest{
        .parent = queue,
        .task = .{
            .name = name,
            .message_type = .{ .http_request = .{
                .url = "https://example.com/",
                .http_method = .put,
                .headers = .{ .entries = &.{.{ .key = "X-A", .value = "b" }} },
                .body = "hi",
                .authorization_header = .{ .oidc_token = .{ .service_account_email = "a@example.com" } },
            } },
            .schedule_time = .{ .seconds = 1709210096 },
            .dispatch_deadline = .fromSeconds(30),
        },
    }, .POST, "/v2/" ++ queue ++ "/tasks?" ++ alt, "{\"task\":{\"name\":\"" ++ name ++ "\",\"httpRequest\":{\"url\":\"https://example.com/\",\"httpMethod\":4,\"headers\":{\"X-A\":\"b\"}," ++
        "\"body\":\"aGk=\",\"oidcToken\":{\"serviceAccountEmail\":\"a@example.com\"}},\"scheduleTime\":\"2024-02-29T12:34:56Z\",\"dispatchDeadline\":\"30s\"}}");
    try check(&client, server, "batchCreateTasks", tasks.BatchCreateTasksRequest{
        .parent = queue,
        // Only the outer parent is in the path, so the inner one stays.
        .requests = &.{.{ .parent = queue, .task = .{ .name = name } }},
        .request_id = "r",
    }, .POST, "/v2/" ++ queue ++ "/tasks:batchCreate?" ++ alt, "{\"requests\":[{\"parent\":\"" ++ queue ++ "\",\"task\":{\"name\":\"" ++ name ++ "\"}}],\"requestId\":\"r\"}");
    try check(&client, server, "deleteTask", tasks.DeleteTaskRequest{ .name = name }, .DELETE, "/v2/" ++ name ++ "?" ++ alt, "");
    try check(&client, server, "batchDeleteTasks", tasks.BatchDeleteTasksRequest{ .parent = queue, .names = &.{name} }, .POST, "/v2/" ++ queue ++ "/tasks:batchDelete?" ++ alt, "{\"names\":[\"" ++ name ++ "\"]}");
    try check(&client, server, "runTask", tasks.RunTaskRequest{ .name = name }, .POST, "/v2/" ++ name ++ ":run?" ++ alt, "{}");
    try check(&client, server, "updateCmekConfig", tasks.UpdateCmekConfigRequest{ .cmek_config = .{ .name = config, .kms_key = "k" } }, .PATCH, "/v2/" ++ config ++ "?" ++ alt, "{\"name\":\"" ++ config ++ "\",\"kmsKey\":\"k\"}");
    try check(&client, server, "getCmekConfig", tasks.GetCmekConfigRequest{ .name = config }, .GET, "/v2/" ++ config ++ "?" ++ alt, "");
    try testing.expectEqual(20, server.requestCount());
}

test "a task decodes with its request and last attempt" {
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{ .body =
            \\{"name":"projects/p/locations/us-east1/queues/q/tasks/t","view":2,"dispatchCount":3,
            \\ "httpRequest":{"url":"https://example.com/","httpMethod":1,"headers":{"a":"b"},"body":"aGk="},
            \\ "scheduleTime":"2024-02-29T12:34:56Z","dispatchDeadline":"600s",
            \\ "lastAttempt":{"responseStatus":{"code":14,"message":"HTTP status code 503"}}}
            };
        }
    }.handle);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    var response = try client.getTask(.{ .name = name }, .{});
    defer response.deinit();
    const task = response.value;
    try testing.expectEqualStrings(name, task.name);
    try testing.expectEqual(.full, task.view);
    try testing.expectEqual(3, task.dispatch_count);
    try testing.expectEqual(1709210096, task.schedule_time.?.seconds);
    try testing.expectEqual(600, task.dispatch_deadline.?.seconds);
    const request = task.message_type.?.http_request;
    try testing.expectEqual(.post, request.http_method);
    try testing.expectEqualStrings("b", request.headers.get("a").?);
    try testing.expectEqualStrings("hi", request.body);
    try testing.expectEqual(14, task.last_attempt.?.response_status.?.code);
}

test "both pagers walk items across pages" {
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{ .body = switch (index) {
                0 => "{\"queues\":[{\"name\":\"a\"}],\"nextPageToken\":\"two\"}",
                1 => "{\"queues\":[{\"name\":\"b\"}]}",
                2 => "{\"tasks\":[{\"name\":\"c\"}],\"nextPageToken\":\"three\"}",
                else => "{\"tasks\":[{\"name\":\"d\"}]}",
            } };
        }
    }.handle);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();

    var queues = client.listQueuesPager(.{ .parent = parent }, .{});
    defer queues.deinit();
    for ([_][]const u8{ "a", "b" }) |expected| try testing.expectEqualStrings(expected, (try queues.nextItem()).?.name);
    try testing.expectEqual(null, try queues.nextItem());
    try testing.expectEqualStrings("/v2/" ++ parent ++ "/queues?pageToken=two&" ++ alt, server.request(1).target);

    var all = client.listTasksPager(.{ .parent = queue }, .{});
    defer all.deinit();
    for ([_][]const u8{ "c", "d" }) |expected| try testing.expectEqualStrings(expected, (try all.nextItem()).?.name);
    try testing.expectEqual(null, try all.nextItem());
    try testing.expectEqualStrings("/v2/" ++ queue ++ "/tasks?pageToken=three&" ++ alt, server.request(3).target);
}

/// A batch create that partly fails, then a batch delete that fails completely.
fn runBatches(_: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
    const start = "{\"name\":\"" ++ operation_name ++ "\",\"metadata\":{\"@type\":\"type.googleapis.com/google.cloud.tasks.v2.";
    return .{ .body = switch (index) {
        0 => start ++ "BatchCreateTasksMetadata\",\"state\":1}}",
        1 => start ++ "BatchCreateTasksMetadata\",\"state\":5,\"failedRequests\":{\"0\":{\"code\":6,\"message\":\"exists\"},\"12\":{\"code\":3}}}," ++
            "\"done\":true,\"response\":{\"@type\":\"type.googleapis.com/google.cloud.tasks.v2.BatchCreateTasksResponse\",\"tasks\":[{\"name\":\"" ++ name ++ "\"}]}}",
        2 => start ++ "BatchDeleteTasksMetadata\",\"state\":1}}",
        else => start ++ "BatchDeleteTasksMetadata\",\"state\":3,\"failedRequests\":{\"0\":{\"code\":7}}}," ++
            "\"done\":true,\"error\":{\"code\":10,\"message\":\"None of the requests succeeded\"}}",
    } };
}

test "batches report each failed request by its index" {
    const server = try fake.FakeServer.create(gpa, io, null, runBatches);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();

    var creating = try client.batchCreateTasks(.{ .parent = queue, .requests = &.{.{ .parent = queue }} }, .{});
    defer creating.deinit();
    try testing.expectEqual(.running, creating.metadata.?.state);
    try testing.expectEqual(0, creating.metadata.?.failed_requests.entries.len);
    var created = try creating.wait(.{ .initial_interval = .fromMilliseconds(1) });
    defer created.deinit();
    try testing.expectEqual(1, created.value.tasks.len);
    try testing.expectEqualStrings(name, created.value.tasks[0].name);
    const progress = creating.metadata.?;
    try testing.expectEqual(.partially_succeeded, progress.state);
    try testing.expectEqualStrings("exists", progress.failed_requests.get(0).?.message);
    try testing.expectEqual(3, progress.failed_requests.get(12).?.code);
    try testing.expectEqual(null, progress.failed_requests.get(1));
    try testing.expectEqualStrings("/v2/" ++ operation_name ++ "?" ++ alt, server.request(1).target);

    // If every request fails, so does the operation, but the details remain.
    var deleting = try client.batchDeleteTasks(.{ .parent = queue, .names = &.{name} }, .{});
    defer deleting.deinit();
    try testing.expectError(error.Aborted, deleting.wait(.{ .initial_interval = .fromMilliseconds(1) }));
    try testing.expectEqual(7, deleting.metadata.?.failed_requests.get(0).?.code);
}

test "methods retry by default only where the service config says so" {
    const retried = [_][]const u8{ "list_queues", "get_queue", "delete_queue", "get_iam_policy", "test_iam_permissions", "list_tasks", "get_task", "delete_task" };
    const names = @typeInfo(Client.methods).@"struct".decl_names;
    try testing.expectEqual(21, names.len); // The 20 methods, and the check on operations.
    var retrying: usize = 0;
    inline for (names) |method_name| {
        if (comptime std.mem.eql(u8, method_name, "get_operation")) continue;
        errdefer std.debug.print("method: {s}\n", .{method_name});
        const method: gax.Method = @field(Client.methods, method_name);
        // The service config does not mention the batch methods, so they have the generator's default.
        const batch = std.mem.startsWith(u8, method_name, "batch_");
        try testing.expectEqual(@as(i64, if (batch) 60 else 20), method.timeout.toSeconds());
        const retries = for (retried) |other| {
            if (std.mem.eql(u8, method_name, other)) break true;
        } else false;
        if (retries) {
            retrying += 1;
            try testing.expectEqual(5, method.retry.max_attempts);
            try testing.expectEqual(100, method.retry.initial_backoff.toMilliseconds());
            try testing.expectEqual(10, method.retry.max_backoff.toSeconds());
            try testing.expectEqual(1.3, method.retry.multiplier);
            try testing.expectEqualSlices(gax.Code, &.{ .deadline_exceeded, .unavailable }, method.retry.retryable);
        } else {
            try testing.expectEqual(1, method.retry.max_attempts);
        }
    }
    try testing.expectEqual(retried.len, retrying);
}
