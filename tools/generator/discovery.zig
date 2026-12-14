//! Turns a discovery document, with which Google describes an HTTP API that has
//! no public protos, into the form that descriptors of protos have.

const std = @import("std");
const descriptor = @import("descriptor.zig");
const isRaw = @import("model.zig").isRaw;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Field = descriptor.Field;

pub const Error = error{Rejected} || Allocator.Error;

/// Reads the document "text". Its types go into "package". The service gets
/// one method per method of the document, such as "BucketsList" for
/// "buckets.list", and a request message for each, such as "BucketsListRequest".
///
/// Booleans and numbers are optional, because zero and false do not mean the
/// same as no value here. Enums are strings: they have no numbers.
///
/// On error.Rejected, "problem" explains why.
pub fn read(arena: Allocator, file_name: []const u8, package: []const u8, text: []const u8, problem: *[]const u8) Error!descriptor.File {
    const document = std.json.parseFromSliceLeaky(Document, arena, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            problem.* = try std.fmt.allocPrint(arena, "{s}: not a discovery document", .{file_name});
            return error.Rejected;
        },
    };
    var r: Reader = .{ .arena = arena, .package = package, .document = &document };
    errdefer problem.* = std.fmt.allocPrint(arena, "{s}: {s}", .{ file_name, r.problem }) catch "out of memory";
    return r.readFile(file_name);
}

const Document = struct {
    name: []const u8,
    canonicalName: ?[]const u8 = null,
    description: []const u8 = "",
    rootUrl: []const u8,
    servicePath: []const u8,
    schemas: std.json.ArrayHashMap(Schema) = .{},
    resources: std.json.ArrayHashMap(Resource) = .{},
    methods: std.json.ArrayHashMap(Method) = .{},
};

const Resource = struct {
    resources: std.json.ArrayHashMap(Resource) = .{},
    methods: std.json.ArrayHashMap(Method) = .{},
};

const Method = struct {
    description: []const u8 = "",
    httpMethod: []const u8,
    path: []const u8,
    parameters: std.json.ArrayHashMap(Schema) = .{},
    request: ?Schema = null,
    response: ?Schema = null,
};

/// A type, or a parameter of a method.
const Schema = struct {
    @"$ref": ?[]const u8 = null,
    type: ?[]const u8 = null,
    format: ?[]const u8 = null,
    description: []const u8 = "",
    properties: std.json.ArrayHashMap(Schema) = .{},
    additionalProperties: ?*const Schema = null,
    items: ?*const Schema = null,
    @"enum": []const []const u8 = &.{},
    enumDescriptions: []const []const u8 = &.{},
    // Only parameters have these.
    location: ?[]const u8 = null,
    /// A regular expression.
    pattern: []const u8 = "",
    repeated: bool = false,
    required: bool = false,
};

