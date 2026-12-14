const std = @import("std");
const descriptor = @import("descriptor.zig");
const model = @import("model.zig");
const testing = std.testing;

fn expectRejected(bindings: []const descriptor.Binding, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = [_]descriptor.File{
        .{
            .name = "google.proto",
            .package = "google.protobuf",
            .syntax = "proto3",
            .messages = &.{
                .{ .name = "Any", .fields = &.{.{ .name = "type_url", .number = 1, .type = .string }} },
                .{ .name = "StringValue", .fields = &.{.{ .name = "value", .number = 1, .type = .string }} },
            },
        },
        .{
            .name = "a.proto",
            .package = "a",
            .syntax = "proto3",
            .messages = &.{
                .{
                    .name = "M",
                    .fields = &.{
                        .{ .name = "name", .number = 1, .type = .string },
                        .{ .name = "other", .number = 2, .type = .string, .optional = true },
                        .{ .name = "child", .number = 3, .type = .message, .type_name = ".a.Child" },
                        .{ .name = "wrapped", .number = 4, .type = .message, .type_name = ".google.protobuf.StringValue" },
                        .{ .name = "id", .number = 5, .type = .int64 },
                        .{ .name = "wrapped_id", .number = 6, .type = .message, .type_name = ".google.protobuf.Int64Value" },
                        .{ .name = "names", .number = 7, .type = .string, .repeated = true },
                        .{ .name = "children", .number = 8, .type = .message, .type_name = ".a.M", .repeated = true },
                        .{ .name = "picked", .number = 9, .type = .string, .oneof_index = 0 },
                        .{ .name = "picked_child", .number = 10, .type = .message, .type_name = ".a.Child", .oneof_index = 0 },
                        .{ .name = "recursive", .number = 11, .type = .message, .type_name = ".a.M" },
                        .{ .name = "time", .number = 12, .type = .message, .type_name = ".google.protobuf.Timestamp" },
                        .{ .name = "any", .number = 13, .type = .message, .type_name = ".google.protobuf.Any" },
                        .{ .name = "object", .number = 14, .type = .message, .type_name = ".google.protobuf.Struct" },
                        .{ .name = "flag", .number = 15, .type = .bool },
                        .{ .name = "data", .number = 16, .type = .bytes },
                        .{ .name = "ratio", .number = 17, .type = .double },
                        .{ .name = "kind", .number = 18, .type = .@"enum", .type_name = ".a.Kind" },
                        // gax could not tell how to write its values.
                        .{ .name = "mixed_kind", .number = 19, .type = .@"enum", .type_name = ".a.MixedKind" },
                    },
                    .oneofs = &.{.{ .name = "choice" }},
                },
                .{ .name = "Child", .fields = &.{
                    .{ .name = "name", .number = 1, .type = .string },
                    .{ .name = "id", .number = 2, .type = .int64 },
                    .{ .name = "child", .number = 3, .type = .message, .type_name = ".a.Grandchild" },
                } },
                .{ .name = "Grandchild", .fields = &.{
                    .{ .name = "wrapped", .number = 1, .type = .message, .type_name = ".google.protobuf.StringValue" },
                } },
            },
            .enums = &.{
                .{ .name = "Kind", .values = &.{ .{ .name = "KIND_UNSPECIFIED" }, .{ .name = "B_2", .number = 1 } } },
                .{ .name = "MixedKind", .values = &.{ .{ .name = "ZERO" }, .{ .name = "One", .number = 1 } } },
            },
            .services = &.{.{
                .name = "S",
                .methods = &.{.{ .name = "Get", .input = ".a.M", .output = ".a.M", .bindings = bindings }},
            }},
        },
    };
    var m: model.Model = try .init(arena.allocator(), &files);
    try testing.expectError(error.Rejected, m.addService(try m.findService("a.S")));
    try testing.expectEqualStrings(expected, m.problem);
}

