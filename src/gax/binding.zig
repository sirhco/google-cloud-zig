//! Turns a request message into a URL and body, following google.api.http.

const std = @import("std");
const wkt = @import("google_cloud_wkt");
const Method = @import("options.zig").Method;
const QueryParameter = @import("options.zig").CallOptions.QueryParameter;
const clearFields = @import("clear.zig").clearFields;
const isHeaderValue = @import("headers.zig").isValue;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// Parameters of every request.
fn systemParameters(method: Method) []const u8 {
    if (method.raw_response) return "";
    return switch (method.style) {
        // Asks the service to send enums as integers: "$alt=json;enum-encoding=int".
        .proto => switch (method.enums) {
            .numbers => "%24alt=json%3Benum-encoding%3Dint",
            .names => "%24alt=json",
        },
        .discovery => "prettyPrint=false",
    };
}

pub const Bound = struct {
    http_method: std.http.Method,
    url: []const u8,
    /// JSON.
    body: ?[]u8,
    /// Replaces "body". Refers to the request.
    raw: ?wkt.HttpBody = null,
};

/// Returns "url", which may have a query, with more parameters.
pub fn addQuery(arena: Allocator, url: []const u8, parameters: []const QueryParameter) Allocator.Error![]const u8 {
    if (parameters.len == 0) return url;
    var out: Writer.Allocating = .init(arena);
    writeParameters(&out.writer, url, parameters) catch return error.OutOfMemory;
    return out.written();
}

fn writeParameters(w: *Writer, url: []const u8, parameters: []const QueryParameter) Writer.Error!void {
    try w.writeAll(url);
    for (parameters, 0..) |parameter, i| {
        try w.writeByte(if (i == 0 and std.mem.findScalar(u8, url, '?') == null) '?' else '&');
        try std.Uri.Component.percentEncode(w, parameter.name, isUnreserved);
        try w.writeByte('=');
        try std.Uri.Component.percentEncode(w, parameter.value, isUnreserved);
    }
}

pub const Result = union(enum) {
    bound: Bound,
    /// No binding fits; the text explains why.
    invalid: []const u8,
};

/// Uses the first binding whose path variables all match "request".
pub fn bind(arena: Allocator, comptime method: Method, endpoint: []const u8, request: anytype) Allocator.Error!Result {
    @setEvalBranchQuota(comptime parseQuota(method));
    if (wkt.json.findInvalid(request)) |field| {
        return .{ .invalid = try std.fmt.allocPrint(arena, "field {s} holds a value that JSON cannot represent, or that nests too deep", .{field}) };
    }
    inline for (method.bindings) |binding| {
        const segments = comptime parsePath(binding.path);
        if (pathMatches(method.style, segments, request)) {
            return bindTo(arena, method, binding, segments, endpoint, request) catch |err| switch (err) {
                error.WriteFailed => error.OutOfMemory,
                error.UnsupportedQueryField => .{ .invalid = "a repeated message, map, Any or free-form field cannot be sent as a query parameter" },
            };
        }
    }
    return .{ .invalid = comptime describeMismatch(method) };
}

/// Enough comptime branches to parse every path of "method" twice: to match
/// requests, and to describe a mismatch.
fn parseQuota(comptime method: Method) u32 {
    var length = 0;
    for (method.bindings) |binding| length += binding.path.len;
    return 1000 + 20 * length;
}

/// Part of a path template.
const Segment = union(enum) {
    literal: []const u8,
    variable: Variable,

    const Variable = struct { field: []const u8, pattern: []const u8 };
};

fn parsePath(comptime path: []const u8) []const Segment {
    var segments: []const Segment = &.{};
    var rest = path;
    while (std.mem.findScalar(u8, rest, '{')) |open| {
        const close = std.mem.findScalarPos(u8, rest, open, '}') orelse @compileError("unclosed variable in " ++ path);
        const inside = rest[open + 1 .. close];
        const equals = std.mem.findScalar(u8, inside, '=');
        const pattern = if (equals) |i| inside[i + 1 ..] else "*";
        if (std.mem.find(u8, pattern, "**")) |i| {
            if (i + 2 != pattern.len or (i > 0 and pattern[i - 1] != '/')) @compileError("** must be the last part of a variable in " ++ path);
        }
        if (open > 0) segments = segments ++ &[_]Segment{.{ .literal = rest[0..open] }};
        segments = segments ++ &[_]Segment{.{ .variable = .{ .field = inside[0 .. equals orelse inside.len], .pattern = pattern } }};
        rest = rest[close + 1 ..];
    }
    if (rest.len > 0) segments = segments ++ &[_]Segment{.{ .literal = rest }};
    return segments;
}

