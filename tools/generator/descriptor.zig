//! The parts of google/protobuf/descriptor.proto and google/api/http.proto that
//! the generator uses, decoded from a binary FileDescriptorSet.

const std = @import("std");
const wire = @import("wire.zig");
const Allocator = std.mem.Allocator;

pub const DecodeError = wire.Error || Allocator.Error;

pub const File = struct {
    name: []const u8 = "",
    package: []const u8 = "",
    syntax: []const u8 = "proto2",
    messages: []const Message = &.{},
    enums: []const Enum = &.{},
    services: []const Service = &.{},
    /// Whether it stands for a discovery document.
    is_discovery: bool = false,
    /// Whether its services read and write enums by name, not number.
    enum_names: bool = false,
};

pub const Message = struct {
    name: []const u8 = "",
    comment: []const u8 = "",
    fields: []const Field = &.{},
    messages: []const Message = &.{},
    enums: []const Enum = &.{},
    /// Includes the synthetic oneofs of fields marked "optional", which no
    /// field's oneof_index refers to.
    oneofs: []const Oneof = &.{},
    is_map_entry: bool = false,
};

pub const Oneof = struct { name: []const u8 = "", comment: []const u8 = "" };

pub const Field = struct {
    name: []const u8 = "",
    comment: []const u8 = "",
    number: i32 = 0,
    repeated: bool = false,
    type: Type = .unknown,
    /// Fully qualified, such as ".google.rpc.Status"; empty for scalars.
    type_name: []const u8 = "",
    /// Null for fields marked "optional", whose oneof is synthetic.
    oneof_index: ?usize = null,
    optional: bool = false,
    json_name: []const u8 = "",

    pub const Type = enum(i32) {
        unknown = 0,
        double = 1,
        float = 2,
        int64 = 3,
        uint64 = 4,
        int32 = 5,
        fixed64 = 6,
        fixed32 = 7,
        bool = 8,
        string = 9,
        group = 10,
        message = 11,
        bytes = 12,
        uint32 = 13,
        @"enum" = 14,
        sfixed32 = 15,
        sfixed64 = 16,
        sint32 = 17,
        sint64 = 18,
        _,
    };
};

pub const Enum = struct {
    name: []const u8 = "",
    comment: []const u8 = "",
    values: []const Value = &.{},

    pub const Value = struct { name: []const u8 = "", comment: []const u8 = "", number: i32 = 0 };
};

pub const Service = struct {
    name: []const u8 = "",
    comment: []const u8 = "",
    /// From google.api.default_host.
    default_host: []const u8 = "",
    methods: []const Method = &.{},
};

pub const Method = struct {
    name: []const u8 = "",
    comment: []const u8 = "",
    input: []const u8 = "",
    output: []const u8 = "",
    client_streaming: bool = false,
    server_streaming: bool = false,
    /// The google.api.http rule followed by its additional bindings.
    bindings: []const Binding = &.{},
    operation_info: OperationInfo = .{},
    /// Whether it comes from a discovery document.
    is_discovery: bool = false,
};

/// From google.longrunning.operation_info. Names are as written in the proto:
/// relative to its package, or fully qualified without a leading dot.
pub const OperationInfo = struct {
    response_type: []const u8 = "",
    metadata_type: []const u8 = "",
};

pub const Binding = struct {
    /// "GET", "PUT", "POST", "DELETE" or "PATCH"; empty for custom verbs.
    verb: []const u8 = "",
    path: []const u8 = "",
    body: []const u8 = "",

    /// Returns whether each "**" in the path is the last part of a variable. gax
    /// supports it nowhere else.
    pub fn hasUsableWildcards(binding: Binding) bool {
        const path = binding.path;
        var start: usize = 0;
        while (std.mem.findPos(u8, path, start, "**")) |i| : (start = i + 2) {
            if (i == 0 or (path[i - 1] != '/' and path[i - 1] != '=')) return false;
            if (i + 2 == path.len or path[i + 2] != '}') return false;
        }
        return true;
    }
};

/// Decodes a FileDescriptorSet. The result refers to "bytes".
pub fn decode(arena: Allocator, bytes: []const u8) DecodeError![]const File {
    var files: std.ArrayList(File) = .empty;
    var r: wire.Reader = .init(bytes);
    while (try r.next()) |f| if (f.number == 1) try files.append(arena, try decodeFile(arena, try f.string()));
    return files.items;
}