test "HTTP rules that gax.Method cannot express are rejected" {
    try expectRejected(&.{.{}}, "a.S.Get: custom HTTP verbs are not supported");
    // Each binding can have a verb of its own.
    try expectRejected(&.{
        .{ .verb = "GET", .path = "/v1/a" },
        .{ .verb = "POST", .path = "/v1/b", .body = "*" },
    }, accepted);
    for ([_][]const u8{ "/v1/{name=**/b}", "/v1/{name=a**}", "/v1/{name=a/***}", "/v1/**", "/v1/{name=a/**}/{other=**/c}" }) |path| {
        try expectRejected(&.{.{ .verb = "GET", .path = path }}, "a.S.Get: a ** that is not the last part of a variable is not supported");
    }
    for ([_][]const u8{ "/v1/{name=**}", "/v1/{name=a/*/**}:go", "/v1/{name=a/**}/{other=**}" }) |path| {
        try expectRejected(&.{.{ .verb = "GET", .path = path }}, "a.S: the service has no google.api.default_host option");
    }
}

const accepted = "a.S: the service has no google.api.default_host option";

test "a path variable must be a string, integer or enum field" {
    for ([_][]const u8{
        "name", "other", "wrapped", "child.name", "child.child.wrapped", "id", "wrapped_id", "child.id",
        "kind",
    }) |field| try expectPathField(field, accepted);
    for ([_][]const u8{
        "names",          "picked",       "child",     "gone",          "children.name", "picked_child.name",
        "recursive.name", "any.type_url", "name.name", "wrapped.value", "flag",          "data",
        "ratio",          "mixed_kind",
    }) |field| {
        var buffer: [128]u8 = undefined;
        try expectPathField(field, try std.fmt.bufPrint(&buffer, "a.S.Get: the path variable {s} is not a string, integer or enum field", .{field}));
    }
    for (std.enums.values(descriptor.Field.Type)) |field_type| {
        const usable = switch (field_type) {
            .string, .int32, .int64, .uint32, .uint64, .sint32, .sint64, .fixed32, .fixed64, .sfixed32, .sfixed64 => true,
            else => false,
        };
        try testing.expectEqual(usable, model.isPathType(field_type));
    }
}

fn expectPathField(field: []const u8, expected: []const u8) !void {
    inline for (.{ "/v1/{{{s}}}", "/v1/{{name}}/{{{s}=a/*}}:go" }) |format| {
        var buffer: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, format, .{field});
        try expectRejected(&.{ .{ .verb = "GET", .path = "/v1/a" }, .{ .verb = "GET", .path = path } }, expected);
    }
}

test "a body must be the whole request or a message field" {
    for ([_][]const u8{ "", "*", "child", "object" }) |body| {
        try expectRejected(&.{.{ .verb = "POST", .path = "/v1/a", .body = body }}, accepted);
    }
    for ([_][]const u8{ "name", "wrapped", "wrapped_id", "children", "picked_child", "recursive", "time", "any", "gone" }) |body| {
        var buffer: [128]u8 = undefined;
        const expected = try std.fmt.bufPrint(&buffer, "a.S.Get: the body {s} is not a message field", .{body});
        try expectRejected(&.{.{ .verb = "POST", .path = "/v1/a", .body = body }}, expected);
    }
}

/// Returns the items field of a method with these fields.
fn itemsField(request: []const descriptor.Field, response: []const descriptor.Field) !?[]const u8 {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = [_]descriptor.File{.{ .name = "a.proto", .package = "a", .syntax = "proto3", .messages = &.{
        .{ .name = "Request", .fields = request },
        .{ .name = "Response", .fields = response },
    } }};
    const m: model.Model = try .init(arena.allocator(), &files);
    const paging = m.pagination(.{ .name = "List", .input = ".a.Request", .output = ".a.Response" }) orelse return null;
    return paging.items_field;
}

