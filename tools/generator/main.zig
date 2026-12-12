//! Usage: generator <descriptor set> <services.zon> <service config root> <output directory>

const std = @import("std");
const generate = @import("generate.zig");
const Io = std.Io;

/// The contents of services.zon.
const Config = struct {
    services: []const struct {
        /// Passed to protoc by build.zig; not used here.
        proto_files: []const []const u8,
        service: []const u8,
        /// Relative to the service config root.
        service_config: []const u8,
        module: []const u8,
    },
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 5) {
        std.debug.print("usage: generator <descriptor set> <services.zon> <service config root> <output directory>\n", .{});
        return 2;
    }
    const cwd = Io.Dir.cwd();
    const descriptor_set = try cwd.readFileAlloc(io, args[1], arena, .unlimited);
    const config_text = try cwd.readFileAllocOptions(io, args[2], arena, .unlimited, .of(u8), 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const config = std.zon.parse.fromSlice(Config, .{
        .gpa = init.gpa,
        .arena = arena,
        .source = config_text,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseZon => {
            std.debug.print("error: {s} is not a valid services.zon file\n", .{args[2]});
            return 1;
        },
    };

    const services = try arena.alloc(generate.Service, config.services.len);
    for (services, config.services) |*service, entry| {
        const path = try std.fs.path.join(arena, &.{ args[3], entry.service_config });
        service.* = .{
            .name = entry.service,
            .module = entry.module,
            .config = try cwd.readFileAlloc(io, path, arena, .unlimited),
        };
    }

    var problem: []const u8 = "";
    const files = generate.generate(arena, descriptor_set, services, &problem) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Rejected => {
            std.debug.print("error: {s}\n", .{problem});
            return 1;
        },
    };
    for (files) |file| {
        const path = try std.fs.path.join(arena, &.{ args[4], file.path });
        try cwd.createDirPath(io, std.fs.path.dirname(path).?);
        try cwd.writeFile(io, .{ .sub_path = path, .data = file.source });
    }
    return 0;
}
