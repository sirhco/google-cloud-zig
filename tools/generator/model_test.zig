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
    for ([_][]const u8{ "/v1/{name=**/b}", "/v1/{name=a**}", "/v1/{name=a/***}", "/v1/**", "/v1/{name=a/**}/{other=**/c}" }) |path| {
        try expectRejected(&.{.{ .verb = "GET", .path = path }}, "a.S.Get: a ** that is not the last part of a variable is not supported");
    }
    for ([_][]const u8{ "/v1/{name=**}", "/v1/{name=a/*/**}:go", "/v1/{name=a/**}/{other=**}" }) |path| {
        try expectRejected(&.{.{ .verb = "GET", .path = path }}, "a.S: the service has no google.api.default_host option");
    }
}

test "a request that is a well-known type is rejected, except Empty" {
    for ([_]struct { []const u8, []const u8 }{
        .{ ".google.protobuf.Value", "a.S.Get: google.protobuf.Value as a request is not supported" },
        .{ ".google.protobuf.Struct", "a.S.Get: google.protobuf.Struct as a request is not supported" },
        .{ ".google.protobuf.Int64Value", "a.S.Get: google.protobuf.Int64Value as a request is not supported" },
        .{ ".google.protobuf.Empty", "a.S: the service has no google.api.default_host option" },
    }) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const methods = [_]descriptor.Method{.{
            .name = "Get",
            .input = case[0],
            .output = ".google.protobuf.Empty",
            .bindings = &.{.{ .verb = "POST", .path = "/v1/a" }},
        }};
        const files = [_]descriptor.File{.{ .name = "a.proto", .package = "a", .syntax = "proto3", .services = &.{.{ .name = "S", .methods = &methods }} }};
        var m: model.Model = try .init(arena.allocator(), &files);
        try testing.expectError(error.Rejected, m.addService(try m.findService("a.S")));
        try testing.expectEqualStrings(case[1], m.problem);
    }
}

test "a response that is a wrapper is rejected" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const methods = [_]descriptor.Method{.{
        .name = "Get",
        .input = ".google.protobuf.Empty",
        .output = ".google.protobuf.BoolValue",
        .bindings = &.{.{ .verb = "GET", .path = "/v1/a" }},
    }};
    const files = [_]descriptor.File{.{ .name = "a.proto", .package = "a", .syntax = "proto3", .services = &.{.{ .name = "S", .methods = &methods }} }};
    var m: model.Model = try .init(arena.allocator(), &files);
    try testing.expectError(error.Rejected, m.addService(try m.findService("a.S")));
    try testing.expectEqualStrings("a.S.Get: google.protobuf.BoolValue as a response is not supported", m.problem);
}

test "a service without a default host is rejected" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = [_]descriptor.File{.{ .name = "a.proto", .package = "a", .syntax = "proto3", .services = &.{.{ .name = "S" }} }};
    var m: model.Model = try .init(arena.allocator(), &files);
    try testing.expectError(error.Rejected, m.addService(try m.findService("a.S")));
    try testing.expectEqualStrings("a.S: the service has no google.api.default_host option", m.problem);
}

fn expectOperationRejected(info: descriptor.OperationInfo, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var m: model.Model = try .init(arena.allocator(), &operationFiles(info));
    try testing.expectError(error.Rejected, m.addService(try m.findService("a.v1.S")));
    try testing.expectEqualStrings(expected, m.problem);
}

/// Package "a.v1" with one long-running method, and package "b" with a message.
fn operationFiles(info: descriptor.OperationInfo) [2]descriptor.File {
    const static = struct {
        var methods: [1]descriptor.Method = undefined;
        const services = [_]descriptor.Service{.{ .name = "S", .default_host = "a.example.com", .methods = &methods }};
    };
    static.methods = .{.{
        .name = "Start",
        .input = ".a.v1.Request",
        .output = ".google.longrunning.Operation",
        .bindings = &.{.{ .verb = "POST", .path = "/v1/a" }},
        .operation_info = info,
    }};
    return .{
        .{
            .name = "a.proto",
            .package = "a.v1",
            .syntax = "proto3",
            .messages = &.{ .{ .name = "Request" }, .{ .name = "Result" }, .{ .name = "Progress" } },
            .enums = &.{.{ .name = "Kind", .values = &.{.{ .name = "ZERO" }} }},
            .services = &static.services,
        },
        .{ .name = "b.proto", .package = "b", .syntax = "proto3", .messages = &.{.{ .name = "Other" }} },
    };
}

test "operations without usable types are rejected" {
    const missing = "a.v1.S.Start: the method has no google.longrunning.operation_info";
    try expectOperationRejected(.{}, missing);
    try expectOperationRejected(.{ .response_type = "Result" }, missing);
    try expectOperationRejected(.{ .metadata_type = "Progress" }, missing);
    try expectOperationRejected(.{ .response_type = "Gone", .metadata_type = "Progress" }, "a.v1.S.Start: operation_info refers to a missing type: Gone");
    try expectOperationRejected(.{ .response_type = "Kind", .metadata_type = "Progress" }, "a.v1.S.Start: operation_info refers to a missing type: Kind");
    // Rejected whether or not its file is imported.
    try expectOperationRejected(.{ .response_type = "Result", .metadata_type = "google.protobuf.Any" }, "a.v1.S.Start: operation_info: google.protobuf.Any is not supported");
    try expectOperationRejected(.{ .response_type = "google.protobuf.Value", .metadata_type = "Progress" }, "a.v1.S.Start: operation_info: google.protobuf.Value is not supported");
}

test "the types inside an operation are reachable, but the operation is not" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var m: model.Model = try .init(arena.allocator(), &operationFiles(.{ .response_type = "Result", .metadata_type = "b.Other" }));
    try m.addService(try m.findService("a.v1.S"));
    for ([_][]const u8{ ".a.v1.Request", ".a.v1.Result", ".b.Other" }) |name| try testing.expect(m.types.get(name).?.reachable);
    try testing.expect(!m.types.get(".a.v1.Progress").?.reachable);

    m = try .init(arena.allocator(), &operationFiles(.{ .response_type = "google.protobuf.Empty", .metadata_type = "a.v1.Progress" }));
    try m.addService(try m.findService("a.v1.S"));
    try testing.expect(m.types.get(".a.v1.Progress").?.reachable);
    try testing.expect(!m.types.get(".a.v1.Result").?.reachable);
}
