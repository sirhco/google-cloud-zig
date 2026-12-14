//! Resolves names, finds the types each service needs, and rejects input the
//! generator cannot handle.

const std = @import("std");
const descriptor = @import("descriptor.zig");
const Allocator = std.mem.Allocator;

pub const Error = error{Rejected} || Allocator.Error;

/// A message or enum together with where it was declared.
pub const Type = struct {
    /// Fully qualified with a leading dot, such as ".google.iam.v1.Policy".
    full_name: []const u8,
    /// Within its package, such as "Replication.UserManaged".
    local_name: []const u8,
    file: *const descriptor.File,
    parent: ?*Type,
    kind: union(enum) { message: *const descriptor.Message, @"enum": *const descriptor.Enum },
    reachable: bool = false,
    /// Whether a reachable type is nested inside. If the message is not
    /// reachable itself, only its nested types are generated.
    holds_reachable: bool = false,

    pub fn isGenerated(t: *const Type) bool {
        return t.reachable or t.holds_reachable;
    }
};

pub const Service = struct {
    /// Without a leading dot.
    full_name: []const u8,
    file: *const descriptor.File,
    descriptor: *const descriptor.Service,
};

pub const Pagination = struct { items_field: []const u8 };

pub const Model = struct {
    arena: Allocator,
    files: []const descriptor.File,
    types: std.StringArrayHashMapUnmanaged(*Type) = .empty,
    /// Explains error.Rejected.
    problem: []const u8 = "",

    pub fn init(arena: Allocator, files: []const descriptor.File) Error!Model {
        var m: Model = .{ .arena = arena, .files = files };
        for (files) |*file| {
            const prefix = if (file.package.len == 0) "" else try std.fmt.allocPrint(arena, ".{s}", .{file.package});
            for (file.messages) |*message| try m.addMessage(file, null, prefix, message);
            for (file.enums) |*e| try m.addType(file, null, prefix, e.name, .{ .@"enum" = e });
        }
        return m;
    }

    fn addMessage(m: *Model, file: *const descriptor.File, parent: ?*Type, prefix: []const u8, message: *const descriptor.Message) Error!void {
        try m.addType(file, parent, prefix, message.name, .{ .message = message });
        const self = m.types.values()[m.types.count() - 1];
        for (message.messages) |*nested| try m.addMessage(file, self, self.full_name, nested);
        for (message.enums) |*e| try m.addType(file, self, self.full_name, e.name, .{ .@"enum" = e });
    }

    fn addType(
        m: *Model,
        file: *const descriptor.File,
        parent: ?*Type,
        prefix: []const u8,
        name: []const u8,
        kind: @FieldType(Type, "kind"),
    ) Error!void {
        const t = try m.arena.create(Type);
        t.* = .{
            .full_name = try std.fmt.allocPrint(m.arena, "{s}.{s}", .{ prefix, name }),
            .local_name = if (parent) |p| try std.fmt.allocPrint(m.arena, "{s}.{s}", .{ p.local_name, name }) else name,
            .file = file,
            .parent = parent,
            .kind = kind,
        };
        try m.types.put(m.arena, t.full_name, t);
    }

    /// Records why the input cannot be used. "element" is a proto element or file.
    pub fn reject(m: *Model, element: []const u8, reason: []const u8) Error {
        m.problem = try std.fmt.allocPrint(m.arena, "{s}: {s}", .{ element, reason });
        return error.Rejected;
    }

    pub fn findService(m: *Model, full_name: []const u8) Error!Service {
        for (m.files) |*file| for (file.services) |*service| {
            const candidate = try std.fmt.allocPrint(m.arena, "{s}.{s}", .{ file.package, service.name });
            if (std.mem.eql(u8, candidate, full_name)) return .{ .full_name = candidate, .file = file, .descriptor = service };
        };
        return m.reject(full_name, "service not found");
    }

    /// Returns null if the client should have the method. Methods that cannot be
    /// used for any other reason are not left out, so their service is rejected.
    pub fn omission(m: *const Model, method: descriptor.Method) ?Omission {
        if (method.client_streaming or method.bindings.len == 0) return .needs_grpc;
        if (isRaw(method.input)) return .raw_data;
        // Services take the HTTP body as it is for such a field, whatever the
        // google.api.http rule says about the body. gax needs one such field, and
        // a body to put it in.
        const input = m.messageNamed(method.input) orelse return null;
        var found = false;
        for (input.fields) |field| {
            if (!isRaw(field.type_name)) continue;
            if (found or field.repeated or field.oneof_index != null) return .raw_data;
            found = true;
        }
        if (found) for (method.bindings) |binding| if (binding.body.len == 0) return .raw_data;
        return null;
    }

    /// Checks "service" and marks every type its methods use as reachable.
    pub fn addService(m: *Model, service: Service) Error!void {
        try m.requireProto3(service.file);
        var omitted: usize = 0;
        for (service.descriptor.methods) |method| {
            if (m.omission(method) != null) {
                omitted += 1;
                continue;
            }
            const name = try std.fmt.allocPrint(m.arena, "{s}.{s}", .{ service.full_name, method.name });
            for (method.bindings) |binding| {
                if (binding.verb.len == 0) return m.reject(name, "custom HTTP verbs are not supported");
                if (!binding.hasUsableWildcards()) {
                    return m.reject(name, "a ** that is not the last part of a variable is not supported");
                }
            }
            const input_is_special = if (wellKnown(method.input)) |input| !std.mem.eql(u8, input, "Empty") else false;
            if (input_is_special or wrappedType(method.input) != null) {
                return m.reject(name, try std.fmt.allocPrint(m.arena, "{s} as a request is not supported", .{method.input[1..]}));
            }
            if (wrappedType(method.output) != null) {
                return m.reject(name, try std.fmt.allocPrint(m.arena, "{s} as a response is not supported", .{method.output[1..]}));
            }
            // gax finds the responses in a stream by their braces.
            if (method.server_streaming and !isRaw(method.output)) if (wellKnown(method.output)) |output| {
                for ([_][]const u8{ "Any", "Empty", "Struct" }) |object| {
                    if (std.mem.eql(u8, output, object)) break;
                } else return m.reject(name, try std.fmt.allocPrint(m.arena, "{s} as a streamed response is not supported", .{method.output[1..]}));
            };
            for (method.bindings) |binding| try m.checkFields(name, method.input, binding);
            try m.markReachable(name, method.input);
            if (isLongRunning(method)) {
                try m.addOperation(name, service.file.package, method.operation_info);
            } else {
                try m.markReachable(name, method.output);
            }
        }
        if (omitted > 0 and omitted == service.descriptor.methods.len) {
            return m.reject(service.full_name, "the client would leave out every method");
        }
        if (service.descriptor.default_host.len == 0) {
            return m.reject(service.full_name, "the service has no google.api.default_host option");
        }
    }

    /// Checks that gax can read the request fields that "binding" refers to.
    fn checkFields(m: *Model, method: []const u8, request: []const u8, binding: descriptor.Binding) Error!void {
        var rest = binding.path;
        while (std.mem.findScalar(u8, rest, '{')) |open| {
            rest = rest[open + 1 ..];
            const path = rest[0 .. std.mem.findAny(u8, rest, "=}") orelse rest.len];
            if (!try m.isUsablePath(request, path)) {
                return m.reject(method, try std.fmt.allocPrint(m.arena, "the path variable {s} is not a string, integer or enum field", .{path}));
            }
        }
        if (binding.body.len == 0 or std.mem.eql(u8, binding.body, "*")) return;
        if (try m.plainMessage(request, binding.body) == null) {
            return m.reject(method, try std.fmt.allocPrint(m.arena, "the body {s} is not a message field", .{binding.body}));
        }
    }

    /// Returns whether the dotted "path" leads from "message" to a string, an
    /// integer or an enum.
    fn isUsablePath(m: *const Model, message: []const u8, path: []const u8) Allocator.Error!bool {
        const dot = std.mem.findScalar(u8, path, '.') orelse {
            const field = m.plainField(message, path) orelse return false;
            if (field.type == .@"enum") return m.hasUpperCaseNames(field.type_name);
            return isPathType(wrappedType(field.type_name) orelse field.type);
        };
        const parent = try m.plainMessage(message, path[0..dot]) orelse return false;
        return m.isUsablePath(parent, path[dot + 1 ..]);
    }

    /// Returns whether gax can tell the names of an enum's values from their
    /// names in Zig, which are in lower case.
    fn hasUpperCaseNames(m: *const Model, type_name: []const u8) bool {
        const t = m.types.get(type_name) orelse return false;
        for (t.kind.@"enum".values) |value| {
            for (value.name) |c| if (std.ascii.isLower(c)) return false;
        }
        return true;
    }

    /// Returns the type of a field that is an optional struct in Zig and a JSON
    /// object, or free-form JSON. Recursive fields are pointers instead.
    fn plainMessage(m: *const Model, message: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
        const field = m.plainField(message, name) orelse return null;
        if (field.type != .message or wrappedType(field.type_name) != null) return null;
        if (wellKnown(field.type_name)) |known| {
            for ([_][]const u8{ "Any", "Duration", "FieldMask", "Timestamp" }) |special| {
                if (std.mem.eql(u8, known, special)) return null;
            }
        }
        const container = m.types.get(message) orelse return null;
        return if (try m.isRecursive(container, field.type_name)) null else field.type_name;
    }

    /// Returns the field if it exists and is neither repeated nor in a oneof.
    fn plainField(m: *const Model, message: []const u8, name: []const u8) ?descriptor.Field {
        const container = m.messageNamed(message) orelse return null;
        for (container.fields) |field| {
            if (std.mem.eql(u8, field.name, name)) return if (field.repeated or field.oneof_index != null) null else field;
        }
        return null;
    }

    /// Marks the types inside a long-running operation as reachable. The
    /// operation itself is part of gax.
    fn addOperation(m: *Model, method: []const u8, package: []const u8, info: descriptor.OperationInfo) Error!void {
        if (info.response_type.len == 0 or info.metadata_type.len == 0) {
            return m.reject(method, "the method has no google.longrunning.operation_info");
        }
        for ([_][]const u8{ info.response_type, info.metadata_type }, 0..) |name, i| {
            // Metadata of any type is kept as it is.
            if (i == 1 and std.mem.eql(u8, name, "google.protobuf.Any")) continue;
            if (std.mem.startsWith(u8, name, "google.protobuf.") and operationWellKnown(name) == null) {
                return m.reject(method, try std.fmt.allocPrint(m.arena, "operation_info: {s} is not supported", .{name}));
            }
            const full_name = try m.operationType(package, name) orelse
                return m.reject(method, try std.fmt.allocPrint(m.arena, "operation_info refers to a missing type: {s}", .{name}));
            try m.markReachable(method, full_name);
        }
    }

    /// Returns the fully qualified name of the message that operation_info
    /// calls "name" in a proto of "package".
    pub fn operationType(m: *const Model, package: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
        if (operationWellKnown(name)) |full_name| return full_name;
        if (std.mem.eql(u8, name, "google.protobuf.Any")) return ".google.protobuf.Any";
        const relative = try std.fmt.allocPrint(m.arena, ".{s}.{s}", .{ package, name });
        if (m.messageNamed(relative) != null) return relative;
        const absolute = relative[package.len + 1 ..];
        return if (m.messageNamed(absolute) != null) absolute else null;
    }

    fn requireProto3(m: *Model, file: *const descriptor.File) Error!void {
        if (!std.mem.eql(u8, file.syntax, "proto3")) return m.reject(file.name, "only proto3 files are supported");
    }

    fn markReachable(m: *Model, used_by: []const u8, type_name: []const u8) Error!void {
        if (wellKnown(type_name) != null or wrappedType(type_name) != null) return;
        if (std.mem.startsWith(u8, type_name, ".google.protobuf.")) {
            return m.reject(used_by, try std.fmt.allocPrint(m.arena, "{s} is not supported", .{type_name[1..]}));
        }
        const t = m.types.get(type_name) orelse return m.reject(used_by, "refers to a missing type");
        if (t.reachable) return;
        t.reachable = true;
        try m.requireProto3(t.file);
        var parent = t.parent;
        while (parent) |p| : (parent = p.parent) p.holds_reachable = true;
        if (t.kind != .message) return;
        for (t.kind.message.fields) |field| {
            const name = try std.fmt.allocPrint(m.arena, "{s}.{s}", .{ t.full_name[1..], field.name });
            switch (field.type) {
                .message => if (m.mapEntry(field)) |entry| {
                    if (entry.fields[0].type == .bool) return m.reject(name, "only maps with string or integer keys are supported");
                    const value = entry.fields[1];
                    if (value.type_name.len > 0) try m.markReachable(name, value.type_name);
                } else try m.markReachable(name, field.type_name),
                .@"enum" => try m.markReachable(name, field.type_name),
                .group, .unknown, _ => return m.reject(name, "the field type is not supported"),
                else => {},
            }
        }
    }

    /// Returns the synthetic entry message if "field" is a map.
    pub fn mapEntry(m: *const Model, field: descriptor.Field) ?*const descriptor.Message {
        if (field.type != .message or !field.repeated) return null;
        const t = m.types.get(field.type_name) orelse return null;
        return if (t.kind == .message and t.kind.message.is_map_entry) t.kind.message else null;
    }

    /// Returns whether a singular field of type "field_type" inside "container"
    /// would make the Zig struct contain itself.
    pub fn isRecursive(m: *const Model, container: *const Type, field_type: []const u8) Allocator.Error!bool {
        var visited: std.StringHashMapUnmanaged(void) = .empty;
        return m.reaches(&visited, field_type, container.full_name);
    }

    fn reaches(m: *const Model, visited: *std.StringHashMapUnmanaged(void), from: []const u8, target: []const u8) Allocator.Error!bool {
        if (std.mem.eql(u8, from, target)) return true;
        if ((try visited.getOrPut(m.arena, from)).found_existing) return false;
        const t = m.types.get(from) orelse return false;
        if (t.kind != .message or wellKnown(from) != null) return false;
        for (t.kind.message.fields) |field| {
            if (field.type == .message and !field.repeated and try m.reaches(visited, field.type_name, target)) return true;
        }
        return false;
    }

    /// Returns how to page through "method", or null if it is not a List method.
    pub fn pagination(m: *const Model, method: descriptor.Method) ?Pagination {
        const response = m.messageNamed(method.output) orelse return null;
        // A method with a page token but no limit is not a List method.
        const limit = m.plainField(method.input, "page_size") orelse m.plainField(method.input, "max_results") orelse return null;
        switch (wrappedType(limit.type_name) orelse limit.type) {
            .int32, .uint32 => {},
            else => return null,
        }
        for ([_]?descriptor.Field{ m.plainField(method.input, "page_token"), m.plainField(method.output, "next_page_token") }) |token| {
            if (token == null or token.?.type != .string) return null;
        }
        var items: ?descriptor.Field = null;
        for (response.fields) |field| {
            if (field.type != .message or !field.repeated or m.mapEntry(field) != null or wrappedType(field.type_name) != null) continue;
            // Cloud SQL lists warnings before its items.
            if (std.mem.eql(u8, field.name, "items")) return .{ .items_field = field.name };
            if (items == null or field.number < items.?.number) items = field;
        }
        return .{ .items_field = (items orelse return null).name };
    }

    fn messageNamed(m: *const Model, name: []const u8) ?*const descriptor.Message {
        const t = m.types.get(name) orelse return null;
        return if (t.kind == .message) t.kind.message else null;
    }
};

