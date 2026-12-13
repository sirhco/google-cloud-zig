//! Hand-written Zig versions of the protobuf well-known types.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const ParseError = error{InvalidProtoJson} || Allocator.Error;

/// google.protobuf.Empty
pub const Empty = struct {};

/// google.protobuf.Any, kept as the text of its JSON object. The text is sent
/// as it is, so it must be valid JSON.
pub const Any = struct {
    json: []const u8 = "{}",
};

/// A protobuf map with string keys. Build one with a struct literal:
/// ".{ .entries = &.{.{ .key = "env", .value = "prod" }} }".
pub fn Map(comptime V: type) type {
    return MapOf([]const u8, V);
}

/// A protobuf map whose keys are strings ([]const u8) or integers.
pub fn MapOf(comptime K: type, comptime V: type) type {
    return struct {
        entries: []const Entry = &.{},

        pub const Entry = struct { key: K, value: V };
        pub const ProtoMapKey = K;
        pub const ProtoMapValue = V;

        /// Returns the value for "key". If the key is repeated, the last one wins.
        pub fn get(map: @This(), key: K) ?V {
            var i = map.entries.len;
            while (i > 0) {
                i -= 1;
                const found = map.entries[i].key;
                if (if (K == []const u8) std.mem.eql(u8, found, key) else found == key) return map.entries[i].value;
            }
            return null;
        }
    };
}

/// google.protobuf.Struct: a free-form JSON object. Build one with a struct
/// literal: ".{ .entries = &.{.{ .key = "env", .value = .{ .string = "prod" } }} }".
pub const Struct = Map(Value);

/// google.protobuf.ListValue: a free-form JSON array.
pub const ListValue = []const Value;

/// google.protobuf.Value: any JSON value.
pub const Value = union(enum) {
    null,
    /// Every number is an f64, so integers beyond 2^53 can lose precision. JSON
    /// cannot represent NaN or the infinities.
    number: f64,
    string: []const u8,
    bool: bool,
    list: ListValue,
    object: Struct,

    /// How many lists and objects may contain each other. The limit bounds the
    /// recursion, and matches what decoding accepts.
    const max_nesting = 100;

    /// Returns whether JSON can represent the value.
    pub fn isValid(value: Value) bool {
        return value.isValidWithin(max_nesting);
    }

    fn isValidWithin(value: Value, levels: usize) bool {
        switch (value) {
            .null, .bool => return true,
            .number => |number| return std.math.isFinite(number),
            .string => |text| return std.unicode.utf8ValidateSlice(text),
            .list => |items| {
                if (levels == 0) return false;
                for (items) |item| if (!item.isValidWithin(levels - 1)) return false;
                return true;
            },
            .object => |object| {
                if (levels == 0) return false;
                for (object.entries) |entry| {
                    if (!std.unicode.utf8ValidateSlice(entry.key) or !entry.value.isValidWithin(levels - 1)) return false;
                }
                return true;
            },
        }
    }
};

/// google.protobuf.NullValue, whose only value is JSON's null.
pub const NullValue = enum(i32) { null_value = 0 };

