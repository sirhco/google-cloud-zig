//! Exercises the real Compute Engine API:
//! zig build test-live-compute -Dproject=<id> [-Dlocation=<zone>]
//!
//! It creates a network without subnets, a disabled firewall rule in it, and a
//! 10 GB disk that no machine uses, and deletes them again. Nothing can connect
//! to anything, and the disk costs a fraction of a cent. You need permission to
//! change networks, firewall rules and disks, such as the role
//! roles/compute.admin.

const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const compute = @import("google_cloud_compute_v1");

pub const Clients = struct {
    networks: compute.Networks,
    firewalls: compute.Firewalls,
    disks: compute.Disks,
    global_operations: compute.GlobalOperations,
    zone_operations: compute.ZoneOperations,
};

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or args[1].len == 0 or args[2].len == 0) {
        std.debug.print("usage: zig build test-live-compute -Dproject=<Google Cloud project ID> [-Dlocation=<zone>]\n", .{});
        return 2;
    }

    var auth_diagnostics: auth.Diagnostics = .{};
    var adc = auth.ApplicationDefault.init(init.gpa, init.io, init.environ_map, .{ .diagnostics = &auth_diagnostics }) catch |err| {
        std.debug.print("credentials: {t}: {s}\n", .{ err, auth_diagnostics.message() });
        return 1;
    };
    defer adc.deinit();
    const client_options: gax.ClientOptions = .{ .gpa = init.gpa, .io = init.io, .credentials = adc.credentials() };
    var clients: Clients = undefined;
    clients.networks = try .init(client_options);
    defer clients.networks.deinit();
    clients.firewalls = try .init(client_options);
    defer clients.firewalls.deinit();
    clients.disks = try .init(client_options);
    defer clients.disks.deinit();
    clients.global_operations = try .init(client_options);
    defer clients.global_operations.deinit();
    clients.zone_operations = try .init(client_options);
    defer clients.zone_operations.deinit();

    var diagnostics: gax.Diagnostics = .init(init.gpa);
    defer diagnostics.deinit();
    run(init.arena.allocator(), init.io, &clients, args[1], args[2], &diagnostics) catch |err| {
        std.debug.print("FAILED: {t}: {s}\n", .{ err, diagnostics.message });
        return 1;
    };
    std.debug.print("live test passed\n", .{});
    return 0;
}

