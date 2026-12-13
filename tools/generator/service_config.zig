//! Reads the gRPC service config JSON files published with googleapis.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Retry = struct {
    max_attempts: u32,
    initial_backoff_ms: i64,
    max_backoff_ms: i64,
    multiplier: f64,
    /// Canonical names, such as "UNAVAILABLE".
    codes: []const []const u8,
};

pub const Settings = struct {
    timeout_ms: i64 = 60_000,
    retry: ?Retry = null,
};

const Json = struct {
    methodConfig: []const struct {
        name: []const struct { service: []const u8 = "", method: []const u8 = "" } = &.{},
        timeout: ?[]const u8 = null,
        retryPolicy: ?struct {
            /// gRPC requires this, but many files in googleapis leave it out.
            /// Those that set it nearly all use 5, which is also gRPC's own cap.
            maxAttempts: u32 = 5,
            initialBackoff: []const u8,
            maxBackoff: []const u8,
            backoffMultiplier: f64,
            retryableStatusCodes: []const []const u8,
        } = null,
    } = &.{},
};

pub const ServiceConfig = struct {
    json: Json,

    pub fn parse(arena: Allocator, text: []const u8) error{ InvalidServiceConfig, OutOfMemory }!ServiceConfig {
        const json = std.json.parseFromSliceLeaky(Json, arena, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return error.InvalidServiceConfig,
        };
        for (json.methodConfig) |entry| for (entry.name) |name| {
            // gRPC allows a method only together with its service.
            if (name.service.len == 0 and name.method.len > 0) return error.InvalidServiceConfig;
        };
        return .{ .json = json };
    }

    /// Returns the settings of a method. An entry for the method beats one for
    /// the whole service, which beats the default entry.
    pub fn lookup(config: ServiceConfig, service: []const u8, method: []const u8) error{InvalidServiceConfig}!Settings {
        var best: u2 = 0;
        var settings: Settings = .{};
        for (config.json.methodConfig) |entry| for (entry.name) |name| {
            const rank: u2 = if (std.mem.eql(u8, name.service, service) and std.mem.eql(u8, name.method, method))
                3
            else if (std.mem.eql(u8, name.service, service) and name.method.len == 0)
                2
            else if (name.service.len == 0)
                1
            else
                0;
            if (rank <= best) continue;
            best = rank;
            settings = .{};
            if (entry.timeout) |timeout| settings.timeout_ms = try parseMilliseconds(timeout);
            if (entry.retryPolicy) |policy| settings.retry = .{
                .max_attempts = policy.maxAttempts,
                .initial_backoff_ms = try parseMilliseconds(policy.initialBackoff),
                .max_backoff_ms = try parseMilliseconds(policy.maxBackoff),
                .multiplier = policy.backoffMultiplier,
                .codes = policy.retryableStatusCodes,
            };
        };
        return settings;
    }
};

/// Parses a duration such as "60s" or "0.1s": digits, and up to nine decimals.
pub fn parseMilliseconds(text: []const u8) error{InvalidServiceConfig}!i64 {
    if (!std.mem.endsWith(u8, text, "s")) return error.InvalidServiceConfig;
    const number = text[0 .. text.len - 1];
    // parseFloat accepts more than protobuf does.
    var parts = std.mem.splitScalar(u8, number, '.');
    if (!isDigits(parts.first())) return error.InvalidServiceConfig;
    if (parts.next()) |decimals| if (!isDigits(decimals) or decimals.len > 9) return error.InvalidServiceConfig;
    if (parts.next() != null) return error.InvalidServiceConfig;
    const seconds = std.fmt.parseFloat(f64, number) catch return error.InvalidServiceConfig;
    if (!(seconds >= 0 and seconds < 1e9)) return error.InvalidServiceConfig;
    return @intFromFloat(@round(seconds * 1000));
}

fn isDigits(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return text.len > 0;
}
