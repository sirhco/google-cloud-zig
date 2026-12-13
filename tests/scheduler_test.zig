const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const scheduler = @import("google_cloud_scheduler_v1");
const fake = @import("fake_server");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const gpa = testing.allocator;
const io = testing.io;
const Client = scheduler.CloudScheduler;

const alt = "%24alt=json%3Benum-encoding%3Dint";
const parent = "projects/p/locations/us-east1";
const name = parent ++ "/jobs/j";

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
}

test "all 8 methods send the documented request" {
    const server = try fake.FakeServer.create(gpa, io, null, emptyReply);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();

    try check(&client, server, "listJobs", scheduler.ListJobsRequest{ .parent = parent, .page_size = 5 }, .GET, "/v1/" ++ parent ++ "/jobs?pageSize=5&" ++ alt, "");
    try check(&client, server, "getJob", scheduler.GetJobRequest{ .name = name }, .GET, "/v1/" ++ name ++ "?" ++ alt, "");
    try check(&client, server, "createJob", scheduler.CreateJobRequest{
        .parent = parent,
        .job = .{
            .name = name,
            .target = .{ .http_target = .{
                .uri = "https://example.com/",
                .http_method = .post,
                .headers = .{ .entries = &.{.{ .key = "X-A", .value = "b" }} },
                .body = "hi",
                .authorization_header = .{ .oidc_token = .{ .service_account_email = "a@example.com" } },
            } },
            .schedule = "* * * * *",
            .attempt_deadline = .fromSeconds(30),
        },
    }, .POST, "/v1/" ++ parent ++ "/jobs?" ++ alt, "{\"name\":\"" ++ name ++ "\",\"httpTarget\":{\"uri\":\"https://example.com/\",\"httpMethod\":1,\"headers\":{\"X-A\":\"b\"}," ++
        "\"body\":\"aGk=\",\"oidcToken\":{\"serviceAccountEmail\":\"a@example.com\"}},\"schedule\":\"* * * * *\",\"attemptDeadline\":\"30s\"}");
    // The name comes from inside the job, which is also the body.
    try check(&client, server, "updateJob", scheduler.UpdateJobRequest{
        .job = .{ .name = name, .time_zone = "utc" },
        .update_mask = .{ .paths = &.{"time_zone"} },
    }, .PATCH, "/v1/" ++ name ++ "?updateMask=timeZone&" ++ alt, "{\"name\":\"" ++ name ++ "\",\"timeZone\":\"utc\"}");
    try check(&client, server, "deleteJob", scheduler.DeleteJobRequest{ .name = name }, .DELETE, "/v1/" ++ name ++ "?" ++ alt, "");
    try check(&client, server, "pauseJob", scheduler.PauseJobRequest{ .name = name }, .POST, "/v1/" ++ name ++ ":pause?" ++ alt, "{}");
    try check(&client, server, "resumeJob", scheduler.ResumeJobRequest{ .name = name }, .POST, "/v1/" ++ name ++ ":resume?" ++ alt, "{}");
    try check(&client, server, "runJob", scheduler.RunJobRequest{ .name = name }, .POST, "/v1/" ++ name ++ ":run?" ++ alt, "{}");
    try testing.expectEqual(8, server.requestCount());
}

test "a job decodes with its target, status and times" {
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{ .body =
            \\{"name":"projects/p/locations/us-east1/jobs/j","state":2,"scheduleTime":"2024-02-29T12:34:56Z",
            \\ "pubsubTarget":{"topicName":"projects/p/topics/t","data":"aGk=","attributes":{"a":"b"}},
            \\ "status":{"code":5,"message":"gone"},"retryConfig":{"retryCount":3,"minBackoffDuration":"5s"}}
            };
        }
    }.handle);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    var response = try client.getJob(.{ .name = name }, .{});
    defer response.deinit();
    const job = response.value;
    try testing.expectEqualStrings(name, job.name);
    try testing.expectEqual(.paused, job.state);
    try testing.expectEqual(1709210096, job.schedule_time.?.seconds);
    const target = job.target.?.pubsub_target;
    try testing.expectEqualStrings("projects/p/topics/t", target.topic_name);
    try testing.expectEqualStrings("hi", target.data);
    try testing.expectEqualStrings("b", target.attributes.get("a").?);
    try testing.expectEqual(5, job.status.?.code);
    try testing.expectEqualStrings("gone", job.status.?.message);
    try testing.expectEqual(3, job.retry_config.?.retry_count);
    try testing.expectEqual(5, job.retry_config.?.min_backoff_duration.?.seconds);
}

test "listJobsPager walks jobs across pages" {
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
            if (index == 0) return .{ .body = "{\"jobs\":[{\"name\":\"a\"}],\"nextPageToken\":\"two\"}" };
            return .{ .body = "{\"jobs\":[{\"name\":\"b\"}]}" };
        }
    }.handle);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    var pager = client.listJobsPager(.{ .parent = parent }, .{});
    defer pager.deinit();
    for ([_][]const u8{ "a", "b" }) |expected| try testing.expectEqualStrings(expected, (try pager.nextItem()).?.name);
    try testing.expectEqual(null, try pager.nextItem());
    try testing.expectEqualStrings("/v1/" ++ parent ++ "/jobs?pageToken=two&" ++ alt, server.request(1).target);
}

test "every method has a 10 minute limit, and only list, get and delete retry" {
    const names = @typeInfo(Client.methods).@"struct".decl_names;
    try testing.expectEqual(8, names.len);
    inline for (names) |method_name| {
        const method: gax.Method = @field(Client.methods, method_name);
        try testing.expectEqual(600, method.timeout.toSeconds());
        const retries = for ([_][]const u8{ "list_jobs", "get_job", "delete_job" }) |retried| {
            if (std.mem.eql(u8, method_name, retried)) break true;
        } else false;
        if (retries) {
            // The service config sets no limit, so this is the generator's default.
            try testing.expectEqual(5, method.retry.max_attempts);
            try testing.expectEqual(100, method.retry.initial_backoff.toMilliseconds());
            try testing.expectEqual(60, method.retry.max_backoff.toSeconds());
            try testing.expectEqual(1.3, method.retry.multiplier);
            try testing.expectEqualSlices(gax.Code, &.{ .deadline_exceeded, .unavailable }, method.retry.retryable);
        } else {
            try testing.expectEqual(1, method.retry.max_attempts);
        }
    }
}