const Reader = struct {
    arena: Allocator,
    package: []const u8,
    document: *const Document,
    problem: []const u8 = "",

    fn reject(r: *Reader, comptime fmt: []const u8, args: anytype) Error {
        r.problem = try std.fmt.allocPrint(r.arena, fmt, args);
        return error.Rejected;
    }

    fn readFile(r: *Reader, file_name: []const u8) Error!descriptor.File {
        const document = r.document;
        var messages: std.ArrayList(descriptor.Message) = .empty;
        for (document.schemas.map.keys(), document.schemas.map.values()) |name, *schema| {
            const has_fields = schema.properties.map.count() > 0;
            if (!isObject(schema) or (!has_fields and schema.additionalProperties != null)) return r.reject("{s}: only types with properties are supported", .{name});
            const full_name = try std.fmt.allocPrint(r.arena, ".{s}.{s}", .{ r.package, name });
            try messages.append(r.arena, try r.readMessage(full_name, name, schema));
        }
        var methods: std.ArrayList(descriptor.Method) = .empty;
        try r.readMethods("", &document.methods, &methods, &messages);
        try r.readResources("", &document.resources, &methods, &messages);

        const host = std.mem.cutPrefix(u8, document.rootUrl, "https://") orelse return r.reject("rootUrl: not an https address", .{});
        const service_name = try upperCamel(r.arena, document.canonicalName orelse document.name);
        return .{
            .name = file_name,
            .package = r.package,
            .syntax = "proto3",
            .is_discovery = true,
            .messages = messages.items,
            .services = try r.arena.dupe(descriptor.Service, &.{.{
                .name = service_name,
                .comment = try wrap(r.arena, document.description),
                .default_host = std.mem.trimEnd(u8, host, "/"),
                .methods = methods.items,
            }}),
        };
    }

    fn readResources(
        r: *Reader,
        prefix: []const u8,
        resources: *const std.json.ArrayHashMap(Resource),
        methods: *std.ArrayList(descriptor.Method),
        messages: *std.ArrayList(descriptor.Message),
    ) Error!void {
        for (resources.map.keys(), resources.map.values()) |name, *resource| {
            const path = try std.mem.concat(r.arena, u8, &.{ prefix, try upperCamel(r.arena, name) });
            try r.readMethods(path, &resource.methods, methods, messages);
            try r.readResources(path, &resource.resources, methods, messages);
        }
    }

    fn readMethods(
        r: *Reader,
        prefix: []const u8,
        source: *const std.json.ArrayHashMap(Method),
        methods: *std.ArrayList(descriptor.Method),
        messages: *std.ArrayList(descriptor.Message),
    ) Error!void {
        for (source.map.keys(), source.map.values()) |short_name, *method| {
            const name = try std.mem.concat(r.arena, u8, &.{ prefix, try upperCamel(r.arena, short_name) });
            const request_name = try std.fmt.allocPrint(r.arena, "{s}Request", .{name});
            const request_type = try std.fmt.allocPrint(r.arena, ".{s}.{s}", .{ r.package, request_name });
            const verb = for ([_][]const u8{ "GET", "PUT", "POST", "DELETE", "PATCH" }) |verb| {
                if (std.mem.eql(u8, method.httpMethod, verb)) break verb;
            } else return r.reject("{s}: the HTTP verb {s} is not supported", .{ name, method.httpMethod });

            var request: descriptor.Message = .{ .name = request_name };
            var has_mask = false;
            var fields: std.ArrayList(Field) = .empty;
            var nested: std.ArrayList(descriptor.Message) = .empty;
            for (method.parameters.map.keys(), method.parameters.map.values()) |parameter, *schema| {
                var field = try r.readField(request_type, parameter, schema, &nested);
                if (field.type == .message and !isWellKnown(field.type_name)) return r.reject("{s}: the parameter {s} is not a simple value", .{ name, parameter });
                if (std.mem.eql(u8, field.type_name, ".google.protobuf.FieldMask")) has_mask = true;
                field.repeated = schema.repeated;
                if (schema.repeated) field.optional = false;
                if (schema.required) field.comment = try std.fmt.allocPrint(r.arena, "Required.{s}{s}", .{ if (field.comment.len > 0) " " else "", field.comment });
                field.comment = try wrap(r.arena, field.comment);
                try fields.append(r.arena, field);
            }
            if (method.request) |*body| {
                const body_type = try r.bodyType(name, body);
                try fields.append(r.arena, .{ .name = "body", .json_name = "body", .type = .message, .type_name = body_type });
                // A mask names the fields to change, so an unset one is removed.
                if (std.mem.eql(u8, verb, "PATCH") and !has_mask and !isRaw(body_type)) try fields.append(r.arena, .{
                    .name = "clear",
                    .json_name = "clear",
                    .type = .string,
                    .repeated = true,
                    .comment = "The fields of \"body\" to remove. Fields that are merely unset keep their\nvalues. Write \"website\" for a field, \"website.not_found_page\" for one\ninside it, or \"labels.env\" for an entry in a map.",
                });
            }
            request.fields = fields.items;
            try messages.append(r.arena, request);
            try methods.append(r.arena, .{
                .name = name,
                .comment = try wrap(r.arena, method.description),
                .input = request_type,
                .output = if (method.response) |*response| try r.bodyType(name, response) else ".google.protobuf.Empty",
                .is_discovery = true,
                .bindings = try r.arena.dupe(descriptor.Binding, &.{.{
                    .verb = verb,
                    .path = try r.readPath(name, method),
                    .body = if (method.request != null) "body" else "",
                }}),
            });
        }
    }

    /// Returns the type of a request or response body.
    fn bodyType(r: *Reader, method_name: []const u8, schema: *const Schema) Error![]const u8 {
        if (schema.@"$ref") |name| return r.resolve(method_name, name);
        const is_free_form = isObject(schema) and schema.properties.map.count() == 0 and
            (schema.additionalProperties == null or isAny(schema.additionalProperties.?));
        if (is_free_form) return ".google.protobuf.Struct";
        return r.reject("{s}: only types with a name and free-form objects can be sent or returned", .{method_name});
    }

    /// Returns the path as a google.api.http template: "{+name}" may hold
    /// several segments, and the variables are the fields of the request.
    fn readPath(r: *Reader, method_name: []const u8, method: *const Method) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.append(r.arena, '/');
        try out.appendSlice(r.arena, r.document.servicePath);
        var rest = method.path;
        while (std.mem.findScalar(u8, rest, '{')) |open| {
            const close = std.mem.findScalarPos(u8, rest, open, '}') orelse return r.reject("{s}: unclosed variable in the path", .{method_name});
            const reserved = rest[open + 1] == '+';
            const variable = rest[open + 1 + @as(usize, @intFromBool(reserved)) .. close];
            const parameter = method.parameters.map.get(variable) orelse return r.reject("{s}: the path variable {s} is not a parameter", .{ method_name, variable });
            if (!std.mem.eql(u8, parameter.location orelse "", "path")) return r.reject("{s}: the path variable {s} is not a path parameter", .{ method_name, variable });
            try out.appendSlice(r.arena, rest[0 .. open + 1]);
            try out.appendSlice(r.arena, try snake(r.arena, variable));
            if (reserved) {
                try out.append(r.arena, '=');
                try out.appendSlice(r.arena, try template(r.arena, parameter.pattern) orelse "**");
            }
            try out.append(r.arena, '}');
            rest = rest[close + 1 ..];
        }
        try out.appendSlice(r.arena, rest);
        return out.items;
    }

    fn resolve(r: *Reader, used_by: []const u8, name: []const u8) Error![]const u8 {
        const schema = r.document.schemas.map.get(name) orelse return r.reject("{s}: there is no type {s}", .{ used_by, name });
        // An HTTP body that is not JSON. Some documents call it "GoogleApiHttpBody".
        if (std.mem.endsWith(u8, name, "HttpBody") and schema.properties.map.contains("contentType")) return ".google.api.HttpBody";
        if (schema.properties.map.count() == 0) {
            for ([_][]const u8{ "Empty", "GoogleProtobufEmpty" }) |empty| if (std.mem.eql(u8, name, empty)) return ".google.protobuf.Empty";
        }
        return std.fmt.allocPrint(r.arena, ".{s}.{s}", .{ r.package, name });
    }

    fn readMessage(r: *Reader, full_name: []const u8, name: []const u8, schema: *const Schema) Error!descriptor.Message {
        var fields: std.ArrayList(Field) = .empty;
        var nested: std.ArrayList(descriptor.Message) = .empty;
        for (schema.properties.map.keys(), schema.properties.map.values()) |property, *property_schema| {
            var field = try r.readField(full_name, property, property_schema, &nested);
            field.comment = try wrap(r.arena, field.comment);
            try fields.append(r.arena, field);
        }
        return .{ .name = name, .comment = try wrap(r.arena, schema.description), .fields = fields.items, .messages = nested.items };
    }

    /// Reads a property of the type "parent". Types declared inside it go to "nested".
    fn readField(r: *Reader, parent: []const u8, json_name: []const u8, schema: *const Schema, nested: *std.ArrayList(descriptor.Message)) Error!Field {
        const where = try std.fmt.allocPrint(r.arena, "{s}.{s}", .{ parent[1..], json_name });
        var field: Field = .{
            .name = try snake(r.arena, json_name),
            .json_name = json_name,
            .comment = schema.description,
        };
        const type_name = try upperCamel(r.arena, json_name);
        if (isObject(schema)) if (schema.additionalProperties) |values| if (schema.properties.map.count() == 0 and !isAny(values)) {
            var value = try r.readElement(where, parent, type_name, values, nested);
            value.name = "value";
            value.json_name = "value";
            value.optional = false;
            // The name cannot clash: none from the document has an underscore.
            const entry_name = try std.fmt.allocPrint(r.arena, "{s}_Entry", .{type_name});
            try nested.append(r.arena, .{
                .name = entry_name,
                .is_map_entry = true,
                .fields = try r.arena.dupe(Field, &.{ .{ .name = "key", .json_name = "key", .type = .string }, value }),
            });
            field.repeated = true;
            field.type = .message;
            field.type_name = try std.fmt.allocPrint(r.arena, "{s}.{s}", .{ parent, entry_name });
            return field;
        };
        if (schema.type != null and std.mem.eql(u8, schema.type.?, "array")) {
            const items = schema.items orelse return r.reject("{s}: the array has no item type", .{where});
            const element = try r.readElement(where, parent, type_name, items, nested);
            field.repeated = true;
            field.type = element.type;
            field.type_name = element.type_name;
        } else {
            const element = try r.readElement(where, parent, type_name, schema, nested);
            field.type = element.type;
            field.type_name = element.type_name;
            field.optional = element.optional;
        }
        const listed = if (schema.@"enum".len > 0) schema else if (schema.items) |items| items else schema;
        if (listed.@"enum".len > 0) field.comment = try r.describeValues(field.comment, listed);
        return field;
    }

    /// Returns the type of one value, in an otherwise empty field.
    fn readElement(
        r: *Reader,
        where: []const u8,
        parent: []const u8,
        type_name: []const u8,
        schema: *const Schema,
        nested: *std.ArrayList(descriptor.Message),
    ) Error!Field {
        if (schema.@"$ref") |name| return .{ .type = .message, .type_name = try r.resolve(where, name) };
        const kind = schema.type orelse return r.reject("{s}: the type is missing", .{where});
        if (isObject(schema)) {
            if (schema.properties.map.count() == 0) {
                if (schema.additionalProperties) |values| if (!isAny(values)) return r.reject("{s}: a map in a list or map is not supported", .{where});
                return .{ .type = .message, .type_name = ".google.protobuf.Struct" };
            }
            const full_name = try std.fmt.allocPrint(r.arena, "{s}.{s}", .{ parent, type_name });
            try nested.append(r.arena, try r.readMessage(full_name, type_name, schema));
            return .{ .type = .message, .type_name = full_name };
        }
        if (std.mem.eql(u8, kind, "array")) if (schema.items) |items| if (isAny(items)) {
            return .{ .type = .message, .type_name = ".google.protobuf.ListValue" };
        };
        const format = schema.format orelse "";
        for (simple_types) |simple| {
            if (!std.mem.eql(u8, kind, simple.kind) or !std.mem.eql(u8, format, simple.format)) continue;
            return .{ .type = simple.type, .type_name = simple.type_name, .optional = simple.optional };
        }
        return r.reject("{s}: the type {s} with the format \"{s}\" is not supported", .{ where, kind, format });
    }

    /// Adds the possible values to a comment.
    fn describeValues(r: *Reader, comment: []const u8, schema: *const Schema) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(r.arena, comment);
        try out.appendSlice(r.arena, if (comment.len > 0) "\n\nThe known values are:" else "The known values are:");
        for (schema.@"enum", 0..) |value, i| {
            const description = if (i < schema.enumDescriptions.len) schema.enumDescriptions[i] else "";
            try out.appendSlice(r.arena, try std.fmt.allocPrint(r.arena, "\n- \"{s}\"{s}{s}", .{ value, if (description.len > 0) ": " else "", description }));
        }
        return out.items;
    }
};

