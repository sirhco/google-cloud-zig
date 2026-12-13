//! Exercises the real Artifact Registry API:
//! zig build test-live-artifact-registry -Dproject=<id> [-Dlocation=<region>]
//!
//! It creates a repository, uploads one small file, and deletes both again. The
//! project needs the Artifact Registry API enabled, and you need permission to
//! create, use and delete repositories, such as the role
//! roles/artifactregistry.admin.

const std = @import("std");
const artifactregistry = @import("google_devtools_artifactregistry_v1");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const Settling = @import("support/Settling.zig");
const Client = artifactregistry.ArtifactRegistry;

const content = "hello from google-cloud-zig\n";
const package_id = "zig-live";
const version_id = "1.0.0";
const description = "updated by google-cloud-zig";

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or args[1].len == 0 or args[2].len == 0) {
        std.debug.print("usage: zig build test-live-artifact-registry -Dproject=<Google Cloud project ID> [-Dlocation=<region>]\n", .{});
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
    const repository_id = try std.fmt.allocPrint(arena, "zig-live-{x:0>16}", .{std.mem.readInt(u64, &random, .little)});
    const parent = try std.fmt.allocPrint(arena, "projects/{s}/locations/{s}", .{ project, location });
    const name = try std.fmt.allocPrint(arena, "{s}/repositories/{s}", .{ parent, repository_id });
    const version = try std.fmt.allocPrint(arena, "{s}/packages/{s}/versions/{s}", .{ name, package_id, version_id });

    std.debug.print("1. create {s}\n", .{name});
    // Registered first, because a create that fails here may still succeed on
    // the server, even after a cleanup that finds nothing.
    var create_finished = false;
    var may_remain = true;
    defer if (may_remain) std.debug.print("the repository may still exist; if it does, remove it with:\n" ++
        "  gcloud artifacts repositories delete {s} --project={s} --location={s}\n", .{ repository_id, project, location });
    var needs_cleanup = true;
    defer if (needs_cleanup) {
        const retry: gax.RetryPolicy = .{ .max_attempts = 5, .retryable = &.{.unavailable} };
        if (delete(client, name, .{ .retry = retry }, .{ .timeout = wait_options.timeout })) |found| {
            may_remain = !found and !create_finished;
        } else |err| std.debug.print("could not delete the repository: {t}\n", .{err});
    };
    var creating = try client.createRepository(.{
        .parent = parent,
        .repository_id = repository_id,
        .repository = .{ .format = .generic, .labels = .{ .entries = &.{.{ .key = "purpose", .value = "live-test" }} } },
    }, options);
    defer creating.deinit();
    var created = try creating.wait(wait_options);
    defer created.deinit();
    create_finished = true;
    if (created.value.format != .generic) return error.WrongFormat;
    if (!std.mem.endsWith(u8, created.value.name, repository_id)) return error.WrongName;

    std.debug.print("2. update its description, and read it back\n", .{});
    var updated = try client.updateRepository(.{
        .repository = .{ .name = name, .description = description },
        .update_mask = .{ .paths = &.{"description"} },
    }, options);
    updated.deinit();
    const updating: Settling = .init(io);
    while (!try hasDescription(client, name, options)) {
        if (!try updating.pause()) return error.WrongDescription;
    }

    std.debug.print("3. upload folder/hello.txt\n", .{});
    try upload(arena, client, name, wait_options);

    std.debug.print("4. list the files until it appears\n", .{});
    const uploading: Settling = .init(io);
    const file_name = while (true) {
        if (try findFile(arena, client, name, repository_id, options)) |found| break found;
        if (!try uploading.pause()) return error.FileNotListed;
    };
    std.debug.print("   {s}\n", .{file_name[std.mem.find(u8, file_name, "/files/").?..]});

    std.debug.print("5. read the file's details by that name\n", .{});
    {
        const reading: Settling = .init(io);
        var file = while (true) {
            break client.getFile(.{ .name = file_name }, options) catch |err| {
                if (err == error.NotFound and try reading.pause()) continue;
                return err;
            };
        };
        defer file.deinit();
        if (!std.mem.eql(u8, file.value.name, file_name)) return error.WrongFileName;
        if (file.value.size_bytes != content.len) return error.WrongSize;
        var expected: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(content, &expected, .{});
        const hash = for (file.value.hashes) |hash| {
            if (hash.type == .sha256) break hash.value;
        } else return error.MissingHash;
        if (!std.mem.eql(u8, hash, &expected)) return error.WrongHash;
    }

    std.debug.print("6. read the version with its free-form metadata\n", .{});
    {
        const reading: Settling = .init(io);
        var read = while (true) {
            break client.getVersion(.{ .name = version, .view = .full }, options) catch |err| {
                if (err == error.NotFound and try reading.pause()) continue;
                return err;
            };
        };
        defer read.deinit();
        if (!std.mem.endsWith(u8, read.value.name, version_id)) return error.WrongVersion;
        if (read.value.metadata) |metadata| {
            std.debug.print("   {d} entries\n", .{metadata.entries.len});
        } else std.debug.print("   it has none\n", .{});
    }

    std.debug.print("7. delete the version\n", .{});
    var deleting = try client.deleteVersion(.{ .name = version, .force = true }, options);
    defer deleting.deinit();
    try deleting.wait(wait_options);

    std.debug.print("8. delete the repository\n", .{});
    if (!try delete(client, name, options, wait_options)) return error.RepositoryMissing;
    needs_cleanup = false;
    const deletion: Settling = .init(io);
    while (try exists(client, name, options)) {
        if (!try deletion.pause()) return error.StillExists;
    }
    may_remain = false;
}

