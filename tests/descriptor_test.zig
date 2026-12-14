const std = @import("std");
const descriptor = @import("generator").descriptor;
const testing = std.testing;

fn findFile(files: []const descriptor.File, name: []const u8) !descriptor.File {
    for (files) |file| if (std.mem.eql(u8, file.name, name)) return file;
    return error.FileNotFound;
}

fn findField(message: descriptor.Message, name: []const u8) !descriptor.Field {
    for (message.fields) |field| if (std.mem.eql(u8, field.name, name)) return field;
    return error.FieldNotFound;
}

test "decodes messages, fields, comments and options" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = try descriptor.decode(arena.allocator(), @embedFile("golden/library/library.binpb"));
    const file = try findFile(files, "library.proto");
    try testing.expectEqualStrings("golden.library.v1", file.package);
    try testing.expectEqualStrings("proto3", file.syntax);

    const book = file.messages[0];
    try testing.expectEqualStrings("Book", book.name);
    try testing.expectEqualStrings(" A book.\n", book.comment);
    try testing.expectEqualStrings("access", book.oneofs[0].name);
    try testing.expectEqualStrings(" How the book can be obtained.\n", book.oneofs[0].comment);
    try testing.expectEqualStrings(" On the shelf.\n", book.enums[0].values[1].comment);
    try testing.expectEqualStrings(" A chapter.\n", book.messages[0].comment);

    const pages = try findField(book, "pages");
    try testing.expect(pages.optional);
    try testing.expectEqual(null, pages.oneof_index);
    try testing.expectEqual(.int64, pages.type);
    try testing.expectEqualStrings("ISBN", (try findField(book, "isbn")).json_name);
    const bundle = try findField(book, "bundle");
    try testing.expectEqual(0, bundle.oneof_index);
    try testing.expectEqualStrings(".golden.library.v1.Book", bundle.type_name);
    try testing.expect((try findField(book, "chapters")).repeated);
    var map_entries: usize = 0;
    for (book.messages) |nested| map_entries += @intFromBool(nested.is_map_entry);
    try testing.expectEqual(4, map_entries);
}

test "decodes services, hosts and HTTP rules" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = try descriptor.decode(arena.allocator(), @embedFile("golden/library/library.binpb"));
    const service = (try findFile(files, "library.proto")).services[0];
    try testing.expectEqualStrings("library.example.com", service.default_host);
    try testing.expectEqualStrings(" Manages books.\n\n A second paragraph.\n", service.comment);
    const list = service.methods[0];
    try testing.expectEqualStrings(".golden.library.v1.ListBooksRequest", list.input);
    try testing.expectEqual(2, list.bindings.len);
    try testing.expectEqualStrings("GET", list.bindings[1].verb);
    try testing.expectEqualStrings("/v1/{parent=rooms/*/shelves/*}/books", list.bindings[1].path);
    const update = service.methods[1];
    try testing.expectEqualStrings("PATCH", update.bindings[0].verb);
    try testing.expectEqualStrings("book", update.bindings[0].body);
    try testing.expect(!update.client_streaming);
    try testing.expect(!update.server_streaming);
}

test "detects which side of a method streams" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = try descriptor.decode(arena.allocator(), @embedFile("golden/library/library.binpb"));
    const methods = (try findFile(files, "library.proto")).services[0].methods;
    for ([_]struct { []const u8, bool, bool }{
        .{ "StreamBooks", false, true },
        .{ "UploadBooks", true, false },
        .{ "DiscussBooks", true, true },
    }) |case| {
        const name, const client_streaming, const server_streaming = case;
        for (methods) |method| {
            if (!std.mem.eql(u8, method.name, name)) continue;
            try testing.expectEqual(client_streaming, method.client_streaming);
            try testing.expectEqual(server_streaming, method.server_streaming);
            break;
        } else return error.MissingMethod;
    }
}

test "detects proto2 files" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const proto2 = try descriptor.decode(arena.allocator(), @embedFile("golden/reject/reject_proto2.binpb"));
    try testing.expectEqualStrings("proto2", (try findFile(proto2, "reject_proto2.proto")).syntax);
}
