//! Methods that send or return data other than JSON.

const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const wkt = @import("google_cloud_wkt");
const healthcare = @import("google_cloud_healthcare_v1");
const aiplatform = @import("google_cloud_aiplatform_v1");
const fake = @import("fake_server");
const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;

const store = "projects/p/locations/l/datasets/d/fhirStores/f";
const patient = store ++ "/fhir/Patient/1";
const model = "projects/p/locations/l/publishers/x/models/m";

const Script = struct {
    replies: []const fake.Reply,

    fn serve(script: *Script) !*fake.FakeServer {
        return fake.FakeServer.create(gpa, io, script, next);
    }

    fn next(context: ?*anyopaque, _: std.mem.Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
        const script: *Script = @ptrCast(@alignCast(context));
        return script.replies[@min(index, script.replies.len - 1)];
    }
};

fn clientOf(comptime Client: type, server: *fake.FakeServer) !Client {
    return .init(.{ .gpa = gpa, .io = io, .credentials = auth.anonymous, .endpoint = try server.url("") });
}

test "a raw response keeps its data, type and headers, and outlives the client" {
    const data = "{\"id\": \"1\",  \"big\": 1.10}\x00\xff";
    var script: Script = .{
        .replies = &.{.{
            .body = data,
            .headers = &.{
                .{ .name = "Content-Type", .value = "application/fhir+json;charset=utf-8" },
                .{ .name = "ETag", .value = "W/\"v1\"" },
                // Not decoded, and not an error although std does not know it.
                .{ .name = "Content-Encoding", .value = "br" },
            },
        }},
    };
    const server = try script.serve();
    defer server.destroy();
    var response = response: {
        var client = try clientOf(healthcare.CloudHealthcare, server);
        defer client.deinit();
        break :response try client.projectsLocationsDatasetsFhirStoresFhirRead(.{ .name = patient }, .{});
    };
    defer response.deinit();
    try testing.expectEqualStrings(data, response.data);
    try testing.expectEqualStrings("application/fhir+json;charset=utf-8", response.content_type);
    try testing.expectEqual(200, response.http_status);
    try testing.expectEqualStrings("W/\"v1\"", response.header("etag").?);
    try testing.expectEqualStrings("br", response.header("content-encoding").?);
    try testing.expectEqual(null, response.header("location"));
    // Parameters about JSON could change what the service returns.
    try testing.expectEqualStrings("/v1/" ++ patient, server.request(0).target);
}

test "a raw request sends its data as it is, also when it is repeated" {
    const data = "\x00\x01 not JSON \xff";
    var script: Script = .{ .replies = &.{ .{ .status = .service_unavailable }, .{ .status = .created, .body = "ok" } } };
    const server = try script.serve();
    defer server.destroy();
    var client = try clientOf(healthcare.CloudHealthcare, server);
    defer client.deinit();
    var response = try client.projectsLocationsDatasetsFhirStoresFhirCreate(.{
        .parent = store,
        .type = "Patient",
        .body = .{ .content_type = "application/fhir+json", .data = data },
    }, .{ .retry = .{ .max_attempts = 2, .initial_backoff = .fromMilliseconds(1), .retryable = &.{.unavailable} } });
    defer response.deinit();
    try testing.expectEqual(201, response.http_status);
    try testing.expectEqualStrings("", response.content_type);
    for (0..2) |i| {
        const sent = server.request(i);
        try testing.expectEqual(.POST, sent.method);
        try testing.expectEqualStrings("/v1/" ++ store ++ "/fhir/Patient", sent.target);
        try testing.expectEqualStrings("application/fhir+json", sent.header("content-type").?);
        try testing.expectEqualStrings(data, sent.body);
    }
}

