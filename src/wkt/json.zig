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

/// The deepest nesting of objects and arrays that decode and findInvalid accept.
/// It bounds the recursion below, and keeps Stringify within its limit of 256.
const max_nesting = 100;

/// Encodes a message or free-form value as ProtoJSON. The caller owns the
/// result. The text is only valid if findInvalid accepts the message.
pub fn encodeAlloc(gpa: Allocator, message: anytype) Allocator.Error![]u8 {
    return encodeExcludingAlloc(gpa, message, &.{});
}

/// Like encodeAlloc, but omits the fields that "exclude" names by proto field
/// path, such as "name" or "secret.name". A path may lead through messages,
/// including members of a oneof, but not through lists, maps or free-form
/// values. A message stays even if all its fields are omitted.
pub fn encodeExcludingAlloc(gpa: Allocator, message: anytype, exclude: []const []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var jw: Stringify = .{ .writer = &out.writer };
    if (comptime isFreeform(@TypeOf(message))) {
        writeFreeform(&jw, message) catch return error.OutOfMemory;
    } else {
        writeMessage(&jw, message, exclude, null) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

/// Decodes ProtoJSON text into a T. All memory comes from "arena". Text nested
/// more than 100 levels deep is an error.
pub fn decode(comptime T: type, arena: Allocator, text: []const u8) DecodeError!T {
    if (nestsDeeperThan(max_nesting, text)) return error.InvalidProtoJson;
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

/// Decodes a google.protobuf.Any that holds a T. All memory comes from "arena".
pub fn decodeAny(comptime T: type, arena: Allocator, any: types.Any) DecodeError!T {
    if (comptime !isFreeform(T) and !isStringLike(T) and T != types.Any) return decode(T, arena, any.json);
    // A type with a JSON form of its own is in a member next to "@type".
    const Holder = struct { value: ?T = null };
    const held = try decode(Holder, arena, any.json);
    return held.value orelse if (T == types.Struct) .{} else error.InvalidProtoJson;
}

/// Returns the JSON name of proto field "name" in T.
pub fn jsonName(comptime T: type, comptime name: []const u8) []const u8 {
    return comptime FieldFacts(T, name).json_name;
}

/// Returns whether field "name" of T has proto type "bytes".
pub fn isBytes(comptime T: type, comptime name: []const u8) bool {
    return comptime FieldFacts(T, name).is_bytes;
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

/// Returns whether T holds free-form JSON.
pub fn isFreeform(comptime T: type) bool {
    return T == types.Struct or T == types.Value or T == types.ListValue;
}

/// Returns whether T is an optional tagged union, which represents a oneof.
pub fn isOneof(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional => |info| @typeInfo(info.child) == .@"union" and info.child != types.Value,
        else => false,
    };
}

/// Returns the name of the first field, at any depth, whose value ProtoJSON
/// cannot represent, such as a string that is not UTF-8, or that nests deeper
/// than decode accepts. A free-form value outside any message is called "value".
pub fn findInvalid(message: anytype) ?[]const u8 {
    if (comptime isFreeform(@TypeOf(message))) return findInvalidValue(message, "value", false, max_nesting);
    return findInvalidWithin(message, max_nesting - 1);
}

/// "levels" is how many objects and arrays may contain each other inside "message".
fn findInvalidWithin(message: anytype, levels: usize) ?[]const u8 {
    const T = @TypeOf(message);
    @setEvalBranchQuota(Reflection(T).branch_quota);
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        const field = @field(message, name);
        if (comptime isOneof(F)) {
            if (field) |u| switch (u) {
                inline else => |payload, tag| {
                    const bytes = comptime isBytes(@TypeOf(u), @tagName(tag));
                    if (findInvalidValue(payload, @tagName(tag), bytes, levels)) |invalid| return invalid;
                },
            };
        } else if (!isUnset(field)) {
            const value = if (@typeInfo(F) == .optional) field.? else field;
            if (findInvalidValue(value, name, comptime isBytes(T, name), levels)) |invalid| return invalid;
        }
    }
    return null;
}

fn findInvalidValue(value: anytype, name: []const u8, comptime bytes: bool, levels: usize) ?[]const u8 {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .pointer => |info| {
            if (T == []const u8) return if (bytes or std.unicode.utf8ValidateSlice(value)) null else name;
            if (levels == 0) return name;
            if (info.size == .one) return findInvalidWithin(value.*, levels - 1);
            for (value) |item| if (findInvalidValue(item, name, bytes, levels - 1)) |invalid| return invalid;
            return null;
        },
        .@"struct" => {
            if (comptime isStringLike(T)) return if (value.isValid()) null else name;
            if (T == types.Any) return if (nestsDeeperThan(levels, value.json)) name else null;
            if (levels == 0) return name;
            if (comptime !isMap(T)) return findInvalidWithin(value, levels - 1);
            for (value.entries) |entry| {
                if (T.ProtoMapKey == []const u8 and !std.unicode.utf8ValidateSlice(entry.key)) return name;
                if (findInvalidValue(entry.value, name, bytes, levels - 1)) |invalid| return invalid;
            }
            return null;
        },
        // Only Value: oneofs are handled by findInvalidWithin.
        .@"union" => switch (value) {
            .null, .bool => return null,
            .number => |number| return if (std.math.isFinite(number)) null else name,
            inline .string, .list, .object => |nested| return findInvalidValue(nested, name, false, levels),
        },
        else => return null,
    }
}

/// What the codec knows about a message or oneof type.
fn Reflection(comptime T: type) type {
    return struct {
        const meta: Meta = if (@hasDecl(T, "proto_meta")) T.proto_meta else .{};

        /// Enough comptime branches to look up every field of T, and every member
        /// of its oneofs, in the metadata and to convert its name.
        const branch_quota = quota: {
            const names, const field_types = switch (@typeInfo(T)) {
                inline .@"struct", .@"union" => |info| .{ info.field_names, info.field_types },
                else => @compileError("not a message or oneof: " ++ @typeName(T)),
            };
            const entries = meta.bytes.len + meta.json_names.len;
            @setEvalBranchQuota(1000 + 10 * names.len);
            var longest = 0;
            var oneofs = 0;
            for (names, field_types) |name, F| {
                longest = @max(longest, name.len);
                if (isOneof(F)) oneofs += Reflection(@typeInfo(F).optional.child).branch_quota;
            }
            break :quota 1000 + oneofs + names.len * (entries + 1) * (longest + 16);
        };
    };
}

/// What the codec knows about one field. These are declarations so that each is
/// evaluated once, with its own branch quota instead of its user's.
fn FieldFacts(comptime T: type, comptime name: []const u8) type {
    return struct {
        const json_name: []const u8 = found: {
            @setEvalBranchQuota(Reflection(T).branch_quota);
            for (Reflection(T).meta.json_names) |entry| {
                if (std.mem.eql(u8, entry.field, name)) break :found entry.json;
            }
            break :found lowerCamel(name);
        };

        const is_bytes: bool = found: {
            @setEvalBranchQuota(Reflection(T).branch_quota);
            for (Reflection(T).meta.bytes) |entry| {
                if (std.mem.eql(u8, entry, name)) break :found true;
            }
            break :found false;
        };
    };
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

/// Where a field is in the message being encoded.
const FieldPath = struct {
    /// The field holding this field's message, or null at the top level.
    parent: ?*const FieldPath,
    name: []const u8,

    fn isIn(path: FieldPath, dotted_paths: []const []const u8) bool {
        for (dotted_paths) |dotted| if (path.matches(dotted)) return true;
        return false;
    }

    fn matches(path: FieldPath, dotted: []const u8) bool {
        const before = std.mem.cutSuffix(u8, dotted, path.name) orelse return false;
        const parent = path.parent orelse return before.len == 0;
        return parent.matches(std.mem.cutSuffix(u8, before, ".") orelse return false);
    }
};

/// "parent" is the field holding "message", or null at the top level.
fn writeMessage(jw: *Stringify, message: anytype, exclude: []const []const u8, parent: ?*const FieldPath) Stringify.Error!void {
    const T = @TypeOf(message);
    @setEvalBranchQuota(Reflection(T).branch_quota);
    try jw.beginObject();
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        const field = @field(message, name);
        if (comptime isOneof(F)) {
            if (field) |u| switch (u) {
                inline else => |payload, tag| {
                    const member = @tagName(tag);
                    const U = @TypeOf(u);
                    const path: FieldPath = .{ .parent = parent, .name = member };
                    if (!path.isIn(exclude)) {
                        try jw.objectField(jsonName(U, member));
                        try writeValue(jw, payload, comptime isBytes(U, member), exclude, &path);
                    }
                },
            };
        } else if (!isUnset(field)) {
            const path: FieldPath = .{ .parent = parent, .name = name };
            if (!path.isIn(exclude)) {
                try jw.objectField(jsonName(T, name));
                try writeValue(jw, if (@typeInfo(F) == .optional) field.? else field, comptime isBytes(T, name), exclude, &path);
            }
        }
    }
    try jw.endObject();
}

/// "path" is the field holding "value". Elements of lists and maps have no path
/// of their own, so nothing is excluded from them.
fn writeValue(
    jw: *Stringify,
    value: anytype,
    comptime bytes: bool,
    exclude: []const []const u8,
    path: *const FieldPath,
) Stringify.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int => |info| if (info.bits == 64) try jw.print("\"{d}\"", .{value}) else try jw.write(value),
        .float => {
            if (std.math.isNan(value)) return jw.write("NaN");
            if (std.math.isInf(value)) return jw.write(if (value > 0) "Infinity" else "-Infinity");
            try jw.print("{f}", .{formatFloat(value)});
        },
        .bool => try jw.write(value),
        .@"enum" => |info| {
            if (T == types.NullValue) return jw.write(null);
            // Such an enum's service numbers it differently from its proto.
            if (comptime @hasDecl(T, "send_names")) {
                inline for (info.field_names) |name| {
                    // Zig code has the proto names in lower case.
                    if (value == @field(T, name)) return jw.write(comptime upperName(name));
                }
            }
            try jw.write(@as(i32, @backingInt(value)));
        },
        .@"union" => try writeFreeform(jw, value), // Only Value: oneofs are handled by writeMessage.
        .pointer => |info| switch (info.size) {
            .one => try writeMessage(jw, value.*, exclude, path),
            .slice => if (T != []const u8) {
                try jw.beginArray();
                for (value) |item| try writeValue(jw, item, bytes, &.{}, path);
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
                if (T.ProtoMapKey == []const u8) {
                    try jw.objectField(entry.key);
                } else {
                    var digits: [20]u8 = undefined; // Fits every 64-bit integer.
                    try jw.objectField(std.fmt.bufPrint(&digits, "{d}", .{entry.key}) catch unreachable);
                }
                try writeValue(jw, entry.value, bytes, &.{}, path);
            }
            try jw.endObject();
        } else if (comptime isStringLike(T)) {
            try jw.print("\"{f}\"", .{value});
        } else if (T == types.Any) {
            try jw.print("{s}", .{value.json});
        } else try writeMessage(jw, value, exclude, path),
        else => @compileError("unsupported field type " ++ @typeName(T)),
    }
}

