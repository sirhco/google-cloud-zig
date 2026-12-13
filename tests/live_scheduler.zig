//! Exercises the real Cloud Scheduler API:
//! zig build test-live-scheduler -Dproject=<id> [-Dlocation=<region>]

const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const scheduler = @import("google_cloud_scheduler_v1");
const Settling = @import("support/Settling.zig");
const Client = scheduler.CloudScheduler;

/// Once a year, on 1 July. The API rejected a job for 29 February in time zone
/// "utc", without saying which of the two it refused.
const schedule = "0 0 1 7 *";
const body = "hello from google-cloud-zig";

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or args[1].len == 0 or args[2].len == 0) {
        std.debug.print("usage: zig build test-live-scheduler -Dproject=<Google Cloud project ID> [-Dlocation=<region>]\n", .{});
        return 2;
    }

    var auth_diagnostics: auth.Diagnostics = .{};
    var adc = auth.ApplicationDefault.init(init.gpa, init.io, init.environ_map, .{ .diagnostics = &auth_diagnostics }) catch |err| {
        std.debug.print("credentials: {t}: {s}\n", .{ err, auth_diagnostics.message() });
        return 1;
    };
    defer adc.deinit();
    var client = try Client.init(.{
        .gpa = init.gpa,
        .io = init.io,
        .credentials = adc.credentials(),
        .timeout = .fromSeconds(60),
    });
    defer client.deinit();

    var diagnostics: gax.Diagnostics = .init(init.gpa);
    defer diagnostics.deinit();
    run(init.arena.allocator(), init.io, &client, args[1], args[2], &diagnostics) catch |err| {
        std.debug.print("FAILED: {t}: {s}\n", .{ err, diagnostics.message });
        return 1;
    };
    std.debug.print("live test passed\n", .{});
    return 0;
}

pub fn run(
    arena: std.mem.Allocator,
    io: std.Io,
    client: *Client,
    project: []const u8,
    location: []const u8,
    diagnostics: *gax.Diagnostics,
) !void {
    const options: gax.CallOptions = .{ .diagnostics = diagnostics };
    var random: [8]u8 = undefined;
    io.random(&random);
    const job_id = try std.fmt.allocPrint(arena, "zig-live-{x:0>16}", .{std.mem.readInt(u64, &random, .little)});
    const parent = try std.fmt.allocPrint(arena, "projects/{s}/locations/{s}", .{ project, location });
    const name = try std.fmt.allocPrint(arena, "{s}/jobs/{s}", .{ parent, job_id });

    std.debug.print("1. create {s}\n", .{name});
    // Registered first, because a create that fails here may still have
    // succeeded on the server.
    var deleted = false;
    defer if (!deleted) client.deleteJob(.{ .name = name }, .{}) catch |err| if (err != error.NotFound) {
        std.debug.print("could not delete the job ({t}); if it exists, remove it with:\n" ++
            "  gcloud scheduler jobs delete {s} --project={s} --location={s}\n", .{ err, job_id, project, location });
    };
    var created = try client.createJob(.{
        .parent = parent,
        .job = .{
            .name = name,
            .schedule = schedule,
            // Never called: the job is paused and is not run by hand.
            .target = .{ .http_target = .{
                .uri = "https://example.com/",
                .http_method = .post,
                .headers = .{ .entries = &.{.{ .key = "X-Zig-Live-Test", .value = "1" }} },
                .body = body,
            } },
            .attempt_deadline = .fromSeconds(30),
        },
    }, options);
    created.deinit();

    std.debug.print("2. pause it\n", .{});
    var paused = try client.pauseJob(.{ .name = name }, options);
    defer paused.deinit();
    if (paused.value.state != .paused) return error.UnexpectedState;

    std.debug.print("3. read it back\n", .{});
    var read = try client.getJob(.{ .name = name }, options);
    defer read.deinit();
    const job = read.value;
    if (!std.mem.endsWith(u8, job.name, job_id)) return error.WrongName;
    if (!std.mem.eql(u8, job.schedule, schedule)) return error.WrongSchedule;
    if (job.state != .paused) return error.UnexpectedState;
    if ((job.attempt_deadline orelse return error.MissingDeadline).seconds != 30) return error.WrongDeadline;
    const target = switch (job.target orelse return error.MissingTarget) {
        .http_target => |http| http,
        else => return error.WrongTarget,
    };
    if (target.http_method != .post) return error.WrongMethod;
    if (!std.mem.eql(u8, target.body, body)) return error.WrongBody;
    const header = target.headers.get("X-Zig-Live-Test") orelse return error.MissingHeader;
    if (!std.mem.eql(u8, header, "1")) return error.WrongHeader;

    std.debug.print("4. find it by listing\n", .{});
    const settling: Settling = .init(io);
    while (!try isListed(client, parent, job_id, options)) {
        if (!try settling.pause()) return error.NotListed;
    }

    std.debug.print("5. update its description\n", .{});
    var updated = try client.updateJob(.{
        .job = .{ .name = name, .description = "zig live test" },
        .update_mask = .{ .paths = &.{"description"} },
    }, options);
    defer updated.deinit();
    if (!std.mem.eql(u8, updated.value.description, "zig live test")) return error.WrongDescription;
    // The mask must have protected the other fields.
    if (!std.mem.eql(u8, updated.value.schedule, schedule)) return error.ScheduleChanged;

    std.debug.print("6. delete it\n", .{});
    // deleteJob retries by default, and a retry finds nothing if the first
    // attempt worked but its reply was lost.
    client.deleteJob(.{ .name = name }, options) catch |err| if (err != error.NotFound) return err;
    deleted = true;
    while (try exists(client, name, options)) {
        if (!try settling.pause()) return error.StillExists;
    }
}

fn isListed(client: *Client, parent: []const u8, job_id: []const u8, options: gax.CallOptions) !bool {
    var pager = client.listJobsPager(.{ .parent = parent, .page_size = 100 }, options);
    defer pager.deinit();
    while (try pager.nextItem()) |job| {
        // The project may come back as its number.
        if (std.mem.endsWith(u8, job.name, job_id)) return true;
    }
    return false;
}

fn exists(client: *Client, name: []const u8, options: gax.CallOptions) !bool {
    var response = client.getJob(.{ .name = name }, options) catch |err| switch (err) {
        error.NotFound => return false,
        else => |e| return e,
    };
    response.deinit();
    return true;
}
