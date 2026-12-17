//! Compiled once for each generated module, as "module", by "zig build smoke".
//! Makes the read-only call that pick.zig chooses for the module and prints one
//! line of JSON (line.zig) saying how it went. It exits with 0 whatever happens,
//! so that one failure does not stop the others; the runner decides.
//! Arguments: project, location, zone, and "dry" or "live".

const std = @import("std");
const module = @import("module");
const options = @import("smoke_options");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const wkt = @import("google_cloud_wkt");
const pick = @import("pick.zig");
const extra = @import("extra.zig");
const classify = @import("classify.zig");
const Line = @import("line.zig").Line;
const Allocator = std.mem.Allocator;

const choice = pick.choose(module, options.key);

comptime {
    if (choice) |c| {
        if (!pick.onlyGet(c.method)) @compileError(options.key ++ ": the smoke run sends only GET requests");
    }
}

/// Two attempts, repeating only when the service is unavailable.
const retry: gax.RetryPolicy = .{
    .max_attempts = 2,
    .initial_backoff = .fromSeconds(1),
    .max_backoff = .fromSeconds(1),
    .multiplier = 1,
    .retryable = &.{.unavailable},
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const line: Line = if (args.len != 5)
        .{ .result = .fail, .message = "usage: probe <project> <location> <zone> dry|live" }
    else
        probe(init, arena, .{ .project = args[1], .location = args[2], .zone = args[3] }, std.mem.eql(u8, args[4], "dry"));
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    try std.json.Stringify.value(line, .{}, &stdout.interface);
    try stdout.interface.writeByte('\n');
    try stdout.interface.flush();
}

fn probe(init: std.process.Init, arena: Allocator, place: pick.Place, dry: bool) Line {
    if (choice) |c| {
        return call(c, init, arena, place, dry) catch |err| .{
            .result = .fail,
            .method = methodLabel(c),
            .code = @errorName(err),
            .message = "the probe could not make the call",
        };
    } else return .{ .result = .none, .reason = extra.exclusionReason(options.key) orelse "" };
}

/// "Client.Method", such as "Zones.List", because a method's name alone can be the same in many clients.
fn methodLabel(comptime c: pick.Choice) []const u8 {
    const full = @typeName(c.Client);
    const client = comptime full[(if (std.mem.lastIndexOfScalar(u8, full, '.')) |i| i + 1 else 0)..];
    return comptime client ++ "." ++ c.method.name;
}

fn call(comptime c: pick.Choice, init: std.process.Init, arena: Allocator, place: pick.Place, dry: bool) !Line {
    var line: Line = .{ .result = .fail, .method = methodLabel(c) };
    var request = try pick.fill(c, arena, place);
    line.url = try bindUrl(c, arena, request, &line) orelse return line;
    if (dry) {
        line.result = .dry;
        return line;
    }

    var auth_diagnostics: auth.Diagnostics = .{};
    var adc = auth.ApplicationDefault.init(init.gpa, init.io, init.environ_map, .{ .diagnostics = &auth_diagnostics }) catch |err| {
        line.code = @errorName(err);
        line.message = try arena.dupe(u8, auth_diagnostics.message());
        return line;
    };
    defer adc.deinit();
    var client = try c.Client.init(.{ .gpa = init.gpa, .io = init.io, .credentials = adc.credentials(), .endpoint = comptime pick.endpoint(c) });
    defer client.deinit();
    var diagnostics: gax.Diagnostics = .init(init.gpa);
    defer diagnostics.deinit();
    const headers = [_]std.http.Header{.{ .name = "X-Goog-User-Project", .value = place.project }};
    const call_options: gax.CallOptions = .{
        .timeout = std.Io.Duration.fromSeconds(60),
        .retry = retry,
        .diagnostics = &diagnostics,
        .headers = &headers,
    };
    const has_location = comptime pick.hasLocation(c);

    var raw = client.transport.callRaw(c.method, request, call_options) catch |first| again: {
        if (!classify.shouldRetryGlobal(first, &diagnostics, c.hand, has_location))
            return failed(arena, line, first, &diagnostics, c.hand, has_location);
        request = try pick.fill(c, arena, .{ .project = place.project, .location = "global", .zone = place.zone });
        line.url = try bindUrl(c, arena, request, &line) orelse return line;
        break :again client.transport.callRaw(c.method, request, call_options) catch |second|
            return failed(arena, line, second, &diagnostics, c.hand, has_location);
    };
    defer raw.deinit();
    line.http_status = raw.http_status;
    const data = try arena.dupe(u8, raw.data);
    _ = wkt.json.decode(c.Response, arena, data) catch |err| {
        line.code = @errorName(err);
        line.message = "the response could not be decoded";
        return line;
    };
    line.unknown = try classify.unknownFields(c.Response, arena, data);
    line.result = if (line.unknown.len > 0) .warn else .pass;
    return line;
}

/// The URL the request goes to, or null with the reason in line.message.
fn bindUrl(comptime c: pick.Choice, arena: Allocator, request: c.Request, line: *Line) !?[]const u8 {
    return switch (try gax.internal.bind(arena, c.method, comptime pick.endpoint(c), request)) {
        .bound => |bound| bound.url,
        .invalid => |reason| {
            line.message = reason;
            return null;
        },
    };
}

fn failed(arena: Allocator, line: Line, err: gax.Error, diagnostics: *const gax.Diagnostics, hand: bool, has_location: bool) Allocator.Error!Line {
    var result = try classify.classify(arena, err, diagnostics, hand, has_location);
    result.method = line.method;
    result.url = line.url;
    return result;
}
