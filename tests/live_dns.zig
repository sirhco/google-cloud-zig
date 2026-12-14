//! Exercises the real Cloud DNS API:
//! zig build test-live-dns -Dproject=<id>
//!
//! It creates a private zone that belongs to no network, so nothing can look up
//! its names, and deletes it again. You need permission to change zones and
//! records, such as the role roles/dns.admin.

const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const dns = @import("google_cloud_dns_v1");
const Settling = @import("support/Settling.zig");
const Client = dns.Dns;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2 or args[1].len == 0) {
        std.debug.print("usage: zig build test-live-dns -Dproject=<Google Cloud project ID>\n", .{});
        return 2;
    }

    var auth_diagnostics: auth.Diagnostics = .{};
    var adc = auth.ApplicationDefault.init(init.gpa, init.io, init.environ_map, .{ .diagnostics = &auth_diagnostics }) catch |err| {
        std.debug.print("credentials: {t}: {s}\n", .{ err, auth_diagnostics.message() });
        return 1;
    };
    defer adc.deinit();
    var client = try Client.init(.{ .gpa = init.gpa, .io = init.io, .credentials = adc.credentials() });
    defer client.deinit();

    var diagnostics: gax.Diagnostics = .init(init.gpa);
    defer diagnostics.deinit();
    run(init.arena.allocator(), init.io, &client, args[1], &diagnostics) catch |err| {
        std.debug.print("FAILED: {t}: {s}\n", .{ err, diagnostics.message });
        return 1;
    };
    std.debug.print("live test passed\n", .{});
    return 0;
}

pub fn run(arena: std.mem.Allocator, io: std.Io, client: *Client, project: []const u8, diagnostics: *gax.Diagnostics) !void {
    const options: gax.CallOptions = .{ .diagnostics = diagnostics };
    var random: [8]u8 = undefined;
    io.random(&random);
    const zone = try std.fmt.allocPrint(arena, "zig-live-{x:0>16}", .{std.mem.readInt(u64, &random, .little)});
    const domain = try std.fmt.allocPrint(arena, "{s}.internal.", .{zone});
    const www = try std.fmt.allocPrint(arena, "www.{s}", .{domain});
    // Holds a character that services often treat specially in a URL.
    const wildcard = try std.fmt.allocPrint(arena, "*.{s}", .{domain});

    std.debug.print("1. create the private zone {s}\n", .{zone});
    // Registered first, because a create that fails here may still succeed on
    // the server.
    var zone_remains = true;
    defer if (zone_remains) {
        if (deleteAll(client, project, zone, .{})) {
            std.debug.print("deleted the zone\n", .{});
        } else |err| std.debug.print("could not delete the zone: {t}. If it exists, delete its records and then the zone:\n" ++
            "  gcloud dns record-sets list --zone={s} --project={s}\n" ++
            "  gcloud dns managed-zones delete {s} --project={s}\n", .{ err, zone, project, zone, project });
    };
    var created = try client.managedZonesCreate(.{ .project = project, .body = .{
        .name = zone,
        .dns_name = domain,
        .description = "A test of google-cloud-zig. It can be deleted.",
        .visibility = "private",
        .labels = .{ .entries = &.{ .{ .key = "keep", .value = "1" }, .{ .key = "drop", .value = "2" } } },
    } }, options);
    defer created.deinit();
    if (!std.mem.eql(u8, created.value.name, zone) or !std.mem.eql(u8, created.value.dns_name, domain)) return error.WrongName;
    if (!std.mem.eql(u8, created.value.visibility, "private")) return error.WrongVisibility;
    // A 64-bit number, which arrives as a string.
    if ((created.value.id orelse 0) == 0) return error.MissingId;

    std.debug.print("2. create two records\n", .{});
    for ([_][]const u8{ www, wildcard }) |name| {
        var record = try client.resourceRecordSetsCreate(.{ .project = project, .managed_zone = zone, .body = .{
            .name = name,
            .type = "A",
            .ttl = 300,
            .rrdatas = &.{ "192.0.2.1", "192.0.2.2" },
        } }, options);
        defer record.deinit();
        try expectRecord(record.value, name, 300, 2);
    }

    std.debug.print("3. read the one whose name holds a star\n", .{});
    var read = try client.resourceRecordSetsGet(.{ .project = project, .managed_zone = zone, .name = wildcard, .type = "A" }, options);
    defer read.deinit();
    try expectRecord(read.value, wildcard, 300, 2);

    std.debug.print("4. replace the other in one change\n", .{});
    var change = try client.changesCreate(.{ .project = project, .managed_zone = zone, .body = .{
        .deletions = &.{.{ .name = www, .type = "A", .ttl = 300, .rrdatas = &.{ "192.0.2.1", "192.0.2.2" } }},
        .additions = &.{.{ .name = www, .type = "A", .ttl = 60, .rrdatas = &.{"192.0.2.3"} }},
    } }, options);
    defer change.deinit();
    const changing: Settling = .init(io);
    while (true) {
        var now = try client.changesGet(.{ .project = project, .managed_zone = zone, .change_id = change.value.id }, options);
        defer now.deinit();
        if (std.mem.eql(u8, now.value.status, "done")) break;
        if (!try changing.pause()) return error.ChangeNotDone;
    }

    std.debug.print("5. list all records, two on a page\n", .{});
    // The zone has an SOA and an NS record of its own.
    var pager = client.resourceRecordSetsListPager(.{ .project = project, .managed_zone = zone, .max_results = 2 }, options);
    defer pager.deinit();
    var count: usize = 0;
    while (try pager.nextItem()) |record| {
        count += 1;
        if (std.mem.eql(u8, record.name, www)) try expectRecord(record.*, www, 60, 1);
    }
    if (count != 4) return error.WrongRecordCount;

    std.debug.print("6. patch the zone's description, and try to remove a label\n", .{});
    var patching = try client.managedZonesPatch(.{
        .project = project,
        .managed_zone = zone,
        .body = .{ .description = "Changed" },
        .clear = &.{"labels.drop"},
    }, options);
    defer patching.deinit();
    try finish(io, client, project, zone, patching.value.id, options);
    var patched = try client.managedZonesGet(.{ .project = project, .managed_zone = zone }, options);
    defer patched.deinit();
    const is_removed = patched.value.labels.get("drop") == null;
    std.debug.print("   description: \"{s}\", label removed: {}\n", .{ patched.value.description, is_removed });
    if (!std.mem.eql(u8, patched.value.description, "Changed")) return error.NotPatched;
    if (!std.mem.eql(u8, patched.value.labels.get("keep") orelse "", "1")) return error.WrongLabels;

    std.debug.print("7. replace the labels by writing the whole zone\n", .{});
    var whole = patched.value;
    whole.labels = .{ .entries = &.{.{ .key = "new", .value = "3" }} };
    var updating = try client.managedZonesUpdate(.{ .project = project, .managed_zone = zone, .body = whole }, options);
    defer updating.deinit();
    try finish(io, client, project, zone, updating.value.id, options);
    var updated = try client.managedZonesGet(.{ .project = project, .managed_zone = zone }, options);
    defer updated.deinit();
    std.debug.print("   labels:", .{});
    for (updated.value.labels.entries) |entry| std.debug.print(" {s}={s}", .{ entry.key, entry.value });
    std.debug.print("\n", .{});
    if (updated.value.labels.entries.len != 1 or updated.value.labels.get("new") == null) return error.WrongLabels;
    if (!std.mem.eql(u8, updated.value.description, "Changed")) return error.WrongDescription;

    std.debug.print("8. ask for a record that does not exist\n", .{});
    if (client.resourceRecordSetsGet(.{ .project = project, .managed_zone = zone, .name = www, .type = "AAAA" }, options)) |response| {
        var unexpected = response;
        unexpected.deinit();
        return error.UnexpectedRecord;
    } else |err| if (err != error.NotFound) return err;

    std.debug.print("9. delete the records and the zone\n", .{});
    try deleteAll(client, project, zone, options);
    zone_remains = false;
    if (client.managedZonesGet(.{ .project = project, .managed_zone = zone }, options)) |response| {
        var unexpected = response;
        unexpected.deinit();
        return error.StillExists;
    } else |err| if (err != error.NotFound) return err;
}

