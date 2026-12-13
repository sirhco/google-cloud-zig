const std = @import("std");
const auth = @import("google_cloud_auth");
const fake = @import("fake_server");
const gax = @import("google_cloud_gax");
const pubsub = @import("google_pubsub_v1");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const gpa = testing.allocator;
const io = testing.io;

const alt = "%24alt=json%3Benum-encoding%3Dint";
const topic = "projects/p/topics/t";
const subscription = "projects/p/subscriptions/s";
const snapshot = "projects/p/snapshots/n";
const schema = "projects/p/schemas/c";

fn connect(comptime Client: type, server: *fake.FakeServer) !Client {
    return .init(.{ .gpa = gpa, .io = io, .credentials = auth.anonymous, .endpoint = try server.url("") });
}

/// Gives every request the reply that "context" points to.
fn sameReply(context: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
    const reply: *const fake.Reply = @ptrCast(@alignCast(context.?));
    return reply.*;
}

/// Calls a method, frees what it returns, and checks what the server received.
fn check(
    client: anytype,
    server: *fake.FakeServer,
    comptime method: []const u8,
    request: anytype,
    http_method: std.http.Method,
    target: []const u8,
    body: []const u8,
) !void {
    const index = server.requestCount();
    const result = try @field(@TypeOf(client.*), method)(client, request, .{});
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

test "all 9 publisher methods send the documented request" {
    var reply: fake.Reply = .{};
    const server = try fake.FakeServer.create(gpa, io, &reply, sameReply);
    defer server.destroy();
    var client = try connect(pubsub.Publisher, server);
    defer client.deinit();

    const labels: @FieldType(pubsub.Topic, "labels") = .{ .entries = &.{.{ .key = "k", .value = "v" }} };
    try check(&client, server, "createTopic", pubsub.Topic{ .name = topic, .labels = labels }, .PUT, "/v1/" ++ topic ++ "?" ++ alt, "{\"labels\":{\"k\":\"v\"}}");
    try check(&client, server, "updateTopic", pubsub.UpdateTopicRequest{
        .topic = .{ .name = topic, .labels = labels },
        .update_mask = .{ .paths = &.{"labels"} },
    }, .PATCH, "/v1/" ++ topic ++ "?" ++ alt, "{\"topic\":{\"labels\":{\"k\":\"v\"}},\"updateMask\":\"labels\"}");
    try check(&client, server, "publish", pubsub.PublishRequest{ .topic = topic, .messages = &.{
        .{ .data = "\x00\xff", .attributes = .{ .entries = &.{.{ .key = "k", .value = "v" }} }, .ordering_key = "o" },
        .{ .data = "hi" },
    } }, .POST, "/v1/" ++ topic ++ ":publish?" ++ alt, "{\"messages\":[{\"data\":\"AP8=\",\"attributes\":{\"k\":\"v\"},\"orderingKey\":\"o\"},{\"data\":\"aGk=\"}]}");
    try check(&client, server, "getTopic", pubsub.GetTopicRequest{ .topic = topic }, .GET, "/v1/" ++ topic ++ "?" ++ alt, "");
    try check(&client, server, "listTopics", pubsub.ListTopicsRequest{ .project = "projects/p", .page_size = 2 }, .GET, "/v1/projects/p/topics?pageSize=2&" ++ alt, "");
    try check(&client, server, "listTopicSubscriptions", pubsub.ListTopicSubscriptionsRequest{ .topic = topic }, .GET, "/v1/" ++ topic ++ "/subscriptions?" ++ alt, "");
    try check(&client, server, "listTopicSnapshots", pubsub.ListTopicSnapshotsRequest{ .topic = topic }, .GET, "/v1/" ++ topic ++ "/snapshots?" ++ alt, "");
    try check(&client, server, "deleteTopic", pubsub.DeleteTopicRequest{ .topic = topic }, .DELETE, "/v1/" ++ topic ++ "?" ++ alt, "");
    try check(&client, server, "detachSubscription", pubsub.DetachSubscriptionRequest{ .subscription = subscription }, .POST, "/v1/" ++ subscription ++ ":detach?" ++ alt, "");
    // Google refuses a POST that does not give the length of its body.
    try testing.expectEqualStrings("0", server.request(server.requestCount() - 1).header("content-length").?);
}

test "all 15 subscriber methods send the documented request" {
    var reply: fake.Reply = .{};
    const server = try fake.FakeServer.create(gpa, io, &reply, sameReply);
    defer server.destroy();
    var client = try connect(pubsub.Subscriber, server);
    defer client.deinit();

    try check(&client, server, "createSubscription", pubsub.Subscription{ .name = subscription, .topic = topic, .ack_deadline_seconds = 20 }, .PUT, "/v1/" ++ subscription ++ "?" ++ alt, "{\"topic\":\"" ++ topic ++ "\",\"ackDeadlineSeconds\":20}");
    try check(&client, server, "getSubscription", pubsub.GetSubscriptionRequest{ .subscription = subscription }, .GET, "/v1/" ++ subscription ++ "?" ++ alt, "");
    try check(&client, server, "updateSubscription", pubsub.UpdateSubscriptionRequest{
        .subscription = .{ .name = subscription, .ack_deadline_seconds = 30 },
        .update_mask = .{ .paths = &.{"ack_deadline_seconds"} },
    }, .PATCH, "/v1/" ++ subscription ++ "?" ++ alt, "{\"subscription\":{\"ackDeadlineSeconds\":30},\"updateMask\":\"ackDeadlineSeconds\"}");
    try check(&client, server, "listSubscriptions", pubsub.ListSubscriptionsRequest{ .project = "projects/p" }, .GET, "/v1/projects/p/subscriptions?" ++ alt, "");
    try check(&client, server, "deleteSubscription", pubsub.DeleteSubscriptionRequest{ .subscription = subscription }, .DELETE, "/v1/" ++ subscription ++ "?" ++ alt, "");
    try check(&client, server, "modifyAckDeadline", pubsub.ModifyAckDeadlineRequest{ .subscription = subscription, .ack_ids = &.{"a"}, .ack_deadline_seconds = 60 }, .POST, "/v1/" ++ subscription ++ ":modifyAckDeadline?" ++ alt, "{\"ackIds\":[\"a\"],\"ackDeadlineSeconds\":60}");
    try check(&client, server, "acknowledge", pubsub.AcknowledgeRequest{ .subscription = subscription, .ack_ids = &.{ "a", "b" } }, .POST, "/v1/" ++ subscription ++ ":acknowledge?" ++ alt, "{\"ackIds\":[\"a\",\"b\"]}");
    try check(&client, server, "pull", pubsub.PullRequest{ .subscription = subscription, .max_messages = 10 }, .POST, "/v1/" ++ subscription ++ ":pull?" ++ alt, "{\"maxMessages\":10}");
    try check(&client, server, "modifyPushConfig", pubsub.ModifyPushConfigRequest{ .subscription = subscription, .push_config = .{} }, .POST, "/v1/" ++ subscription ++ ":modifyPushConfig?" ++ alt, "{\"pushConfig\":{}}");
    try check(&client, server, "getSnapshot", pubsub.GetSnapshotRequest{ .snapshot = snapshot }, .GET, "/v1/" ++ snapshot ++ "?" ++ alt, "");
    try check(&client, server, "listSnapshots", pubsub.ListSnapshotsRequest{ .project = "projects/p" }, .GET, "/v1/projects/p/snapshots?" ++ alt, "");
    try check(&client, server, "createSnapshot", pubsub.CreateSnapshotRequest{ .name = snapshot, .subscription = subscription }, .PUT, "/v1/" ++ snapshot ++ "?" ++ alt, "{\"subscription\":\"" ++ subscription ++ "\"}");
    try check(&client, server, "updateSnapshot", pubsub.UpdateSnapshotRequest{
        .snapshot = .{ .name = snapshot, .expire_time = .{ .seconds = 0 } },
        .update_mask = .{ .paths = &.{"expire_time"} },
    }, .PATCH, "/v1/" ++ snapshot ++ "?" ++ alt, "{\"snapshot\":{\"expireTime\":\"1970-01-01T00:00:00Z\"},\"updateMask\":\"expireTime\"}");
    try check(&client, server, "deleteSnapshot", pubsub.DeleteSnapshotRequest{ .snapshot = snapshot }, .DELETE, "/v1/" ++ snapshot ++ "?" ++ alt, "");
    try check(&client, server, "seek", pubsub.SeekRequest{ .subscription = subscription, .target = .{ .snapshot = snapshot } }, .POST, "/v1/" ++ subscription ++ ":seek?" ++ alt, "{\"snapshot\":\"" ++ snapshot ++ "\"}");
}

test "all 10 schema methods send the documented request" {
    var reply: fake.Reply = .{};
    const server = try fake.FakeServer.create(gpa, io, &reply, sameReply);
    defer server.destroy();
    var client = try connect(pubsub.SchemaService, server);
    defer client.deinit();

    const avro: pubsub.Schema = .{ .type = .avro, .definition = "d" };
    try check(&client, server, "createSchema", pubsub.CreateSchemaRequest{ .parent = "projects/p", .schema = avro, .schema_id = "c" }, .POST, "/v1/projects/p/schemas?schemaId=c&" ++ alt, "{\"type\":2,\"definition\":\"d\"}");
    try check(&client, server, "getSchema", pubsub.GetSchemaRequest{ .name = schema, .view = .full }, .GET, "/v1/" ++ schema ++ "?view=2&" ++ alt, "");
    try check(&client, server, "listSchemas", pubsub.ListSchemasRequest{ .parent = "projects/p" }, .GET, "/v1/projects/p/schemas?" ++ alt, "");
    try check(&client, server, "listSchemaRevisions", pubsub.ListSchemaRevisionsRequest{ .name = schema }, .GET, "/v1/" ++ schema ++ ":listRevisions?" ++ alt, "");
    try check(&client, server, "commitSchema", pubsub.CommitSchemaRequest{ .name = schema, .schema = avro }, .POST, "/v1/" ++ schema ++ ":commit?" ++ alt, "{\"schema\":{\"type\":2,\"definition\":\"d\"}}");
    try check(&client, server, "rollbackSchema", pubsub.RollbackSchemaRequest{ .name = schema, .revision_id = "r" }, .POST, "/v1/" ++ schema ++ ":rollback?" ++ alt, "{\"revisionId\":\"r\"}");
    try check(&client, server, "deleteSchemaRevision", pubsub.DeleteSchemaRevisionRequest{ .name = schema ++ "@r" }, .DELETE, "/v1/" ++ schema ++ "%40r:deleteRevision?" ++ alt, "");
    try check(&client, server, "deleteSchema", pubsub.DeleteSchemaRequest{ .name = schema }, .DELETE, "/v1/" ++ schema ++ "?" ++ alt, "");
    try check(&client, server, "validateSchema", pubsub.ValidateSchemaRequest{ .parent = "projects/p", .schema = avro }, .POST, "/v1/projects/p/schemas:validate?" ++ alt, "{\"schema\":{\"type\":2,\"definition\":\"d\"}}");
    try check(&client, server, "validateMessage", pubsub.ValidateMessageRequest{ .parent = "projects/p", .schema_spec = .{ .name = schema }, .message = "hi", .encoding = .json }, .POST, "/v1/projects/p/schemas:validateMessage?" ++ alt, "{\"name\":\"" ++ schema ++ "\",\"message\":\"aGk=\",\"encoding\":1}");
}

test "pulled messages are decoded" {
    var reply: fake.Reply = .{ .body =
        \\{"receivedMessages": [{"ackId": "a", "deliveryAttempt": 2, "message": {
        \\  "data": "AP8=", "attributes": {"k": "v"}, "messageId": "7", "publishTime": "2026-12-13T23:40:49.5Z"}}]}
    };
    const server = try fake.FakeServer.create(gpa, io, &reply, sameReply);
    defer server.destroy();
    var client = try connect(pubsub.Subscriber, server);
    defer client.deinit();

    var pulled = try client.pull(.{ .subscription = subscription, .max_messages = 1 }, .{});
    defer pulled.deinit();
    try testing.expectEqual(1, pulled.value.received_messages.len);
    const received = pulled.value.received_messages[0];
    try testing.expectEqualStrings("a", received.ack_id);
    try testing.expectEqual(2, received.delivery_attempt);
    const message = received.message.?;
    try testing.expectEqualStrings("\x00\xff", message.data);
    try testing.expectEqualStrings("v", message.attributes.get("k").?);
    try testing.expectEqualStrings("7", message.message_id);
    try testing.expectEqual(500_000_000, message.publish_time.?.nanos);
}

test "streaming pulls are left out, and publishing is retried by default" {
    try testing.expect(!@hasDecl(pubsub.Subscriber, "streamingPull"));
    const retry = pubsub.Publisher.methods.publish.retry;
    try testing.expectEqual(5, retry.max_attempts);
    try testing.expect(retry.allows(.deadline_exceeded));
    try testing.expect(!pubsub.Subscriber.methods.acknowledge.retry.allows(.unknown));
}