/// google.protobuf.Timestamp: seconds and nanoseconds since the Unix epoch.
pub const Timestamp = struct {
    seconds: i64 = 0,
    nanos: i32 = 0,

    const min_seconds = -62135596800; // 0001-01-01T00:00:00Z
    const max_seconds = 253402300799; // 9999-12-31T23:59:59Z

    pub fn isValid(t: Timestamp) bool {
        return t.seconds >= min_seconds and t.seconds <= max_seconds and t.nanos >= 0 and t.nanos <= 999_999_999;
    }

    /// Writes RFC 3339 in UTC with 0, 3, 6 or 9 fractional digits.
    pub fn format(t: Timestamp, w: *Writer) Writer.Error!void {
        const seconds = std.math.clamp(t.seconds, min_seconds, max_seconds);
        const days = @divFloor(seconds, std.time.s_per_day);
        const in_day: u32 = @intCast(@mod(seconds, std.time.s_per_day));
        const date = civilFromDays(days);
        try w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{
            date.year, date.month, date.day, in_day / 3600, in_day / 60 % 60, in_day % 60,
        });
        try writeFraction(w, @intCast(std.math.clamp(t.nanos, 0, 999_999_999)));
        try w.writeByte('Z');
    }

    pub fn parse(text: []const u8) ParseError!Timestamp {
        if (text.len < "0001-01-01T00:00:00Z".len) return error.InvalidProtoJson;
        if (text[4] != '-' or text[7] != '-' or text[13] != ':' or text[16] != ':' or
            (text[10] != 'T' and text[10] != 't')) return error.InvalidProtoJson;
        const year = try digits(text[0..4]);
        const month = try digits(text[5..7]);
        const day = try digits(text[8..10]);
        const hour = try digits(text[11..13]);
        const minute = try digits(text[14..16]);
        const second = try digits(text[17..19]);
        if (year < 1 or month < 1 or month > 12 or day < 1 or day > daysInMonth(year, month) or
            hour > 23 or minute > 59 or second > 59) return error.InvalidProtoJson;

        var rest = text[19..];
        var nanos: i32 = 0;
        if (rest[0] == '.') {
            const end = std.mem.findNonePos(u8, rest, 1, "0123456789") orelse return error.InvalidProtoJson;
            nanos = try parseFraction(rest[1..end]);
            rest = rest[end..];
        }
        const offset_seconds: i64 = if (rest.len == 1 and (rest[0] == 'Z' or rest[0] == 'z')) 0 else offset: {
            if (rest.len != 6 or rest[3] != ':' or (rest[0] != '+' and rest[0] != '-')) return error.InvalidProtoJson;
            const off_hour = try digits(rest[1..3]);
            const off_minute = try digits(rest[4..6]);
            if (off_hour > 23 or off_minute > 59) return error.InvalidProtoJson;
            const magnitude: i64 = off_hour * 3600 + off_minute * 60;
            break :offset if (rest[0] == '-') -magnitude else magnitude;
        };
        const seconds = daysFromCivil(year, month, day) * std.time.s_per_day +
            hour * 3600 + minute * 60 + second - offset_seconds;
        if (seconds < min_seconds or seconds > max_seconds) return error.InvalidProtoJson;
        return .{ .seconds = seconds, .nanos = nanos };
    }
};

/// google.protobuf.Duration. Both fields share the same sign.
pub const Duration = struct {
    seconds: i64 = 0,
    nanos: i32 = 0,

    const max_seconds = 315_576_000_000;

    pub fn fromSeconds(seconds: i64) Duration {
        return .{ .seconds = seconds };
    }

    pub fn isValid(d: Duration) bool {
        const same_sign = (d.seconds <= 0 or d.nanos >= 0) and (d.seconds >= 0 or d.nanos <= 0);
        return same_sign and @abs(d.seconds) <= max_seconds and @abs(d.nanos) <= 999_999_999;
    }

    /// Writes decimal seconds ending in "s", such as "3600s" or "-1.500s".
    pub fn format(d: Duration, w: *Writer) Writer.Error!void {
        if (d.seconds < 0 or d.nanos < 0) try w.writeByte('-');
        try w.print("{d}", .{@abs(d.seconds)});
        try writeFraction(w, @min(@abs(d.nanos), 999_999_999));
        try w.writeByte('s');
    }

    pub fn parse(text: []const u8) ParseError!Duration {
        if (text.len < 2 or text[text.len - 1] != 's') return error.InvalidProtoJson;
        const negative = text[0] == '-';
        const body = text[@intFromBool(negative) .. text.len - 1];
        const dot = std.mem.findScalar(u8, body, '.');
        const seconds = try digits(body[0 .. dot orelse body.len]);
        const nanos = if (dot) |i| try parseFraction(body[i + 1 ..]) else 0;
        if (seconds > max_seconds) return error.InvalidProtoJson;
        return if (negative) .{ .seconds = -seconds, .nanos = -nanos } else .{ .seconds = seconds, .nanos = nanos };
    }
};

