//! Usage: generator <descriptor set> <services.zon> <service config root> <output directory> [<module file>...]
//!
//! The module files, such as "google/rpc.zig", are the outputs build.zig knows
//! about. Any other output is an error, because nothing would use it.

const std = @import("std");
const generate = @import("generate.zig");
const Io = std.Io;

/// The contents of services.zon.
const Config = struct {
    services: []const struct {
        /// Must be in the descriptor set, which build.zig makes from its own list.
        proto_files: []const []const u8,
        service: []const u8,
        /// Relative to the service config root.
        service_config: []const u8,
        /// Also relative to it. Needed only for long-running operations.
        service_yaml: ?[]const u8 = null,
        module: []const u8,
    },
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 5) {
        std.debug.print("usage: generator <descriptor set> <services.zon> <service config root> <output directory> [<module file>...]\n", .{});
        return 2;
    }
    const cwd = Io.Dir.cwd();
    const descriptor_set = cwd.readFileAlloc(io, args[1], arena, .unlimited) catch |err| return cannotRead(args[1], err);
    const config_text = cwd.readFileAllocOptions(io, args[2], arena, .unlimited, .of(u8), 0) catch |err| return cannotRead(args[2], err);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const config = std.zon.parse.fromSlice(Config, .{
        .gpa = init.gpa,
        .arena = arena,
        .source = config_text,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseZon => {
            std.debug.print("{f}\n", .{diagnostics.fmt(args[2])});
            return 1;
        },
    };

    const services = try arena.alloc(generate.Service, config.services.len);
    for (services, config.services) |*service, entry| {
        const path = try std.fs.path.join(arena, &.{ args[3], entry.service_config });
        service.* = .{
            .name = entry.service,
            .module = entry.module,
            .config = cwd.readFileAlloc(io, path, arena, .unlimited) catch |err| return cannotRead(path, err),
            .service_yaml = if (entry.service_yaml) |name| yaml: {
                const yaml_path = try std.fs.path.join(arena, &.{ args[3], name });
                break :yaml cwd.readFileAlloc(io, yaml_path, arena, .unlimited) catch |err| return cannotRead(yaml_path, err);
            } else null,
            .proto_files = entry.proto_files,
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
    const modules = args[5..];
    for (files) |file| {
        for (modules) |module| {
            if (std.mem.eql(u8, module, file.path)) break;
        } else {
            std.debug.print("error: {s}: add this module to generated_modules in build.zig\n", .{file.path});
            return 1;
        }
    }
    for (files) |file| {
        const path = try std.fs.path.join(arena, &.{ args[4], file.path });
        try cwd.createDirPath(io, std.fs.path.dirname(path).?);
        try cwd.writeFile(io, .{ .sub_path = path, .data = file.source });
    }
    return 0;
}

fn cannotRead(path: []const u8, err: anyerror) u8 {
    std.debug.print("error: cannot read {s}: {t}\n", .{ path, err });
    return 1;
}
