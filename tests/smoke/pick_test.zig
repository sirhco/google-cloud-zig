const std = @import("std");
const gax = @import("google_cloud_gax");
const pick = @import("pick.zig");
const extra = @import("extra.zig");

const place: pick.Place = .{ .project = "p", .location = "l", .zone = "z" };

fn get(comptime name: []const u8, comptime path: []const u8) gax.Method {
    return .{ .name = name, .http_method = .GET, .bindings = &.{.{ .path = path }}, .timeout = .fromSeconds(1) };
}

/// A module with one client whose methods are the decls of M, and whose request has
/// the string fields parent, project, zone and name. The functions are never called.
fn Fake(comptime M: type) type {
    return struct {
        pub const Request = struct { parent: []const u8 = "", project: []const u8 = "", project_id: []const u8 = "", monitored_resource_container: []const u8 = "", zone: []const u8 = "", name: []const u8 = "", count: i32 = 0 };
        pub const Reply = struct { items: []const []const u8 = &.{} };
        pub const Service = struct {
            transport: gax.Transport,
            pub const default_endpoint = "https://fake.googleapis.com";
            pub const methods = M;
            pub fn init(options: gax.ClientOptions) gax.InitError!Service {
                return .{ .transport = try .init(options, default_endpoint) };
            }
            pub fn listA(c: *Service, r: Request, o: gax.CallOptions) gax.Error!gax.Response(Reply) {
                _ = .{ c, r, o };
                unreachable;
            }
            pub fn listB(c: *Service, r: Request, o: gax.CallOptions) gax.Error!gax.Response(Reply) {
                _ = .{ c, r, o };
                unreachable;
            }
            pub fn listC(c: *Service, r: Request, o: gax.CallOptions) gax.Error!gax.Response(Reply) {
                _ = .{ c, r, o };
                unreachable;
            }
            pub fn listD(c: *Service, r: Request, o: gax.CallOptions) gax.Error!gax.Response(Reply) {
                _ = .{ c, r, o };
                unreachable;
            }
            pub fn getE(c: *Service, r: Request, o: gax.CallOptions) gax.Error!gax.Response(Reply) {
                _ = .{ c, r, o };
                unreachable;
            }
            pub fn zonesList(c: *Service, r: Request, o: gax.CallOptions) gax.Error!gax.Response(Reply) {
                _ = .{ c, r, o };
                unreachable;
            }
        };
    };
}

test "the shortest GET List method whose URL can be filled is chosen" {
    const Module = Fake(struct {
        pub const list_a = get("ListA", "/v1/{parent=projects/*/locations/*}/a");
        pub const list_b = get("ListB", "/v1/{parent=projects/*}/b");
        pub const list_c: gax.Method = .{ .name = "ListC", .http_method = .POST, .bindings = &.{.{ .path = "/v1/c" }}, .timeout = .fromSeconds(1) };
        pub const list_d: gax.Method = .{ .name = "ListD", .http_method = .GET, .bindings = &.{.{ .path = "/v1/d", .http_method = .POST }}, .timeout = .fromSeconds(1) };
        pub const get_e = get("GetE", "/v1/e");
    });
    const choice = comptime pick.choose(Module, "fake/v1").?;
    try std.testing.expectEqualStrings("ListB", choice.method.name);
    try std.testing.expectEqualStrings("listB", choice.function);
    try std.testing.expect(!choice.hand);
    try std.testing.expect(choice.Response == Module.Reply);
}

test "of two equally long paths, the method first in alphabetical order is chosen" {
    const Module = Fake(struct {
        pub const list_b = get("ListB", "/v1/{parent=projects/*}/x");
        pub const list_a = get("ListA", "/v1/{parent=projects/*}/y");
    });
    try std.testing.expectEqualStrings("ListA", (comptime pick.choose(Module, "fake/v1").?).method.name);
}

