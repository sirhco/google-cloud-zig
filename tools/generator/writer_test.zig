const std = @import("std");
const descriptor = @import("descriptor.zig");
const model = @import("model.zig");
const Settings = @import("service_config.zig").Settings;
const writer = @import("writer.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;

test "a comment line starting with a slash is still a doc comment" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = [_]descriptor.File{.{
        .name = "a.proto",
        .package = "a",
        .syntax = "proto3",
        // What protoc reports for "/// First." and "///second/".
        .enums = &.{.{ .name = "E", .comment = "/ First.\n/second/\n", .values = &.{.{ .name = "ZERO" }} }},
    }};
    var m: model.Model = try .init(arena.allocator(), &files);
    m.types.get(".a.E").?.reachable = true;
    const source = (try writer.writePackage(&m, "a", &.{})).source;
    // Zig reads "////" as an ordinary comment.
    try testing.expect(std.mem.find(u8, source, "\n/// / First.\n/// /second/\npub const E = ") != null);
}

const Method = descriptor.Method;

/// A method that takes and returns "M".
fn method(name: []const u8) Method {
    return .{ .name = name, .input = ".a.M", .output = ".a.M", .bindings = &.{.{ .verb = "GET", .path = "/v1/a" }} };
}

/// Generates package "a" with service "S" and returns its source.
fn write(m: *model.Model) ![]const u8 {
    const service = try m.findService("a.S");
    try m.addService(service);
    const settings = try m.arena.alloc(Settings, service.descriptor.methods.len);
    @memset(settings, .{});
    return (try writer.writePackage(m, "a", &.{.{ .service = service, .settings = settings }})).source;
}

fn expectClash(methods: []const Method, messages: []const descriptor.Message, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = [_]descriptor.File{.{
        .name = "a.proto",
        .package = "a",
        .syntax = "proto3",
        .messages = messages,
        .services = &.{.{ .name = "S", .default_host = "a.example.com", .methods = methods }},
    }};
    var m: model.Model = try .init(arena.allocator(), &files);
    try testing.expectError(error.Rejected, write(&m));
    try testing.expectEqualStrings(expected, m.problem);
}

test "names that clash in the generated code are rejected" {
    const empty = [_]descriptor.Message{.{ .name = "M" }};
    // Each clashes with a declaration every client has.
    try expectClash(&.{method("Methods")}, &empty, "a: the generated code is not valid Zig: duplicate struct member name 'methods'");
    try expectClash(&.{method("Init")}, &empty, "a: the generated code is not valid Zig: duplicate struct member name 'init'");
    try expectClash(&.{ method("Get"), method("get") }, &empty, "a: the generated code is not valid Zig: duplicate struct member name 'get'");
    // The oneof "choice" needs a type with the same name as the nested message.
    try expectClash(&.{method("Get")}, &.{.{
        .name = "M",
        .fields = &.{
            .{ .name = "a", .json_name = "a", .type = .string, .oneof_index = 0 },
            .{ .name = "b", .json_name = "b", .type = .message, .type_name = ".a.M.ChoiceOneof" },
        },
        .oneofs = &.{.{ .name = "choice" }},
        .messages = &.{.{ .name = "ChoiceOneof" }},
    }}, "a: the generated code is not valid Zig: duplicate struct member name 'ChoiceOneof'");
}

/// Generates an enum with these values.
fn writeValues(arena: Allocator, m: *model.Model, values: []const descriptor.Enum.Value) ![]const u8 {
    const files = try arena.alloc(descriptor.File, 1);
    const enums = try arena.alloc(descriptor.Enum, 1);
    enums[0] = .{ .name = "E", .values = values };
    files[0] = .{ .name = "a.proto", .package = "a", .syntax = "proto3", .enums = enums };
    m.* = try .init(arena, files);
    m.types.get(".a.E").?.reachable = true;
    return (try writer.writePackage(m, "a", &.{})).source;
}

