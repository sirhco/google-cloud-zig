//! ProtoJSON encoding and decoding for generated messages, driven by comptime
//! reflection plus the small "proto_meta" declaration each message may carry.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const Value = std.json.Value;
const types = @import("types.zig");

/// Facts about a message that its Zig field types cannot express. Generated
/// messages declare "pub const proto_meta: wkt.Meta" when they need one.
pub const Meta = struct {
    /// Fields of proto type "bytes". Other []const u8 fields are strings.
    bytes: []const []const u8 = &.{},
    /// Fields whose JSON name is not the lowerCamelCase form of their name.
    json_names: []const JsonName = &.{},

    pub const JsonName = struct { field: []const u8, json: []const u8 };
};

pub const DecodeError = types.ParseError;

/// Encodes "message" as ProtoJSON. The caller owns the result.
pub fn encodeAlloc(gpa: Allocator, message: anytype) Allocator.Error![]u8 {
    return encodeExcludingAlloc(gpa, message, &.{});
}

/// Like encodeAlloc, but omits the named top-level proto fields.
pub fn encodeExcludingAlloc(gpa: Allocator, message: anytype, exclude: []const []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var jw: Stringify = .{ .writer = &out.writer };
    writeMessage(&jw, message, exclude) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Decodes ProtoJSON text into a T. All memory comes from "arena".
pub fn decode(comptime T: type, arena: Allocator, text: []const u8) DecodeError!T {
    const value = std.json.parseFromSliceLeaky(Value, arena, text, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .use_last,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidProtoJson,
    };
    return readValue(T, arena, value, false);
}

/// Returns the JSON name of proto field "name" in T.
pub fn jsonName(comptime T: type, comptime name: []const u8) []const u8 {
    return comptime found: {
        for (metaOf(T).json_names) |entry| {
            if (std.mem.eql(u8, entry.field, name)) break :found entry.json;
        }
        break :found lowerCamel(name);
    };
}

/// Returns whether field "name" of T has proto type "bytes".
pub fn isBytes(comptime T: type, comptime name: []const u8) bool {
    return comptime for (metaOf(T).bytes) |entry| {
        if (std.mem.eql(u8, entry, name)) break true;
    } else false;
}

/// Returns whether ProtoJSON omits this field value.
pub fn isUnset(value: anytype) bool {
    const T = @TypeOf(value);
    return switch (@typeInfo(T)) {
        .optional => value == null,
        .int, .float => value == 0,
        .bool => !value,
        .@"enum" => @backingInt(value) == 0,
        .pointer => value.len == 0,
        .@"struct" => if (comptime isMap(T)) value.entries.len == 0 else @compileError("message fields must be optional: " ++ @typeName(T)),
        else => @compileError("unsupported field type " ++ @typeName(T)),
    };
}

pub fn isMap(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "ProtoMapValue");
}

/// Returns whether T is a well-known type written as a single JSON string.
pub fn isStringLike(comptime T: type) bool {
    return T == types.Timestamp or T == types.Duration or T == types.FieldMask;
}

/// Returns whether T is an optional tagged union, which represents a oneof.
pub fn isOneof(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional => |info| @typeInfo(info.child) == .@"union",
        else => false,
    };
}

/// Returns the name of the first field, at any depth, whose value ProtoJSON
/// cannot represent, such as a string that is not UTF-8.
pub fn findInvalid(message: anytype) ?[]const u8 {
    const T = @TypeOf(message);
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        const field = @field(message, name);
        if (comptime isOneof(F)) {
            if (field) |u| switch (u) {
                inline else => |payload, tag| {
                    const bytes = comptime isBytes(@TypeOf(u), @tagName(tag));
                    if (findInvalidValue(payload, @tagName(tag), bytes)) |invalid| return invalid;
                },
            };
        } else if (@typeInfo(F) == .optional) {
            if (field) |value| if (findInvalidValue(value, name, comptime isBytes(T, name))) |invalid| return invalid;
        } else {
            if (findInvalidValue(field, name, comptime isBytes(T, name))) |invalid| return invalid;
        }
    }
    return null;
}

fn findInvalidValue(value: anytype, name: []const u8, comptime bytes: bool) ?[]const u8 {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .pointer => |info| {
            if (info.size == .one) return findInvalid(value.*);
            if (T == []const u8) return if (bytes or std.unicode.utf8ValidateSlice(value)) null else name;
            for (value) |item| if (findInvalidValue(item, name, bytes)) |invalid| return invalid;
            return null;
        },
        .@"struct" => {
            if (comptime isMap(T)) {
                for (value.entries) |entry| {
                    if (!std.unicode.utf8ValidateSlice(entry.key)) return name;
                    if (findInvalidValue(entry.value, name, bytes)) |invalid| return invalid;
                }
                return null;
            }
            if (comptime isStringLike(T)) return if (value.isValid()) null else name;
            return if (T == types.Any) null else findInvalid(value);
        },
        else => return null,
    }
}

