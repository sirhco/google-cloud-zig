const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// No credentials were found.
    CredentialsUnavailable,
    /// The credential file has a type this library does not support.
    UnsupportedCredentialType,
    /// The credential file is missing, unreadable or malformed.
    InvalidCredentials,
    /// The token server refused to issue a token.
    TokenRefreshRejected,
    /// The token server could not be reached or failed.
    TokenRefreshFailed,
    /// The Io implementation cannot run the concurrent task a time limit needs.
    ConcurrencyUnavailable,
    OutOfMemory,
    Canceled,
};

/// Lets tokens be used with every Google Cloud API that their owner may use.
pub const cloud_platform_scope = "https://www.googleapis.com/auth/cloud-platform";

/// Receives a human-readable explanation when an auth operation fails.
pub const Diagnostics = struct {
    buffer: [1024]u8 = undefined,
    len: usize = 0,

    pub fn message(d: *const Diagnostics) []const u8 {
        return d.buffer[0..d.len];
    }

    /// Replaces the message, truncating it if it is too long.
    pub fn set(d: *Diagnostics, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&d.buffer);
        w.print(fmt, args) catch {};
        d.len = w.buffered().len;
    }
};

pub fn report(diagnostics: ?*Diagnostics, comptime fmt: []const u8, args: anytype) void {
    if (diagnostics) |d| d.set(fmt, args);
}

/// Supplies the HTTP headers that authenticate a request.
pub const Credentials = struct {
    context: *anyopaque,
    vtable: *const VTable,
    /// Whether these credentials may be used with an "http://" endpoint. Only
    /// credentials that reveal nothing secret should set this.
    allows_insecure_endpoint: bool = false,

    pub const VTable = struct {
        getHeaders: *const fn (context: *anyopaque, arena: Allocator, diagnostics: ?*Diagnostics) Error![]const std.http.Header,
    };

    /// Returns headers allocated from "arena". May perform a token request.
    pub fn getHeaders(c: Credentials, arena: Allocator, diagnostics: ?*Diagnostics) Error![]const std.http.Header {
        return c.vtable.getHeaders(c.context, arena, diagnostics);
    }
};

/// Sends no authentication. Useful for emulators and tests.
pub const anonymous: Credentials = .{
    .context = undefined,
    .vtable = &.{ .getHeaders = noHeaders },
    .allows_insecure_endpoint = true,
};

fn noHeaders(_: *anyopaque, _: Allocator, _: ?*Diagnostics) Error![]const std.http.Header {
    return &.{};
}

/// Whether "value" can be sent as a header value. A line break would start a new header.
pub fn isHeaderSafe(value: []const u8) bool {
    for (value) |c| if (!std.ascii.isPrint(c)) return false;
    return value.len > 0;
}

/// Whether "value" is a host name or address with an optional ":port". Anything
/// else could change the URL built from it, or add a header. IPv6 addresses
/// need brackets.
pub fn isHostWithPort(value: []const u8) bool {
    const port_start = if (std.mem.startsWith(u8, value, "[")) bracketed: {
        const end = std.mem.findScalar(u8, value, ']') orelse return false;
        const address = value[1..end];
        // The parser accepts a scope as well, which a URL cannot hold.
        for (address) |c| if (!std.ascii.isHex(c) and c != ':' and c != '.') return false;
        if (address.len > "ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255".len) return false;
        _ = std.Io.net.Ip6Address.parse(address, 0) catch return false;
        break :bracketed end + 1;
    } else name: {
        const end = std.mem.findScalar(u8, value, ':') orelse value.len;
        // This accepts IPv4 addresses too.
        std.Io.net.HostName.validate(value[0..end]) catch return false;
        break :name end;
    };
    const rest = value[port_start..];
    if (rest.len == 0) return true;
    if (rest[0] != ':') return false;
    // parseInt would also accept a sign or underscores.
    for (rest[1..]) |c| if (!std.ascii.isDigit(c)) return false;
    _ = std.fmt.parseInt(u16, rest[1..], 10) catch return false;
    return true;
}

/// Builds the headers for a bearer token and an optional quota project.
pub fn bearerHeaders(arena: Allocator, token: []const u8, quota_project: ?[]const u8, diagnostics: ?*Diagnostics) Error![]const std.http.Header {
    if (quota_project) |project| if (!isHeaderSafe(project)) {
        report(diagnostics, "the quota project is not a valid project", .{});
        return error.InvalidCredentials;
    };
    var headers: std.ArrayList(std.http.Header) = try .initCapacity(arena, 2);
    headers.appendAssumeCapacity(.{ .name = "Authorization", .value = try std.mem.concat(arena, u8, &.{ "Bearer ", token }) });
    if (quota_project) |project| {
        headers.appendAssumeCapacity(.{ .name = "x-goog-user-project", .value = try arena.dupe(u8, project) });
    }
    return headers.items;
}
