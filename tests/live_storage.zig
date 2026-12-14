//! Exercises the real Cloud Storage API:
//! zig build test-live-storage -Dproject=<id>
//!
//! It creates a private bucket in us-central1, stores about 11 MB in it, and
//! deletes everything again. Twice it cuts its own connection to check that
//! transfers continue. You need permission to create and delete buckets and
//! objects, such as the role roles/storage.admin.

const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const storage = @import("google_cloud_storage");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Holds characters that a URL must encode.
const small_name = "folder/a b+ü?#%&=.txt";
const large_name = "folder/large.bin";
const gzip_name = "folder/hello.gz";
const empty_name = "folder/empty";

/// The bytes of a gzip file.
const gzip_content = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xcb\x48\xcd\xc9\xc9\xd7\x51\x48\xce\xcf\x2d\x28\x4a\x2d\x2e\x4e\x4d\x51" ++
    "\x28\xcf\x2f\xca\x49\xe1\xca\x18\x22\xe2\x00\x28\xef\x6a\xe5\xc0\x00\x00\x00";
const piece = 4 * 1024 * 1024;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2 or args[1].len == 0) {
        std.debug.print("usage: zig build test-live-storage -Dproject=<Google Cloud project ID>\n", .{});
        return 2;
    }

    var auth_diagnostics: auth.Diagnostics = .{};
    var adc = auth.ApplicationDefault.init(init.gpa, init.io, init.environ_map, .{ .diagnostics = &auth_diagnostics }) catch |err| {
        std.debug.print("credentials: {t}: {s}\n", .{ err, auth_diagnostics.message() });
        return 1;
    };
    defer adc.deinit();
    var client = try storage.Client.init(.{ .gpa = init.gpa, .io = init.io, .credentials = adc.credentials() });
    defer client.deinit();

    var diagnostics: gax.Diagnostics = .init(init.gpa);
    defer diagnostics.deinit();
    run(init.gpa, init.arena.allocator(), init.io, &client, args[1], &diagnostics) catch |err| {
        std.debug.print("FAILED: {t}: {s}\n", .{ err, diagnostics.message });
        return 1;
    };
    std.debug.print("live test passed\n", .{});
    return 0;
}