fn metaOf(comptime T: type) Meta {
    return if (@hasDecl(T, "proto_meta")) T.proto_meta else .{};
}

fn lowerCamel(comptime name: []const u8) []const u8 {
    comptime var out: []const u8 = "";
    comptime var upper_next = false;
    inline for (name) |c| {
        if (c == '_') {
            upper_next = true;
        } else {
            out = out ++ &[_]u8{if (upper_next) std.ascii.toUpper(c) else c};
            upper_next = false;
        }
    }
    return out;
}

// Encoding

fn writeMessage(jw: *Stringify, message: anytype, exclude: []const []const u8) Stringify.Error!void {
    const T = @TypeOf(message);
    try jw.beginObject();
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        const field = @field(message, name);
        if (comptime isOneof(F)) {
            if (field) |u| switch (u) {
                inline else => |payload, tag| {
                    const member = @tagName(tag);
                    const U = @TypeOf(u);
                    if (!contains(exclude, member)) {
                        try jw.objectField(jsonName(U, member));
                        try writeValue(jw, payload, comptime isBytes(U, member));
                    }
                },
            };
        } else if (!isUnset(field) and !contains(exclude, name)) {
            try jw.objectField(jsonName(T, name));
            try writeValue(jw, if (@typeInfo(F) == .optional) field.? else field, comptime isBytes(T, name));
        }
    }
    try jw.endObject();
}

fn writeValue(jw: *Stringify, value: anytype, comptime bytes: bool) Stringify.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int => |info| if (info.bits == 64) try jw.print("\"{d}\"", .{value}) else try jw.write(value),
        .float => {
            if (std.math.isNan(value)) return jw.write("NaN");
            if (std.math.isInf(value)) return jw.write(if (value > 0) "Infinity" else "-Infinity");
            try jw.write(value);
        },
        .bool => try jw.write(value),
        .@"enum" => try jw.write(@as(i32, @backingInt(value))),
        .pointer => |info| switch (info.size) {
            .one => try writeMessage(jw, value.*, &.{}),
            .slice => if (T != []const u8) {
                try jw.beginArray();
                for (value) |item| try writeValue(jw, item, bytes);
                try jw.endArray();
            } else if (bytes) {
                try jw.beginWriteRaw();
                try jw.writer.writeByte('"');
                try std.base64.standard.Encoder.encodeWriter(jw.writer, value);
                try jw.writer.writeByte('"');
                jw.endWriteRaw();
            } else try jw.write(value),
            else => comptime unreachable,
        },
        .@"struct" => if (comptime isMap(T)) {
            try jw.beginObject();
            for (value.entries) |entry| {
                try jw.objectField(entry.key);
                try writeValue(jw, entry.value, bytes);
            }
            try jw.endObject();
        } else if (comptime isStringLike(T)) {
            try jw.print("\"{f}\"", .{value});
        } else if (T == types.Any) {
            try jw.print("{s}", .{value.json});
        } else try writeMessage(jw, value, &.{}),
        else => @compileError("unsupported field type " ++ @typeName(T)),
    }
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

// Decoding

fn readMessage(comptime T: type, arena: Allocator, value: Value) DecodeError!T {
    if (value != .object) return error.InvalidProtoJson;
    const object = value.object;
    var message: T = .{};
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        if (comptime isOneof(F)) {
            const U = @typeInfo(F).optional.child;
            const members = @typeInfo(U).@"union";
            inline for (members.field_names, members.field_types) |member, M| {
                if (lookup(object, comptime jsonName(U, member), member)) |found| {
                    if (@field(message, name) != null) return error.InvalidProtoJson;
                    @field(message, name) = @unionInit(U, member, try readValue(M, arena, found, comptime isBytes(U, member)));
                }
            }
        } else if (lookup(object, comptime jsonName(T, name), name)) |found| {
            const V = if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F;
            @field(message, name) = try readValue(V, arena, found, comptime isBytes(T, name));
        }
    }
    return message;
}

fn lookup(object: std.json.ObjectMap, json_name: []const u8, proto_name: []const u8) ?Value {
    const found = object.get(json_name) orelse object.get(proto_name) orelse return null;
    return if (found == .null) null else found;
}