fn describeMismatch(comptime method: Method) []const u8 {
    var text: []const u8 = "the request matches no URL of " ++ method.name ++ "; expected ";
    for (method.bindings, 0..) |binding, i| {
        if (i > 0) text = text ++ " or ";
        var first = true;
        for (parsePath(binding.path)) |segment| switch (segment) {
            .literal => {},
            .variable => |variable| {
                text = text ++ (if (first) "" else " and ") ++ variable.field ++ " like \"" ++ variable.pattern ++ "\"";
                first = false;
            },
        };
    }
    return text;
}

fn pathMatches(comptime style: Method.Style, comptime segments: []const Segment, request: anytype) bool {
    inline for (segments) |segment| switch (segment) {
        .literal => {},
        .variable => |variable| {
            var buffer: [max_integer_len]u8 = undefined;
            const value = pathValue(&buffer, request, variable.field) orelse return false;
            if (comptime isWhole(style, variable)) {
                if (!isSafeSegment(value)) return false;
            } else if (!matches(variable.pattern, value)) return false;
        },
    };
    return true;
}

/// Whether the variable is one segment of the URL, whatever its value holds.
fn isWhole(style: Method.Style, variable: Segment.Variable) bool {
    return style == .discovery and std.mem.eql(u8, variable.pattern, "*");
}

/// Enough for every i64 and u64.
const max_integer_len = 20;

/// Returns the text of a dotted string, integer or enum field, or null if it or
/// a message on the way is unset. An integer is written to "buffer".
fn pathValue(buffer: *[max_integer_len]u8, message: anytype, comptime path: []const u8) ?[]const u8 {
    const dot = comptime std.mem.findScalar(u8, path, '.');
    const field = @field(message, path[0 .. dot orelse path.len]);
    if (dot) |i| return pathValue(buffer, field orelse return null, path[i + 1 ..]);
    const value = if (@typeInfo(@TypeOf(field)) == .optional) field orelse return null else field;
    switch (@typeInfo(@TypeOf(value))) {
        .int => return std.fmt.bufPrint(buffer, "{d}", .{value}) catch unreachable,
        .@"enum" => |info| {
            const number = @backingInt(value);
            if (number == 0) return null;
            inline for (info.field_names) |name| {
                // Zig code has the proto names in lower case.
                if (value == @field(@TypeOf(value), name)) return comptime upper(name);
            }
            return std.fmt.bufPrint(buffer, "{d}", .{number}) catch unreachable;
        },
        else => {},
    }
    return value;
}

fn upper(comptime text: []const u8) []const u8 {
    var out: [text.len]u8 = undefined;
    const final = std.ascii.upperString(&out, text)[0..text.len].*;
    return &final;
}

/// In "pattern", "*" matches one segment. A final "**" matches all the remaining
/// ones, of which there may be none.
fn matches(pattern: []const u8, value: []const u8) bool {
    var patterns = std.mem.splitScalar(u8, pattern, '/');
    var values = std.mem.splitScalar(u8, value, '/');
    while (patterns.next()) |expected| {
        if (std.mem.eql(u8, expected, "**")) {
            while (values.next()) |actual| if (!isSafeSegment(actual)) return false;
            return true;
        }
        const actual = values.next() orelse return false;
        if (!isSafeSegment(actual)) return false;
        if (!std.mem.eql(u8, expected, "*") and !std.mem.eql(u8, expected, actual)) return false;
    }
    return values.next() == null;
}

/// A proxy could normalize away an empty segment, "." or "..", which would
/// change the resource.
fn isSafeSegment(segment: []const u8) bool {
    return segment.len > 0 and !std.mem.eql(u8, segment, ".") and !std.mem.eql(u8, segment, "..");
}

const BindError = Writer.Error || error{UnsupportedQueryField};

