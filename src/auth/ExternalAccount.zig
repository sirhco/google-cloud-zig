//! Workload identity federation: exchanges an identity token from outside
//! Google Cloud, such as one from GitHub Actions, for a Google access token.

const std = @import("std");
const cancel_safe = @import("cancel_safe.zig");
const http = @import("http.zig");
const Allocator = std.mem.Allocator;
const auth = @import("credentials.zig");
const Credentials = auth.Credentials;
const Diagnostics = auth.Diagnostics;
const Error = auth.Error;
const TokenCache = @import("TokenCache.zig");
const token_request = @import("token_request.zig");
const ExternalAccount = @This();

pub const default_sts_url = "https://sts.googleapis.com/v1/token";
pub const default_iam_url = "https://iamcredentials.googleapis.com";
const scope = "https://www.googleapis.com/auth/cloud-platform";
const max_response_bytes = 1024 * 1024;

arena: std.heap.ArenaAllocator,
options: Options,
http_client: http.Client,
cache: TokenCache,

pub const Options = struct {
    /// The workload identity provider, usually as its full name, which starts
    /// with "//iam.googleapis.com/projects/". Only sent to Google.
    audience: []const u8,
    /// Such as "urn:ietf:params:oauth:token-type:jwt".
    subject_token_type: []const u8,
    subject_token: SubjectToken,
    /// The email address or ID of a service account to act as. Null uses the
    /// exchanged token itself.
    service_account: ?[]const u8 = null,
    /// How long tokens of the service account are valid. Google allows more
    /// than an hour only if an organization policy does.
    service_account_token_seconds: u32 = 3600,
    quota_project: ?[]const u8 = null,
    /// Receives an explanation when init fails.
    diagnostics: ?*Diagnostics = null,
    /// Internal: replaced in tests.
    sts_url: []const u8 = default_sts_url,
    /// Internal: replaced in tests.
    iam_url: []const u8 = default_iam_url,
};

/// Where the identity token comes from. It is read again for every refresh.
pub const SubjectToken = struct {
    source: Source,
    /// The member that holds the token, if the source supplies a JSON object.
    /// Null if it supplies the token itself.
    json_field: ?[]const u8 = null,

    pub const Source = union(enum) {
        /// A path.
        file: []const u8,
        url: Url,
    };

    pub const Url = struct {
        /// Must use https, except on this machine and for a cloud's metadata server.
        url: []const u8,
        headers: []const std.http.Header = &.{},
    };
};

/// Returns what is wrong with "options", in the terms of a credential file.
/// Never repeats a value, which may be secret.
pub fn findProblem(options: Options) ?[]const u8 {
    if (options.audience.len == 0) return "audience is missing";
    if (options.subject_token_type.len == 0) return "subject_token_type is missing";
    switch (options.subject_token.source) {
        .file => |path| if (path.len == 0) return "credential_source.file is empty",
        .url => |source| {
            if (!isTrustworthy(source.url)) {
                return "credential_source.url is neither an https URL nor an http URL of this machine or of a metadata server";
            }
            for (source.headers) |header| {
                if (!isHeaderName(header.name) or !auth.isHeaderSafe(header.value)) return "credential_source.headers are not valid headers";
                if (isReserved(header.name)) return "credential_source.headers include one that the HTTP client sets itself";
            }
        },
    }
    if (options.subject_token.json_field) |field| {
        if (field.len == 0) return "credential_source.format.subject_token_field_name is missing";
    }
    if (options.service_account) |account| if (!isAccount(account)) return "the service account is not an email address or ID";
    if (options.service_account_token_seconds < 600 or options.service_account_token_seconds > 43200) {
        return "token_lifetime_seconds is not between 600 and 43200";
    }
    return null;
}

/// Whether an identity token, and secrets in the request for it, can be sent
/// over a connection to "url".
fn isTrustworthy(url: []const u8) bool {
    for (url) |c| if (!std.ascii.isGraphical(c)) return false;
    const uri = std.Uri.parse(url) catch return false;
    // A user name could be mistaken for the host.
    if (uri.user != null or uri.password != null) return false;
    const host = switch (uri.host orelse return false) {
        .raw, .percent_encoded => |text| text,
    };
    // As strict as std.http.Client, which cannot connect to IPv6 addresses and
    // needs schemes in lower case.
    std.Io.net.HostName.validate(host) catch return false;
    if (std.mem.eql(u8, uri.scheme, "https")) return true;
    if (!std.mem.eql(u8, uri.scheme, "http")) return false;
    for ([_][]const u8{ "localhost", "127.0.0.1", "169.254.169.254" }) |local| {
        if (std.mem.eql(u8, host, local)) return true;
    }
    return false;
}