/// Returns whether gax can write a field of this type into a URL path.
pub fn isPathType(field_type: descriptor.Field.Type) bool {
    return switch (field_type) {
        .string, .int32, .int64, .uint32, .uint64, .sint32, .sint64, .fixed32, .fixed64, .sfixed32, .sfixed64 => true,
        else => false,
    };
}

pub fn isLongRunning(method: descriptor.Method) bool {
    return !method.client_streaming and !method.server_streaming and std.mem.eql(u8, method.output, ".google.longrunning.Operation");
}

/// Returns whether the type stands for an HTTP body that is not JSON.
pub fn isRaw(type_name: []const u8) bool {
    return std.mem.eql(u8, type_name, ".google.api.HttpBody");
}

/// Why a client leaves out a method.
pub const Omission = enum {
    /// Requests can only be streamed over gRPC, and some other methods have no
    /// HTTP form either.
    needs_grpc,
    /// The request holds arbitrary data in a place where gax cannot send it.
    raw_data,
};

/// Returns the fully qualified name of a well-known type that an operation may
/// hold. Its file need not be imported.
fn operationWellKnown(name: []const u8) ?[]const u8 {
    for ([_][]const u8{ ".google.protobuf.Empty", ".google.protobuf.Struct" }) |full_name| {
        if (std.mem.eql(u8, name, full_name[1..])) return full_name;
    }
    return null;
}

