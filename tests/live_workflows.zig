//! Creates, updates and deletes one workflow in a real project. The workflow is
//! never run. Run it with:
//!   zig build test-live-workflows -Dproject=<id> [-Dlocation=<region>]
//!
//! The project needs the Workflows API (workflows.googleapis.com) and a service
//! account for the workflow: by default the Compute Engine one, which the
//! caller must be allowed to use.

const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const workflows = @import("google_cloud_workflows_v1");
const Settling = @import("support/Settling.zig");
const Client = workflows.Workflows;

const source =
    \\main:
    \\  steps:
    \\    - done:
    \\        return: "hello from google-cloud-zig"
    \\
;
const description = "zig live test";
const wait_limit: std.Io.Duration = .fromSeconds(5 * 60);

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or args[1].len == 0 or args[2].len == 0) {
        std.debug.print("usage: zig build test-live-workflows -Dproject=<Google Cloud project ID> [-Dlocation=<region>]\n", .{});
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
    const wait_options: gax.WaitOptions = .{ .timeout = wait_limit, .diagnostics = diagnostics };
    var random: [8]u8 = undefined;
    io.random(&random);
    const workflow_id = try std.fmt.allocPrint(arena, "zig-live-{x:0>16}", .{std.mem.readInt(u64, &random, .little)});
    const parent = try std.fmt.allocPrint(arena, "projects/{s}/locations/{s}", .{ project, location });
    const name = try std.fmt.allocPrint(arena, "{s}/workflows/{s}", .{ parent, workflow_id });

    std.debug.print("1. create {s}\n", .{name});
    // Registered first, because a create that fails here may still succeed on
    // the server, even after a cleanup that finds nothing.
    var create_finished = false;
    var may_remain = true;
    defer if (may_remain) std.debug.print("the workflow may still exist; if it does, remove it with:\n" ++
        "  gcloud workflows delete {s} --project={s} --location={s}\n", .{ workflow_id, project, location });
    var needs_cleanup = true;
    defer if (needs_cleanup) {
        if (delete(client, name, .{}, .{ .timeout = wait_limit })) |found| {
            may_remain = !found and !create_finished;
        } else |err| std.debug.print("could not delete the workflow: {t}\n", .{err});
    };
    var creating = try client.createWorkflow(.{
        .parent = parent,
        .workflow_id = workflow_id,
        .workflow = .{ .source_code = .{ .source_contents = source } },
    }, options);
    defer creating.deinit();
    var created = try creating.wait(wait_options);
    defer created.deinit();
    create_finished = true;
    if (created.value.state != .active) return error.UnexpectedState;
    if (!std.mem.endsWith(u8, created.value.name, workflow_id)) return error.WrongName;
    const metadata = creating.metadata orelse return error.MissingMetadata;
    if (!std.mem.endsWith(u8, metadata.target, workflow_id)) return error.WrongTarget;

    std.debug.print("2. read it back\n", .{});
    var read = try client.getWorkflow(.{ .name = name }, options);
    defer read.deinit();
    switch (read.value.source_code orelse return error.MissingSource) {
        .source_contents => |contents| if (!std.mem.eql(u8, contents, source)) return error.WrongSource,
    }

    std.debug.print("3. update its description, and wait by the operation's name\n", .{});
    const operation_name = started: {
        var updating = try client.updateWorkflow(.{
            .workflow = .{ .name = name, .description = description },
            .update_mask = .{ .paths = &.{"description"} },
        }, options);
        defer updating.deinit();
        break :started try arena.dupe(u8, updating.name);
    };
    var resumed = try client.updateWorkflowOperation(operation_name);
    defer resumed.deinit();
    var updated = try resumed.wait(wait_options);
    defer updated.deinit();
    if (!std.mem.eql(u8, updated.value.description, description)) return error.WrongDescription;

    std.debug.print("4. find it by listing\n", .{});
    const listing: Settling = .init(io);
    while (!try isListed(client, parent, workflow_id, options)) {
        if (!try listing.pause()) return error.NotListed;
    }

    std.debug.print("5. delete it\n", .{});
    _ = try delete(client, name, options, wait_options);
    needs_cleanup = false;
    const deletion: Settling = .init(io);
    while (try exists(client, name, options)) {
        if (!try deletion.pause()) return error.StillExists;
    }
    may_remain = false;
}

/// Deletes the workflow and waits until that is done. Returns false if there was
/// none.
fn delete(client: *Client, name: []const u8, options: gax.CallOptions, wait_options: gax.WaitOptions) !bool {
    var deleting = client.deleteWorkflow(.{ .name = name }, options) catch |err| switch (err) {
        error.NotFound => return false,
        else => |e| return e,
    };
    defer deleting.deinit();
    deleting.wait(wait_options) catch |err| switch (err) {
        error.NotFound => return false,
        else => |e| return e,
    };
    return true;
}

fn isListed(client: *Client, parent: []const u8, workflow_id: []const u8, options: gax.CallOptions) !bool {
    var pager = client.listWorkflowsPager(.{ .parent = parent, .page_size = 100 }, options);
    defer pager.deinit();
    while (try pager.nextItem()) |workflow| {
        // The project may come back as its number.
        if (std.mem.endsWith(u8, workflow.name, workflow_id)) return true;
    }
    return false;
}

fn exists(client: *Client, name: []const u8, options: gax.CallOptions) !bool {
    var response = client.getWorkflow(.{ .name = name }, options) catch |err| switch (err) {
        error.NotFound => return false,
        else => |e| return e,
    };
    response.deinit();
    return true;
}
