//! The generator as a library: descriptor set in, Zig files out.

const std = @import("std");
const descriptor = @import("descriptor.zig");
const discovery = @import("discovery.zig");
const model = @import("model.zig");
const service_config = @import("service_config.zig");
const getBindings = @import("service_yaml.zig").getBindings;
const writer = @import("writer.zig");
const Allocator = std.mem.Allocator;

/// One version of one API: the services defined in one folder of googleapis.
pub const Api = struct {
    /// Such as "google/cloud/secretmanager/v1".
    dir: []const u8,
    /// The names of the services to generate. Null means every one.
    services: ?[]const []const u8 = null,
    /// The text of its gRPC service config. A few APIs have none.
    config: ?[]const u8 = null,
    /// The text of its service YAML file. Needed only for long-running operations.
    service_yaml: ?[]const u8 = null,
    /// Where to check its long-running operations, such as
    /// "/v1/{name=operations/**}", if the service YAML file does not say.
    get_operation: ?[]const u8 = null,
    /// Whether the service reads and writes enums by name, not number. Compute
    /// Engine numbers them differently from its protos.
    enum_names: bool = false,
};

/// An API that is described by a discovery document instead of protos.
pub const Discovery = struct {
    /// The path of the document in googleapis/discovery-artifact-manager.
    name: []const u8,
    /// Where its types go, such as "google.storage.v1".
    package: []const u8,
    text: []const u8,
};

pub const File = struct {
    /// Such as "google_cloud_secretmanager_v1".
    module: []const u8,
    /// Such as "google/cloud/secretmanager/v1.zig".
    path: []const u8,
    /// The other generated modules it imports, sorted.
    imports: []const []const u8,
    source: []const u8,
};

pub const Error = error{Rejected} || Allocator.Error;

