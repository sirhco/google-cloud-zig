//! Reads credential files of type "external_account".

const std = @import("std");
const Allocator = std.mem.Allocator;
const ExternalAccount = @import("ExternalAccount.zig");

pub const Error = error{ InvalidCredentials, UnsupportedCredentialType, OutOfMemory };

const File = struct {
    audience: []const u8 = "",
    subject_token_type: []const u8 = "",
    token_url: []const u8 = "",
    service_account_impersonation_url: ?[]const u8 = null,
    service_account_impersonation: ?struct { token_lifetime_seconds: ?i64 = null } = null,
    credential_source: ?Source = null,
    workforce_pool_user_project: ?std.json.Value = null,
    client_id: ?std.json.Value = null,

    const Source = struct {
        file: ?[]const u8 = null,
        url: ?[]const u8 = null,
        headers: ?std.json.ArrayHashMap([]const u8) = null,
        format: ?struct { type: []const u8 = "text", subject_token_field_name: []const u8 = "" } = null,
        environment_id: ?std.json.Value = null,
        executable: ?std.json.Value = null,
        certificate: ?std.json.Value = null,
    };
};

/// Returns options that refer to "arena" and "text". The file may have been
/// tampered with, so it cannot choose which servers get Google's tokens. On
/// failure, "reason" explains it without repeating values from the file.
pub fn parse(arena: Allocator, text: []const u8, reason: *[]const u8) Error!ExternalAccount.Options {
    const file = std.json.parseFromSliceLeaky(File, arena, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return invalid(reason, "it is not a credential file"),
    };
    if (file.audience.len == 0) return invalid(reason, "audience is missing");
    if (file.subject_token_type.len == 0) return invalid(reason, "subject_token_type is missing");
    // These come first, because gcloud writes another token_url for some of them.
    if (file.workforce_pool_user_project != null or std.mem.find(u8, file.audience, "/workforcePools/") != null) return unsupported(reason, "workforce identity is not supported");
    if (file.client_id != null) return unsupported(reason, "client_id is not supported in this type of file");

    const source = file.credential_source orelse return invalid(reason, "credential_source is missing");
    if (source.environment_id != null) return unsupported(reason, "identities from AWS are not supported");
    if (source.executable != null) return unsupported(reason, "running a program to get the identity token is not supported");
    if (source.certificate != null) return unsupported(reason, "client certificates are not supported");
    if (!std.mem.eql(u8, file.token_url, ExternalAccount.default_sts_url)) {
        return invalid(reason, "token_url is not " ++ ExternalAccount.default_sts_url);
    }

    var options: ExternalAccount.Options = .{
        .audience = file.audience,
        .subject_token_type = file.subject_token_type,
        .subject_token = .{
            .source = if (source.file) |path|
                .{ .file = path }
            else if (source.url) |url|
                .{ .url = .{ .url = url, .headers = try readHeaders(arena, source.headers) } }
            else
                return invalid(reason, "credential_source has neither a file nor a url"),
        },
    };
    if (source.format) |format| {
        if (std.mem.eql(u8, format.type, "json")) {
            options.subject_token.json_field = format.subject_token_field_name;
        } else if (!std.mem.eql(u8, format.type, "text")) {
            return invalid(reason, "credential_source.format is neither text nor json");
        }
    }
    if (file.service_account_impersonation_url) |url| {
        options.service_account = accountOf(url) orelse
            return invalid(reason, "service_account_impersonation_url is not one of " ++ ExternalAccount.default_iam_url);
        if (file.service_account_impersonation) |impersonation| if (impersonation.token_lifetime_seconds) |seconds| {
            // findProblem rejects 0.
            options.service_account_token_seconds = std.math.cast(u32, seconds) orelse 0;
        };
    }
    if (ExternalAccount.findProblem(options)) |problem| return invalid(reason, problem);
    return options;
}

/// The service account that "url" generates access tokens for. Only this part
/// of the URL is used.
fn accountOf(url: []const u8) ?[]const u8 {
    const rest = std.mem.cutPrefix(u8, url, ExternalAccount.default_iam_url ++ "/v1/projects/-/serviceAccounts/") orelse return null;
    const account = std.mem.cutSuffix(u8, rest, ":generateAccessToken") orelse return null;
    return if (ExternalAccount.isAccount(account)) account else null;
}

fn readHeaders(arena: Allocator, map: ?std.json.ArrayHashMap([]const u8)) Allocator.Error![]const std.http.Header {
    const entries = (map orelse return &.{}).map;
    const headers = try arena.alloc(std.http.Header, entries.count());
    for (headers, entries.keys(), entries.values()) |*header, name, value| header.* = .{ .name = name, .value = value };
    return headers;
}

fn invalid(reason: *[]const u8, text: []const u8) Error {
    reason.* = text;
    return error.InvalidCredentials;
}

fn unsupported(reason: *[]const u8, text: []const u8) Error {
    reason.* = text;
    return error.UnsupportedCredentialType;
}