pub fn run(gpa: Allocator, arena: Allocator, io: Io, client: *storage.Client, project: []const u8, diagnostics: *gax.Diagnostics) !void {
    const options: gax.CallOptions = .{ .diagnostics = diagnostics };
    var random: [8]u8 = undefined;
    io.random(&random);
    const bucket = try std.fmt.allocPrint(arena, "zig-live-{x:0>16}", .{std.mem.readInt(u64, &random, .little)});

    std.debug.print("1. create the bucket {s}\n", .{bucket});
    // Registered first, because a create that fails here may still succeed on
    // the server.
    var bucket_remains = true;
    defer if (bucket_remains) {
        if (deleteAll(client, bucket, .{})) {
            std.debug.print("deleted the bucket\n", .{});
        } else |err| std.debug.print("could not delete the bucket: {t}. If it exists, remove it with:\n" ++
            "  gcloud storage rm --recursive gs://{s}\n", .{ err, bucket });
    };
    var created = try client.bucketsInsert(.{
        .project = project,
        .body = .{
            .name = bucket,
            .location = "US-CENTRAL1",
            .iam_configuration = .{
                .public_access_prevention = "enforced",
                .uniform_bucket_level_access = .{ .enabled = true },
            },
            // Deleted objects would otherwise be kept, and billed, for a week.
            .soft_delete_policy = .{ .retention_duration_seconds = 0 },
            // In case this test cannot clean up.
            .lifecycle = .{ .rule = &.{.{ .action = .{ .type = "Delete" }, .condition = .{ .age = 1 } }} },
        },
    }, options);
    defer created.deinit();
    if (!std.mem.eql(u8, created.value.name, bucket)) return error.WrongName;
    if (created.value.soft_delete_policy) |policy| if ((policy.retention_duration_seconds orelse 0) != 0) return error.WrongPolicy;

    std.debug.print("2. upload a small object\n", .{});
    const small = "hello from google-cloud-zig";
    var stored = try upload(client, .{
        .bucket = bucket,
        .name = small_name,
        .if_generation_match = 0,
        .body = .{
            .content_type = "text/plain",
            .cache_control = "no-store",
            .metadata = .{ .entries = &.{ .{ .key = "keep", .value = "1" }, .{ .key = "drop", .value = "2" } } },
        },
    }, small, diagnostics);
    defer stored.deinit();
    if (!std.mem.eql(u8, stored.value.name, small_name)) return error.WrongName;
    if (!std.mem.eql(u8, stored.value.content_type, "text/plain")) return error.WrongContentType;
    if (stored.value.crc32c.len == 0) return error.MissingChecksum;

    std.debug.print("3. do not replace it by mistake\n", .{});
    if (upload(client, .{ .bucket = bucket, .name = small_name, .if_generation_match = 0 }, "other", diagnostics)) |response| {
        var replaced = response;
        replaced.deinit();
        return error.Replaced;
    } else |err| if (err != error.FailedPrecondition) return err;

    std.debug.print("4. download it, and part of it\n", .{});
    const whole = try expectContent(gpa, client, bucket, small_name, small, .{ .diagnostics = diagnostics });
    if (whole.generation != stored.value.generation) return error.WrongGeneration;
    _ = try expectContent(gpa, client, bucket, small_name, small[6..10], .{ .offset = 6, .length = 4, .diagnostics = diagnostics });
    _ = try expectContent(gpa, client, bucket, small_name, small[6..], .{ .offset = 6, .length = 1000, .diagnostics = diagnostics });

    std.debug.print("5. change and clear some of its properties\n", .{});
    var patched = try client.objectsPatch(.{
        .bucket = bucket,
        .object = small_name,
        .body = .{ .content_language = "en", .temporary_hold = false },
        .clear = &.{ "cache_control", "metadata.drop" },
    }, options);
    defer patched.deinit();
    if (!std.mem.eql(u8, patched.value.content_language, "en")) return error.WrongLanguage;
    if (patched.value.cache_control.len > 0 or patched.value.metadata.get("drop") != null) return error.NotCleared;
    if (!std.mem.eql(u8, patched.value.metadata.get("keep") orelse "", "1")) return error.WrongMetadata;
    if (patched.value.temporary_hold orelse false) return error.WrongHold;

    std.debug.print("6. upload a large object in pieces, and cut the connection\n", .{});
    const large = try gpa.alloc(u8, 2 * piece + piece / 2 + 1);
    defer gpa.free(large);
    io.random(large);
    var read_buffer: [4096]u8 = undefined;
    var source: CuttingSource = .{ .client = client, .content = large, .reader = .{
        .vtable = &.{ .stream = CuttingSource.stream },
        .buffer = &read_buffer,
        .seek = 0,
        .end = 0,
    } };
    var large_stored = try storage.upload(client, .{ .bucket = bucket, .name = large_name }, &source.reader, .{ .chunk_size = piece, .diagnostics = diagnostics });
    defer large_stored.deinit();
    if (!source.has_cut) return error.NotCut;
    std.debug.print("   {d} requests instead of 4\n", .{diagnostics.attempts});
    if (diagnostics.attempts <= 4) return error.NotContinued;

    std.debug.print("7. download it, and cut the connection\n", .{});
    var destination: CuttingDestination = .{ .client = client, .expected = large, .writer = .{
        .vtable = &.{ .drain = CuttingDestination.drain },
        .buffer = &.{},
    } };
    const downloaded = try storage.download(client, .{ .bucket = bucket, .object = large_name }, &destination.writer, .{ .diagnostics = diagnostics });
    if (destination.is_wrong or destination.received != large.len or downloaded.size != large.len) return error.WrongContent;
    if (!destination.has_cut) return error.NotCut;
    std.debug.print("   {d} requests instead of 1\n", .{diagnostics.attempts});
    if (diagnostics.attempts <= 1) return error.NotContinued;

    std.debug.print("8. store gzip content, and nothing at all\n", .{});
    var compressed = try upload(client, .{
        .bucket = bucket,
        .name = gzip_name,
        .body = .{ .content_type = "text/plain", .content_encoding = "gzip" },
    }, gzip_content, diagnostics);
    compressed.deinit();
    _ = try expectContent(gpa, client, bucket, gzip_name, gzip_content, .{ .diagnostics = diagnostics });
    var empty = try upload(client, .{ .bucket = bucket, .name = empty_name }, "", diagnostics);
    empty.deinit();
    _ = try expectContent(gpa, client, bucket, empty_name, "", .{ .diagnostics = diagnostics });

    std.debug.print("9. list the objects, two on a page\n", .{});
    var pager = client.objectsListPager(.{ .bucket = bucket, .prefix = "folder/", .max_results = 2 }, options);
    defer pager.deinit();
    for ([_][]const u8{ small_name, empty_name, gzip_name, large_name }) |name| {
        const object = try pager.nextItem() orelse return error.MissingObject;
        if (!std.mem.eql(u8, object.name, name)) return error.WrongName;
    }
    if (try pager.nextItem() != null) return error.UnexpectedObject;

    std.debug.print("10. ask for an object that does not exist\n", .{});
    if (expectContent(gpa, client, bucket, "folder/none", "", .{ .diagnostics = diagnostics })) |_| {
        return error.UnexpectedObject;
    } else |err| if (err != error.NotFound) return err;

    std.debug.print("11. delete the objects and the bucket\n", .{});
    try deleteAll(client, bucket, options);
    bucket_remains = false;
}