fn isHeaderName(name: []const u8) bool {
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    return name.len > 0;
}

/// Whether another value for the header could change how the request is read.
fn isReserved(name: []const u8) bool {
    for ([_][]const u8{ "Host", "Connection", "Content-Length", "Transfer-Encoding", "Accept-Encoding" }) |reserved| {
        if (std.ascii.eqlIgnoreCase(name, reserved)) return true;
    }
    return false;
}

/// Whether "account" can be part of a URL's path without changing the rest.
pub fn isAccount(account: []const u8) bool {
    for (account) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "-._@", c) == null) return false;
    return account.len > 0 and std.ascii.isAlphanumeric(account[0]);
}

/// Copies every option. The result must not move once credentials() is called.
pub fn init(gpa: Allocator, io: std.Io, options: Options) Error!ExternalAccount {
    if (findProblem(options)) |problem| {
        auth.report(options.diagnostics, "cannot use workload identity: {s}", .{problem});
        return error.InvalidCredentials;
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const copy: Options = .{
        .audience = try a.dupe(u8, options.audience),
        .subject_token_type = try a.dupe(u8, options.subject_token_type),
        .subject_token = .{
            .source = switch (options.subject_token.source) {
                .file => |path| .{ .file = try a.dupe(u8, path) },
                .url => |source| url: {
                    const headers = try a.alloc(std.http.Header, source.headers.len);
                    for (headers, source.headers) |*header, original| header.* = .{
                        .name = try a.dupe(u8, original.name),
                        .value = try a.dupe(u8, original.value),
                    };
                    break :url .{ .url = .{ .url = try a.dupe(u8, source.url), .headers = headers } };
                },
            },
            .json_field = try dupeOptional(a, options.subject_token.json_field),
        },
        .service_account = try dupeOptional(a, options.service_account),
        .service_account_token_seconds = options.service_account_token_seconds,
        .quota_project = try dupeOptional(a, options.quota_project),
        .sts_url = try a.dupe(u8, options.sts_url),
        .iam_url = try a.dupe(u8, options.iam_url),
    };
    const safe = try a.create(cancel_safe.CancelSafeAllocator);
    safe.* = .{ .child = gpa, .io = cancel_safe.cancelSafeIo(io) };
    return .{
        .arena = arena,
        .options = copy,
        .http_client = .{ .allocator = safe.allocator(), .io = safe.io },
        .cache = .{ .gpa = safe.allocator(), .io = safe.io },
    };
}

fn dupeOptional(arena: Allocator, text: ?[]const u8) Allocator.Error!?[]const u8 {
    return if (text) |t| try arena.dupe(u8, t) else null;
}

pub fn deinit(account: *ExternalAccount) void {
    account.cache.deinit();
    account.http_client.deinit();
    account.arena.deinit();
    account.* = undefined;
}

pub fn credentials(account: *ExternalAccount) Credentials {
    return .{ .context = account, .vtable = &.{ .getHeaders = getHeaders } };
}

fn getHeaders(context: *anyopaque, arena: Allocator, diagnostics: ?*Diagnostics) Error![]const std.http.Header {
    const account: *ExternalAccount = @ptrCast(@alignCast(context));
    const token = try account.cache.get(arena, .{ .context = account, .fetch = fetch }, diagnostics);
    return auth.bearerHeaders(arena, token, account.options.quota_project, diagnostics);
}

fn fetch(context: *anyopaque, arena: Allocator, diagnostics: ?*Diagnostics) Error!TokenCache.Token {
    const account: *ExternalAccount = @ptrCast(@alignCast(context));
    const subject_token = try account.readSubjectToken(arena, diagnostics);
    const federated = try token_request.requestToken(&account.http_client, arena, .{
        .method = .POST,
        .url = account.options.sts_url,
        .content_type = "application/x-www-form-urlencoded",
        .body = try token_request.encodeForm(arena, &.{
            .{ "grant_type", "urn:ietf:params:oauth:grant-type:token-exchange" },
            .{ "audience", account.options.audience },
            .{ "scope", scope },
            .{ "requested_token_type", "urn:ietf:params:oauth:token-type:access_token" },
            .{ "subject_token_type", account.options.subject_token_type },
            .{ "subject_token", subject_token },
        }),
        .max_response_bytes = max_response_bytes,
    }, subject_token, diagnostics);
    const service_account = account.options.service_account orelse return federated;
    return account.impersonate(arena, service_account, federated.access_token, diagnostics);
}

fn readSubjectToken(account: *ExternalAccount, arena: Allocator, diagnostics: ?*Diagnostics) Error![]const u8 {
    const text = switch (account.options.subject_token.source) {
        .file => |path| try account.readSubjectTokenFile(arena, path, diagnostics),
        .url => |source| text: {
            const what = "get the identity token";
            const response = try account.send(arena, what, .{
                .method = .GET,
                .url = source.url,
                .headers = source.headers,
                .max_response_bytes = max_response_bytes,
            }, diagnostics);
            // The body may hold anything, so it is not repeated.
            if (response.status != .ok) return refused(what, response.status, "", diagnostics);
            break :text response.body orelse {
                auth.report(diagnostics, "the response with the identity token is larger than {d} bytes", .{max_response_bytes});
                return error.TokenRefreshFailed;
            };
        },
    };
    const token = if (account.options.subject_token.json_field) |field| token: {
        const object = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return unexpectedJson(diagnostics),
        };
        if (object != .object) return unexpectedJson(diagnostics);
        const value = object.object.get(field) orelse return unexpectedJson(diagnostics);
        break :token if (value == .string) value.string else return unexpectedJson(diagnostics);
    } else std.mem.trim(u8, text, &std.ascii.whitespace);
    if (token.len == 0) {
        auth.report(diagnostics, "the identity token is empty", .{});
        return error.TokenRefreshFailed;
    }
    return token;
}