test "List methods are found by their fields" {
    const token: descriptor.Field = .{ .name = "page_token", .number = 1, .type = .string };
    const size: descriptor.Field = .{ .name = "page_size", .number = 2, .type = .int32 };
    const next: descriptor.Field = .{ .name = "next_page_token", .number = 1, .type = .string };
    const things: descriptor.Field = .{ .name = "things", .number = 3, .type = .message, .type_name = ".a.Request", .repeated = true };
    const warnings: descriptor.Field = .{ .name = "warnings", .number = 2, .type = .message, .type_name = ".google.protobuf.StringValue", .repeated = true };
    try testing.expectEqualStrings("things", (try itemsField(&.{ token, size }, &.{ next, warnings, things })).?);
    try testing.expectEqual(null, try itemsField(&.{ token, size }, &.{ next, warnings }));
    try testing.expectEqual(null, try itemsField(&.{token}, &.{ next, things }));
    try testing.expectEqual(null, try itemsField(&.{ token, size }, &.{things}));
    var numbered = token;
    numbered.type = .int32;
    try testing.expectEqual(null, try itemsField(&.{ numbered, size }, &.{ next, things }));

    // Cloud SQL lists warnings before its items.
    const api_warnings: descriptor.Field = .{ .name = "warnings", .number = 2, .type = .message, .type_name = ".a.Request", .repeated = true };
    const items: descriptor.Field = .{ .name = "items", .number = 3, .type = .message, .type_name = ".a.Request", .repeated = true };
    try testing.expectEqualStrings("items", (try itemsField(&.{ token, size }, &.{ next, api_warnings, items })).?);
    try testing.expectEqualStrings("items", (try itemsField(&.{ token, size }, &.{ next, items, api_warnings })).?);
    // Otherwise the lowest number counts, not the order.
    try testing.expectEqualStrings("warnings", (try itemsField(&.{ token, size }, &.{ next, things, api_warnings })).?);
    var names = items;
    names.type = .string;
    try testing.expectEqualStrings("things", (try itemsField(&.{ token, size }, &.{ next, names, things })).?);

    // BigQuery uses max_results, which is often a wrapper.
    for ([_]descriptor.Field{
        .{ .name = "max_results", .number = 2, .type = .int32 },
        .{ .name = "max_results", .number = 2, .type = .uint32 },
        .{ .name = "max_results", .number = 2, .type = .message, .type_name = ".google.protobuf.UInt32Value" },
        .{ .name = "page_size", .number = 2, .type = .message, .type_name = ".google.protobuf.Int32Value" },
    }) |limit| try testing.expectEqualStrings("things", (try itemsField(&.{ token, limit }, &.{ next, things })).?);
    try testing.expectEqual(null, try itemsField(&.{ token, .{ .name = "max_results", .number = 2, .type = .string } }, &.{ next, things }));

    // The pager cannot set a token inside a oneof.
    var picked = token;
    picked.oneof_index = 0;
    try testing.expectEqual(null, try itemsField(&.{ picked, size }, &.{ next, things }));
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
    try expectOperationRejected(.{ .response_type = "google.protobuf.Any", .metadata_type = "Progress" }, "a.v1.S.Start: operation_info: google.protobuf.Any is not supported");
    try expectOperationRejected(.{ .response_type = "Result", .metadata_type = "google.protobuf.Value" }, "a.v1.S.Start: operation_info: google.protobuf.Value is not supported");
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

    m = try .init(arena.allocator(), &operationFiles(.{ .response_type = "Result", .metadata_type = "google.protobuf.Any" }));
    try m.addService(try m.findService("a.v1.S"));
}

fn expectStreaming(method: descriptor.Method, problem: ?[]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const bindings: []const descriptor.Binding = &.{.{ .verb = "GET", .path = "/v1/x" }};
    var tested = method;
    tested.name = "Watch";
    tested.input = ".a.M";
    const files = [_]descriptor.File{.{
        .name = "a.proto",
        .package = "a",
        .syntax = "proto3",
        .messages = &.{.{ .name = "M" }},
        .services = &.{.{
            .name = "S",
            .default_host = "example.com",
            .methods = &.{ .{ .name = "Get", .input = ".a.M", .output = ".a.M", .bindings = bindings }, tested },
        }},
    }};
    var m: model.Model = try .init(arena.allocator(), &files);
    const service = try m.findService("a.S");
    if (problem) |text| {
        try testing.expectError(error.Rejected, m.addService(service));
        try testing.expectEqualStrings(text, m.problem);
    } else try m.addService(service);
}