/// Returns the type of the value in a wrapper such as google.protobuf.Int64Value.
/// ProtoJSON writes a wrapper as that value, so an optional field represents it.
pub fn wrappedType(type_name: []const u8) ?descriptor.Field.Type {
    const wrappers = [_]struct { []const u8, descriptor.Field.Type }{
        .{ ".google.protobuf.BoolValue", .bool },
        .{ ".google.protobuf.BytesValue", .bytes },
        .{ ".google.protobuf.DoubleValue", .double },
        .{ ".google.protobuf.FloatValue", .float },
        .{ ".google.protobuf.Int32Value", .int32 },
        .{ ".google.protobuf.Int64Value", .int64 },
        .{ ".google.protobuf.StringValue", .string },
        .{ ".google.protobuf.UInt32Value", .uint32 },
        .{ ".google.protobuf.UInt64Value", .uint64 },
    };
    for (wrappers) |wrapper| if (std.mem.eql(u8, type_name, wrapper[0])) return wrapper[1];
    return null;
}

/// Returns the name in the wkt module of a supported well-known type.
pub fn wellKnown(type_name: []const u8) ?[]const u8 {
    if (isRaw(type_name)) return "HttpBody";
    const prefix = ".google.protobuf.";
    if (!std.mem.startsWith(u8, type_name, prefix)) return null;
    for ([_][]const u8{
        "Any",           "Duration", "Empty",     "FieldMask", "ListValue", "NullValue", "Struct", "Timestamp", "Value",
        // These describe other APIs.
        "Api",           "Enum",     "EnumValue", "Field",     "Method",    "Mixin",     "Option", "Type",      "Syntax",
        "SourceContext",
    }) |name| {
        if (std.mem.eql(u8, type_name[prefix.len..], name)) return name;
    }
    return null;
}
