//! Finds the files of one API in its folder of googleapis.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Folder = struct {
    /// Relative to the root of googleapis, and sorted.
    protos: []const []const u8,
    /// The text of the gRPC service config, if there is one.
    config: ?[]const u8,
    /// The text of the service YAML file, if there is one.
    service_yaml: ?[]const u8,
};

/// Reads the folder "dir" in "root". On error.Rejected, "problem" explains why.
pub fn read(arena: Allocator, io: Io, root: []const u8, dir: []const u8, problem: *[]const u8) error{ Rejected, OutOfMemory }!Folder {
    const path = try std.fs.path.join(arena, &.{ root, dir });
    return readFrom(arena, io, path, dir, problem) catch |err| switch (err) {
        error.Rejected, error.OutOfMemory => |e| return e,
        else => return reject(arena, problem, "cannot read {s}: {t}", .{ path, err }),
    };
}

fn readFrom(arena: Allocator, io: Io, path: []const u8, dir: []const u8, problem: *[]const u8) !Folder {
    var handle = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer handle.close(io);
    var protos: std.ArrayList([]const u8) = .empty;
    var folder: Folder = .{ .protos = &.{}, .config = null, .service_yaml = null };
    var entries = handle.iterate();
    while (try entries.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".proto")) {
            try protos.append(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, entry.name }));
        } else if (std.mem.endsWith(u8, entry.name, "_grpc_service_config.json")) {
            if (folder.config != null) return reject(arena, problem, "{s}: the folder has more than one gRPC service config", .{dir});
            folder.config = try handle.readFileAlloc(io, entry.name, arena, .unlimited);
        } else if (std.mem.endsWith(u8, entry.name, ".yaml")) {
            // Other YAML files configure Google's own generators.
            const text = try handle.readFileAlloc(io, entry.name, arena, .unlimited);
            if (!isServiceYaml(text)) continue;
            if (folder.service_yaml != null) return reject(arena, problem, "{s}: the folder has more than one service YAML file", .{dir});
            folder.service_yaml = text;
        }
    }
    std.mem.sortUnstable([]const u8, protos.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    folder.protos = protos.items;
    return folder;
}

fn isServiceYaml(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (std.mem.eql(u8, line, "type: google.api.Service")) return true;
    return false;
}

fn reject(arena: Allocator, problem: *[]const u8, comptime fmt: []const u8, args: anytype) error{ Rejected, OutOfMemory } {
    problem.* = try std.fmt.allocPrint(arena, fmt, args);
    return error.Rejected;
}