test "methods that only gRPC can call are left out" {
    const bindings: []const descriptor.Binding = &.{.{ .verb = "GET", .path = "/v1/x" }};
    // These would be rejected if the client had them.
    try expectStreaming(.{ .output = ".a.M", .server_streaming = true }, null);
    try expectStreaming(.{ .output = ".a.M", .client_streaming = true }, null);
    try expectStreaming(.{ .output = ".a.M" }, null);
    // Not left out.
    try expectStreaming(.{ .output = ".google.api.HttpBody", .server_streaming = true, .bindings = bindings }, null);
    try expectStreaming(.{ .output = ".google.api.HttpBody", .bindings = bindings }, null);
}

test "streamed responses must be JSON objects" {
    const bindings: []const descriptor.Binding = &.{.{ .verb = "GET", .path = "/v1/x" }};
    for ([_][]const u8{ ".a.M", ".google.protobuf.Empty", ".google.protobuf.Struct" }) |output| {
        try expectStreaming(.{ .output = output, .server_streaming = true, .bindings = bindings }, null);
    }
    for ([_][]const u8{ "Value", "ListValue", "Timestamp", "FieldMask" }) |name| {
        var output: [64]u8 = undefined;
        var problem: [128]u8 = undefined;
        try expectStreaming(
            .{ .output = try std.fmt.bufPrint(&output, ".google.protobuf.{s}", .{name}), .server_streaming = true, .bindings = bindings },
            try std.fmt.bufPrint(&problem, "a.S.Watch: google.protobuf.{s} as a streamed response is not supported", .{name}),
        );
    }
}

/// Returns whether the client has a method with this request and HTTP body.
fn rawOmission(fields: []const descriptor.Field, input: []const u8, body: []const u8) !?model.Omission {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = [_]descriptor.File{ .{
        .name = "httpbody.proto",
        .package = "google.api",
        .syntax = "proto3",
        .messages = &.{.{ .name = "HttpBody" }},
    }, .{
        .name = "a.proto",
        .package = "a",
        .syntax = "proto3",
        .messages = &.{ .{ .name = "M" }, .{ .name = "Raw", .fields = fields, .oneofs = &.{.{ .name = "o" }} } },
        .services = &.{.{
            .name = "S",
            .default_host = "example.com",
            .methods = &.{
                .{ .name = "Get", .input = ".a.M", .output = ".a.M", .bindings = &.{.{ .verb = "GET", .path = "/v1/x" }} },
                .{ .name = "Send", .input = input, .output = ".a.M", .bindings = &.{.{ .verb = "POST", .path = "/v1/x", .body = body }} },
            },
        }},
    } };
    var m: model.Model = try .init(arena.allocator(), &files);
    const service = try m.findService("a.S");
    try m.addService(service);
    try testing.expectEqual(null, m.omission(service.descriptor.methods[0]));
    return m.omission(service.descriptor.methods[1]);
}

test "methods that send raw data need one field for it, which is the body" {
    const raw: descriptor.Field = .{ .name = "data", .number = 1, .type = .message, .type_name = ".google.api.HttpBody" };
    var second = raw;
    second.name = "more";
    var repeated = raw;
    repeated.repeated = true;
    var in_oneof = raw;
    in_oneof.oneof_index = 0;
    for ([_][]const u8{ "data", "*" }) |body| try testing.expectEqual(null, try rawOmission(&.{raw}, ".a.Raw", body));
    try testing.expectEqual(.raw_data, try rawOmission(&.{raw}, ".a.Raw", ""));
    try testing.expectEqual(.raw_data, try rawOmission(&.{ raw, second }, ".a.Raw", "*"));
    try testing.expectEqual(.raw_data, try rawOmission(&.{repeated}, ".a.Raw", "*"));
    try testing.expectEqual(.raw_data, try rawOmission(&.{in_oneof}, ".a.Raw", "*"));
    try testing.expectEqual(.raw_data, try rawOmission(&.{raw}, ".google.api.HttpBody", "*"));
}