/// Writes a Struct, Value or ListValue.
fn writeFreeform(jw: *Stringify, value: anytype) Stringify.Error!void {
    switch (@TypeOf(value)) {
        types.Struct => {
            try jw.beginObject();
            for (value.entries) |entry| {
                try jw.objectField(entry.key);
                try writeFreeform(jw, entry.value);
            }
            try jw.endObject();
        },
        types.ListValue => {
            try jw.beginArray();
            for (value) |item| try writeFreeform(jw, item);
            try jw.endArray();
        },
        types.Value => switch (value) {
            .null => try jw.write(null),
            inline .number, .string, .bool => |scalar| try jw.write(scalar),
            inline .list, .object => |nested| try writeFreeform(jw, nested),
        },
        else => comptime unreachable,
    }
}

// Decoding

/// Returns whether more than "levels" objects and arrays contain each other. The
/// answer is only meaningful for valid JSON.
fn nestsDeeperThan(levels: usize, text: []const u8) bool {
    var depth: usize = 0;
    var in_string = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '"' => in_string = !in_string,
        '\\' => i += 1, // Skips the escaped character, which may be a quote.
        '[', '{' => if (!in_string) {
            depth += 1;
            if (depth > levels) return true;
        },
        ']', '}' => if (!in_string) {
            depth -|= 1;
        },
        else => {},
    };
    return false;
}