const SimpleType = struct {
    kind: []const u8,
    format: []const u8 = "",
    type: Field.Type,
    type_name: []const u8 = "",
    optional: bool = false,
};

/// An empty string means the same as no value, so strings are not optional.
const simple_types = [_]SimpleType{
    .{ .kind = "any", .type = .message, .type_name = ".google.protobuf.Value" },
    .{ .kind = "boolean", .type = .bool, .optional = true },
    .{ .kind = "integer", .format = "int32", .type = .int32, .optional = true },
    .{ .kind = "integer", .format = "uint32", .type = .uint32, .optional = true },
    .{ .kind = "number", .format = "double", .type = .double, .optional = true },
    .{ .kind = "number", .format = "float", .type = .float, .optional = true },
    .{ .kind = "string", .type = .string },
    .{ .kind = "string", .format = "byte", .type = .bytes },
    // A day without a time.
    .{ .kind = "string", .format = "date", .type = .string },
    .{ .kind = "string", .format = "date-time", .type = .message, .type_name = ".google.protobuf.Timestamp" },
    .{ .kind = "string", .format = "google-datetime", .type = .message, .type_name = ".google.protobuf.Timestamp" },
    .{ .kind = "string", .format = "google-duration", .type = .message, .type_name = ".google.protobuf.Duration" },
    .{ .kind = "string", .format = "google-fieldmask", .type = .message, .type_name = ".google.protobuf.FieldMask" },
    .{ .kind = "string", .format = "int64", .type = .int64, .optional = true },
    .{ .kind = "string", .format = "uint64", .type = .uint64, .optional = true },
};