/// Returns one file per package that holds a needed type. On error.Rejected,
/// "problem" names the offending proto element.
pub fn generate(arena: Allocator, descriptor_set: []const u8, apis: []const Api, discoveries: []const Discovery, problem: *[]const u8) Error![]const File {
    const decoded = descriptor.decode(arena, descriptor_set) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidProtobuf => {
            problem.* = "the descriptor set is malformed";
            return error.Rejected;
        },
    };
    const files = try arena.alloc(descriptor.File, decoded.len + discoveries.len);
    @memcpy(files[0..decoded.len], decoded);
    for (files[decoded.len..], discoveries) |*file, d| file.* = try discovery.read(arena, d.name, d.package, d.text, problem);
    for (apis) |api| {
        if (!api.enum_names) continue;
        for (files) |*file| {
            if (std.mem.eql(u8, std.fs.path.dirname(file.name) orelse ".", api.dir)) file.enum_names = true;
        }
    }
    // protoc's order can change when any file does, and would change the output.
    std.mem.sortUnstable(descriptor.File, files, {}, struct {
        fn lessThan(_: void, a: descriptor.File, b: descriptor.File) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    var m: model.Model = try .init(arena, files);
    errdefer problem.* = m.problem;

    var inputs: std.ArrayList(writer.ServiceInput) = .empty;
    for (apis) |api| for (try serviceNames(&m, api)) |name| {
        const service = try m.findService(name);
        try m.addService(service);
        try inputs.append(arena, .{
            .service = service,
            .settings = try methodSettings(&m, service, api.config),
            .get_operation = try operationBindings(&m, service, api),
        });
    };

    for (m.files) |*file| {
        if (!file.is_discovery) continue;
        const service = try m.findService(try std.fmt.allocPrint(arena, "{s}.{s}", .{ file.package, file.services[0].name }));
        try m.addService(service);
        const settings = try arena.alloc(service_config.Settings, service.descriptor.methods.len);
        for (settings, service.descriptor.methods) |*s, method| {
            s.* = if (std.mem.eql(u8, method.bindings[0].verb, "GET")) discovery_read_settings else .{};
        }
        try inputs.append(arena, .{ .service = service, .settings = settings });
    }

    var packages: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (inputs.items) |input| try packages.put(arena, input.service.file.package, {});
    for (m.types.values()) |t| if (t.reachable) try packages.put(arena, t.file.package, {});

    const outputs = try arena.alloc(File, packages.count());
    for (outputs, packages.keys()) |*output, package| {
        var in_package: std.ArrayList(writer.ServiceInput) = .empty;
        for (inputs.items) |input| {
            if (std.mem.eql(u8, input.service.file.package, package)) try in_package.append(arena, input);
        }
        const path = try std.fmt.allocPrint(arena, "{s}.zig", .{package});
        std.mem.replaceScalar(u8, path[0..package.len], '.', '/');
        const module = try writer.writePackage(&m, package, in_package.items);
        output.* = .{
            .module = try writer.moduleName(arena, package),
            .path = path,
            .imports = module.imports,
            .source = module.source,
        };
    }
    return outputs;
}

/// Discovery documents do not say which calls are safe to repeat. Those that only
/// read are. The codes are what Google's own clients retry: the HTTP statuses
/// 408, 429 and 5xx.
const discovery_read_settings: service_config.Settings = .{ .retry = .{
    .max_attempts = 5,
    .initial_backoff_ms = 1_000,
    .max_backoff_ms = 32_000,
    .multiplier = 2.0,
    .codes = &.{ "UNAVAILABLE", "RESOURCE_EXHAUSTED", "INTERNAL", "DEADLINE_EXCEEDED" },
} };

/// Returns the full names of the services that "api" asks for, sorted.
fn serviceNames(m: *model.Model, api: Api) Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    const requested = api.services orelse &.{};
    const found = try m.arena.alloc(bool, requested.len);
    @memset(found, false);
    for (m.files) |file| {
        if (!std.mem.eql(u8, std.fs.path.dirname(file.name) orelse ".", api.dir)) continue;
        for (file.services) |service| {
            if (api.services != null) {
                const index = for (requested, 0..) |name, i| {
                    if (std.mem.eql(u8, name, service.name)) break i;
                } else continue;
                found[index] = true;
            }
            try names.append(m.arena, try std.fmt.allocPrint(m.arena, "{s}.{s}", .{ file.package, service.name }));
        }
    }
    for (requested, found) |name, was_found| {
        if (!was_found) return m.reject(api.dir, try std.fmt.allocPrint(m.arena, "the folder has no service {s}", .{name}));
    }
    if (names.items.len == 0) return m.reject(api.dir, "the folder has no services");
    std.mem.sortUnstable([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return names.items;
}

/// Returns the list of modules that build.zig imports, sorted.
pub fn writeModules(arena: Allocator, files: []const File) Allocator.Error![]const u8 {
    const Module = struct {
        module: []const u8,
        path: []const u8,
        imports: []const []const u8,

        fn lessThan(_: void, a: @This(), b: @This()) bool {
            return std.mem.lessThan(u8, a.module, b.module);
        }
    };
    const modules = try arena.alloc(Module, files.len);
    for (modules, files) |*module, file| module.* = .{ .module = file.module, .path = file.path, .imports = file.imports };
    std.mem.sortUnstable(Module, modules, {}, Module.lessThan);
    var out: std.Io.Writer.Allocating = .init(arena);
    out.writer.writeAll("// Generated by tools/generator. DO NOT EDIT.\n") catch return error.OutOfMemory;
    std.zon.stringify.serialize(modules, .{}, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.written();
}

fn methodSettings(m: *model.Model, service: model.Service, text: ?[]const u8) Error![]const service_config.Settings {
    const config = service_config.ServiceConfig.parse(m.arena, text orelse "{}") catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidServiceConfig => return m.reject(service.full_name, "the gRPC service config is malformed"),
    };
    const settings = try m.arena.alloc(service_config.Settings, service.descriptor.methods.len);
    for (settings, service.descriptor.methods) |*s, method| {
        s.* = config.lookup(service.full_name, method.name) catch
            return m.reject(service.full_name, "the gRPC service config has a malformed duration");
    }
    return settings;
}

/// Returns how to check the service's long-running operations, if it has any.
fn operationBindings(m: *model.Model, service: model.Service, api: Api) Error![]const descriptor.Binding {
    for (service.descriptor.methods) |method| {
        if (m.omission(method) == null and model.isLongRunning(method)) break;
    } else return &.{};
    const selector = "google.longrunning.Operations.GetOperation";
    if (api.get_operation) |path| {
        if (getBindings(m.arena, api.service_yaml orelse "", selector)) |_| {
            return m.reject(service.full_name, "the service YAML says where operations are, so get_operation must not");
        } else |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidServiceYaml => {},
        }
        const binding: descriptor.Binding = .{ .verb = "GET", .path = path };
        if (!binding.hasUsableWildcards() or !hasOnlyName(path)) {
            return m.reject(service.full_name, "get_operation must be a path with the variable name");
        }
        return m.arena.dupe(descriptor.Binding, &.{binding});
    }
    const text = api.service_yaml orelse return m.reject(service.full_name, "long-running operations need a service YAML file in the folder of the API");
    return getBindings(m.arena, text, selector) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidServiceYaml => return m.reject(service.full_name, "the service YAML has no usable HTTP rule for " ++ selector),
    };
}

/// Returns whether "name" is the one variable of "path".
fn hasOnlyName(path: []const u8) bool {
    const open = std.mem.findScalar(u8, path, '{') orelse return false;
    const close = std.mem.findScalar(u8, path, '}') orelse return false;
    return path[0] == '/' and std.mem.startsWith(u8, path[open..], "{name=") and
        close > open and std.mem.findScalarPos(u8, path, open + 1, '{') == null;
}
