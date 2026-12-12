//! Exercises the real Secret Manager API: zig build test-live -Dproject=<id>

const std = @import("std");
const Io = std.Io;
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const secretmanager = @import("google_cloud_secretmanager_v1");

const payload = "hello from google-cloud-zig";

/// The 1 ms call may take this long to stop, as the spec allows for R13.
const overrun_limit: Io.Duration = .fromSeconds(2);
/// Total wait, over the whole run, for eventually consistent results.
const settle_limit: Io.Duration = .fromSeconds(180);
const settle_pause: Io.Duration = .fromSeconds(2);

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2 or args[1].len == 0) {
        std.debug.print("usage: zig build test-live -Dproject=<Google Cloud project ID>\n", .{});
        return 2;
    }

    var auth_diagnostics: auth.Diagnostics = .{};
    var adc = auth.ApplicationDefault.init(init.gpa, init.io, init.environ_map, .{ .diagnostics = &auth_diagnostics }) catch |err| {
        std.debug.print("credentials: {t}: {s}\n", .{ err, auth_diagnostics.message() });
        return 1;
    };
    defer adc.deinit();
    var client = try secretmanager.SecretManagerService.init(.{
        .gpa = init.gpa,
        .io = init.io,
        .credentials = adc.credentials(),
    });
    defer client.deinit();

    var diagnostics: gax.Diagnostics = .init(init.gpa);
    defer diagnostics.deinit();
    run(init, &client, args[1], &diagnostics) catch |err| {
        std.debug.print("FAILED: {t}: {s}\n", .{ err, diagnostics.message });
        return 1;
    };
    std.debug.print("live test passed\n", .{});
    return 0;
}

fn run(init: std.process.Init, client: *secretmanager.SecretManagerService, project: []const u8, diagnostics: *gax.Diagnostics) !void {
    const arena = init.arena.allocator();
    const options: gax.CallOptions = .{ .diagnostics = diagnostics };
    var random: [8]u8 = undefined;
    init.io.random(&random);
    const secret_id = try std.fmt.allocPrint(arena, "zig-live-{x:0>16}", .{std.mem.readInt(u64, &random, .little)});
    const parent = try std.fmt.allocPrint(arena, "projects/{s}", .{project});
    const name = try std.fmt.allocPrint(arena, "{s}/secrets/{s}", .{ parent, secret_id });

    std.debug.print("1. a 1 ms time limit expires\n", .{});
    try checkTimeLimit(init.io, client, name);

    std.debug.print("2. create {s}\n", .{name});
    // Registered first, because a create that fails here may still have
    // succeeded on the server.
    var deleted = false;
    defer if (!deleted) client.deleteSecret(.{ .name = name }, .{}) catch |err| if (err != error.NotFound) {
        std.debug.print("could not delete {s} ({t}); if it exists, it expires within an hour\n", .{ name, err });
    };
    var created = try client.createSecret(.{
        .parent = parent,
        .secret_id = secret_id,
        .secret = .{
            .replication = .{ .replication = .{ .automatic = .{} } },
            // Deletes the secret even if this program is interrupted.
            .expiration = .{ .ttl = .fromSeconds(3600) },
        },
    }, options);
    defer created.deinit();
    // The first check probably ended during the token request. Now the token is
    // cached, so this one ends while waiting for the API over TLS.
    std.debug.print("   a 1 ms time limit expires again\n", .{});
    try checkTimeLimit(init.io, client, name);

    std.debug.print("3. add and access a version\n", .{});
    var version = try client.addSecretVersion(.{ .parent = name, .payload = .{ .data = payload } }, options);
    defer version.deinit();
    if (version.value.state != .enabled) return error.UnexpectedState;
    // Only access by version number is strongly consistent. "latest", listing
    // and the result of a deletion may lag behind, so those are polled.
    try checkAccess(client, version.value.name, options);
    const settling: Settling = .init(init.io);
    const latest = try std.fmt.allocPrint(arena, "{s}/versions/latest", .{name});
    while (true) {
        if (checkAccess(client, latest, options)) break else |err| {
            if (err != error.NotFound or !try settling.pause()) return err;
        }
    }

    std.debug.print("4. find it by listing\n", .{});
    while (!try isListed(client, parent, secret_id, options)) {
        if (!try settling.pause()) return error.NotListed;
    }

    std.debug.print("5. update its labels\n", .{});
    var updated = try client.updateSecret(.{
        .secret = .{ .name = name, .labels = .{ .entries = &.{.{ .key = "created-by", .value = "zig-live-test" }} } },
        .update_mask = .{ .paths = &.{"labels"} },
    }, options);
    defer updated.deinit();
    const label = updated.value.labels.get("created-by") orelse return error.LabelMissing;
    if (!std.mem.eql(u8, label, "zig-live-test")) return error.WrongLabel;

    std.debug.print("6. delete it\n", .{});
    try client.deleteSecret(.{ .name = name }, options);
    deleted = true;
    while (try exists(client, name, options)) {
        if (!try settling.pause()) return error.StillExists;
    }
}