/// Turns "^projects/[^/]+/keys/.*$" into "projects/*/keys/**". Returns null for an
/// expression that has no such form.
fn template(arena: Allocator, pattern: []const u8) Allocator.Error!?[]const u8 {
    if (pattern.len < 2 or pattern[0] != '^' or pattern[pattern.len - 1] != '$') return null;
    var out: std.ArrayList(u8) = .empty;
    var rest = pattern[1 .. pattern.len - 1];
    while (true) {
        if (std.mem.eql(u8, rest, ".*")) {
            try out.appendSlice(arena, "**");
            return out.items;
        }
        if (std.mem.cutPrefix(u8, rest, "[^/]+")) |after| {
            try out.append(arena, '*');
            rest = after;
        } else {
            const end = for (rest, 0..) |c, i| {
                if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') break i;
            } else rest.len;
            if (end == 0) return null;
            try out.appendSlice(arena, rest[0..end]);
            rest = rest[end..];
        }
        if (rest.len == 0) return out.items;
        rest = std.mem.cutPrefix(u8, rest, "/") orelse return null;
        try out.append(arena, '/');
    }
}

fn isObject(schema: *const Schema) bool {
    return schema.type != null and std.mem.eql(u8, schema.type.?, "object");
}

fn isAny(schema: *const Schema) bool {
    return schema.type != null and std.mem.eql(u8, schema.type.?, "any");
}

