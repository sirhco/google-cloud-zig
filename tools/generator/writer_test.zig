const std = @import("std");
const descriptor = @import("descriptor.zig");
const model = @import("model.zig");
const writer = @import("writer.zig");
const testing = std.testing;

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
    const source = try writer.writePackage(&m, "a", &.{});
    // Zig reads "////" as an ordinary comment.
    try testing.expect(std.mem.find(u8, source, "\n/// / First.\n/// /second/\npub const E = ") != null);
}
