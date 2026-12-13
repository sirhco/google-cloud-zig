//! Compiles the expected generator output, which the golden test only compares as text.

const std = @import("std");
const gax = @import("google_cloud_gax");
const library = @import("golden_library_v1");
const shared = @import("golden_shared");

/// Analyzes every public declaration of "T", including function bodies.
fn refAll(comptime T: type) void {
    inline for (comptime std.meta.declarations(T)) |name| {
        const value = &@field(T, name);
        if (@TypeOf(value.*) == type) switch (@typeInfo(value.*)) {
            .@"struct", .@"enum", .@"union" => refAll(value.*),
            else => {},
        };
    }
}

test "the golden output compiles" {
    refAll(library);
    refAll(shared);
}

test "the golden client can be created" {
    var client: library.Library = try .init(.{
        .gpa = std.testing.allocator,
        .io = std.testing.io,
        .credentials = @import("google_cloud_auth").anonymous,
    });
    defer client.deinit();
    try std.testing.expectEqualStrings("https://library.example.com", client.transport.endpoint);
    try std.testing.expectEqual(gax.Method, @TypeOf(library.Library.methods.list_books));
}