fn upload(client: *storage.Client, request: storage.v1.ObjectsInsertRequest, content: []const u8, diagnostics: *gax.Diagnostics) !gax.Response(storage.v1.Object) {
    var reader: Io.Reader = .fixed(content);
    return storage.upload(client, request, &reader, .{ .diagnostics = diagnostics });
}

fn expectContent(
    gpa: Allocator,
    client: *storage.Client,
    bucket: []const u8,
    object: []const u8,
    expected: []const u8,
    options: storage.DownloadOptions,
) !storage.Downloaded {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const downloaded = try storage.download(client, .{ .bucket = bucket, .object = object }, &out.writer, options);
    if (!std.mem.eql(u8, out.written(), expected)) return error.WrongContent;
    return downloaded;
}

fn deleteAll(client: *storage.Client, bucket: []const u8, options: gax.CallOptions) !void {
    var pager = client.objectsListPager(.{ .bucket = bucket }, options);
    defer pager.deinit();
    while (try pager.nextItem()) |object| try client.objectsDelete(.{ .bucket = bucket, .object = object.name }, options);
    try client.bucketsDelete(.{ .bucket = bucket }, options);
}

/// Cuts every connection of the client, without telling it.
fn cutConnections(client: *storage.Client) void {
    const generation = client.transport.http_client.current orelse return;
    const io = generation.client.io;
    const pool = &generation.client.connection_pool;
    pool.mutex.lockUncancelable(io);
    defer pool.mutex.unlock(io);
    for ([_]?*std.DoublyLinkedList.Node{ pool.used.first, pool.free.first }) |first| {
        var next = first;
        while (next) |node| : (next = node.next) {
            const connection: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", node));
            connection.stream_writer.stream.shutdown(io, .both) catch {};
        }
    }
}

/// Gives "content", and cuts the connections once the first piece has been sent.
const CuttingSource = struct {
    client: *storage.Client,
    content: []const u8,
    position: usize = 0,
    has_cut: bool = false,
    reader: Io.Reader,

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const source: *CuttingSource = @fieldParentPtr("reader", r);
        const rest = source.content[source.position..];
        if (rest.len == 0) return error.EndOfStream;
        // The first piece was sent once one byte more had been read.
        if (source.position > piece and !source.has_cut) {
            source.has_cut = true;
            cutConnections(source.client);
        }
        const n = try w.write(limit.sliceConst(rest));
        source.position += n;
        return n;
    }
};

/// Compares what arrives, and cuts the connections after the first bytes.
const CuttingDestination = struct {
    client: *storage.Client,
    expected: []const u8,
    received: usize = 0,
    is_wrong: bool = false,
    has_cut: bool = false,
    writer: Io.Writer,

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const destination: *CuttingDestination = @fieldParentPtr("writer", w);
        _ = splat; // Is never zero here, and fewer bytes may be taken.
        const bytes = data[0];
        const rest = destination.expected[destination.received..];
        if (!std.mem.startsWith(u8, rest, bytes)) destination.is_wrong = true;
        destination.received += bytes.len;
        if (!destination.has_cut) {
            destination.has_cut = true;
            cutConnections(destination.client);
        }
        return bytes.len;
    }
};
