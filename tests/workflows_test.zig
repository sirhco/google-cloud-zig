const std = @import("std");
const auth = @import("google_cloud_auth");
const fake = @import("fake_server");
const workflows = @import("google_cloud_workflows_v1");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const gpa = testing.allocator;
const io = testing.io;
const Client = workflows.Workflows;

const alt = "%24alt=json%3Benum-encoding%3Dint";
const parent = "projects/p/locations/us-east1";
const name = parent ++ "/workflows/w";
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
    var result = try @field(Client, method)(client, request, .{});
    result.deinit();
    const sent = server.request(index);
    errdefer std.debug.print("method {s} sent {s}\n", .{ method, sent.target });
    try testing.expectEqual(http_method, sent.method);
    try testing.expectEqualStrings(target, sent.target);
    try testing.expectEqualStrings(body, sent.body);
}

test "all 6 methods send the documented request" {
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{ .body = "{\"name\":\"" ++ operation_name ++ "\"}" };
        }
    }.handle);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();

    try check(&client, server, "listWorkflows", workflows.ListWorkflowsRequest{ .parent = parent, .page_size = 5, .filter = "a=b" }, .GET, "/v1/" ++ parent ++ "/workflows?pageSize=5&filter=a%3Db&" ++ alt, "");
    try check(&client, server, "getWorkflow", workflows.GetWorkflowRequest{ .name = name, .revision_id = "000001-a4d" }, .GET, "/v1/" ++ name ++ "?revisionId=000001-a4d&" ++ alt, "");
    try check(&client, server, "createWorkflow", workflows.CreateWorkflowRequest{
        .parent = parent,
        .workflow = .{
            .description = "d",
            .source_code = .{ .source_contents = "main:" },
            .call_log_level = .log_none,
        },
        .workflow_id = "w",
    }, .POST, "/v1/" ++ parent ++ "/workflows?workflowId=w&" ++ alt, "{\"description\":\"d\",\"sourceContents\":\"main:\",\"callLogLevel\":3}");
    // The name comes from inside the workflow, which is also the body.
    try check(&client, server, "updateWorkflow", workflows.UpdateWorkflowRequest{
        .workflow = .{ .name = name, .description = "e" },
        .update_mask = .{ .paths = &.{"description"} },
    }, .PATCH, "/v1/" ++ name ++ "?updateMask=description&" ++ alt, "{\"name\":\"" ++ name ++ "\",\"description\":\"e\"}");
    try check(&client, server, "deleteWorkflow", workflows.DeleteWorkflowRequest{ .name = name }, .DELETE, "/v1/" ++ name ++ "?" ++ alt, "");
    try check(&client, server, "listWorkflowRevisions", workflows.ListWorkflowRevisionsRequest{ .name = name, .page_size = 5 }, .GET, "/v1/" ++ name ++ ":listRevisions?pageSize=5&" ++ alt, "");
    try testing.expectEqual(6, server.requestCount());
}

test "both pagers walk workflows across pages" {
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
            if (index % 2 == 0) return .{ .body = "{\"workflows\":[{\"name\":\"a\"}],\"nextPageToken\":\"two\"}" };
            return .{ .body = "{\"workflows\":[{\"name\":\"b\"}]}" };
        }
    }.handle);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();

    var all = client.listWorkflowsPager(.{ .parent = parent }, .{});
    defer all.deinit();
    try testing.expectEqualStrings("a", (try all.nextItem()).?.name);
    try testing.expectEqualStrings("b", (try all.nextItem()).?.name);
    try testing.expectEqual(null, try all.nextItem());
    try testing.expectEqualStrings("/v1/" ++ parent ++ "/workflows?pageToken=two&" ++ alt, server.request(1).target);

    var revisions = client.listWorkflowRevisionsPager(.{ .name = name }, .{});
    defer revisions.deinit();
    try testing.expectEqualStrings("a", (try revisions.nextItem()).?.name);
    try testing.expectEqualStrings("b", (try revisions.nextItem()).?.name);
    try testing.expectEqual(null, try revisions.nextItem());
    try testing.expectEqualStrings("/v1/" ++ name ++ ":listRevisions?pageToken=two&" ++ alt, server.request(3).target);
}

/// A create that finishes at the second check, and a delete that finishes at once.
fn runOperations(_: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
    const type_prefix = "{\"@type\":\"type.googleapis.com/google.cloud.workflows.v1.";
    const start = "{\"name\":\"" ++ operation_name ++ "\",\"metadata\":" ++ type_prefix ++ "OperationMetadata\"," ++
        "\"createTime\":\"2024-02-29T12:34:56Z\",\"target\":\"" ++ name ++ "\",\"verb\":\"create\",\"apiVersion\":\"v1\"}";
    return switch (index) {
        0, 1 => .{ .body = start ++ "}" },
        2 => .{ .body = start ++ ",\"done\":true,\"response\":" ++ type_prefix ++ "Workflow\"," ++
            "\"name\":\"" ++ name ++ "\",\"state\":1,\"revisionId\":\"000001-a4d\",\"sourceContents\":\"main:\"}}" },
        else => .{ .body = "{\"name\":\"" ++ operation_name ++ "\",\"done\":true," ++
            "\"response\":{\"@type\":\"type.googleapis.com/google.protobuf.Empty\"}}" },
    };
}

test "a workflow is created and deleted through operations" {
    const server = try fake.FakeServer.create(gpa, io, null, runOperations);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();

    var created = try client.createWorkflow(.{ .parent = parent, .workflow_id = "w", .workflow = .{} }, .{});
    defer created.deinit();
    try testing.expectEqualStrings(operation_name, created.name);
    try testing.expectEqualStrings("create", created.metadata.?.verb);
    try testing.expectEqual(1709210096, created.metadata.?.create_time.?.seconds);
    try testing.expect(!try created.poll(.{}));

    // Finish waiting through a second object, as another process would.
    var resumed = try client.createWorkflowOperation(created.name);
    defer resumed.deinit();
    var workflow = try resumed.wait(.{});
    defer workflow.deinit();
    try testing.expectEqualStrings(name, workflow.value.name);
    try testing.expectEqual(.active, workflow.value.state);
    try testing.expectEqualStrings("main:", workflow.value.source_code.?.source_contents);
    try testing.expectEqual(.GET, server.request(2).method);
    try testing.expectEqualStrings("/v1/" ++ operation_name ++ "?" ++ alt, server.request(2).target);

    var deleted = try client.deleteWorkflow(.{ .name = name }, .{});
    defer deleted.deinit();
    try deleted.wait(.{});
    try testing.expectEqual(4, server.requestCount());
}

test "an update is continued from its operation's name" {
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{ .body = "{\"name\":\"" ++ operation_name ++ "\",\"done\":true,\"response\":{" ++
                "\"@type\":\"type.googleapis.com/google.cloud.workflows.v1.Workflow\",\"description\":\"e\"}}" };
        }
    }.handle);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();

    var updating = try client.updateWorkflowOperation(operation_name);
    defer updating.deinit();
    var workflow = try updating.wait(.{});
    defer workflow.deinit();
    try testing.expectEqualStrings("e", workflow.value.description);
    try testing.expectEqualStrings("/v1/" ++ operation_name ++ "?" ++ alt, server.request(0).target);
}