fn bindTo(
    arena: Allocator,
    comptime method: Method,
    comptime binding: Method.Binding,
    comptime segments: []const Segment,
    endpoint: []const u8,
    request: anytype,
) BindError!Result {
    var url: Writer.Allocating = .init(arena);
    const w = &url.writer;
    try w.writeAll(endpoint);
    const Request = @TypeOf(request);
    comptime var path_fields: []const []const u8 = &.{};
    comptime var path_parameters: []const []const u8 = &.{};
    inline for (segments) |segment| switch (segment) {
        .literal => |text| try w.writeAll(text),
        .variable => |variable| {
            path_fields = path_fields ++ &[_][]const u8{variable.field};
            path_parameters = path_parameters ++ &[_][]const u8{comptime jsonPath(Request, variable.field)};
            var buffer: [max_integer_len]u8 = undefined;
            const allowed = if (comptime isWhole(method.style, variable)) isUnreserved else isPathChar;
            try std.Uri.Component.percentEncode(w, pathValue(&buffer, request, variable.field).?, allowed);
        },
    };
    try w.writeByte('?');
    const raw_field = comptime if (binding.body == .none) null else rawField(Request);
    if (raw_field) |name| {
        const raw = @field(request, name) orelse return .{ .invalid = "field " ++ name ++ " is not set" };
        if (raw.content_type.len == 0 or !isHeaderValue(raw.content_type)) {
            return .{ .invalid = "the content_type of " ++ name ++ " is missing or malformed" };
        }
        try writeQuery(w, request, "", path_parameters ++ &[_][]const u8{comptime jsonPath(Request, name)});
        return .{ .bound = .{ .http_method = binding.http_method orelse method.http_method, .url = try finish(w, &url, method), .body = null, .raw = raw } };
    }
    const body: ?[]u8 = switch (binding.body) {
        .none => none: {
            try writeQuery(w, request, "", path_parameters);
            break :none null;
        },
        .all => wkt.json.encodeExcludingAlloc(arena, request, path_fields) catch return error.WriteFailed,
        .field => |name| field: {
            const can_clear = method.style == .discovery and @hasField(Request, "clear");
            const in_body: []const []const u8 = if (can_clear) &.{ comptime jsonPath(Request, name), "clear" } else &.{comptime jsonPath(Request, name)};
            try writeQuery(w, request, "", path_parameters ++ in_body);
            if (can_clear and request.clear.len > 0) {
                const Body = @typeInfo(@FieldType(Request, name)).optional.child;
                break :field switch (clearFields(arena, @field(request, name) orelse Body{}, request.clear) catch return error.WriteFailed) {
                    .body => |text| text,
                    .unknown => |path| return .{ .invalid = std.fmt.allocPrint(arena, "clear names {s}, which the {s} does not have", .{ path, name }) catch return error.WriteFailed },
                };
            }
            const value = @field(request, name) orelse {
                const unset = switch (@typeInfo(@FieldType(Request, name)).optional.child) {
                    wkt.Value => return .{ .invalid = "field " ++ name ++ " is not set" },
                    wkt.ListValue => "[]",
                    else => "{}",
                };
                break :field arena.dupe(u8, unset) catch return error.WriteFailed;
            };
            break :field wkt.json.encodeAlloc(arena, value) catch return error.WriteFailed;
        },
    };
    return .{ .bound = .{ .http_method = binding.http_method orelse method.http_method, .url = try finish(w, &url, method), .body = body } };
}

/// Adds the last parameters to the URL, and returns it.
fn finish(w: *Writer, url: *Writer.Allocating, comptime method: Method) Writer.Error![]const u8 {
    try w.writeAll(comptime systemParameters(method));
    return std.mem.trimEnd(u8, url.written(), "?&");
}

/// Returns the field that holds a body other than JSON.
fn rawField(comptime Request: type) ?[]const u8 {
    const info = @typeInfo(Request).@"struct";
    for (info.field_names, info.field_types) |name, F| if (F == ?wkt.HttpBody) return name;
    return null;
}

/// The query parameter name of a dotted proto field path.
fn jsonPath(comptime T: type, comptime path: []const u8) []const u8 {
    const dot = std.mem.findScalar(u8, path, '.') orelse return wkt.json.jsonName(T, path);
    const head = path[0..dot];
    const Child = @typeInfo(@FieldType(T, head)).optional.child;
    return wkt.json.jsonName(T, head) ++ "." ++ jsonPath(Child, path[dot + 1 ..]);
}

/// Writes every set field as "name=value&", except those in "exclude", which
/// holds complete parameter names.
fn writeQuery(w: *Writer, message: anytype, prefix: []const u8, exclude: []const []const u8) BindError!void {
    const T = @TypeOf(message);
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        const field = @field(message, name);
        if (comptime wkt.json.isOneof(F)) {
            if (field) |u| switch (u) {
                inline else => |payload, tag| try writeParameter(w, @TypeOf(u), @tagName(tag), payload, prefix, exclude),
            };
        } else if (!wkt.json.isUnset(field)) {
            try writeParameter(w, T, name, if (@typeInfo(F) == .optional) field.? else field, prefix, exclude);
        }
    }
}