/// Comments by source path, such as "4.0.2.1" for the second field of the first message.
const Comments = std.StringHashMapUnmanaged([]const u8);

const Context = struct {
    arena: Allocator,
    comments: *const Comments,

    fn comment(c: Context, path: []const u8) []const u8 {
        return c.comments.get(path) orelse "";
    }

    fn child(c: Context, path: []const u8, number: u32, index: usize) Allocator.Error![]const u8 {
        const separator = if (path.len == 0) "" else ".";
        return std.fmt.allocPrint(c.arena, "{s}{s}{d}.{d}", .{ path, separator, number, index });
    }
};

fn decodeFile(arena: Allocator, bytes: []const u8) DecodeError!File {
    // Comments come last in the file but are needed first.
    var comments: Comments = .empty;
    var scan: wire.Reader = .init(bytes);
    while (try scan.next()) |f| if (f.number == 9) try decodeComments(arena, &comments, try f.string());
    const c: Context = .{ .arena = arena, .comments = &comments };

    var file: File = .{};
    var messages: std.ArrayList(Message) = .empty;
    var enums: std.ArrayList(Enum) = .empty;
    var services: std.ArrayList(Service) = .empty;
    var r: wire.Reader = .init(bytes);
    while (try r.next()) |f| switch (f.number) {
        1 => file.name = try f.string(),
        2 => file.package = try f.string(),
        4 => try messages.append(arena, try decodeMessage(c, try f.string(), try c.child("", 4, messages.items.len))),
        5 => try enums.append(arena, try decodeEnum(c, try f.string(), try c.child("", 5, enums.items.len))),
        6 => try services.append(arena, try decodeService(c, try f.string(), try c.child("", 6, services.items.len))),
        12 => file.syntax = try f.string(),
        else => {},
    };
    file.messages = messages.items;
    file.enums = enums.items;
    file.services = services.items;
    return file;
}

fn decodeComments(arena: Allocator, comments: *Comments, bytes: []const u8) DecodeError!void {
    var r: wire.Reader = .init(bytes);
    while (try r.next()) |f| {
        if (f.number != 1) continue;
        var path: std.ArrayList(u8) = .empty;
        var leading: []const u8 = "";
        var trailing: []const u8 = "";
        var location: wire.Reader = .init(try f.string());
        while (try location.next()) |part| switch (part.number) {
            1 => {
                var packed_path: wire.Reader = .init(try part.string());
                while (packed_path.rest.len > 0) {
                    if (path.items.len > 0) try path.append(arena, '.');
                    try path.print(arena, "{d}", .{try packed_path.varint()});
                }
            },
            3 => leading = try part.string(),
            4 => trailing = try part.string(),
            else => {},
        };
        const text = if (leading.len > 0) leading else trailing;
        if (text.len > 0) try comments.put(arena, path.items, text);
    }
}

fn decodeMessage(c: Context, bytes: []const u8, path: []const u8) DecodeError!Message {
    var message: Message = .{ .comment = c.comment(path) };
    var fields: std.ArrayList(Field) = .empty;
    var messages: std.ArrayList(Message) = .empty;
    var enums: std.ArrayList(Enum) = .empty;
    var oneofs: std.ArrayList(Oneof) = .empty;
    var r: wire.Reader = .init(bytes);
    while (try r.next()) |f| switch (f.number) {
        1 => message.name = try f.string(),
        2 => try fields.append(c.arena, try decodeField(c, try f.string(), try c.child(path, 2, fields.items.len))),
        3 => try messages.append(c.arena, try decodeMessage(c, try f.string(), try c.child(path, 3, messages.items.len))),
        4 => try enums.append(c.arena, try decodeEnum(c, try f.string(), try c.child(path, 4, enums.items.len))),
        7 => {
            var options: wire.Reader = .init(try f.string());
            while (try options.next()) |option| if (option.number == 7) {
                message.is_map_entry = option.boolean();
            };
        },
        8 => {
            var oneof: Oneof = .{ .comment = c.comment(try c.child(path, 8, oneofs.items.len)) };
            var parts: wire.Reader = .init(try f.string());
            while (try parts.next()) |part| if (part.number == 1) {
                oneof.name = try part.string();
            };
            try oneofs.append(c.arena, oneof);
        },
        else => {},
    };
    message.fields = fields.items;
    message.messages = messages.items;
    message.enums = enums.items;
    message.oneofs = oneofs.items;
    return message;
}