fn readValue(comptime T: type, arena: Allocator, value: Value, comptime bytes: bool) DecodeError!T {
    switch (@typeInfo(T)) {
        .int => return readInt(T, value),
        .float => return readFloat(T, value),
        .bool => return if (value == .bool) value.bool else error.InvalidProtoJson,
        .@"enum" => return readEnum(T, value),
        .pointer => |info| switch (info.size) {
            .one => {
                const child = try arena.create(info.child);
                child.* = try readMessage(info.child, arena, value);
                return child;
            },
            .slice => {
                if (T == []const u8) {
                    if (value != .string) return error.InvalidProtoJson;
                    return if (bytes) readBytes(arena, value.string) else value.string;
                }
                if (value != .array) return error.InvalidProtoJson;
                const items = try arena.alloc(info.child, value.array.items.len);
                for (items, value.array.items) |*item, element| item.* = try readValue(info.child, arena, element, bytes);
                return items;
            },
            else => comptime unreachable,
        },
        .@"struct" => {
            if (comptime isMap(T)) {
                if (value != .object) return error.InvalidProtoJson;
                const entries = try arena.alloc(T.Entry, value.object.count());
                for (entries, value.object.keys(), value.object.values()) |*entry, key, element| {
                    entry.* = .{ .key = key, .value = try readValue(T.ProtoMapValue, arena, element, bytes) };
                }
                return .{ .entries = entries };
            }
            if (comptime isStringLike(T)) {
                if (value != .string) return error.InvalidProtoJson;
                return if (T == types.FieldMask) types.FieldMask.parse(arena, value.string) else T.parse(value.string);
            }
            if (T == types.Any) {
                if (value != .object) return error.InvalidProtoJson;
                return .{ .json = try Stringify.valueAlloc(arena, value, .{}) };
            }
            return readMessage(T, arena, value);
        },
        else => @compileError("unsupported field type " ++ @typeName(T)),
    }
}

fn numberText(value: Value) ?[]const u8 {
    return switch (value) {
        .number_string, .string => |text| text,
        else => null,
    };
}

fn readInt(comptime T: type, value: Value) DecodeError!T {
    const text = numberText(value) orelse return error.InvalidProtoJson;
    if (std.mem.findAny(u8, text, "_+ ") == null) {
        if (std.fmt.parseInt(T, text, 10)) |parsed| return parsed else |err| switch (err) {
            error.Overflow => return error.InvalidProtoJson,
            error.InvalidCharacter => {},
        }
    }
    // ProtoJSON also allows integral values in float notation, such as 1.0 or 1e3.
    const float = try readFloat(f64, value);
    const limit = 9007199254740992; // 2^53: every integer up to here is exact.
    if (float != @trunc(float) or @abs(float) > limit) return error.InvalidProtoJson;
    return std.math.cast(T, @as(i64, @intFromFloat(float))) orelse error.InvalidProtoJson;
}

fn readFloat(comptime T: type, value: Value) DecodeError!T {
    const text = numberText(value) orelse return error.InvalidProtoJson;
    if (std.mem.eql(u8, text, "NaN")) return std.math.nan(T);
    if (std.mem.eql(u8, text, "Infinity")) return std.math.inf(T);
    if (std.mem.eql(u8, text, "-Infinity")) return -std.math.inf(T);
    if (std.mem.findNone(u8, text, "0123456789+-.eE") != null) return error.InvalidProtoJson;
    const parsed = std.fmt.parseFloat(T, text) catch return error.InvalidProtoJson;
    return if (std.math.isFinite(parsed)) parsed else error.InvalidProtoJson;
}

fn readEnum(comptime T: type, value: Value) DecodeError!T {
    if (value == .string) {
        const info = @typeInfo(T).@"enum";
        inline for (info.field_names) |name| {
            if (std.ascii.eqlIgnoreCase(name, value.string)) return @field(T, name);
        }
        return @fromBackingInt(0);
    }
    return @fromBackingInt(try readInt(i32, value));
}

fn readBytes(arena: Allocator, text: []const u8) DecodeError![]const u8 {
    const unpadded = std.mem.trimEnd(u8, text, "=");
    const standard = try arena.dupe(u8, unpadded);
    for (standard) |*c| c.* = switch (c.*) {
        '-' => '+',
        '_' => '/',
        else => c.*,
    };
    const decoder = std.base64.standard_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(standard) catch return error.InvalidProtoJson;
    const out = try arena.alloc(u8, size);
    decoder.decode(out, standard) catch return error.InvalidProtoJson;
    return out;
}