test "an alias whose name only differs in case is left out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var m: model.Model = undefined;
    // From BigQuery's ListJobsRequest.Projection, plus another alias.
    const source = try writeValues(arena.allocator(), &m, &.{
        .{ .name = "minimal", .number = 0 },
        .{ .name = "MINIMAL", .number = 0 },
        .{ .name = "least", .number = 0 },
        .{ .name = "full", .number = 1 },
        .{ .name = "LEAST", .number = 0 },
        .{ .name = "FULL", .number = 1 },
    });
    try testing.expect(std.mem.endsWith(u8, source,
        \\pub const E = enum(i32) {
        \\    minimal = 0,
        \\    full = 1,
        \\    _,
        \\
        \\    pub const least: @This() = .minimal;
        \\};
        \\
    ));
    // Different values with the same name in Zig are still an error.
    try testing.expectError(error.Rejected, writeValues(arena.allocator(), &m, &.{
        .{ .name = "ZERO", .number = 0 },
        .{ .name = "one", .number = 1 },
        .{ .name = "ONE", .number = 2 },
    }));
    try testing.expectError(error.Rejected, writeValues(arena.allocator(), &m, &.{
        .{ .name = "zero", .number = 0 },
        .{ .name = "one", .number = 1 },
        .{ .name = "two", .number = 2 },
        .{ .name = "ONE", .number = 2 },
    }));
}

test "a message that only holds a needed type is generated without its fields" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = [_]descriptor.File{.{
        .name = "a.proto",
        .package = "a",
        .syntax = "proto3",
        .messages = &.{
            .{ .name = "M", .fields = &.{.{ .name = "child", .json_name = "child", .type = .message, .type_name = ".a.Outer.Inner" }} },
            .{
                .name = "Outer",
                .fields = &.{.{ .name = "unused", .json_name = "unused", .type = .message, .type_name = ".a.Unused" }},
                .messages = &.{ .{ .name = "Inner" }, .{ .name = "Sibling" } },
            },
            .{ .name = "Unused" },
        },
        .services = &.{.{ .name = "S", .default_host = "a.example.com", .methods = &.{method("Get")} }},
    }};
    var m: model.Model = try .init(arena.allocator(), &files);
    const source = try write(&m);
    try testing.expect(std.mem.find(u8, source, "pub const Outer = struct {\n    pub const Inner = struct {") != null);
    try testing.expect(std.mem.find(u8, source, "child: ?_root.Outer.Inner = null") != null);
    for ([_][]const u8{ "unused", "Unused", "Sibling" }) |name| try testing.expectEqual(null, std.mem.find(u8, source, name));
}

test "the header lists only files that contributed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = [_]descriptor.File{
        .{ .name = "types.proto", .package = "a", .syntax = "proto3", .messages = &.{.{ .name = "M" }} },
        .{ .name = "unused.proto", .package = "a", .syntax = "proto3", .messages = &.{.{ .name = "Unused" }} },
        .{
            .name = "service.proto",
            .package = "a",
            .syntax = "proto3",
            .services = &.{.{ .name = "S", .default_host = "a.example.com", .methods = &.{method("Get")} }},
        },
    };
    var m: model.Model = try .init(arena.allocator(), &files);
    const source = try write(&m);
    try testing.expect(std.mem.find(u8, source, "//   types.proto\n//   service.proto\n") != null);
    try testing.expectEqual(null, std.mem.find(u8, source, "unused.proto"));
}

test "a service that uses enum names says so, and so do its enums" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = [_]descriptor.File{.{
        .name = "a.proto",
        .package = "a",
        .syntax = "proto3",
        .messages = &.{.{
            .name = "M",
            .fields = &.{.{ .name = "status", .json_name = "status", .type = .@"enum", .type_name = ".a.M.Status" }},
            .enums = &.{.{ .name = "Status", .values = &.{ .{ .name = "UNDEFINED_STATUS" }, .{ .name = "DONE", .number = 2104194 } } }},
        }},
        .services = &.{.{ .name = "S", .default_host = "a.example.com", .methods = &.{method("Get")} }},
        .enum_names = true,
    }};
    var m: model.Model = try .init(arena.allocator(), &files);
    const source = try write(&m);
    try testing.expect(std.mem.find(u8, source, "        done = 2104194,\n        _,\n\n        pub const send_names = true;\n    };") != null);
    try testing.expect(std.mem.find(u8, source, ".enums = .names,\n") != null);
}
