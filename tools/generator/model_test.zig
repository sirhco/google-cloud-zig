const std = @import("std");
const descriptor = @import("descriptor.zig");
const model = @import("model.zig");
const testing = std.testing;

fn expectRejected(bindings: []const descriptor.Binding, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = [_]descriptor.File{.{
        .name = "a.proto",
        .package = "a",
        .syntax = "proto3",
        .messages = &.{.{ .name = "M" }},
        .services = &.{.{
            .name = "S",
            .methods = &.{.{ .name = "Get", .input = ".a.M", .output = ".a.M", .bindings = bindings }},
        }},
    }};
    var m: model.Model = try .init(arena.allocator(), &files);
    try testing.expectError(error.Rejected, m.addService(try m.findService("a.S")));
    try testing.expectEqualStrings(expected, m.problem);
}

test "HTTP rules that gax.Method cannot express are rejected" {
    try expectRejected(&.{.{}}, "a.S.Get: custom HTTP verbs are not supported");
    try expectRejected(&.{
        .{ .verb = "GET", .path = "/v1/a" },
        .{ .verb = "POST", .path = "/v1/b", .body = "*" },
    }, "a.S.Get: bindings with different HTTP verbs are not supported");
}

test "a service without a default host is rejected" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = [_]descriptor.File{.{ .name = "a.proto", .package = "a", .syntax = "proto3", .services = &.{.{ .name = "S" }} }};
    var m: model.Model = try .init(arena.allocator(), &files);
    try testing.expectError(error.Rejected, m.addService(try m.findService("a.S")));
    try testing.expectEqualStrings("a.S: the service has no google.api.default_host option", m.problem);
}