fn checkTimeLimit(io: Io, client: *secretmanager.SecretManagerService, name: []const u8) !void {
    const started: Io.Clock.Timestamp = .now(io, .awake);
    const limited = client.getSecret(.{ .name = name }, .{ .timeout = .fromMilliseconds(1) });
    const elapsed = started.untilNow(io).raw;
    if (limited) |response| {
        var unexpected = response;
        unexpected.deinit();
        return error.TimeLimitIgnored;
    } else |err| if (err != error.DeadlineExceeded) return err;
    // A slow cancellation also ends in DeadlineExceeded, only late.
    std.debug.print("   stopped after {d} ms\n", .{elapsed.toMilliseconds()});
    if (elapsed.nanoseconds > overrun_limit.nanoseconds) return error.TimeLimitOverrun;
}

/// Limits the time spent waiting for eventually consistent results.
const Settling = struct {
    io: Io,
    deadline: Io.Clock.Timestamp,

    fn init(io: Io) Settling {
        return .{ .io = io, .deadline = .fromNow(io, .{ .raw = settle_limit, .clock = .awake }) };
    }

    /// Pauses before another attempt, or returns false if none is left.
    fn pause(settling: Settling) Io.Cancelable!bool {
        if (settling.deadline.durationFromNow(settling.io).raw.nanoseconds <= settle_pause.nanoseconds) {
            std.debug.print("   still out of date after {d} s\n", .{settle_limit.toSeconds()});
            return false;
        }
        std.debug.print("   not up to date yet, trying again\n", .{});
        try settling.io.sleep(settle_pause, .awake);
        return true;
    }
};

fn checkAccess(client: *secretmanager.SecretManagerService, version_name: []const u8, options: gax.CallOptions) !void {
    var accessed = try client.accessSecretVersion(.{ .name = version_name }, options);
    defer accessed.deinit();
    const data = (accessed.value.payload orelse return error.MissingPayload).data;
    if (!std.mem.eql(u8, data, payload)) return error.WrongPayload;
}

fn isListed(client: *secretmanager.SecretManagerService, parent: []const u8, secret_id: []const u8, options: gax.CallOptions) !bool {
    var pager = client.listSecretsPager(.{ .parent = parent, .page_size = 100 }, options);
    defer pager.deinit();
    while (try pager.nextItem()) |secret| {
        if (std.mem.endsWith(u8, secret.name, secret_id)) return true;
    }
    return false;
}

fn exists(client: *secretmanager.SecretManagerService, name: []const u8, options: gax.CallOptions) !bool {
    var response = client.getSecret(.{ .name = name }, options) catch |err| switch (err) {
        error.NotFound => return false,
        else => |e| return e,
    };
    response.deinit();
    return true;
}
