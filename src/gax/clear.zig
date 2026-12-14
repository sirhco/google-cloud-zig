//! Writes a message whose PATCH request removes some fields.

const std = @import("std");
const wkt = @import("google_cloud_wkt");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Cleared = union(enum) {
    body: []u8,
    /// The first path that leads to no field.
    unknown: []const u8,
};

/// Encodes "message" with null for each field in "paths". A path is the name of
/// a field in Zig, such as "lifecycle", of one inside it, such as
/// "website.not_found_page", or of an entry in a map, such as "labels.env".
/// What follows the name of a map is the key as a whole.
pub fn clearFields(arena: Allocator, message: anytype, paths: []const []const u8) Allocator.Error!Cleared {
    const text = try wkt.json.encodeAlloc(arena, message);
    var tree = std.json.parseFromSliceLeaky(Value, arena, text, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => unreachable, // The text comes from the encoder, which checks the message first.
    };
    for (paths) |path| if (!try clear(@TypeOf(message), arena, &tree.object, path)) return .{ .unknown = path };
    return .{ .body = try std.json.Stringify.valueAlloc(arena, tree, .{}) };
}

fn clear(comptime T: type, arena: Allocator, object: *std.json.ObjectMap, path: []const u8) Allocator.Error!bool {
    const dot = std.mem.findScalar(u8, path, '.');
    const head = path[0 .. dot orelse path.len];
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        if (comptime wkt.json.isOneof(F)) continue;
        if (std.mem.eql(u8, head, name)) {
            const json_name = comptime wkt.json.jsonName(T, name);
            const rest = path[(dot orelse {
                try object.put(arena, json_name, .null);
                return true;
            }) + 1 ..];
            const Nested = if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F;
            // A message that can contain itself is behind a pointer.
            const Child = if (@typeInfo(Nested) == .pointer and @typeInfo(Nested).pointer.size == .one) @typeInfo(Nested).pointer.child else Nested;
            if (comptime @typeInfo(Child) != .@"struct" or wkt.json.isStringLike(Child) or Child == wkt.Any) return false;
            const entry = try object.getOrPut(arena, json_name);
            if (!entry.found_existing) entry.value_ptr.* = .{ .object = .empty };
            if (entry.value_ptr.* == .null) {
                // An earlier path clears all of it. This one must still be valid.
                if (comptime wkt.json.isMap(Child)) return true;
                var ignored: std.json.ObjectMap = .empty;
                return clear(Child, arena, &ignored, rest);
            }
            if (comptime wkt.json.isMap(Child)) {
                try entry.value_ptr.object.put(arena, rest, .null);
                return true;
            }
            return clear(Child, arena, &entry.value_ptr.object, rest);
        }
    }
    return false;
}