fn decodeField(c: Context, bytes: []const u8, path: []const u8) DecodeError!Field {
    var field: Field = .{ .comment = c.comment(path) };
    var r: wire.Reader = .init(bytes);
    while (try r.next()) |f| switch (f.number) {
        1 => field.name = try f.string(),
        3 => field.number = try f.int(),
        4 => field.repeated = try f.int() == 3,
        5 => field.type = @fromBackingInt(try f.int()),
        6 => field.type_name = try f.string(),
        9 => field.oneof_index = std.math.cast(usize, try f.int()) orelse return error.InvalidProtobuf,
        10 => field.json_name = try f.string(),
        17 => field.optional = f.boolean(),
        else => {},
    };
    if (field.optional) field.oneof_index = null;
    return field;
}

fn decodeEnum(c: Context, bytes: []const u8, path: []const u8) DecodeError!Enum {
    var result: Enum = .{ .comment = c.comment(path) };
    var values: std.ArrayList(Enum.Value) = .empty;
    var r: wire.Reader = .init(bytes);
    while (try r.next()) |f| switch (f.number) {
        1 => result.name = try f.string(),
        2 => {
            var value: Enum.Value = .{ .comment = c.comment(try c.child(path, 2, values.items.len)) };
            var parts: wire.Reader = .init(try f.string());
            while (try parts.next()) |part| switch (part.number) {
                1 => value.name = try part.string(),
                2 => value.number = try part.int(),
                else => {},
            };
            try values.append(c.arena, value);
        },
        else => {},
    };
    result.values = values.items;
    return result;
}

fn decodeService(c: Context, bytes: []const u8, path: []const u8) DecodeError!Service {
    var service: Service = .{ .comment = c.comment(path) };
    var methods: std.ArrayList(Method) = .empty;
    var r: wire.Reader = .init(bytes);
    while (try r.next()) |f| switch (f.number) {
        1 => service.name = try f.string(),
        2 => try methods.append(c.arena, try decodeMethod(c, try f.string(), try c.child(path, 2, methods.items.len))),
        3 => {
            var options: wire.Reader = .init(try f.string());
            // google.api.default_host
            while (try options.next()) |option| if (option.number == 1049) {
                service.default_host = try option.string();
            };
        },
        else => {},
    };
    service.methods = methods.items;
    return service;
}

fn decodeMethod(c: Context, bytes: []const u8, path: []const u8) DecodeError!Method {
    var method: Method = .{ .comment = c.comment(path) };
    var bindings: std.ArrayList(Binding) = .empty;
    var r: wire.Reader = .init(bytes);
    while (try r.next()) |f| switch (f.number) {
        1 => method.name = try f.string(),
        2 => method.input = try f.string(),
        3 => method.output = try f.string(),
        4 => {
            var options: wire.Reader = .init(try f.string());
            while (try options.next()) |option| switch (option.number) {
                // google.api.http
                72295728 => try decodeHttpRule(c.arena, try option.string(), &bindings),
                // google.longrunning.operation_info
                1049 => {
                    var info: wire.Reader = .init(try option.string());
                    while (try info.next()) |part| switch (part.number) {
                        1 => method.operation_info.response_type = try part.string(),
                        2 => method.operation_info.metadata_type = try part.string(),
                        else => {},
                    };
                },
                else => {},
            };
        },
        5 => method.client_streaming = f.boolean(),
        6 => method.server_streaming = f.boolean(),
        else => {},
    };
    method.bindings = bindings.items;
    return method;
}

fn decodeHttpRule(arena: Allocator, bytes: []const u8, bindings: *std.ArrayList(Binding)) DecodeError!void {
    const index = bindings.items.len;
    try bindings.append(arena, .{});
    var r: wire.Reader = .init(bytes);
    while (try r.next()) |f| {
        const verb: []const u8 = switch (f.number) {
            2 => "GET",
            3 => "PUT",
            4 => "POST",
            5 => "DELETE",
            6 => "PATCH",
            7 => {
                bindings.items[index].body = try f.string();
                continue;
            },
            11 => {
                try decodeHttpRule(arena, try f.string(), bindings);
                continue;
            },
            else => continue,
        };
        bindings.items[index].verb = verb;
        bindings.items[index].path = try f.string();
    }
}