test "a raw request needs data of a stated type" {
    var script: Script = .{ .replies = &.{.{}} };
    const server = try script.serve();
    defer server.destroy();
    var client = try clientOf(healthcare.CloudHealthcare, server);
    defer client.deinit();
    var diagnostics: gax.Diagnostics = .init(gpa);
    defer diagnostics.deinit();
    for ([_]struct { ?wkt.HttpBody, []const u8 }{
        .{ null, "field body is not set" },
        .{ .{ .data = "x" }, "the content_type of body is missing or malformed" },
        .{ .{ .content_type = "a/b\r\nx: y", .data = "x" }, "the content_type of body is missing or malformed" },
    }) |case| {
        const body, const message = case;
        try testing.expectError(error.InvalidRequest, client.projectsLocationsDatasetsFhirStoresFhirExecuteBundle(.{ .parent = store, .body = body }, .{ .diagnostics = &diagnostics }));
        try testing.expectEqualStrings(message, diagnostics.message);
    }
    try testing.expectEqual(0, server.requestCount());
}

test "an error in a form of the service's own becomes the message" {
    const outcome = "{\"resourceType\":\"OperationOutcome\",\"issue\":[{\"code\":\"not-found\"}]}";
    var script: Script = .{ .replies = &.{
        .{ .status = .not_found, .body = outcome },
        .{ .status = .forbidden, .body = "{\"error\":{\"code\":403,\"message\":\"no\",\"status\":\"PERMISSION_DENIED\"}}" },
        .{ .status = .bad_request, .body = "\xff" },
    } };
    const server = try script.serve();
    defer server.destroy();
    var client = try clientOf(healthcare.CloudHealthcare, server);
    defer client.deinit();
    var diagnostics: gax.Diagnostics = .init(gpa);
    defer diagnostics.deinit();
    for ([_]struct { gax.Error, []const u8 }{
        .{ error.NotFound, outcome },
        .{ error.PermissionDenied, "no" },
        .{ error.InvalidArgument, "" },
    }) |case| {
        const expected, const message = case;
        try testing.expectError(expected, client.projectsLocationsDatasetsFhirStoresFhirRead(.{ .name = patient }, .{ .diagnostics = &diagnostics }));
        try testing.expectEqualStrings(message, diagnostics.message);
    }
}

test "a call can have headers and parameters of its own" {
    var script: Script = .{ .replies = &.{ .{ .body = "[]" }, .{} } };
    const server = try script.serve();
    defer server.destroy();
    var client = try clientOf(healthcare.CloudHealthcare, server);
    defer client.deinit();
    var found = try client.projectsLocationsDatasetsDicomStoresSearchForStudies(
        .{ .parent = "projects/p/locations/l/datasets/d/dicomStores/s", .dicom_web_path = "studies" },
        .{
            .headers = &.{.{ .name = "Accept", .value = "application/dicom+json" }},
            .query = &.{ .{ .name = "PatientName", .value = "A&B ü" }, .{ .name = "limit", .value = "5" } },
        },
    );
    found.deinit();
    try testing.expectEqualStrings("/v1/projects/p/locations/l/datasets/d/dicomStores/s/dicomWeb/studies?PatientName=A%26B%20%C3%BC&limit=5", server.request(0).target);
    try testing.expectEqualStrings("application/dicom+json", server.request(0).header("accept").?);

    // Any method takes them.
    var dataset = try client.projectsLocationsDatasetsGet(.{ .name = "projects/p/locations/l/datasets/d" }, .{
        .headers = &.{.{ .name = "x-goog-user-project", .value = "q" }},
        .query = &.{.{ .name = "a", .value = "b" }},
    });
    dataset.deinit();
    try testing.expectEqualStrings("/v1/projects/p/locations/l/datasets/d?prettyPrint=false&a=b", server.request(1).target);
    try testing.expectEqualStrings("q", server.request(1).header("x-goog-user-project").?);

    var diagnostics: gax.Diagnostics = .init(gpa);
    defer diagnostics.deinit();
    for ([_]std.http.Header{
        .{ .name = "", .value = "x" },
        .{ .name = "a b", .value = "x" },
        .{ .name = "a", .value = "x\r\nb: c" },
        .{ .name = "Authorization", .value = "Bearer x" },
        .{ .name = "content-length", .value = "1" },
        .{ .name = "Content-Type", .value = "a/b" },
        .{ .name = "host", .value = "x" },
    }) |header| {
        try testing.expectError(error.InvalidRequest, client.projectsLocationsDatasetsFhirStoresFhirRead(.{ .name = patient }, .{ .headers = &.{header}, .diagnostics = &diagnostics }));
        try testing.expect(std.mem.startsWith(u8, diagnostics.message, "CallOptions.headers"));
    }
    try testing.expectEqual(2, server.requestCount());
}

