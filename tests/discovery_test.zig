//! Calls clients generated from discovery documents against a local server.

const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const dns = @import("google_cloud_dns_v1");
const healthcare = @import("google_cloud_healthcare_v1");
const fake = @import("fake_server");
const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;

const Script = struct {
    replies: []const fake.Reply,

    fn serve(script: *Script) !*fake.FakeServer {
        return fake.FakeServer.create(gpa, io, script, next);
    }

    fn next(context: ?*anyopaque, _: std.mem.Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
        const script: *Script = @ptrCast(@alignCast(context));
        return script.replies[index];
    }
};

test "Cloud DNS: change records, and page through zones" {
    var script: Script = .{ .replies = &.{
        .{ .body = "{\"id\":\"7\",\"status\":\"pending\",\"startTime\":\"2026-12-14T10:00:00.000Z\"}" },
        .{ .body = "{\"managedZones\":[{\"id\":\"18446744073709551615\",\"name\":\"a\"}],\"nextPageToken\":\"t\"}" },
        .{ .body = "{\"managedZones\":[{\"name\":\"b\"}]}" },
    } };
    const server = try script.serve();
    defer server.destroy();
    var client: dns.Dns = try .init(.{ .gpa = gpa, .io = io, .credentials = auth.anonymous, .endpoint = try server.url("") });
    defer client.deinit();

    var change = try client.changesCreate(.{
        .project = "p",
        .managed_zone = "z",
        .body = .{ .additions = &.{.{ .name = "www.example.com.", .type = "A", .ttl = 300, .rrdatas = &.{"192.0.2.1"} }} },
    }, .{});
    defer change.deinit();
    try testing.expectEqualStrings("pending", change.value.status);
    const sent = server.request(0);
    try testing.expectEqual(.POST, sent.method);
    try testing.expectEqualStrings("/dns/v1/projects/p/managedZones/z/changes?prettyPrint=false", sent.target);
    try testing.expectEqualStrings("{\"additions\":[{\"name\":\"www.example.com.\",\"rrdatas\":[\"192.0.2.1\"],\"ttl\":300,\"type\":\"A\"}]}", sent.body);

    var pager = client.managedZonesListPager(.{ .project = "p" }, .{});
    defer pager.deinit();
    const first = (try pager.nextItem()).?;
    try testing.expectEqual(std.math.maxInt(u64), first.id);
    try testing.expectEqualStrings("a", first.name);
    try testing.expectEqualStrings("b", (try pager.nextItem()).?.name);
    try testing.expectEqual(null, try pager.nextItem());
    try testing.expectEqualStrings("/dns/v1/projects/p/managedZones?pageToken=t&prettyPrint=false", server.request(2).target);
}

test "Cloud Healthcare: names, masks, empty messages and errors" {
    const dataset = "projects/p/locations/l/datasets/d";
    var script: Script = .{ .replies = &.{
        .{},
        .{ .body = "{\"name\":\"" ++ dataset ++ "\"}" },
        .{},
        .{ .status = .not_found, .body = "{\"error\":{\"code\":404,\"message\":\"no such dataset\",\"status\":\"NOT_FOUND\"}}" },
    } };
    const server = try script.serve();
    defer server.destroy();
    var client: healthcare.CloudHealthcare = try .init(.{ .gpa = gpa, .io = io, .credentials = auth.anonymous, .endpoint = try server.url("") });
    defer client.deinit();

    // The URLs of datasets and of the stores inside them have the same form, so
    // the name of a store must not get through.
    try testing.expectError(error.InvalidRequest, client.projectsLocationsDatasetsDelete(.{ .name = dataset ++ "/fhirStores/f" }, .{}));
    try testing.expectEqual(0, server.requestCount());
    try client.projectsLocationsDatasetsDelete(.{ .name = dataset }, .{});
    try testing.expectEqual(.DELETE, server.request(0).method);
    try testing.expectEqualStrings("/v1/" ++ dataset ++ "?prettyPrint=false", server.request(0).target);

    // A field that the mask names but the body lacks is removed.
    var patched = try client.projectsLocationsDatasetsPatch(.{ .name = dataset, .update_mask = .{ .paths = &.{"time_zone"} }, .body = .{} }, .{});
    defer patched.deinit();
    try testing.expectEqualStrings("/v1/" ++ dataset ++ "?updateMask=timeZone&prettyPrint=false", server.request(1).target);
    try testing.expectEqualStrings("{}", server.request(1).body);

    try client.projectsLocationsDatasetsOperationsCancel(.{ .name = dataset ++ "/operations/1" }, .{});
    try testing.expectEqualStrings("/v1/" ++ dataset ++ "/operations/1:cancel?prettyPrint=false", server.request(2).target);
    try testing.expectEqualStrings("{}", server.request(2).body);

    var diagnostics: gax.Diagnostics = .init(gpa);
    defer diagnostics.deinit();
    try testing.expectError(error.NotFound, client.projectsLocationsDatasetsGet(.{ .name = dataset }, .{ .diagnostics = &diagnostics }));
    try testing.expectEqualStrings("no such dataset", diagnostics.message);
}