test "a location path is filled from the place" {
    const Module = Fake(struct {
        pub const list_a = get("ListA", "/v1/{parent=projects/*/locations/*}/a");
    });
    const choice = comptime pick.choose(Module, "fake/v1").?;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const request = try pick.fill(choice, arena.allocator(), place);
    try std.testing.expectEqualStrings("projects/p/locations/l", request.parent);
    try std.testing.expect(comptime pick.hasLocation(choice));
}

test "bare variables take the project and the zone, as in Compute Engine" {
    const Module = Fake(struct {
        pub const zones_list = get("ZonesList", "/compute/v1/projects/{project}/zones/{zone}/a");
    });
    const choice = comptime pick.choose(Module, "fake/v1").?;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const request = try pick.fill(choice, arena.allocator(), place);
    try std.testing.expectEqualStrings("p", request.project);
    try std.testing.expectEqualStrings("z", request.zone);
    try std.testing.expect(!comptime pick.hasLocation(choice));
}

test "a parent of two segments of any kind is filled with the project" {
    const Module = Fake(struct {
        pub const list_a = get("ListA", "/v1/{parent=*/*}/a");
    });
    const choice = comptime pick.choose(Module, "fake/v1").?;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("projects/p", (try pick.fill(choice, arena.allocator(), place)).parent);
    try std.testing.expect(!comptime pick.hasLocation(choice));
}

test "paths that need something other than the project, location or zone choose nothing" {
    const Module = Fake(struct {
        pub const list_a = get("ListA", "/v1/{parent=organizations/*}/a");
        pub const list_b = get("ListB", "/v1/{parent=*}/b");
        pub const list_c = get("ListC", "/v1/{name}/c");
        pub const list_d = get("ListD", "/v1/{count}/d");
    });
    try std.testing.expect(comptime pick.choose(Module, "fake/v1") == null);
}

test "the golden modules have no call to choose" {
    try std.testing.expect(comptime pick.choose(@import("golden_library_v1"), "golden/library/v1") == null);
    try std.testing.expect(comptime pick.choose(@import("golden_zoo_v1"), "golden/zoo/v1") == null);
}

test "a path without variables gets the project fields of its request" {
    const Module = Fake(struct {
        pub const list_a = get("ListA", "/v1/a");
    });
    const choice = comptime pick.choose(Module, "fake/v1").?;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const request = try pick.fill(choice, arena.allocator(), place);
    try std.testing.expectEqualStrings("p", request.project);
    try std.testing.expectEqualStrings("projects/p", request.parent);
    try std.testing.expectEqualStrings("p", request.project_id);
    try std.testing.expectEqualStrings("projects/p", request.monitored_resource_container);
    try std.testing.expectEqualStrings("", request.name);
    try std.testing.expect(!comptime pick.hasLocation(choice));
}

test "a path with variables gets no extra fills" {
    const Module = Fake(struct {
        pub const list_a = get("ListA", "/v1/{parent=projects/*/locations/*}/a");
    });
    const choice = comptime pick.choose(Module, "fake/v1").?;
    try std.testing.expectEqual(@as(usize, 1), choice.fills.len);
    try std.testing.expectEqualStrings("parent", choice.fills[0].field);
    try std.testing.expectEqualStrings("projects/{project}/locations/{location}", choice.fills[0].text);
}

test "an excluded module has no call, and says why" {
    const key = "google/cloud/resourcemanager/v2";
    try std.testing.expect(comptime pick.choose(@import("google_cloud_resourcemanager_v2"), key) == null);
    try std.testing.expect(comptime extra.exclusionReason(key) != null);
    try std.testing.expect(comptime extra.exclusionReason("google/cloud/productregistry/v1") != null);
    try std.testing.expect(comptime extra.exclusionReason("google/appengine/v1") == null);
}

test "expand replaces the placeholders and keeps other text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("projects/p/locations/l/x/(default)/z", try pick.expand(arena.allocator(), "projects/{project}/locations/{location}/x/(default)/{zone}", place));
}

