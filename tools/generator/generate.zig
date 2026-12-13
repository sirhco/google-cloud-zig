//! The generator as a library: descriptor set in, Zig files out.

const std = @import("std");
const descriptor = @import("descriptor.zig");
const model = @import("model.zig");
const service_config = @import("service_config.zig");
const getBindings = @import("service_yaml.zig").getBindings;
const writer = @import("writer.zig");
const Allocator = std.mem.Allocator;

pub const Service = struct {
    /// Such as "google.cloud.secretmanager.v1.SecretManagerService".
    name: []const u8,
    /// The module expected to hold the service; a mismatch is an error.
    module: []const u8,
    /// The text of its gRPC service config.
    config: []const u8,
    /// The text of its service YAML file. Needed only if it has long-running
    /// operations.
    service_yaml: ?[]const u8 = null,
    /// Files that must be in the descriptor set.
    proto_files: []const []const u8 = &.{},
};

pub const File = struct {
    /// Such as "google/cloud/secretmanager/v1.zig".
    path: []const u8,
    source: []const u8,
};

pub const Error = error{Rejected} || Allocator.Error;

/// Returns one file per package that holds a needed type. On error.Rejected,
/// "problem" names the offending proto element.
pub fn generate(arena: Allocator, descriptor_set: []const u8, services: []const Service, problem: *[]const u8) Error![]const File {
    const files = descriptor.decode(arena, descriptor_set) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidProtobuf => {
            problem.* = "the descriptor set is malformed";
            return error.Rejected;
        },
    };
    var m: model.Model = try .init(arena, files);
    errdefer problem.* = m.problem;

    const inputs = try arena.alloc(writer.ServiceInput, services.len);
    for (inputs, services) |*input, requested| {
        for (requested.proto_files) |name| {
            if (!contains(files, name)) return m.reject(name, "not in the descriptor set; add it to proto_files in build.zig");
        }
        const service = try m.findService(requested.name);
        const module = try writer.moduleName(arena, service.file.package);
        if (!std.mem.eql(u8, module, requested.module)) {
            return m.reject(requested.name, try std.fmt.allocPrint(arena, "belongs to module {s}, not {s}", .{ module, requested.module }));
        }
        try m.addService(service);
        input.* = .{
            .service = service,
            .settings = try methodSettings(&m, service, requested.config),
            .get_operation = try operationBindings(&m, service, requested.service_yaml),
        };
    }

    var packages: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (inputs) |input| try packages.put(arena, input.service.file.package, {});
    for (m.types.values()) |t| if (t.reachable) try packages.put(arena, t.file.package, {});

    const outputs = try arena.alloc(File, packages.count());
    for (outputs, packages.keys()) |*output, package| {
        var in_package: std.ArrayList(writer.ServiceInput) = .empty;
        for (inputs) |input| {
            if (std.mem.eql(u8, input.service.file.package, package)) try in_package.append(arena, input);
        }
        const path = try std.fmt.allocPrint(arena, "{s}.zig", .{package});
        std.mem.replaceScalar(u8, path[0..package.len], '.', '/');
        output.* = .{
            .path = path,
            .source = try writer.writePackage(&m, package, in_package.items),
        };
    }
    return outputs;
}

fn methodSettings(m: *model.Model, service: model.Service, text: []const u8) Error![]const service_config.Settings {
    const config = service_config.ServiceConfig.parse(m.arena, text) catch |err| switch (err) {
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
fn operationBindings(m: *model.Model, service: model.Service, service_yaml: ?[]const u8) Error![]const descriptor.Binding {
    for (service.descriptor.methods) |method| {
        if (m.omission(method) == null and model.isLongRunning(method)) break;
    } else return &.{};
    const text = service_yaml orelse return m.reject(service.full_name, "long-running operations need service_yaml in services.zon");
    const selector = "google.longrunning.Operations.GetOperation";
    return getBindings(m.arena, text, selector) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidServiceYaml => return m.reject(service.full_name, "the service YAML has no usable HTTP rule for " ++ selector),
    };
}

fn contains(files: []const descriptor.File, name: []const u8) bool {
    for (files) |file| if (std.mem.eql(u8, file.name, name)) return true;
    return false;
}
