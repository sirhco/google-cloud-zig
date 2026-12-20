//! Usage: docs_trim <sources.tar> <output.tar> <module>=<file>...
//!
//! Zig's documentation puts every Zig file under a module's folder into
//! sources.tar. The generated modules share folders, such as src/generated/google
//! for google_api, so each would bring along most of the others. This copies
//! sources.tar, keeping only <file> for each <module> named, and everything of
//! the modules not named.

const std = @import("std");

/// A module whose only file in the documentation is `file`.
pub const Root = struct { module: []const u8, file: []const u8 };

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) {
        std.debug.print("usage: docs_trim <sources.tar> <output.tar> <module>=<file>...\n", .{});
        return 2;
    }
    const roots = try arena.alloc(Root, args.len - 3);
    for (args[3..], roots) |arg, *root| {
        const equals = std.mem.indexOfScalar(u8, arg, '=') orelse {
            std.debug.print("error: expected <module>=<file>, got {s}\n", .{arg});
            return 2;
        };
        root.* = .{ .module = arg[0..equals], .file = arg[equals + 1 ..] };
    }

    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const in_file = try cwd.openFile(io, args[1], .{});
    defer in_file.close(io);
    const out_file = try cwd.createFile(io, args[2], .{});
    defer out_file.close(io);
    var in_buffer: [64 * 1024]u8 = undefined;
    var out_buffer: [64 * 1024]u8 = undefined;
    var in_reader = in_file.reader(io, &in_buffer);
    var out_writer = out_file.writer(io, &out_buffer);
    try trim(&in_reader.interface, &out_writer.interface, roots);
    try out_writer.interface.flush();
    return 0;
}

/// Whether the documentation keeps `name`, a path in sources.tar such as "google_api/api.zig".
pub fn keep(name: []const u8, roots: []const Root) bool {
    const slash = std.mem.indexOfScalar(u8, name, '/') orelse return true;
    for (roots) |root| {
        if (std.mem.eql(u8, name[0..slash], root.module)) return std.mem.eql(u8, name[slash + 1 ..], root.file);
    }
    return true;
}

/// Copies the tar file in `reader` to `writer`, leaving out the files that `keep` rejects.
pub fn trim(reader: *std.Io.Reader, writer: *std.Io.Writer, roots: []const Root) !void {
    var name_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var files = std.tar.Iterator.init(reader, .{ .file_name_buffer = &name_buffer, .link_name_buffer = &link_buffer });
    var tar: std.tar.Writer = .{ .underlying_writer = writer };
    while (try files.next()) |file| {
        if (file.kind != .file or !keep(file.name, roots)) continue;
        try tar.writeFileStream(file.name, file.size, files.reader, .{ .mode = file.mode });
        files.unread_file_bytes = 0;
    }
}

test "a generated module keeps only its own file" {
    const roots = [_]Root{.{ .module = "google_api", .file = "api.zig" }};
    try std.testing.expect(keep("google_api/api.zig", &roots));
    try std.testing.expect(!keep("google_api/cloud/compute/v1.zig", &roots));
    try std.testing.expect(!keep("google_api/apikeys/v2.zig", &roots));
}

test "other modules keep every file" {
    const roots = [_]Root{.{ .module = "google_api", .file = "api.zig" }};
    try std.testing.expect(keep("std/std.zig", &roots));
    try std.testing.expect(keep("google_cloud_gax/internal/bind.zig", &roots));
    try std.testing.expect(keep("google_api_apikeys_v2/v2.zig", &roots));
    try std.testing.expect(keep("no_folder.zig", &roots));
}

test "trim copies the kept files and drops the rest" {
    var input: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer input.deinit();
    var tar: std.tar.Writer = .{ .underlying_writer = &input.writer };
    try tar.writeFileBytes("google_api/api.zig", "pub const a = 1;\n", .{});
    try tar.writeFileBytes("google_api/cloud/compute/v1.zig", "pub const b = 2;\n", .{});
    try tar.writeFileBytes("std/std.zig", "pub const c = 3;\n", .{});

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var reader: std.Io.Reader = .fixed(input.written());
    const roots = [_]Root{.{ .module = "google_api", .file = "api.zig" }};
    try trim(&reader, &output.writer, &roots);

    var result: std.Io.Reader = .fixed(output.written());
    var name_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var files = std.tar.Iterator.init(&result, .{ .file_name_buffer = &name_buffer, .link_name_buffer = &link_buffer });
    var contents: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer contents.deinit();

    const first = (try files.next()).?;
    try std.testing.expectEqualStrings("google_api/api.zig", first.name);
    try files.streamRemaining(first, &contents.writer);
    try std.testing.expectEqualStrings("pub const a = 1;\n", contents.written());
    contents.clearRetainingCapacity();

    const second = (try files.next()).?;
    try std.testing.expectEqualStrings("std/std.zig", second.name);
    try files.streamRemaining(second, &contents.writer);
    try std.testing.expectEqualStrings("pub const c = 3;\n", contents.written());

    try std.testing.expectEqual(null, try files.next());
}