pub fn run(arena: std.mem.Allocator, io: std.Io, clients: *Clients, project: []const u8, zone: []const u8, diagnostics: *gax.Diagnostics) !void {
    const options: gax.CallOptions = .{ .diagnostics = diagnostics };
    var random: [8]u8 = undefined;
    io.random(&random);
    const name = try std.fmt.allocPrint(arena, "zig-live-{x:0>16}", .{std.mem.readInt(u64, &random, .little)});
    const network_path = try std.fmt.allocPrint(arena, "projects/{s}/global/networks/{s}", .{ project, name });

    std.debug.print("1. create the network {s}, without subnets\n", .{name});
    // Registered first, because a create that fails here may still succeed on
    // the server. Deleted last, after what is in it.
    var network_remains = true;
    defer if (network_remains) {
        if (deleteNetwork(clients, project, name, .{})) {
            std.debug.print("deleted the network\n", .{});
        } else |err| std.debug.print("could not delete the network: {t}. If it exists, delete it with\n" ++
            "  gcloud compute networks delete {s} --project={s}\n", .{ err, name, project });
    };
    {
        var inserting = try clients.networks.insert(.{ .project = project, .network_resource = .{
            .name = name,
            .description = "A test of google-cloud-zig. It can be deleted.",
            .auto_create_subnetworks = false,
        } }, options);
        defer inserting.deinit();
        try waitGlobal(clients, project, inserting.value, options);
    }
    {
        var network = try clients.networks.get(.{ .project = project, .network = name }, options);
        defer network.deinit();
        if (!std.mem.eql(u8, network.value.name orelse "", name)) return error.WrongName;
        if (network.value.auto_create_subnetworks orelse true) return error.WrongMode;
        // A 64-bit number, which arrives as a string.
        if ((network.value.id orelse 0) == 0) return error.MissingId;
    }

    std.debug.print("2. add a disabled firewall rule to it\n", .{});
    var firewall_remains = true;
    defer if (firewall_remains) {
        if (deleteFirewall(clients, project, name, .{})) {
            std.debug.print("deleted the firewall rule\n", .{});
        } else |err| std.debug.print("could not delete the firewall rule: {t}. If it exists, delete it with\n" ++
            "  gcloud compute firewall-rules delete {s} --project={s}\n", .{ err, name, project });
    };
    {
        var inserting = try clients.firewalls.insert(.{
            .project = project,
            .firewall_resource = .{
                .name = name,
                .network = network_path,
                .direction = "INGRESS",
                .disabled = true,
                .priority = 1000,
                // Addresses reserved for documentation.
                .source_ranges = &.{"192.0.2.0/24"},
                .allowed = &.{
                    .{ .I_p_protocol = "tcp", .ports = &.{ "22", "8000-8001" } },
                    .{ .I_p_protocol = "icmp" },
                },
            },
        }, options);
        defer inserting.deinit();
        try waitGlobal(clients, project, inserting.value, options);
    }
    {
        var firewall = try clients.firewalls.get(.{ .project = project, .firewall = name }, options);
        defer firewall.deinit();
        const allowed = firewall.value.allowed;
        if (allowed.len != 2) return error.WrongRules;
        // Named IPProtocol in JSON.
        if (!std.mem.eql(u8, allowed[0].I_p_protocol orelse "", "tcp")) return error.WrongProtocol;
        if (allowed[0].ports.len != 2 or !std.mem.eql(u8, allowed[0].ports[1], "8000-8001")) return error.WrongPorts;
        if (!(firewall.value.disabled orelse false)) return error.NotDisabled;
        if (!std.mem.endsWith(u8, firewall.value.network orelse "", network_path)) return error.WrongNetwork;
    }

    std.debug.print("3. find it with a filter\n", .{});
    {
        const filter = try std.fmt.allocPrint(arena, "name = \"{s}\"", .{name});
        var pager = clients.firewalls.listPager(.{ .project = project, .filter = filter, .max_results = 1 }, options);
        defer pager.deinit();
        var count: usize = 0;
        while (try pager.nextItem()) |firewall| {
            count += 1;
            if (!std.mem.eql(u8, firewall.name orelse "", name)) return error.WrongName;
        }
        if (count != 1) return error.NotListed;
    }

    std.debug.print("4. patch its description and source addresses\n", .{});
    {
        var patching = try clients.firewalls.patch(.{ .project = project, .firewall = name, .firewall_resource = .{
            .description = "Changed",
            .source_ranges = &.{ "192.0.2.0/25", "198.51.100.0/24" },
        } }, options);
        defer patching.deinit();
        try waitGlobal(clients, project, patching.value, options);
        var firewall = try clients.firewalls.get(.{ .project = project, .firewall = name }, options);
        defer firewall.deinit();
        if (!std.mem.eql(u8, firewall.value.description orelse "", "Changed")) return error.NotPatched;
        if (firewall.value.source_ranges.len != 2) return error.NotPatched;
        if (firewall.value.allowed.len != 2) return error.RulesLost;
    }

    std.debug.print("5. create a 10 GB disk in {s}\n", .{zone});
    var disk_remains = true;
    defer if (disk_remains) {
        if (deleteDisk(clients, project, zone, name, .{})) {
            std.debug.print("deleted the disk\n", .{});
        } else |err| std.debug.print("could not delete the disk: {t}. If it exists, delete it with\n" ++
            "  gcloud compute disks delete {s} --zone={s} --project={s}\n", .{ err, name, zone, project });
    };
    {
        const disk_type = try std.fmt.allocPrint(arena, "projects/{s}/zones/{s}/diskTypes/pd-standard", .{ project, zone });
        var inserting = try clients.disks.insert(.{ .project = project, .zone = zone, .disk_resource = .{
            .name = name,
            .size_gb = 10,
            .type = disk_type,
            .labels = .{ .entries = &.{.{ .key = "created-by", .value = "zig-live-test" }} },
        } }, options);
        defer inserting.deinit();
        try waitZone(clients, project, zone, inserting.value, options);
    }

    std.debug.print("6. change its labels, which needs their fingerprint\n", .{});
    {
        var disk = try clients.disks.get(.{ .project = project, .zone = zone, .disk = name }, options);
        defer disk.deinit();
        if ((disk.value.size_gb orelse 0) != 10) return error.WrongSize;
        var labelling = try clients.disks.setLabels(.{ .project = project, .zone = zone, .resource = name, .zone_set_labels_request_resource = .{
            .label_fingerprint = disk.value.label_fingerprint orelse return error.NoFingerprint,
            .labels = .{ .entries = &.{ .{ .key = "created-by", .value = "zig-live-test" }, .{ .key = "step", .value = "6" } } },
        } }, options);
        defer labelling.deinit();
        try waitZone(clients, project, zone, labelling.value, options);
    }

    std.debug.print("7. find it in the list of disks in every zone\n", .{});
    {
        const filter = try std.fmt.allocPrint(arena, "name = \"{s}\"", .{name});
        var list = try clients.disks.aggregatedList(.{ .project = project, .filter = filter }, options);
        defer list.deinit();
        // A map from "zones/<zone>" to the disks there.
        const key = try std.fmt.allocPrint(arena, "zones/{s}", .{zone});
        const scoped = list.value.items.get(key) orelse return error.ZoneMissing;
        if (scoped.disks.len != 1) return error.NotListed;
        const labels = scoped.disks[0].labels;
        std.debug.print("   {d} zones and regions listed\n", .{list.value.items.entries.len});
        if (labels.entries.len != 2 or !std.mem.eql(u8, labels.get("step") orelse "", "6")) return error.WrongLabels;
    }

    std.debug.print("8. ask for a disk that does not exist\n", .{});
    const missing = try std.fmt.allocPrint(arena, "{s}-missing", .{name});
    if (clients.disks.get(.{ .project = project, .zone = zone, .disk = missing }, options)) |response| {
        var unexpected = response;
        unexpected.deinit();
        return error.UnexpectedDisk;
    } else |err| if (err != error.NotFound) return err;

    std.debug.print("9. delete the disk, the firewall rule and the network\n", .{});
    try deleteDisk(clients, project, zone, name, options);
    disk_remains = false;
    try deleteFirewall(clients, project, name, options);
    firewall_remains = false;
    try deleteNetwork(clients, project, name, options);
    network_remains = false;
    if (clients.networks.get(.{ .project = project, .network = name }, options)) |response| {
        var unexpected = response;
        unexpected.deinit();
        return error.StillExists;
    } else |err| if (err != error.NotFound) return err;
}

