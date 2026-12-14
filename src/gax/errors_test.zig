const std = @import("std");
const testing = std.testing;
const errors = @import("errors.zig");
const Code = errors.Code;

test "every canonical code has a name, a number and an error" {
    // In the order of their numbers, from 1.
    const cases = [_]struct { []const u8, errors.Error }{
        .{ "CANCELLED", error.RpcCancelled },
        .{ "UNKNOWN", error.Unknown },
        .{ "INVALID_ARGUMENT", error.InvalidArgument },
        .{ "DEADLINE_EXCEEDED", error.DeadlineExceeded },
        .{ "NOT_FOUND", error.NotFound },
        .{ "ALREADY_EXISTS", error.AlreadyExists },
        .{ "PERMISSION_DENIED", error.PermissionDenied },
        .{ "RESOURCE_EXHAUSTED", error.ResourceExhausted },
        .{ "FAILED_PRECONDITION", error.FailedPrecondition },
        .{ "ABORTED", error.Aborted },
        .{ "OUT_OF_RANGE", error.OutOfRange },
        .{ "UNIMPLEMENTED", error.Unimplemented },
        .{ "INTERNAL", error.Internal },
        .{ "UNAVAILABLE", error.Unavailable },
        .{ "DATA_LOSS", error.DataLoss },
        .{ "UNAUTHENTICATED", error.Unauthenticated },
    };
    try testing.expectEqual(@typeInfo(Code).@"enum".field_names.len, cases.len);
    for (cases, 1..) |case, number| {
        try testing.expectEqual(case[1], Code.fromName(case[0]).?.toError());
        try testing.expectEqual(case[1], Code.fromNumber(@intCast(number)).toError());
    }
    try testing.expectEqual(null, Code.fromName("OK"));
}

test "HTTP statuses map to codes" {
    const cases = [_]struct { u16, Code }{
        .{ 302, .unknown },           .{ 400, .invalid_argument },    .{ 401, .unauthenticated },
        .{ 403, .permission_denied }, .{ 404, .not_found },           .{ 409, .aborted },
        .{ 408, .unavailable },       .{ 412, .failed_precondition }, .{ 416, .out_of_range },
        .{ 418, .unknown },           .{ 429, .resource_exhausted },  .{ 499, .cancelled },
        .{ 500, .internal },          .{ 501, .unimplemented },       .{ 502, .unavailable },
        .{ 503, .unavailable },       .{ 504, .deadline_exceeded },
    };
    for (cases) |case| try testing.expectEqual(case[1], Code.fromHttpStatus(case[0]));
}

test "other status numbers are unknown" {
    for ([_]i32{ -1, 0, 17, 99 }) |number| try testing.expectEqual(Code.unknown, Code.fromNumber(number));
}

test "Failure prefers the named status and falls back to the HTTP status" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const named = errors.Failure.fromResponse(arena.allocator(), 409,
        \\{"error":{"code":409,"message":"exists","status":"ALREADY_EXISTS","details":[{"@type":"t"}]}}
    );
    try testing.expectEqual(Code.already_exists, named.code);
    try testing.expectEqualStrings("exists", named.message);
    try testing.expectEqualStrings("{\"@type\":\"t\"}", named.details[0].json);
    for ([_][]const u8{ "<html>", "{}", "{\"error\":{\"status\":\"NEW_CODE\"}}" }) |body| {
        try testing.expectEqual(Code.unavailable, errors.Failure.fromResponse(arena.allocator(), 503, body).code);
    }
}

test "Diagnostics owns its memory and keeps the attempt count" {
    var diagnostics: errors.Diagnostics = .init(testing.allocator);
    defer diagnostics.deinit();
    diagnostics.attempts = 3;
    diagnostics.record(.{ .code = .not_found, .http_status = 404, .message = "gone", .details = &.{.{ .json = "{}" }} });
    try testing.expectEqual(404, diagnostics.http_status);
    try testing.expectEqualStrings("gone", diagnostics.message);
    try testing.expectEqual(1, diagnostics.details.len);
    try testing.expectEqual(3, diagnostics.attempts);
    diagnostics.reset();
    try testing.expectEqual(0, diagnostics.attempts);
    try testing.expectEqualStrings("", diagnostics.message);
}
