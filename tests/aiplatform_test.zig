const std = @import("std");
const aiplatform = @import("google_cloud_aiplatform_v1");
const auth = @import("google_cloud_auth");
const fake = @import("fake_server");
const gax = @import("google_cloud_gax");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const gpa = testing.allocator;
const io = testing.io;
const Client = aiplatform.PredictionService;

const alt = "?%24alt=json%3Benum-encoding%3Dint";
const parent = "projects/p/locations/global";
const endpoint = parent ++ "/endpoints/1";
const model = parent ++ "/publishers/google/models/gemini";

fn connect(server: *fake.FakeServer) !Client {
    return .init(.{ .gpa = gpa, .io = io, .credentials = auth.anonymous, .endpoint = try server.url("") });
}

/// Gives every request the reply that "context" points to.
fn sameReply(context: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
    const reply: *const fake.Reply = @ptrCast(@alignCast(context.?));
    return reply.*;
}

/// Calls a method, frees what it returns, and checks what the server received.
fn check(
    client: *Client,
    server: *fake.FakeServer,
    comptime method: []const u8,
    request: anytype,
    target: []const u8,
    body: []const u8,
) !void {
    const index = server.requestCount();
    var result = try @field(Client, method)(client, request, .{});
    result.deinit();
    const sent = server.request(index);
    errdefer std.debug.print("method {s} sent {s}\n", .{ method, sent.target });
    try testing.expectEqual(.POST, sent.method);
    try testing.expectEqualStrings(target, sent.target);
    try testing.expectEqualStrings(body, sent.body);
}

test "all 8 methods send the documented request" {
    var reply: fake.Reply = .{};
    const server = try fake.FakeServer.create(gpa, io, &reply, sameReply);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();

    const instances: []const @import("google_cloud_wkt").Value = &.{.{ .string = "x" }};
    try check(&client, server, "predict", aiplatform.PredictRequest{ .endpoint = endpoint, .instances = instances }, "/v1/" ++ endpoint ++ ":predict" ++ alt, "{\"instances\":[\"x\"]}");
    try check(&client, server, "predict", aiplatform.PredictRequest{ .endpoint = model, .instances = instances }, "/v1/" ++ model ++ ":predict" ++ alt, "{\"instances\":[\"x\"]}");
    try check(&client, server, "explain", aiplatform.ExplainRequest{ .endpoint = endpoint, .deployed_model_id = "2" }, "/v1/" ++ endpoint ++ ":explain" ++ alt, "{\"deployedModelId\":\"2\"}");
    try check(&client, server, "directPredict", aiplatform.DirectPredictRequest{ .endpoint = endpoint }, "/v1/" ++ endpoint ++ ":directPredict" ++ alt, "{}");
    try check(&client, server, "directRawPredict", aiplatform.DirectRawPredictRequest{ .endpoint = endpoint, .method_name = "m", .input = "hi" }, "/v1/" ++ endpoint ++ ":directRawPredict" ++ alt, "{\"methodName\":\"m\",\"input\":\"aGk=\"}");
    try check(&client, server, "generateContent", aiplatform.GenerateContentRequest{
        .model = model,
        .contents = &.{.{ .role = "user", .parts = &.{.{ .data = .{ .text = "hi" } }} }},
        .generation_config = .{ .max_output_tokens = 5 },
    }, "/v1/" ++ model ++ ":generateContent" ++ alt, "{\"contents\":[{\"role\":\"user\",\"parts\":[{\"text\":\"hi\"}]}],\"generationConfig\":{\"maxOutputTokens\":5}}");
    try check(&client, server, "generateContent", aiplatform.GenerateContentRequest{ .model = endpoint }, "/v1/" ++ endpoint ++ ":generateContent" ++ alt, "{}");
    try check(&client, server, "generateContent", aiplatform.GenerateContentRequest{ .model = "publishers/google/models/gemini" }, "/v1/publishers/google/models/gemini:generateContent" ++ alt, "{}");
    try check(&client, server, "embedContent", aiplatform.EmbedContentRequest{ .model = model, .title = "t" }, "/v1/" ++ model ++ ":embedContent" ++ alt, "{\"title\":\"t\"}");

    reply.body = "[{}]";
    try check(&client, server, "serverStreamingPredict", aiplatform.StreamingPredictRequest{ .endpoint = model }, "/v1/" ++ model ++ ":serverStreamingPredict" ++ alt, "{}");
    try check(&client, server, "streamGenerateContent", aiplatform.GenerateContentRequest{
        .model = model,
        .contents = &.{.{ .role = "user", .parts = &.{.{ .data = .{ .text = "hi" } }} }},
    }, "/v1/" ++ model ++ ":streamGenerateContent" ++ alt, "{\"contents\":[{\"role\":\"user\",\"parts\":[{\"text\":\"hi\"}]}]}");
}

test "generated content arrives in pieces" {
    var reply: fake.Reply = .{ .pieces = &.{
        "[{\"candidates\": [{\"content\": {\"role\": \"model\",\"parts\": [{\"text\": \"Hel\"}]}}],\"modelVersion\": \"gemini\"}\n",
        ",\r\n{\"candidates\": [{\"content\": {\"role\": \"model\",\"parts\": [{\"text\": \"lo\"}]},\"finishReason\": 1}]," ++
            "\"usageMetadata\": {\"promptTokenCount\": 3,\"candidatesTokenCount\": 2,\"trafficType\": 1},\"createTime\": \"2026-12-13T21:11:03.149Z\"}\n]",
    } };
    const server = try fake.FakeServer.create(gpa, io, &reply, sameReply);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();

    var stream = try client.streamGenerateContent(.{ .model = model }, .{});
    defer stream.deinit();
    const first = (try stream.next()).?;
    try testing.expectEqualStrings("Hel", first.candidates[0].content.?.parts[0].data.?.text);
    try testing.expectEqual(.finish_reason_unspecified, first.candidates[0].finish_reason);
    const second = (try stream.next()).?;
    try testing.expectEqualStrings("lo", second.candidates[0].content.?.parts[0].data.?.text);
    try testing.expectEqual(.stop, second.candidates[0].finish_reason);
    try testing.expectEqual(2, second.usage_metadata.?.candidates_token_count);
    try testing.expectEqual(null, try stream.next());
}

test "an unknown model fails the call" {
    var reply: fake.Reply = .{ .status = .not_found, .body = "[{\n  \"error\": {\n    \"code\": 404,\n    \"message\": \"no such model\",\n    \"status\": \"NOT_FOUND\"\n  }\n}\n]" };
    const server = try fake.FakeServer.create(gpa, io, &reply, sameReply);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    var diagnostics: gax.Diagnostics = .init(gpa);
    defer diagnostics.deinit();
    try testing.expectError(error.NotFound, client.streamGenerateContent(.{ .model = model }, .{ .diagnostics = &diagnostics }));
    try testing.expectEqualStrings("no such model", diagnostics.message);
}
