//! Compiles the expected generator output, which the golden test only compares as text.

const std = @import("std");
const gax = @import("google_cloud_gax");
const wkt = @import("google_cloud_wkt");
const library = @import("golden_library_v1");
const shared = @import("golden_shared");
const zoo = @import("golden_zoo_v1");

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
    refAll(zoo);
}

test "wrapped fields keep the difference between unset and zero" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const cases = [_]struct { library.Wrapped, []const u8 }{
        .{ .{}, "{}" },
        .{
            .{ .a_bool = false, .a_int64 = 0, .a_string = "", .a_bytes = "" },
            \\{"aBool":false,"aBytes":"","aInt64":"0","aString":""}
        },
        .{
            .{
                .a_bool = true,
                .a_bytes = "hi",
                .a_double = 1.5,
                .a_float = 0.5,
                .a_int32 = -1,
                .a_int64 = std.math.maxInt(i64),
                .a_string = "s",
                .a_uint32 = 2,
                .a_uint64 = std.math.maxInt(u64),
                .numbers = &.{ 0, 3 },
                .blobs = .{ .entries = &.{.{ .key = "k", .value = "hi" }} },
                .choice = .{ .data = "" },
            },
            \\{"aBool":true,"aBytes":"aGk=","aDouble":1.5,"aFloat":0.5,"aInt32":-1,"aInt64":"9223372036854775807","aString":"s","aUint32":2,"aUint64":"18446744073709551615","numbers":["0","3"],"blobs":{"k":"aGk="},"data":""}
        },
    };
    for (cases) |case| {
        const text = try wkt.json.encodeAlloc(arena.allocator(), case[0]);
        try std.testing.expectEqualStrings(case[1], text);
        try std.testing.expectEqualDeep(case[0], try wkt.json.decode(library.Wrapped, arena.allocator(), text));
    }
    try std.testing.expectEqualDeep(library.Wrapped{}, try wkt.json.decode(library.Wrapped, arena.allocator(), "{\"aBool\":null,\"text\":null}"));
}

test "streaming methods are streams, and the client leaves out what it cannot call" {
    const Library = library.Library;
    const StreamBooks = @typeInfo(@TypeOf(Library.streamBooks)).@"fn";
    try std.testing.expectEqual(gax.Error!gax.Stream(library.ListBooksResponse), StreamBooks.return_type.?);
    // A stream is not a list with pages.
    try std.testing.expect(!@hasDecl(Library, "StreamBooksPager"));
    inline for (.{ "countBooks", "uploadBooks", "discussBooks", "watchBooks" }) |name| try std.testing.expect(!@hasDecl(Library, name));
    inline for (.{ "upload_books", "discuss_books", "watch_books" }) |name| try std.testing.expect(!@hasDecl(Library.methods, name));
    try std.testing.expect(!@hasDecl(library, "UploadBooksRequest"));
}

fn ReturnType(comptime function: anytype) type {
    return @typeInfo(@TypeOf(function)).@"fn".return_type.?;
}

test "data other than JSON is sent and returned as it is" {
    const Library = library.Library;
    try std.testing.expectEqual(gax.Error!gax.RawResponse, ReturnType(Library.fetchCover));
    try std.testing.expectEqual(gax.Error!gax.RawStream, ReturnType(Library.downloadBook));
    try std.testing.expectEqual(gax.Error!gax.Response(library.Book), ReturnType(Library.receiveCover));
    try std.testing.expectEqual(?wkt.HttpBody, @FieldType(library.ReceiveCoverRequest, "cover"));
    try std.testing.expect(Library.methods.fetch_cover.raw_response);
    try std.testing.expect(Library.methods.download_book.raw_response);
    try std.testing.expect(!Library.methods.receive_cover.raw_response);

    // Discovery documents describe the type themselves, under two names.
    try std.testing.expectEqual(gax.Error!gax.RawResponse, ReturnType(zoo.Zoo.animalsDraw));
    try std.testing.expectEqual(gax.Error!gax.Response(zoo.Animal), ReturnType(zoo.Zoo.animalsPaint));
    try std.testing.expectEqual(?wkt.HttpBody, @FieldType(zoo.AnimalsPaintRequest, "body"));
    try std.testing.expect(!@hasField(zoo.AnimalsPaintRequest, "clear"));
    try std.testing.expect(!@hasDecl(zoo, "HttpBody"));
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

test "a discovery document's patterns, masks, empty types and free-form bodies" {
    const methods = zoo.Zoo.methods;
    // A name of another kind must not reach the service: one URL often serves several.
    try std.testing.expectEqualStrings("/zoo/v1/{name=cages/*/animals/*}", methods.animals_delete.bindings[0].path);
    try std.testing.expectEqualStrings("/zoo/v1/{name=cages/**}:release", methods.animals_release.bindings[0].path);
    // Other patterns are left for the service to check.
    try std.testing.expectEqualStrings("/zoo/v1/{name=**}:wake", methods.animals_wake.bindings[0].path);

    // With a mask, a field that is named but unset is removed. Without one, "clear" does that.
    try std.testing.expect(!@hasField(zoo.AnimalsUpdateRequest, "clear"));
    try std.testing.expect(@hasField(zoo.AnimalsUpdateRequest, "update_mask"));
    try std.testing.expect(@hasField(zoo.AnimalsPatchRequest, "clear"));

    try std.testing.expectEqual(?zoo.WakeAnimalRequest, @FieldType(zoo.AnimalsWakeRequest, "body"));
    try std.testing.expectEqual(?wkt.Struct, @FieldType(zoo.AnimalsAskRequest, "body"));
    try std.testing.expectEqual([]const wkt.ListValue, @FieldType(zoo.Animal, "scores"));
    try std.testing.expectEqual(gax.Error!void, @typeInfo(@TypeOf(zoo.Zoo.animalsRelease)).@"fn".return_type.?);
    try std.testing.expect(!@hasDecl(zoo, "Empty"));
}