test "a raw stream gives the data as it arrives" {
    const pieces: []const []const u8 = &.{ "event: a\n", "data: {\"x\":\n\n", "\xff]" };
    const typed: []const std.http.Header = &.{.{ .name = "Content-Type", .value = "text/event-stream" }};
    var script: Script = .{ .replies = &.{
        .{ .pieces = pieces, .pause = .fromMilliseconds(20), .headers = typed },
        .{ .body = "" },
        .{ .pieces = pieces[0..1], .hang = true },
        .{ .pieces = pieces[0..1], .disconnect = true },
        .{ .status = .too_many_requests, .body = "{\"type\":\"error\"}" },
    } };
    const server = try script.serve();
    defer server.destroy();
    var client = try clientOf(aiplatform.PredictionService, server);
    defer client.deinit();
    const request: aiplatform.StreamRawPredictRequest = .{
        .endpoint = model,
        .http_body = .{ .content_type = "application/json", .data = "{ \"stream\": true }" },
    };
    {
        var stream = try client.streamRawPredict(request, .{});
        defer stream.deinit();
        try testing.expectEqualStrings("text/event-stream", stream.contentType());
        var all: std.ArrayList(u8) = .empty;
        defer all.deinit(gpa);
        while (try stream.next()) |piece| {
            try testing.expect(piece.len > 0);
            try all.appendSlice(gpa, piece);
        }
        try testing.expectEqualStrings("event: a\ndata: {\"x\":\n\n\xff]", all.items);
        try testing.expectEqual(null, try stream.next());
    }
    try testing.expectEqualStrings("/v1/" ++ model ++ ":streamRawPredict", server.request(0).target);
    try testing.expectEqualStrings("{ \"stream\": true }", server.request(0).body);
    {
        var empty = try client.streamRawPredict(request, .{});
        defer empty.deinit();
        try testing.expectEqual(null, try empty.next());
    }
    {
        // The first piece does not wait for the second one.
        var stalled = try client.streamRawPredict(request, .{ .timeout = .fromMilliseconds(500) });
        defer stalled.deinit();
        try testing.expectEqualStrings(pieces[0], (try stalled.next()).?);
        try testing.expectError(error.DeadlineExceeded, stalled.next());
        try testing.expectError(error.DeadlineExceeded, stalled.next());
    }
    {
        // Data that breaks off does not look complete.
        var broken = try client.streamRawPredict(request, .{});
        defer broken.deinit();
        try testing.expectEqualStrings(pieces[0], (try broken.next()).?);
        try testing.expectError(error.Unavailable, broken.next());
    }
    var diagnostics: gax.Diagnostics = .init(gpa);
    defer diagnostics.deinit();
    try testing.expectError(error.ResourceExhausted, client.streamRawPredict(request, .{ .diagnostics = &diagnostics }));
    try testing.expectEqualStrings("{\"type\":\"error\"}", diagnostics.message);
}

