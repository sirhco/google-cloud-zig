//! Application Default Credentials: finds credentials in the environment.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const auth = @import("credentials.zig");
const cancelSafeIo = @import("cancel_safe.zig").cancelSafeIo;
const AuthorizedUser = @import("AuthorizedUser.zig");
const ExternalAccount = @import("ExternalAccount.zig");
const external_account_file = @import("external_account_file.zig");
const MetadataServer = @import("MetadataServer.zig");
const ServiceAccount = @import("ServiceAccount.zig");
const ApplicationDefault = @This();

gpa: Allocator,
source: Source,

/// The credential that was found. Heap-allocated so its address is stable.
pub const Source = union(enum) {
    authorized_user: *AuthorizedUser,
    external_account: *ExternalAccount,
    metadata_server: *MetadataServer,
    service_account: *ServiceAccount,
};

pub const Options = struct {
    /// Receives an explanation when init fails.
    diagnostics: ?*auth.Diagnostics = null,
    /// Internal: replaced in tests.
    token_url: []const u8 = AuthorizedUser.default_token_url,
    /// Internal: replaced in tests.
    sts_url: []const u8 = ExternalAccount.default_sts_url,
    /// Internal: replaced in tests.
    iam_url: []const u8 = ExternalAccount.default_iam_url,
    /// Internal: replaced in tests.
    probe_limit: Io.Duration = .fromSeconds(3),
};

/// Looks for credentials in this order:
/// 1. the file named by GOOGLE_APPLICATION_CREDENTIALS;
/// 2. the file written by "gcloud auth application-default login";
/// 3. the metadata server.
pub fn init(gpa: Allocator, io: Io, environ_map: *const std.process.Environ.Map, options: Options) auth.Error!ApplicationDefault {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const quota_project = nonEmpty(environ_map, "GOOGLE_CLOUD_QUOTA_PROJECT");
    if (quota_project) |project| if (!auth.isHeaderSafe(project)) {
        auth.report(options.diagnostics, "GOOGLE_CLOUD_QUOTA_PROJECT is not a valid project", .{});
        return error.InvalidCredentials;
    };

    if (nonEmpty(environ_map, "GOOGLE_APPLICATION_CREDENTIALS")) |path| {
        const shown = if (looksLikePath(path)) path else "the file named by GOOGLE_APPLICATION_CREDENTIALS (not shown: it does not look like a path)";
        const text = readFile(arena, io, path) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => return invalidFile(options.diagnostics, shown, "it cannot be read"),
        };
        return fromFile(gpa, io, arena, shown, text, quota_project, options);
    }

    if (try wellKnownPath(arena, environ_map)) |path| {
        if (readFile(arena, io, path)) |text| {
            return fromFile(gpa, io, arena, path, text, quota_project, options);
        } else |err| switch (err) {
            // NotDir: a parent is not a directory, as with HOME=/dev/null.
            error.FileNotFound, error.NotDir => {},
            error.OutOfMemory, error.Canceled => |e| return e,
            else => return invalidFile(options.diagnostics, path, "it cannot be read"),
        }
    }

    const host = nonEmpty(environ_map, "GCE_METADATA_HOST") orelse MetadataServer.default_host;
    if (!auth.isHostWithPort(host)) {
        auth.report(options.diagnostics, "GCE_METADATA_HOST is not a host name or address with an optional port", .{});
        return error.InvalidCredentials;
    }
    const server = try gpa.create(MetadataServer);
    errdefer gpa.destroy(server);
    server.* = try .init(gpa, io, .{
        .host = host,
        .quota_project = quota_project,
    });
    errdefer server.deinit();
    if (!try server.probe(options.probe_limit)) {
        auth.report(options.diagnostics, "no credentials found; run \"gcloud auth application-default login\"", .{});
        return error.CredentialsUnavailable;
    }
    return .{ .gpa = gpa, .source = .{ .metadata_server = server } };
}

pub fn deinit(adc: *ApplicationDefault) void {
    switch (adc.source) {
        inline else => |source| {
            source.deinit();
            adc.gpa.destroy(source);
        },
    }
    adc.* = undefined;
}

/// Valid until deinit.
pub fn credentials(adc: ApplicationDefault) auth.Credentials {
    return switch (adc.source) {
        inline else => |source| source.credentials(),
    };
}