/// Waits until a global operation is done, and fails if it failed.
fn waitGlobal(clients: *Clients, project: []const u8, started: compute.Operation, options: gax.CallOptions) !void {
    var operation = started;
    var latest: ?gax.Response(compute.Operation) = null;
    defer if (latest) |*response| response.deinit();
    // Each wait returns when the operation is done, or after about two minutes.
    for (0..10) |_| {
        if (operation.status == .done) return check(operation);
        std.debug.print("   operation {s} is {s} ({d}%), waiting\n", .{ operation.name orelse "?", statusName(operation.status), operation.progress orelse 0 });
        const next = try clients.global_operations.wait(.{ .project = project, .operation = operation.name orelse return error.NoName }, options);
        if (latest) |*response| response.deinit();
        latest = next;
        operation = next.value;
    }
    if (operation.status == .done) return check(operation);
    std.debug.print("   operation {s} is still {s} ({d}%)\n", .{ operation.name orelse "?", statusName(operation.status), operation.progress orelse 0 });
    return error.OperationNotDone;
}

/// Waits until an operation in a zone is done, and fails if it failed.
fn waitZone(clients: *Clients, project: []const u8, zone: []const u8, started: compute.Operation, options: gax.CallOptions) !void {
    var operation = started;
    var latest: ?gax.Response(compute.Operation) = null;
    defer if (latest) |*response| response.deinit();
    for (0..10) |_| {
        if (operation.status == .done) return check(operation);
        std.debug.print("   operation {s} is {s} ({d}%), waiting\n", .{ operation.name orelse "?", statusName(operation.status), operation.progress orelse 0 });
        const next = try clients.zone_operations.wait(.{ .project = project, .zone = zone, .operation = operation.name orelse return error.NoName }, options);
        if (latest) |*response| response.deinit();
        latest = next;
        operation = next.value;
    }
    if (operation.status == .done) return check(operation);
    std.debug.print("   operation {s} is still {s} ({d}%)\n", .{ operation.name orelse "?", statusName(operation.status), operation.progress orelse 0 });
    return error.OperationNotDone;
}

fn check(operation: compute.Operation) !void {
    const failure = operation.@"error" orelse return;
    for (failure.errors) |item| std.debug.print("   operation failed: {s}: {s}\n", .{ item.code orelse "", item.message orelse "" });
    return error.OperationFailed;
}

fn deleteDisk(clients: *Clients, project: []const u8, zone: []const u8, name: []const u8, options: gax.CallOptions) !void {
    var deleting = try clients.disks.delete(.{ .project = project, .zone = zone, .disk = name }, options);
    defer deleting.deinit();
    try waitZone(clients, project, zone, deleting.value, options);
}

fn deleteFirewall(clients: *Clients, project: []const u8, name: []const u8, options: gax.CallOptions) !void {
    var deleting = try clients.firewalls.delete(.{ .project = project, .firewall = name }, options);
    defer deleting.deinit();
    try waitGlobal(clients, project, deleting.value, options);
}

fn deleteNetwork(clients: *Clients, project: []const u8, name: []const u8, options: gax.CallOptions) !void {
    var deleting = try clients.networks.delete(.{ .project = project, .network = name }, options);
    defer deleting.deinit();
    try waitGlobal(clients, project, deleting.value, options);
}

fn statusName(status: ?compute.Operation.Status) []const u8 {
    const value = status orelse return "unset";
    return std.enums.tagName(compute.Operation.Status, value) orelse "unknown";
}