test "data of unknown length does not look complete when the connection closes" {
    var script: Script = .{ .replies = &.{.{ .pieces = &.{"half"}, .framing = .close, .disconnect = true }} };
    const server = try script.serve();
    defer server.destroy();
    var client = try clientOf(aiplatform.PredictionService, server);
    defer client.deinit();
    const body: wkt.HttpBody = .{ .content_type = "a/b" };
    var diagnostics: gax.Diagnostics = .init(gpa);
    defer diagnostics.deinit();
    try testing.expectError(error.Unavailable, client.rawPredict(.{ .endpoint = model, .http_body = body }, .{ .diagnostics = &diagnostics }));
    try testing.expectEqualStrings("the connection closed, and the service had not said where the data ends", diagnostics.message);
    var stream = try client.streamRawPredict(.{ .endpoint = model, .http_body = body }, .{});
    defer stream.deinit();
    try testing.expectEqualStrings("half", (try stream.next()).?);
    try testing.expectError(error.Unavailable, stream.next());
}

fn quotaHeaders(_: *anyopaque, arena: std.mem.Allocator, _: ?*auth.Diagnostics) auth.Error![]const std.http.Header {
    return arena.dupe(std.http.Header, &.{
        .{ .name = "authorization", .value = "Bearer t" },
        .{ .name = "x-goog-user-project", .value = "from-credentials" },
    });
}

test "a header of the call replaces the one from the credentials" {
    var script: Script = .{ .replies = &.{.{}} };
    const server = try script.serve();
    defer server.destroy();
    var client = try clientOf(healthcare.CloudHealthcare, server);
    defer client.deinit();
    var context: u8 = 0;
    client.transport.credentials = .{ .context = &context, .vtable = &.{ .getHeaders = quotaHeaders } };
    for ([_][]const std.http.Header{ &.{}, &.{.{ .name = "X-Goog-User-Project", .value = "mine" }} }) |headers| {
        var dataset = try client.projectsLocationsDatasetsGet(.{ .name = "projects/p/locations/l/datasets/d" }, .{ .headers = headers });
        dataset.deinit();
    }
    for ([_][]const u8{ "from-credentials", "mine" }, 0..) |expected, i| {
        const sent = server.request(i);
        try testing.expectEqualStrings("Bearer t", sent.header("authorization").?);
        var count: usize = 0;
        for (sent.headers) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, "x-goog-user-project")) continue;
            count += 1;
            try testing.expectEqualStrings(expected, header.value);
        }
        try testing.expectEqual(1, count);
    }
}

test "other fields beside raw data go into the address, and the reply may be JSON" {
    const cloudbuild = @import("google_devtools_cloudbuild_v1");
    var script: Script = .{ .replies = &.{.{}} };
    const server = try script.serve();
    defer server.destroy();
    var client = try clientOf(cloudbuild.CloudBuild, server);
    defer client.deinit();
    var received = try client.receiveTriggerWebhook(.{
        .project_id = "p",
        .trigger = "t",
        .secret = "s/1",
        .body = .{ .content_type = "text/plain", .data = "hi" },
    }, .{});
    received.deinit();
    try testing.expectEqualStrings("/v1/projects/p/triggers/t:webhook?secret=s%2F1&%24alt=json%3Benum-encoding%3Dint", server.request(0).target);
    try testing.expectEqualStrings("hi", server.request(0).body);
}

test "raw calls survive running out of memory" {
    const Case = struct {
        fn call(allocator: std.mem.Allocator, endpoint: []const u8) !void {
            var client: healthcare.CloudHealthcare = try .init(.{ .gpa = allocator, .io = io, .credentials = auth.anonymous, .endpoint = endpoint });
            defer client.deinit();
            var response = try client.projectsLocationsDatasetsFhirStoresFhirRead(.{ .name = patient }, .{
                .headers = &.{.{ .name = "accept", .value = "a/b" }},
                .query = &.{.{ .name = "a", .value = "b" }},
            });
            response.deinit();
        }
    };
    var script: Script = .{ .replies = &.{.{ .body = "data", .headers = &.{.{ .name = "x", .value = "y" }} }} };
    const server = try script.serve();
    defer server.destroy();
    try testing.checkAllAllocationFailures(gpa, Case.call, .{try server.url("")});
}