fn unexpectedJson(diagnostics: ?*Diagnostics) Error {
    auth.report(diagnostics, "the source of the identity token did not supply it in a string of a JSON object: not the expected JSON", .{});
    return error.TokenRefreshFailed;
}

fn readSubjectTokenFile(account: *ExternalAccount, arena: Allocator, path: []const u8, diagnostics: ?*Diagnostics) Error![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(account.http_client.io, path, arena, .limited(max_response_bytes)) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => {
            // Without a separator it may be the token itself, put there by mistake.
            const is_path = path.len <= 256 and auth.isHeaderSafe(path) and std.mem.findScalar(u8, path, '/') != null;
            auth.report(diagnostics, "cannot read the identity token from {s}: {t}", .{
                if (is_path) path else "the file named by credential_source.file", err,
            });
            return error.InvalidCredentials;
        },
    };
}

/// Exchanges the token of the workload for one of the service account.
fn impersonate(
    account: *ExternalAccount,
    arena: Allocator,
    service_account: []const u8,
    token: []const u8,
    diagnostics: ?*Diagnostics,
) Error!TokenCache.Token {
    const what = "act as the service account";
    const seconds = account.options.service_account_token_seconds;
    const response = try account.send(arena, what, .{
        .method = .POST,
        .url = try std.fmt.allocPrint(arena, "{s}/v1/projects/-/serviceAccounts/{s}:generateAccessToken", .{ account.options.iam_url, service_account }),
        .headers = try auth.bearerHeaders(arena, token, null, diagnostics),
        .body = try std.fmt.allocPrint(arena, "{{\"scope\":[\"{s}\"],\"lifetime\":\"{d}s\"}}", .{ scope, seconds }),
        .max_response_bytes = max_response_bytes,
    }, diagnostics);
    const body = response.body orelse "";
    const parse_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
    if (response.status != .ok) {
        const Failure = struct { @"error": struct { message: []const u8 = "" } = .{} };
        const failure: Failure = std.json.parseFromSliceLeaky(Failure, arena, body, parse_options) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => .{},
        };
        return refused(what, response.status, token_request.withoutSecret(failure.@"error".message, token), diagnostics);
    }
    const Success = struct { accessToken: []const u8 };
    const success = std.json.parseFromSliceLeaky(Success, arena, body, parse_options) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return token_request.malformedResponse(diagnostics),
    };
    if (!auth.isHeaderSafe(success.accessToken)) return token_request.malformedResponse(diagnostics);
    // Google grants exactly the requested lifetime or refuses. Reading
    // expireTime instead would depend on this machine's clock being right.
    return .{ .access_token = success.accessToken, .expires_in = seconds };
}

/// "what" completes the sentence "could not ...".
fn send(account: *ExternalAccount, arena: Allocator, what: []const u8, request: http.Request, diagnostics: ?*Diagnostics) Error!http.Response {
    var single_use = request;
    // Refreshes are far apart, so the server may close an idle connection in between.
    single_use.keep_alive = false;
    return http.send(&account.http_client, arena, single_use) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        error.RequestFailed => {
            auth.report(diagnostics, "could not {s}: the server could not be reached", .{what});
            return error.TokenRefreshFailed;
        },
    };
}

fn refused(what: []const u8, status: std.http.Status, message: []const u8, diagnostics: ?*Diagnostics) Error {
    auth.report(diagnostics, "could not {s}: HTTP {d}{s}{s}", .{ what, @backingInt(status), if (message.len > 0) ": " else "", message });
    return if (status.class() == .client_error) error.TokenRefreshRejected else error.TokenRefreshFailed;
}