fn readMessage(comptime T: type, arena: Allocator, value: Value) DecodeError!T {
    @setEvalBranchQuota(Reflection(T).branch_quota);
    if (value != .object) return error.InvalidProtoJson;
    const object = value.object;
    var message: T = .{};
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        if (comptime isOneof(F)) {
            const U = @typeInfo(F).optional.child;
            const members = @typeInfo(U).@"union";
            inline for (members.field_names, members.field_types) |member, M| {
                if (lookup(M, object, comptime jsonName(U, member), member)) |found| {
                    if (@field(message, name) != null) return error.InvalidProtoJson;
                    @field(message, name) = @unionInit(U, member, try readValue(M, arena, found, comptime isBytes(U, member)));
                }
            }
        } else {
            const V = if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F;
            if (lookup(V, object, comptime jsonName(T, name), name)) |found| {
                @field(message, name) = try readValue(V, arena, found, comptime isBytes(T, name));
            }
        }
    }
    return message;
}

/// Returns the JSON for a field of type T, or null if it is not set. JSON's null
/// means that too, unless T has a null of its own.
fn lookup(comptime T: type, object: std.json.ObjectMap, json_name: []const u8, proto_name: []const u8) ?Value {
    const found = object.get(json_name) orelse object.get(proto_name) orelse return null;
    if (T == types.Value or T == types.NullValue) return found;
    return if (found == .null) null else found;
}

