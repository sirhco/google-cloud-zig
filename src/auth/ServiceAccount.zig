//! Service account keys: signs tokens with a key that was downloaded from
//! Google Cloud, without asking a token server (AIP-4111).

const std = @import("std");
const cancel_safe = @import("cancel_safe.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const auth = @import("credentials.zig");
const Credentials = auth.Credentials;
const Diagnostics = auth.Diagnostics;
const Error = auth.Error;
const rsa = @import("rsa.zig");
const TokenCache = @import("TokenCache.zig");
const ServiceAccount = @This();

/// The longest that Google allows.
const token_seconds = 3600;
/// How far the clock may be ahead. Google refuses tokens from the future.
const max_clock_lead_seconds = 10;
const url_safe = std.base64.url_safe_no_pad.Encoder;

arena: std.heap.ArenaAllocator,
client_email: []const u8,
private_key_id: []const u8,
quota_project: ?[]const u8,
/// In the arena, so it stays in one place until deinit clears it.
key: *rsa.PrivateKey,
now: *const fn (Io) Io.Timestamp,
cache: TokenCache,

/// The names are those of the members of a key file.
pub const Options = struct {
    client_email: []const u8,
    private_key_id: []const u8,
    /// In PEM format (PKCS #8).
    private_key: []const u8,
    quota_project: ?[]const u8 = null,
    /// Receives an explanation when init fails.
    diagnostics: ?*Diagnostics = null,
    /// Internal: replaced in tests.
    now: *const fn (Io) Io.Timestamp = realNow,
};

/// Copies every option. The result must not move once credentials() is called.
pub fn init(gpa: Allocator, io: Io, options: Options) Error!ServiceAccount {
    if (!auth.isHeaderSafe(options.client_email)) return invalid(options, "client_email is missing or not valid");
    if (!auth.isHeaderSafe(options.private_key_id)) return invalid(options, "private_key_id is missing or not valid");
    if (options.private_key.len == 0) return invalid(options, "private_key is missing");

    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const key = try a.create(rsa.PrivateKey);
    key.fromPem(options.private_key) catch |err| return invalid(options, switch (err) {
        error.NotRsaKey => "private_key is not an RSA private key in PEM format (PKCS #8)",
        error.UnsupportedKeySize => "private_key is not an RSA key of 2048 to 4096 bits",
    });
    errdefer key.deinit();
    const client_email = try a.dupe(u8, options.client_email);
    const private_key_id = try a.dupe(u8, options.private_key_id);
    const quota_project = if (options.quota_project) |project| try a.dupe(u8, project) else null;
    const safe = try a.create(cancel_safe.CancelSafeAllocator);
    safe.* = .{ .child = gpa, .io = cancel_safe.cancelSafeIo(io) };
    return .{
        .arena = arena,
        .client_email = client_email,
        .private_key_id = private_key_id,
        .quota_project = quota_project,
        .key = key,
        .now = options.now,
        .cache = .{ .gpa = safe.allocator(), .io = safe.io },
    };
}

pub fn deinit(account: *ServiceAccount) void {
    account.cache.deinit();
    account.key.deinit();
    account.arena.deinit();
    account.* = undefined;
}

pub fn credentials(account: *ServiceAccount) Credentials {
    return .{ .context = account, .vtable = &.{ .getHeaders = getHeaders } };
}

fn getHeaders(context: *anyopaque, arena: Allocator, diagnostics: ?*Diagnostics) Error![]const std.http.Header {
    const account: *ServiceAccount = @ptrCast(@alignCast(context));
    const token = try account.cache.get(arena, .{ .context = account, .fetch = signToken }, diagnostics);
    return auth.bearerHeaders(arena, token, account.quota_project, diagnostics);
}

/// Makes a JSON Web Token (RFC 7519) that Google's APIs accept as an access token.
fn signToken(context: *anyopaque, arena: Allocator, diagnostics: ?*Diagnostics) Error!TokenCache.Token {
    const account: *ServiceAccount = @ptrCast(@alignCast(context));
    const issued_at = account.now(account.cache.io).toSeconds() - max_clock_lead_seconds;
    const header = try std.json.Stringify.valueAlloc(arena, .{
        .alg = "RS256",
        .typ = "JWT",
        .kid = account.private_key_id,
    }, .{});
    const claims = try std.json.Stringify.valueAlloc(arena, .{
        .iss = account.client_email,
        .sub = account.client_email,
        .scope = auth.cloud_platform_scope,
        .iat = issued_at,
        .exp = issued_at + token_seconds,
    }, .{});
    const signed = try std.mem.concat(arena, u8, &.{ try encode(arena, header), ".", try encode(arena, claims) });
    var buffer: [512]u8 = undefined;
    const signature = account.key.sign(signed, &buffer) catch |err| switch (err) {
        error.DamagedKey => {
            auth.report(diagnostics, "the service account's private key is damaged", .{});
            return error.InvalidCredentials;
        },
    };
    return .{
        .access_token = try std.mem.concat(arena, u8, &.{ signed, ".", try encode(arena, signature) }),
        .expires_in = token_seconds - max_clock_lead_seconds,
    };
}

fn encode(arena: Allocator, data: []const u8) Allocator.Error![]const u8 {
    return url_safe.encode(try arena.alloc(u8, url_safe.calcSize(data.len)), data);
}

fn invalid(options: Options, problem: []const u8) Error {
    auth.report(options.diagnostics, "{s}", .{problem});
    return error.InvalidCredentials;
}

fn realNow(io: Io) Io.Timestamp {
    return Io.Clock.real.now(io);
}