/// "path" is only used in diagnostics.
fn fromFile(
    gpa: Allocator,
    io: Io,
    arena: Allocator,
    path: []const u8,
    text: []const u8,
    quota_project: ?[]const u8,
    options: Options,
) auth.Error!ApplicationDefault {
    const File = struct {
        type: []const u8,
        client_id: ?[]const u8 = null,
        client_secret: ?[]const u8 = null,
        refresh_token: ?[]const u8 = null,
        quota_project_id: ?[]const u8 = null,
        client_email: ?[]const u8 = null,
        private_key_id: ?[]const u8 = null,
        private_key: ?[]const u8 = null,
        universe_domain: ?[]const u8 = null,
    };
    const file = std.json.parseFromSliceLeaky(File, arena, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return invalidFile(options.diagnostics, path, "it is not a credential file"),
    };
    const Type = enum { authorized_user, external_account, service_account };
    const file_type = std.meta.stringToEnum(Type, file.type) orelse {
        auth.report(options.diagnostics, "credentials of type \"{s}\" in {s} are not supported yet", .{ file.type, path });
        return error.UnsupportedCredentialType;
    };
    const effective_quota_project = quota_project orelse project: {
        const project = file.quota_project_id orelse break :project null;
        if (project.len == 0) break :project null;
        if (!auth.isHeaderSafe(project)) return invalidFile(options.diagnostics, path, "quota_project_id is not a valid project");
        break :project project;
    };
    if (file_type == .external_account) {
        var reason: []const u8 = "";
        var account_options = external_account_file.parse(arena, text, &reason) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidCredentials => return invalidFile(options.diagnostics, path, reason),
            error.UnsupportedCredentialType => |e| {
                auth.report(options.diagnostics, "cannot use credentials from {s}: {s}", .{ path, reason });
                return e;
            },
        };
        account_options.quota_project = effective_quota_project;
        account_options.sts_url = options.sts_url;
        account_options.iam_url = options.iam_url;
        account_options.diagnostics = options.diagnostics;
        const account = try gpa.create(ExternalAccount);
        errdefer gpa.destroy(account);
        account.* = try .init(gpa, io, account_options);
        return .{ .gpa = gpa, .source = .{ .external_account = account } };
    }
    if (file_type == .service_account) {
        const universe = file.universe_domain orelse "";
        if (universe.len > 0 and !std.mem.eql(u8, universe, "googleapis.com")) {
            auth.report(options.diagnostics, "cannot use credentials from {s}: a universe_domain other than googleapis.com is not supported", .{path});
            return error.UnsupportedCredentialType;
        }
        const account = try gpa.create(ServiceAccount);
        errdefer gpa.destroy(account);
        var problem: auth.Diagnostics = .{};
        account.* = ServiceAccount.init(gpa, io, .{
            .client_email = file.client_email orelse "",
            .private_key_id = file.private_key_id orelse "",
            .private_key = file.private_key orelse "",
            .quota_project = effective_quota_project,
            .diagnostics = &problem,
        }) catch |err| switch (err) {
            error.InvalidCredentials => return invalidFile(options.diagnostics, path, problem.message()),
            else => |e| return e,
        };
        return .{ .gpa = gpa, .source = .{ .service_account = account } };
    }
    const user = try gpa.create(AuthorizedUser);
    errdefer gpa.destroy(user);
    user.* = try .init(gpa, io, .{
        .client_id = file.client_id orelse return invalidFile(options.diagnostics, path, "client_id is missing"),
        .client_secret = file.client_secret orelse return invalidFile(options.diagnostics, path, "client_secret is missing"),
        .refresh_token = file.refresh_token orelse return invalidFile(options.diagnostics, path, "refresh_token is missing"),
        .quota_project = effective_quota_project,
        .token_url = options.token_url,
    });
    return .{ .gpa = gpa, .source = .{ .authorized_user = user } };
}

/// Whether a value may appear in diagnostics as a path. People sometimes put
/// the credentials themselves in the variable, as JSON or base64, instead of a path.
fn looksLikePath(value: []const u8) bool {
    if (value.len > 256) return false;
    for (value) |c| if (c == '{' or std.ascii.isControl(c)) return false;
    return true;
}

fn invalidFile(diagnostics: ?*auth.Diagnostics, path: []const u8, reason: []const u8) auth.Error {
    auth.report(diagnostics, "cannot use credentials from {s}: {s}", .{ path, reason });
    return error.InvalidCredentials;
}

fn readFile(arena: Allocator, io: Io, path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(cancelSafeIo(io), path, arena, .limited(1024 * 1024));
}

fn wellKnownPath(arena: Allocator, environ_map: *const std.process.Environ.Map) Allocator.Error!?[]const u8 {
    const name = "application_default_credentials.json";
    if (nonEmpty(environ_map, "CLOUDSDK_CONFIG")) |dir| return try std.fs.path.join(arena, &.{ dir, name });
    if (nonEmpty(environ_map, "HOME")) |home| return try std.fs.path.join(arena, &.{ home, ".config", "gcloud", name });
    return null;
}

fn nonEmpty(environ_map: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const value = environ_map.get(name) orelse return null;
    return if (value.len == 0) null else value;
}
