//! Reads the protobuf binary format, one field at a time.

const std = @import("std");

pub const Error = error{InvalidProtobuf};

pub const Field = struct {
    number: u32,
    value: Value,

    pub const Value = union(enum) {
        varint: u64,
        fixed64: u64,
        bytes: []const u8,
        fixed32: u32,
    };

    /// A varint as a bool, or false for other wire types.
    pub fn boolean(f: Field) bool {
        return f.value == .varint and f.value.varint != 0;
    }

    pub fn int(f: Field) Error!i32 {
        if (f.value != .varint) return error.InvalidProtobuf;
        return @truncate(@as(i64, @bitCast(f.value.varint)));
    }

    pub fn string(f: Field) Error![]const u8 {
        return if (f.value == .bytes) f.value.bytes else error.InvalidProtobuf;
    }
};

pub const Reader = struct {
    rest: []const u8,

    pub fn init(bytes: []const u8) Reader {
        return .{ .rest = bytes };
    }

    /// Returns the next field, or null at the end.
    pub fn next(r: *Reader) Error!?Field {
        if (r.rest.len == 0) return null;
        const tag = try r.varint();
        const number = std.math.cast(u29, tag >> 3) orelse return error.InvalidProtobuf;
        if (number == 0) return error.InvalidProtobuf;
        const value: Field.Value = switch (@as(u3, @truncate(tag))) {
            0 => .{ .varint = try r.varint() },
            1 => .{ .fixed64 = std.mem.readInt(u64, (try r.take(8))[0..8], .little) },
            2 => .{ .bytes = try r.take(std.math.cast(usize, try r.varint()) orelse return error.InvalidProtobuf) },
            5 => .{ .fixed32 = std.mem.readInt(u32, (try r.take(4))[0..4], .little) },
            else => return error.InvalidProtobuf,
        };
        return .{ .number = number, .value = value };
    }

    pub fn varint(r: *Reader) Error!u64 {
        var result: u64 = 0;
        var shift: u7 = 0;
        while (shift < 64) : (shift += 7) {
            const byte = (try r.take(1))[0];
            result |= @as(u64, byte & 0x7f) << @intCast(shift);
            if (byte & 0x80 == 0) return result;
        }
        return error.InvalidProtobuf;
    }

    fn take(r: *Reader, len: usize) Error![]const u8 {
        if (len > r.rest.len) return error.InvalidProtobuf;
        defer r.rest = r.rest[len..];
        return r.rest[0..len];
    }
};