fn readValue(comptime T: type, arena: Allocator, value: Value, comptime bytes: bool) DecodeError!T {
    switch (@typeInfo(T)) {
        .int => return readInt(T, value),
        .float => return readFloat(T, value),
        .bool => return if (value == .bool) value.bool else error.InvalidProtoJson,
        .@"enum" => return if (T == types.NullValue) readNull(value) else readEnum(T, value),
        .@"union" => return readFreeform(arena, value),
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
                    entry.* = .{
                        .key = if (T.ProtoMapKey == []const u8) key else parseInteger(T.ProtoMapKey, key) orelse return error.InvalidProtoJson,
                        .value = try readValue(T.ProtoMapValue, arena, element, bytes),
                    };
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

fn readFreeform(arena: Allocator, value: Value) DecodeError!types.Value {
    return switch (value) {
        .null => .null,
        .bool => |flag| .{ .bool = flag },
        .string => |text| .{ .string = text },
        .array => .{ .list = try readValue(types.ListValue, arena, value, false) },
        .object => .{ .object = try readValue(types.Struct, arena, value, false) },
        .number_string => .{ .number = try readFloat(f64, value) },
        .integer, .float => unreachable, // decode does not parse numbers.
    };
}

/// Accepts the forms of other enums too, since a service may use them here.
fn readNull(value: Value) DecodeError!types.NullValue {
    const is_null = switch (value) {
        .null => true,
        .string => |text| std.mem.eql(u8, text, "NULL_VALUE"),
        .number_string => try readInt(i32, value) == 0,
        else => false,
    };
    return if (is_null) .null_value else error.InvalidProtoJson;
}

fn numberText(value: Value) ?[]const u8 {
    return switch (value) {
        .number_string, .string => |text| text,
        else => null,
    };
}

fn readInt(comptime T: type, value: Value) DecodeError!T {
    const text = numberText(value) orelse return error.InvalidProtoJson;
    return parseInteger(T, text) orelse error.InvalidProtoJson;
}

/// Parses a JSON number exactly. ProtoJSON also allows integral values in float
/// notation, such as 1.0 or 1e3. Returns null if the text is not a JSON number,
/// or its value is not an integer that fits T.
fn parseInteger(comptime T: type, text: []const u8) ?T {
    var rest = text;
    const negative = takeAny(&rest, "-") != null;
    const whole = takeDigits(&rest) orelse return null;
    if (whole.len > 1 and whole[0] == '0') return null;
    const fraction = if (takeAny(&rest, ".") != null) takeDigits(&rest) orelse return null else "";
    var exponent: i64 = 0;
    if (takeAny(&rest, "eE") != null) {
        const sign = takeAny(&rest, "+-") orelse '+';
        for (takeDigits(&rest) orelse return null) |c| exponent = exponent *| 10 +| (c - '0');
        if (sign == '-') exponent = -exponent;
    }
    if (rest.len != 0) return null;

    // The value is magnitude * 10^(zeros + exponent - fraction.len), where
    // "zeros" counts the zeros after the last nonzero digit.
    var magnitude: u64 = 0;
    var zeros: u64 = 0;
    for ([_][]const u8{ whole, fraction }) |part| for (part) |c| {
        if (c == '0') {
            zeros += 1;
            continue;
        }
        if (magnitude != 0) magnitude = timesPowerOfTen(magnitude, zeros + 1) orelse return null;
        magnitude = std.math.add(u64, magnitude, c - '0') catch return null;
        zeros = 0;
    };
    if (magnitude == 0) return 0;
    const scale = exponent +| (@as(i64, @intCast(zeros)) - @as(i64, @intCast(fraction.len)));
    if (scale < 0) return null; // The last nonzero digit is after the decimal point.
    magnitude = timesPowerOfTen(magnitude, @intCast(scale)) orelse return null;
    return std.math.cast(T, if (negative) -@as(i128, magnitude) else magnitude);
}

/// Returns null on overflow, which ends the loop within 20 steps because "n" is not 0.
fn timesPowerOfTen(n: u64, power: u64) ?u64 {
    std.debug.assert(n != 0);
    var product = n;
    for (0..power) |_| product = std.math.mul(u64, product, 10) catch return null;
    return product;
}

/// Removes and returns the first character of "rest" if it is one of "chars".
fn takeAny(rest: *[]const u8, chars: []const u8) ?u8 {
    if (rest.len == 0 or std.mem.findScalar(u8, chars, rest.*[0]) == null) return null;
    defer rest.* = rest.*[1..];
    return rest.*[0];
}

/// Removes and returns the digits that "rest" starts with, if there are any.
fn takeDigits(rest: *[]const u8) ?[]const u8 {
    const end = std.mem.findNone(u8, rest.*, "0123456789") orelse rest.len;
    if (end == 0) return null;
    defer rest.* = rest.*[end..];
    return rest.*[0..end];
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

/// Formats a finite float as a JSON number: in decimal from 1e-6 up to 1e21, as
/// JavaScript does, and in exponent form outside that range, so that a number
/// such as 1.5e300 does not become hundreds of digits.
pub fn formatFloat(value: anytype) std.fmt.Alt(@TypeOf(value), FloatWriter(@TypeOf(value)).write) {
    return .{ .data = value };
}

fn FloatWriter(comptime T: type) type {
    return struct {
        fn write(value: T, w: *std.Io.Writer) std.Io.Writer.Error!void {
            const magnitude = @abs(value);
            if (magnitude == 0 or (magnitude >= 1e-6 and magnitude < 1e21)) {
                try w.print("{d}", .{value});
            } else {
                try w.print("{e}", .{value});
            }
        }
    };
}

/// The proto name of an enum value whose Zig name is the proto name in lower case.
pub fn upperName(comptime name: []const u8) []const u8 {
    var out: [name.len]u8 = undefined;
    const final = std.ascii.upperString(&out, name)[0..name.len].*;
    return &final;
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