/// Uploads "content" and waits until the server has stored it. Uploads are not
/// part of the published API definitions, so the client has no method for them.
fn upload(arena: std.mem.Allocator, client: *Client, repository: []const u8, wait_options: gax.WaitOptions) !void {
    const boundary = "google-cloud-zig-live-test";
    const transport = &client.transport;
    const body = try std.mem.concat(arena, u8, &.{
        "--" ++ boundary ++ "\r\n" ++
            "Content-Disposition: form-data; name=\"meta\"\r\n" ++
            "Content-Type: application/json\r\n\r\n" ++
            "{\"filename\":\"folder/hello.txt\",\"package_id\":\"" ++ package_id ++ "\",\"version_id\":\"" ++ version_id ++ "\"}\r\n" ++
            "--" ++ boundary ++ "\r\n" ++
            "Content-Disposition: form-data; name=\"blob\"; filename=\"hello.txt\"\r\n" ++
            "Content-Type: application/octet-stream\r\n\r\n",
        content,
        "\r\n--" ++ boundary ++ "--\r\n",
    });
    const response = try (auth.internal.callWithTimeout(
        transport.http_client.io,
        .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
        auth.internal.http.send,
        .{ &transport.http_client, arena, .{
            .method = .POST,
            .url = try std.fmt.allocPrint(arena, "{s}/upload/v1/{s}/genericArtifacts:create?alt=json", .{ transport.endpoint, repository }),
            .headers = try transport.credentials.getHeaders(arena, null),
            .content_type = "multipart/form-data; boundary=" ++ boundary,
            .body = body,
            .max_response_bytes = 1024 * 1024,
        } },
    ) catch |err| return err);
    const text = response.body orelse "";
    errdefer std.debug.print("   the upload's reply: HTTP {d}: {s}\n", .{ @backingInt(response.status), text });
    if (response.status.class() != .success) return error.UploadFailed;
    const Reply = struct { operation: struct { name: []const u8 = "", done: bool = false, @"error": ?std.json.Value = null } };
    const reply = try std.json.parseFromSliceLeaky(Reply, arena, text, .{ .ignore_unknown_fields = true });
    if (reply.operation.@"error" != null) return error.UploadFailed;
    if (reply.operation.done) return;
    // Any operation without a result can stand in for the upload's own type.
    var storing = try client.deleteVersionOperation(reply.operation.name);
    defer storing.deinit();
    try storing.wait(wait_options);
}

/// Returns the name of the uploaded file, or null if it is not listed yet.
fn findFile(arena: std.mem.Allocator, client: *Client, repository: []const u8, id: []const u8, options: gax.CallOptions) !?[]const u8 {
    // The server may name the project by its number.
    const expected = try std.fmt.allocPrint(arena, "/repositories/{s}/files/", .{id});
    var pager = client.listFilesPager(.{ .parent = repository, .page_size = 1 }, options);
    defer pager.deinit();
    while (try pager.nextItem()) |file| {
        if (std.mem.find(u8, file.name, expected) == null) return error.WrongFileName;
        if (std.mem.endsWith(u8, file.name, "hello.txt")) return try arena.dupe(u8, file.name);
    }
    return null;
}

fn hasDescription(client: *Client, name: []const u8, options: gax.CallOptions) !bool {
    var read = try client.getRepository(.{ .name = name }, options);
    defer read.deinit();
    const purpose = read.value.labels.get("purpose") orelse return error.MissingLabel;
    if (!std.mem.eql(u8, purpose, "live-test")) return error.WrongLabel;
    return std.mem.eql(u8, read.value.description, description);
}

/// Deletes the repository and waits, or returns false if there is none.
fn delete(client: *Client, name: []const u8, options: gax.CallOptions, wait_options: gax.WaitOptions) !bool {
    var deleting = client.deleteRepository(.{ .name = name }, options) catch |err| switch (err) {
        error.NotFound => return false,
        else => |e| return e,
    };
    defer deleting.deinit();
    deleting.wait(wait_options) catch |err| if (err != error.NotFound) return err;
    return true;
}

fn exists(client: *Client, name: []const u8, options: gax.CallOptions) !bool {
    var response = client.getRepository(.{ .name = name }, options) catch |err| switch (err) {
        error.NotFound => return false,
        else => |e| return e,
    };
    response.deinit();
    return true;
}