fn isWellKnown(type_name: []const u8) bool {
    return std.mem.startsWith(u8, type_name, ".google.protobuf.");
}

/// Turns "hmacKeys" and "hmac_keys" into "HmacKeys".
fn upperCamel(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var upper_next = true;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c)) {
            upper_next = true;
            continue;
        }
        try out.append(arena, if (upper_next) std.ascii.toUpper(c) else c);
        upper_next = false;
    }
    return out.items;
}

/// Turns "ifGenerationMatch" into "if_generation_match" and "satisfiesPZS" into
/// "satisfies_pzs".
fn snake(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name, 0..) |c, i| {
        if (!std.ascii.isAlphanumeric(c)) {
            if (out.items.len > 0) try out.append(arena, '_');
            continue;
        }
        if (std.ascii.isUpper(c) and i > 0) {
            const after_word = !std.ascii.isUpper(name[i - 1]);
            const before_word = i + 1 < name.len and std.ascii.isLower(name[i + 1]);
            if ((after_word or before_word) and out.items[out.items.len - 1] != '_') try out.append(arena, '_');
        }
        try out.append(arena, std.ascii.toLower(c));
    }
    return out.items;
}

/// Breaks long lines, which discovery documents do not, and starts each with a
/// space, as the comments of protos do.
fn wrap(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const limit = 77;
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, text, " \r\n"), '\n');
    while (lines.next()) |line| {
        if (out.items.len > 0) try out.append(arena, '\n');
        const is_item = std.mem.startsWith(u8, line, "- ");
        var length: usize = 0;
        var words = std.mem.tokenizeAny(u8, line, " \t\r");
        while (words.next()) |word| {
            if (length > 0 and length + 1 + word.len > limit) {
                try out.append(arena, '\n');
                length = 0;
                if (is_item) {
                    try out.append(arena, ' ');
                    length = 1;
                }
            }
            try out.append(arena, ' ');
            try out.appendSlice(arena, word);
            length += 1 + word.len;
        }
    }
    return out.items;
}
