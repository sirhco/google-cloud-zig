//! How the smoke run reads a failed call, and finds fields of a response that
//! this library's types do not have.

const std = @import("std");
const gax = @import("google_cloud_gax");
const wkt = @import("google_cloud_wkt");
const Line = @import("line.zig").Line;
const Allocator = std.mem.Allocator;

/// Whether the failure came with Google's JSON error envelope. Without one,
/// Failure.fromRawResponse puts the body itself, typically HTML, in the message.
pub fn hasEnvelope(diagnostics: *const gax.Diagnostics) bool {
    if (diagnostics.details.len > 0) return true;
    const message = std.mem.trim(u8, diagnostics.message, " \t\r\n");
    return message.len > 0 and message[0] != '<' and message[0] != '{' and message[0] != '[';
}

fn isLocationError(err: gax.Error) bool {
    return err == error.InvalidArgument or err == error.NotFound or err == error.Unimplemented;
}

/// Whether to repeat an automatic call with the location "global".
pub fn shouldRetryGlobal(err: gax.Error, diagnostics: *const gax.Diagnostics, hand: bool, has_location: bool) bool {
    return !hand and has_location and isLocationError(err) and hasEnvelope(diagnostics);
}

/// The result of a failed call; see the smoke run's spec, R8.
pub fn classify(arena: Allocator, err: gax.Error, diagnostics: *const gax.Diagnostics, hand: bool, has_location: bool) Allocator.Error!Line {
    const reason = try errorReason(arena, diagnostics);
    var line: Line = .{
        .result = .fail,
        .http_status = diagnostics.http_status,
        .code = @errorName(err),
        .message = try arena.dupe(u8, diagnostics.message),
    };
    if (std.mem.eql(u8, reason, "SERVICE_DISABLED") or
        std.mem.find(u8, line.message, "has not been used in project") != null or
        std.mem.find(u8, line.message, "is disabled") != null)
    {
        line.result = .skip;
        line.reason = "disabled";
    } else if (std.mem.eql(u8, reason, "BILLING_DISABLED")) {
        line.result = .skip;
        line.reason = "billing";
    } else if (err == error.FailedPrecondition) {
        line.result = .skip;
        line.reason = "not set up";
    } else if (hand and (err == error.NotFound or err == error.PermissionDenied)) {
        line.result = .reached;
    } else if (err == error.PermissionDenied) {
        line.result = .skip;
        line.reason = "permission";
    } else if (has_location and isLocationError(err) and hasEnvelope(diagnostics)) {
        line.result = .skip;
        line.reason = "location";
    }
    return line;
}

/// The reason of the first google.rpc.ErrorInfo among the details, or "".
fn errorReason(arena: Allocator, diagnostics: *const gax.Diagnostics) Allocator.Error![]const u8 {
    const Info = struct { @"@type": []const u8 = "", reason: []const u8 = "" };
    for (diagnostics.details) |detail| {
        const info = std.json.parseFromSliceLeaky(Info, arena, detail.json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (std.mem.endsWith(u8, info.@"@type", "google.rpc.ErrorInfo")) return info.reason;
    }
    return "";
}

/// The paths of the keys in "body" that no field of T, or of the messages within
/// it, has, such as "keyRings[].foo". Map keys and free-form or well-known values
/// are not looked into. A body that is not JSON has none.
pub fn unknownFields(comptime T: type, arena: Allocator, body: []const u8) Allocator.Error![]const []const u8 {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    var found: std.ArrayList([]const u8) = .empty;
    try walkMessage(T, arena, value, "", &found);
    return found.items;
}

fn walkMessage(comptime T: type, arena: Allocator, value: std.json.Value, path: []const u8, found: *std.ArrayList([]const u8)) Allocator.Error!void {
    if (value != .object) return;
    const info = @typeInfo(T).@"struct";
    var entries = value.object.iterator();
    next: while (entries.next()) |entry| {
        const key = entry.key_ptr.*;
        const inner = if (path.len == 0) key else try std.fmt.allocPrint(arena, "{s}.{s}", .{ path, key });
        inline for (info.field_names, info.field_types) |name, F| {
            if (comptime wkt.json.isOneof(F)) {
                const U = @typeInfo(F).optional.child;
                const members = @typeInfo(U).@"union";
                inline for (members.field_names, members.field_types) |member, M| {
                    if (matchesField(U, member, key)) {
                        try walkValue(M, arena, entry.value_ptr.*, inner, found);
                        continue :next;
                    }
                }
            } else if (matchesField(T, name, key)) {
                try walkValue(F, arena, entry.value_ptr.*, inner, found);
                continue :next;
            }
        }
        for (found.items) |known| {
            if (std.mem.eql(u8, known, inner)) continue :next;
        }
        try found.append(arena, inner);
    }
}

/// A key matches a field by its JSON name or by its proto name.
fn matchesField(comptime T: type, comptime name: []const u8, key: []const u8) bool {
    return std.mem.eql(u8, key, comptime wkt.json.jsonName(T, name)) or std.mem.eql(u8, key, name);
}

fn walkValue(comptime F: type, arena: Allocator, value: std.json.Value, path: []const u8, found: *std.ArrayList([]const u8)) Allocator.Error!void {
    switch (@typeInfo(F)) {
        .optional => |o| return walkValue(o.child, arena, value, path, found),
        .pointer => |p| {
            if (p.size == .one) return walkValue(p.child, arena, value, path, found);
            if (F == []const u8 or value != .array) return;
            const element = try std.fmt.allocPrint(arena, "{s}[]", .{path});
            for (value.array.items) |item| try walkValue(p.child, arena, item, element, found);
        },
        .@"struct" => {
            if (comptime wkt.json.isMap(F)) {
                if (value != .object) return;
                const element = try std.fmt.allocPrint(arena, "{s}{{}}", .{path});
                for (value.object.values()) |item| try walkValue(F.ProtoMapValue, arena, item, element, found);
            } else if (comptime wkt.json.isFreeform(F) or wkt.json.isStringLike(F) or F == wkt.Any) {
                return;
            } else {
                try walkMessage(F, arena, value, path, found);
            }
        },
        else => {},
    }
}
