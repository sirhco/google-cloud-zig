//! Usage: generator protos <services.zon> <googleapis>
//!        generator code <services.zon> <googleapis> <descriptor set> <output directory>
//!
//! "protos" prints the proto files that the descriptor set must hold, for protoc.
//! "code" replaces the output directory with a Zig file for each module, and
//! modules.zon, which lists them for build.zig.

const std = @import("std");
const folder = @import("folder.zig");
const generate = @import("generate.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The contents of services.zon.
const Config = struct {
    apis: []const struct {
        /// A folder of googleapis, such as "google/cloud/secretmanager/v1".
        dir: []const u8,
        /// The names of the services to generate. Null means every one.
        services: ?[]const []const u8 = null,
        /// Where to check long-running operations, such as
        /// "/v1/{name=operations/**}", if the API's own files do not say.
        get_operation: ?[]const u8 = null,
        /// Whether the service reads and writes enums by name, not number.
        enum_names: bool = false,
    } = &.{},
    /// APIs that are described by a discovery document instead of protos. The
    /// documents are in the folder "discoveries" next to services.zon.
    discoveries: []const struct {
        /// Such as "storage.v1.json".
        file: []const u8,
        /// Where its types go, such as "google.storage.v1".
        package: []const u8,
    } = &.{},
};

const Command = enum { protos, code };

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const command = (if (args.len > 1) std.meta.stringToEnum(Command, args[1]) else null) orelse return usage();
    const expected_args: usize = switch (command) {
        .protos => 4,
        .code => 6,
    };
    if (args.len != expected_args) return usage();
    var problem: []const u8 = "";
    run(init, args, command, &problem) catch |err| switch (err) {
        error.Rejected => {
            std.debug.print("error: {s}\n", .{problem});
            return 1;
        },
        else => |e| return e,
    };
    return 0;
}

fn usage() u8 {
    std.debug.print(
        \\usage: generator protos <services.zon> <googleapis>
        \\       generator code <services.zon> <googleapis> <descriptor set> <output directory>
        \\
    , .{});
    return 2;
}

fn run(init: std.process.Init, args: []const [:0]const u8, command: Command, problem: *[]const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const config = try readConfig(init, args[2], problem);
    const folders = try arena.alloc(folder.Folder, config.apis.len);
    for (folders, config.apis) |*f, api| f.* = try folder.read(arena, io, args[3], api.dir, problem);

    switch (command) {
        .protos => {
            var buffer: [4096]u8 = undefined;
            var stdout = Io.File.stdout().writer(io, &buffer);
            for (folders) |f| for (f.protos) |name| try stdout.interface.print("{s}\n", .{name});
            try stdout.interface.flush();
        },
        .code => {
            const cwd = Io.Dir.cwd();
            const descriptor_set = cwd.readFileAlloc(io, args[4], arena, .unlimited) catch |err| return cannotRead(arena, args[4], err, problem);
            const apis = try arena.alloc(generate.Api, folders.len);
            for (apis, config.apis, folders) |*api, entry, f| api.* = .{
                .dir = entry.dir,
                .services = entry.services,
                .config = f.config,
                .service_yaml = f.service_yaml,
                .get_operation = entry.get_operation,
                .enum_names = entry.enum_names,
            };
            const discoveries = try arena.alloc(generate.Discovery, config.discoveries.len);
            for (discoveries, config.discoveries) |*discovery, entry| {
                const path = try std.fs.path.join(arena, &.{ std.fs.path.dirname(args[2]) orelse ".", "discoveries", entry.file });
                discovery.* = .{
                    .name = try std.fmt.allocPrint(arena, "discoveries/{s}", .{entry.file}),
                    .package = entry.package,
                    .text = cwd.readFileAlloc(io, path, arena, .unlimited) catch |err| return cannotRead(arena, path, err, problem),
                };
            }
            const files = try generate.generate(arena, descriptor_set, apis, discoveries, problem);

            try cwd.deleteTree(io, args[5]);
            for (files) |file| try writeFile(arena, io, args[5], file.path, file.source);
            try writeFile(arena, io, args[5], "modules.zon", try generate.writeModules(arena, files));
        },
    }
}

fn readConfig(init: std.process.Init, path: []const u8, problem: *[]const u8) !Config {
    const arena = init.arena.allocator();
    const text = Io.Dir.cwd().readFileAllocOptions(init.io, path, arena, .unlimited, .of(u8), 0) catch |err| return cannotRead(arena, path, err, problem);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(Config, .{
        .gpa = init.gpa,
        .arena = arena,
        .source = text,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseZon => {
            problem.* = try std.fmt.allocPrint(arena, "the list of APIs is malformed\n{f}", .{diagnostics.fmt(path)});
            return error.Rejected;
        },
    };
}

fn writeFile(arena: Allocator, io: Io, dir: []const u8, name: []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(arena, &.{ dir, name });
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn cannotRead(arena: Allocator, path: []const u8, err: anyerror, problem: *[]const u8) error{ Rejected, OutOfMemory } {
    problem.* = try std.fmt.allocPrint(arena, "cannot read {s}: {t}", .{ path, err });
    return error.Rejected;
}
