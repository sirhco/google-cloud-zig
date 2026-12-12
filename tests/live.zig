//! Exercises the real Secret Manager API: zig build test-live -Dproject=<id>

const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const secretmanager = @import("google_cloud_secretmanager_v1");

const payload = "hello from google-cloud-zig";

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
    if (client.getSecret(.{ .name = name }, .{ .timeout = .fromMilliseconds(1) })) |response| {
        var unexpected = response;
        unexpected.deinit();
        return error.TimeLimitIgnored;
    } else |err| if (err != error.DeadlineExceeded) return err;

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

    std.debug.print("3. add and access a version\n", .{});
    var version = try client.addSecretVersion(.{ .parent = name, .payload = .{ .data = payload } }, options);
    defer version.deinit();
    if (version.value.state != .enabled) return error.UnexpectedState;
    const latest = try std.fmt.allocPrint(arena, "{s}/versions/latest", .{name});
    var accessed = try client.accessSecretVersion(.{ .name = latest }, options);
    defer accessed.deinit();
    const data = (accessed.value.payload orelse return error.MissingPayload).data;
    if (!std.mem.eql(u8, data, payload)) return error.WrongPayload;

    std.debug.print("4. find it by listing\n", .{});
    var pager = client.listSecretsPager(.{ .parent = parent, .page_size = 100 }, options);
    defer pager.deinit();
    while (try pager.nextItem()) |secret| {
        if (std.mem.endsWith(u8, secret.name, secret_id)) break;
    } else return error.NotListed;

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
    if (client.getSecret(.{ .name = name }, options)) |response| {
        var unexpected = response;
        unexpected.deinit();
        return error.StillExists;
    } else |err| if (err != error.NotFound) return err;
}