/// Waits until a change of the zone is done.
fn finish(io: std.Io, client: *Client, project: []const u8, zone: []const u8, operation: []const u8, options: gax.CallOptions) !void {
    const settling: Settling = .init(io);
    while (true) {
        var now = try client.managedZoneOperationsGet(.{ .project = project, .managed_zone = zone, .operation = operation }, options);
        defer now.deinit();
        if (std.ascii.eqlIgnoreCase(now.value.status, "done")) return;
        if (!try settling.pause()) return error.OperationNotDone;
    }
}

fn expectRecord(record: dns.ResourceRecordSet, name: []const u8, ttl: i32, addresses: usize) !void {
    if (!std.mem.eql(u8, record.name, name)) return error.WrongName;
    if (record.ttl != ttl) return error.WrongTtl;
    if (record.rrdatas.len != addresses) return error.WrongAddresses;
}

/// A zone can only be deleted once its own records, SOA and NS, are the only ones.
fn deleteAll(client: *Client, project: []const u8, zone: []const u8, options: gax.CallOptions) !void {
    var pager = client.resourceRecordSetsListPager(.{ .project = project, .managed_zone = zone }, options);
    defer pager.deinit();
    while (try pager.nextItem()) |record| {
        if (!std.mem.eql(u8, record.type, "A")) continue;
        var deleted = try client.resourceRecordSetsDelete(.{ .project = project, .managed_zone = zone, .name = record.name, .type = record.type }, options);
        deleted.deinit();
    }
    try client.managedZonesDelete(.{ .project = project, .managed_zone = zone }, options);
}
