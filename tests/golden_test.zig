const std = @import("std");
const generator = @import("generator");
const testing = std.testing;

const service: generator.Service = .{
    .name = "golden.library.v1.Library",
    .module = "golden_library_v1",
    .config = @embedFile("golden/library_config.json"),
    .service_yaml = @embedFile("golden/library.yaml"),
};

test "the library descriptor set generates the expected files" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var problem: []const u8 = "";
    const files = try generator.generate(arena.allocator(), @embedFile("golden/library.binpb"), &.{service}, &problem);
    try testing.expectEqual(2, files.len);
    for (files) |file| {
        const expected = if (std.mem.eql(u8, file.path, "golden/library/v1.zig"))
            @embedFile("golden/expected/golden/library/v1.zig")
        else if (std.mem.eql(u8, file.path, "golden/shared.zig"))
            @embedFile("golden/expected/golden/shared.zig")
        else
            return error.UnexpectedFile;
        try testing.expectEqualStrings(expected, file.source);
    }
}

fn expectRejected(descriptor_set: []const u8, requested: generator.Service, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var problem: []const u8 = "";
    try testing.expectError(error.Rejected, generator.generate(arena.allocator(), descriptor_set, &.{requested}, &problem));
    try testing.expectEqualStrings(expected, problem);
}

test "bad inputs are explained" {
    const library = @embedFile("golden/library.binpb");
    var requested = service;
    requested.name = "golden.library.v1.Missing";
    try expectRejected(library, requested, "golden.library.v1.Missing: service not found");
    requested = service;
    requested.module = "wrong";
    try expectRejected(library, requested, "golden.library.v1.Library: belongs to module golden_library_v1, not wrong");
    requested = service;
    requested.config = "[";
    try expectRejected(library, requested, "golden.library.v1.Library: the gRPC service config is malformed");
    requested = service;
    requested.proto_files = &.{ "library.proto", "other.proto" };
    try expectRejected(library, requested, "other.proto: not in the descriptor set; add it to proto_files in build.zig");
    try expectRejected("\x0a\xff", service, "the descriptor set is malformed");
}