fn writeParameter(
    w: *Writer,
    comptime Parent: type,
    comptime name: []const u8,
    value: anytype,
    prefix: []const u8,
    exclude: []const []const u8,
) BindError!void {
    const T = @TypeOf(value);
    const json_name = comptime wkt.json.jsonName(Parent, name);
    for (exclude) |path| {
        if (path.len == prefix.len + json_name.len and std.mem.startsWith(u8, path, prefix) and
            std.mem.endsWith(u8, path, json_name)) return;
    }
    if (comptime T == wkt.Any or wkt.json.isMap(T) or wkt.json.isFreeform(T)) return error.UnsupportedQueryField;
    const bytes = comptime wkt.json.isBytes(Parent, name);
    if (comptime isMessage(T)) {
        const nested = if (@typeInfo(T) == .pointer) value.* else value;
        var buffer: [512]u8 = undefined;
        const nested_prefix = std.fmt.bufPrint(&buffer, "{s}{s}.", .{ prefix, json_name }) catch return error.UnsupportedQueryField;
        return writeQuery(w, nested, nested_prefix, exclude);
    }
    if (comptime @typeInfo(T) == .pointer and T != []const u8) {
        for (value) |item| {
            if (comptime isMessage(@TypeOf(item)) or wkt.json.isFreeform(@TypeOf(item))) return error.UnsupportedQueryField;
            try writePair(w, prefix, json_name, item, bytes);
        }
        return;
    }
    try writePair(w, prefix, json_name, value, bytes);
}

fn isMessage(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => !wkt.json.isStringLike(T) and !wkt.json.isMap(T),
        .pointer => |info| info.size == .one,
        else => false,
    };
}

fn writePair(w: *Writer, prefix: []const u8, name: []const u8, value: anytype, comptime bytes: bool) Writer.Error!void {
    try std.Uri.Component.percentEncode(w, prefix, isUnreserved);
    try std.Uri.Component.percentEncode(w, name, isUnreserved);
    try w.writeByte('=');
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int => try w.print("{d}", .{value}),
        .float => if (std.math.isNan(value)) {
            try w.writeAll("NaN");
        } else if (std.math.isInf(value)) {
            try w.writeAll(if (value > 0) "Infinity" else "-Infinity");
        } else try w.print("{d}", .{value}),
        .bool => try w.print("{}", .{value}),
        .@"enum" => |info| written: {
            if (comptime @hasDecl(T, "send_names")) {
                inline for (info.field_names) |field_name| {
                    // Zig code has the proto names in lower case.
                    if (value == @field(T, field_name)) break :written try w.writeAll(comptime upper(field_name));
                }
            }
            try w.print("{d}", .{@backingInt(value)});
        },
        .pointer => if (bytes) {
            var rest = value;
            while (rest.len > 0) {
                const chunk = rest[0..@min(rest.len, 3)];
                var buffer: [4]u8 = undefined;
                try std.Uri.Component.percentEncode(w, std.base64.standard.Encoder.encode(&buffer, chunk), isUnreserved);
                rest = rest[chunk.len..];
            }
        } else try std.Uri.Component.percentEncode(w, value, isUnreserved),
        .@"struct" => if (comptime wkt.json.isStringLike(T)) {
            var buffer: [64]u8 = undefined;
            var encoder: QueryEncoder = .{ .out = w, .writer = .{ .buffer = &buffer, .vtable = &.{ .drain = QueryEncoder.drain } } };
            try encoder.writer.print("{f}", .{value});
            try encoder.writer.flush();
        } else comptime unreachable,
        else => comptime unreachable,
    }
    try w.writeByte('&');
}

/// A writer that percent-encodes everything it forwards to "out".
const QueryEncoder = struct {
    out: *Writer,
    writer: Writer,

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const encoder: *QueryEncoder = @fieldParentPtr("writer", w);
        try std.Uri.Component.percentEncode(encoder.out, w.buffered(), isUnreserved);
        w.end = 0;
        var written: usize = 0;
        for (data, 0..) |part, i| {
            const times = if (i == data.len - 1) splat else 1;
            for (0..times) |_| try std.Uri.Component.percentEncode(encoder.out, part, isUnreserved);
            written += part.len * times;
        }
        return written;
    }
};

fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
}

fn isPathChar(c: u8) bool {
    return isUnreserved(c) or c == '/';
}
