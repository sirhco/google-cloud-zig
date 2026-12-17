const std = @import("std");
const gax = @import("google_cloud_gax");
const wkt = @import("google_cloud_wkt");
const classify = @import("classify.zig");

const disabled_body =
    \\{"error":{"code":403,"message":"Cloud KMS API has not been used in project 123 before or it is disabled.","status":"PERMISSION_DENIED",
    \\"details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"SERVICE_DISABLED","domain":"googleapis.com"}]}}
;
const disabled_message_only = "{\"error\":{\"code\":403,\"message\":\"Cloud KMS API has not been used in project 123 before or it is disabled.\",\"status\":\"PERMISSION_DENIED\"}}";
const billing_body =
    \\{"error":{"code":403,"message":"This API method requires billing to be enabled.","status":"PERMISSION_DENIED",
    \\"details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"BILLING_DISABLED","domain":"googleapis.com"}]}}
;
const not_found_body = "{\"error\":{\"code\":404,\"message\":\"Instance not found.\",\"status\":\"NOT_FOUND\"}}";
const permission_body = "{\"error\":{\"code\":403,\"message\":\"Permission denied on resource project p.\",\"status\":\"PERMISSION_DENIED\"}}";
const location_body = "{\"error\":{\"code\":404,\"message\":\"Location us-central1 is not found or access is unauthorized.\",\"status\":\"NOT_FOUND\"}}";
const invalid_location_body = "{\"error\":{\"code\":400,\"message\":\"Malformed name: projects/p/locations/us-central1\",\"status\":\"INVALID_ARGUMENT\"}}";
const html_body = "<!DOCTYPE html><html><body>404. That's an error.</body></html>";

/// Diagnostics as a failed callRaw leaves them.
fn recorded(status: u16, body: []const u8) !gax.Diagnostics {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: gax.Diagnostics = .init(std.testing.allocator);
    diagnostics.record(gax.internal.Failure.fromRawResponse(arena.allocator(), status, body));
    return diagnostics;
}

fn expectClass(err: gax.Error, status: u16, body: []const u8, hand: bool, has_location: bool, kind: @import("line.zig").Kind, reason: []const u8) !void {
    var diagnostics = try recorded(status, body);
    defer diagnostics.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const line = try classify.classify(arena.allocator(), err, &diagnostics, hand, has_location);
    try std.testing.expectEqual(kind, line.result);
    try std.testing.expectEqualStrings(reason, line.reason);
    try std.testing.expectEqual(@as(?u16, status), line.http_status);
    try std.testing.expectEqualStrings(@errorName(err), line.code);
}

test "a disabled API is skipped, by its ErrorInfo or by its message" {
    try expectClass(error.PermissionDenied, 403, disabled_body, false, false, .skip, "disabled");
    try expectClass(error.PermissionDenied, 403, disabled_message_only, false, false, .skip, "disabled");
}

test "billing that is off is skipped" {
    try expectClass(error.PermissionDenied, 403, billing_body, false, false, .skip, "billing");
}

test "a hand-table call that finds nothing reached the API" {
    try expectClass(error.NotFound, 404, not_found_body, true, false, .reached, "");
    try expectClass(error.PermissionDenied, 403, permission_body, true, false, .reached, "");
}

test "a failed precondition is skipped as not set up" {
    const body =
        \\{"error":{"code":400,"message":"Invalid resource state for \"projects/p/locations/us-central1\": API Hub instance is not provisioned for this project","status":"FAILED_PRECONDITION"}}
    ;
    try expectClass(error.FailedPrecondition, 400, body, false, true, .skip, "not set up");
}

test "permission denied is skipped" {
    try expectClass(error.PermissionDenied, 403, permission_body, false, false, .skip, "permission");
}

test "an unsupported location is skipped only for calls with a location" {
    try expectClass(error.NotFound, 404, location_body, false, true, .skip, "location");
    try expectClass(error.NotFound, 404, location_body, false, false, .fail, "");
}

test "a 404 page without Google's error envelope fails" {
    try expectClass(error.NotFound, 404, html_body, false, true, .fail, "");
}

test "a transport failure fails" {
    var diagnostics: gax.Diagnostics = .init(std.testing.allocator);
    defer diagnostics.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const line = try classify.classify(arena.allocator(), error.Unavailable, &diagnostics, false, true);
    try std.testing.expectEqual(@import("line.zig").Kind.fail, line.result);
    try std.testing.expectEqual(@as(?u16, null), line.http_status);
}

test "only an automatic call with a location, rejected with an envelope, is repeated with global" {
    var invalid = try recorded(400, invalid_location_body);
    defer invalid.deinit();
    var html = try recorded(404, html_body);
    defer html.deinit();
    try std.testing.expect(classify.shouldRetryGlobal(error.InvalidArgument, &invalid, false, true));
    try std.testing.expect(!classify.shouldRetryGlobal(error.InvalidArgument, &invalid, false, false));
    try std.testing.expect(!classify.shouldRetryGlobal(error.InvalidArgument, &invalid, true, true));
    try std.testing.expect(!classify.shouldRetryGlobal(error.NotFound, &html, false, true));
}

const Ring = struct {
    name: []const u8 = "",
    create_time: ?wkt.Timestamp = null,
    labels: wkt.Map([]const u8) = .{},
    payload: ?Payload = null,

    pub const Payload = union(enum) { text: []const u8, number: i64 };
};

const Reply = struct {
    key_rings: []const Ring = &.{},
    next_page_token: []const u8 = "",
    extra: ?wkt.Struct = null,
};

test "keys that no field has are listed by path, once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const body =
        \\{"keyRings":[{"name":"a","createTime":"2026-01-01T00:00:00Z","labels":{"anything":"x"},"text":"hi","foo":1},{"foo":2}],
        \\"next_page_token":"","extra":{"whatever":{"deep":1}},"bar":true}
    ;
    const unknown = try classify.unknownFields(Reply, arena.allocator(), body);
    try std.testing.expectEqual(@as(usize, 2), unknown.len);
    try std.testing.expectEqualStrings("keyRings[].foo", unknown[0]);
    try std.testing.expectEqualStrings("bar", unknown[1]);
}

test "a response with only known fields has no unknown fields" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const unknown = try classify.unknownFields(Reply, arena.allocator(), "{\"keyRings\":[{\"name\":\"a\",\"number\":\"5\"}],\"nextPageToken\":\"t\"}");
    try std.testing.expectEqual(@as(usize, 0), unknown.len);
}

const Node = struct {
    name: []const u8 = "",
    child: ?*const Node = null,
};

test "keys inside a message held by a pointer are found" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const unknown = try classify.unknownFields(Node, arena.allocator(), "{\"name\":\"a\",\"child\":{\"name\":\"b\",\"foo\":1}}");
    try std.testing.expectEqual(@as(usize, 1), unknown.len);
    try std.testing.expectEqualStrings("child.foo", unknown[0]);
}
