//! Exercises the real Cloud Tasks API:
//! zig build test-live-tasks -Dproject=<id> [-Dlocation=<region>]
//!
//! It creates a queue and deletes it again. No task is sent: the queue is paused
//! before it gets any, and they are all scheduled for an hour later.

const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const tasks = @import("google_cloud_tasks_v2");
const Settling = @import("support/Settling.zig");
const Client = tasks.CloudTasks;

const url = "https://example.com/";

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or args[1].len == 0 or args[2].len == 0) {
        std.debug.print("usage: zig build test-live-tasks -Dproject=<Google Cloud project ID> [-Dlocation=<region>]\n", .{});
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
    const wait_options: gax.WaitOptions = .{ .timeout = .fromSeconds(5 * 60), .diagnostics = diagnostics };
    var random: [8]u8 = undefined;
    io.random(&random);
    const queue_id = try std.fmt.allocPrint(arena, "zig-live-{x:0>16}", .{std.mem.readInt(u64, &random, .little)});
    const parent = try std.fmt.allocPrint(arena, "projects/{s}/locations/{s}", .{ project, location });
    const queue = try std.fmt.allocPrint(arena, "{s}/queues/{s}", .{ parent, queue_id });
    const single = try std.fmt.allocPrint(arena, "{s}/tasks/single", .{queue});
    const batch = [_][]const u8{
        try std.fmt.allocPrint(arena, "{s}/tasks/batch-0", .{queue}),
        try std.fmt.allocPrint(arena, "{s}/tasks/batch-1", .{queue}),
    };

    std.debug.print("1. create {s}\n", .{queue});
    // Registered first, because a create that fails here may still succeed on
    // the server, even after a cleanup that finds nothing.
    var create_finished = false;
    var may_remain = true;
    defer if (may_remain) std.debug.print("the queue may still exist; if it does, remove it with:\n" ++
        "  gcloud tasks queues delete {s} --project={s} --location={s}\n", .{ queue_id, project, location });
    var needs_cleanup = true;
    defer if (needs_cleanup) {
        if (client.deleteQueue(.{ .name = queue }, .{})) {
            may_remain = false;
        } else |err| if (err == error.NotFound) {
            may_remain = !create_finished;
        } else std.debug.print("could not delete the queue: {t}\n", .{err});
    };
    var created = try client.createQueue(.{ .parent = parent, .queue = .{ .name = queue } }, options);
    defer created.deinit();
    create_finished = true;
    if (!std.mem.endsWith(u8, created.value.name, queue_id)) return error.WrongName;

    std.debug.print("2. pause it\n", .{});
    var paused = try client.pauseQueue(.{ .name = queue }, options);
    defer paused.deinit();
    if (paused.value.state != .paused) return error.UnexpectedState;

    std.debug.print("3. create a task for later\n", .{});
    const later: i64 = std.Io.Clock.real.now(io).toSeconds() + 60 * 60;
    var task = try client.createTask(.{ .parent = queue, .task = futureTask(single, later) }, options);
    defer task.deinit();
    if (!std.mem.endsWith(u8, task.value.name, "/tasks/single")) return error.WrongName;
    if ((task.value.schedule_time orelse return error.MissingTime).seconds != later) return error.WrongTime;
    switch (task.value.message_type orelse return error.MissingRequest) {
        .http_request => |request| if (!std.mem.eql(u8, request.url, url)) return error.WrongUrl,
        else => return error.WrongRequest,
    }

    std.debug.print("4. create two more in a batch\n", .{});
    var creating = try client.batchCreateTasks(.{ .parent = queue, .requests = &.{
        .{ .parent = queue, .task = futureTask(batch[0], later) },
        .{ .parent = queue, .task = futureTask(batch[1], later) },
    } }, options);
    defer creating.deinit();
    var batch_created = try creating.wait(wait_options);
    defer batch_created.deinit();
    if (creating.metadata) |metadata| try expectNoFailures(metadata.failed_requests);
    if (batch_created.value.tasks.len != batch.len) return error.WrongTaskCount;

    std.debug.print("5. list all three\n", .{});
    const listing: Settling = .init(io);
    while (try countTasks(client, queue, options) != 3) {
        if (!try listing.pause()) return error.WrongTaskCount;
    }

    std.debug.print("6. delete them, one alone and two in a batch\n", .{});
    // deleteTask and deleteQueue retry by default, and a retry finds nothing if
    // the first attempt worked but its reply was lost.
    client.deleteTask(.{ .name = single }, options) catch |err| if (err != error.NotFound) return err;
    var deleting = try client.batchDeleteTasks(.{ .parent = queue, .names = &batch }, options);
    defer deleting.deinit();
    try deleting.wait(wait_options);
    if (deleting.metadata) |metadata| try expectNoFailures(metadata.failed_requests);
    const emptying: Settling = .init(io);
    while (try countTasks(client, queue, options) != 0) {
        if (!try emptying.pause()) return error.TasksRemain;
    }

    std.debug.print("7. delete the queue\n", .{});
    client.deleteQueue(.{ .name = queue }, options) catch |err| if (err != error.NotFound) return err;
    needs_cleanup = false;
    const deletion: Settling = .init(io);
    while (try exists(client, queue, options)) {
        if (!try deletion.pause()) return error.StillExists;
    }
    may_remain = false;
}

fn futureTask(name: []const u8, seconds: i64) tasks.Task {
    return .{
        .name = name,
        .schedule_time = .{ .seconds = seconds },
        .message_type = .{ .http_request = .{ .url = url, .http_method = .post, .body = "hello from google-cloud-zig" } },
    };
}

/// Prints each failure in a batch operation's metadata.
fn expectNoFailures(failed_requests: anytype) !void {
    for (failed_requests.entries) |entry| {
        std.debug.print("   request {d} failed: code {d}: {s}\n", .{ entry.key, entry.value.code, entry.value.message });
    }
    if (failed_requests.entries.len > 0) return error.BatchPartlyFailed;
}

fn countTasks(client: *Client, queue: []const u8, options: gax.CallOptions) !usize {
    var pager = client.listTasksPager(.{ .parent = queue, .page_size = 2 }, options);
    defer pager.deinit();
    var count: usize = 0;
    while (try pager.nextItem()) |_| count += 1;
    return count;
}

fn exists(client: *Client, queue: []const u8, options: gax.CallOptions) !bool {
    var response = client.getQueue(.{ .name = queue }, options) catch |err| switch (err) {
        error.NotFound => return false,
        else => |e| return e,
    };
    response.deinit();
    return true;
}