/// Every module in the hand table, as "key" and module.
const hand_modules = .{
    .{ "google/appengine/v1", @import("google_appengine_v1") },
    .{ "google/cloud/recommender/v1", @import("google_cloud_recommender_v1") },
    .{ "google/cloud/managedidentities/v1", @import("google_cloud_managedidentities_v1") },
    .{ "google/cloud/apigee/v1", @import("google_cloud_apigee_v1") },
    .{ "google/cloud/serviceconsumermanagement/v1", @import("google_cloud_serviceconsumermanagement_v1") },
    .{ "google/cloud/gkemulticloud/v1", @import("google_cloud_gkemulticloud_v1") },
    .{ "google/cloud/agentregistryendpoint/v1", @import("google_cloud_agentregistryendpoint_v1") },
    .{ "google/cloud/apigeeconnect/v1", @import("google_cloud_apigeeconnect_v1") },
    .{ "google/cloud/chronicle/v1", @import("google_cloud_chronicle_v1") },
    .{ "google/cloud/connectors/v2", @import("google_cloud_connectors_v2") },
    .{ "google/cloud/integrations/v2", @import("google_cloud_integrations_v2") },
    .{ "google/cloud/policysimulator/v1", @import("google_cloud_policysimulator_v1") },
    .{ "google/cloud/workflows/executions/v1", @import("google_cloud_workflows_executions_v1") },
    .{ "google/spanner/admin/database/v1", @import("google_spanner_admin_database_v1") },
    .{ "google/spanner/v1", @import("google_spanner_v1") },
    .{ "google/firestore/v1", @import("google_firestore_v1") },
    .{ "google/devtools/resultstore/v2", @import("google_devtools_resultstore_v2") },
};

test "the hand table has 17 GET calls, and each one binds" {
    try std.testing.expectEqual(@as(usize, 17), extra.entries.len);
    try std.testing.expectEqual(extra.entries.len, hand_modules.len);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    inline for (hand_modules, 0..) |pair, i| {
        try std.testing.expectEqualStrings(extra.entries[i].key, pair[0]);
        const choice = comptime pick.choose(pair[1], pair[0]).?;
        try std.testing.expect(choice.hand);
        try std.testing.expect(comptime pick.onlyGet(choice.method));
        const request = try pick.fill(choice, arena.allocator(), place);
        const result = try gax.internal.bind(arena.allocator(), choice.method, comptime pick.endpoint(choice), request);
        try std.testing.expect(result == .bound);
    }
}

test "a hand-table call can go to a regional host" {
    const choice = comptime pick.choose(@import("google_cloud_gkemulticloud_v1"), "google/cloud/gkemulticloud/v1").?;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const request = try pick.fill(choice, arena.allocator(), place);
    const result = try gax.internal.bind(arena.allocator(), choice.method, comptime pick.endpoint(choice), request);
    try std.testing.expect(std.mem.startsWith(u8, result.bound.url, "https://us-west1-gkemulticloud.googleapis.com/v1/projects/p/locations/us-west1/awsClusters?"));
}

test "other calls go to the client's default host" {
    const choice = comptime pick.choose(@import("google_cloud_chronicle_v1"), "google/cloud/chronicle/v1").?;
    try std.testing.expectEqualStrings(choice.Client.default_endpoint, comptime pick.endpoint(choice));
}

test "has-location counts hand-table values that use the location" {
    const chronicle = comptime pick.choose(@import("google_cloud_chronicle_v1"), "google/cloud/chronicle/v1").?;
    const spanner = comptime pick.choose(@import("google_spanner_admin_database_v1"), "google/spanner/admin/database/v1").?;
    try std.testing.expect(comptime pick.hasLocation(chronicle));
    try std.testing.expect(!comptime pick.hasLocation(spanner));
}