/// google.protobuf.FieldMask. Paths use proto field names, such as "version_aliases".
pub const FieldMask = struct {
    paths: []const []const u8 = &.{},

    /// Returns whether every path survives the conversion to lowerCamelCase.
    pub fn isValid(m: FieldMask) bool {
        for (m.paths) |path| {
            if (path.len == 0) return false;
            if (std.mem.eql(u8, path, "*")) continue;
            for (path, 0..) |c, i| switch (c) {
                'a'...'z', '0'...'9', '.' => {},
                '_' => if (i + 1 == path.len or !std.ascii.isLower(path[i + 1])) return false,
                else => return false,
            };
        }
        return true;
    }

    /// Writes comma-separated lowerCamelCase paths.
    pub fn format(m: FieldMask, w: *Writer) Writer.Error!void {
        for (m.paths, 0..) |path, i| {
            if (i > 0) try w.writeByte(',');
            var upper_next = false;
            for (path) |c| {
                if (c == '_') {
                    upper_next = true;
                } else {
                    try w.writeByte(if (upper_next) std.ascii.toUpper(c) else c);
                    upper_next = false;
                }
            }
        }
    }

    pub fn parse(arena: Allocator, text: []const u8) ParseError!FieldMask {
        if (text.len == 0) return .{};
        var paths: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, text, ',');
        while (it.next()) |camel| {
            var path: std.ArrayList(u8) = .empty;
            for (camel) |c| {
                if (c == '_') return error.InvalidProtoJson;
                if (std.ascii.isUpper(c)) try path.append(arena, '_');
                try path.append(arena, std.ascii.toLower(c));
            }
            try paths.append(arena, path.items);
        }
        return .{ .paths = paths.items };
    }
};

fn digits(text: []const u8) error{InvalidProtoJson}!i64 {
    if (text.len == 0) return error.InvalidProtoJson;
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidProtoJson;
    return std.fmt.parseInt(i64, text, 10) catch error.InvalidProtoJson;
}

fn parseFraction(text: []const u8) error{InvalidProtoJson}!i32 {
    if (text.len > 9) return error.InvalidProtoJson;
    var nanos = try digits(text);
    for (text.len..9) |_| nanos *= 10;
    return @intCast(nanos);
}

fn writeFraction(w: *Writer, nanos: u32) Writer.Error!void {
    if (nanos == 0) return;
    if (nanos % 1_000_000 == 0) return w.print(".{d:0>3}", .{nanos / 1_000_000});
    if (nanos % 1_000 == 0) return w.print(".{d:0>6}", .{nanos / 1_000});
    return w.print(".{d:0>9}", .{nanos});
}

fn daysInMonth(year: i64, month: i64) i64 {
    return switch (month) {
        4, 6, 9, 11 => 30,
        2 => if (@mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0)) 29 else 28,
        else => 31,
    };
}

/// Days since 1970-01-01 in the proleptic Gregorian calendar. Years are
/// counted from March so that leap days fall at the end of a year.
fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const year_of_era = y - era * 400;
    const month_from_march = @mod(month + 9, 12);
    const day_of_year = @divFloor(153 * month_from_march + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

const Civil = struct { year: u32, month: u32, day: u32 };

/// Inverse of daysFromCivil.
fn civilFromDays(days: i64) Civil {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const day_of_era = z - era * 146097;
    const year_of_era = @divFloor(day_of_era - @divFloor(day_of_era, 1460) +
        @divFloor(day_of_era, 36524) - @divFloor(day_of_era, 146096), 365);
    const day_of_year = day_of_era - (365 * year_of_era + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100));
    const month_from_march = @divFloor(5 * day_of_year + 2, 153);
    const day = day_of_year - @divFloor(153 * month_from_march + 2, 5) + 1;
    const month = if (month_from_march < 10) month_from_march + 3 else month_from_march - 9;
    const year = year_of_era + era * 400 + @intFromBool(month <= 2);
    return .{ .year = @intCast(year), .month = @intCast(month), .day = @intCast(day) };
}
