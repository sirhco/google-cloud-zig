//! Exercises the real Pub/Sub API:
//! zig build test-live-pubsub -Dproject=<id>
//!
//! It creates a topic and a subscription, sends three small messages through
//! them, and deletes both again. The project needs the Pub/Sub API enabled, and
//! you need permission to create, use and delete topics and subscriptions, such
//! as the role roles/pubsub.editor.

const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const pubsub = @import("google_pubsub_v1");
const wkt = @import("google_cloud_wkt");
const Settling = @import("support/Settling.zig");

pub const Clients = struct {
    publisher: pubsub.Publisher,
    subscriber: pubsub.Subscriber,
    schemas: pubsub.SchemaService,

    pub fn init(options: gax.ClientOptions) !Clients {
        var publisher: pubsub.Publisher = try .init(options);
        errdefer publisher.deinit();
        var subscriber: pubsub.Subscriber = try .init(options);
        errdefer subscriber.deinit();
        return .{ .publisher = publisher, .subscriber = subscriber, .schemas = try .init(options) };
    }

    pub fn deinit(clients: *Clients) void {
        clients.publisher.deinit();
        clients.subscriber.deinit();
        clients.schemas.deinit();
    }
};

/// The second is not UTF-8, so it shows whether data survives as bytes.
const contents = [_][]const u8{ "hello from google-cloud-zig", "\x00\xff\xfe", "{\"three\": 3}" };

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2 or args[1].len == 0) {
        std.debug.print("usage: zig build test-live-pubsub -Dproject=<Google Cloud project ID>\n", .{});
        return 2;
    }

    var auth_diagnostics: auth.Diagnostics = .{};
    var adc = auth.ApplicationDefault.init(init.gpa, init.io, init.environ_map, .{ .diagnostics = &auth_diagnostics }) catch |err| {
        std.debug.print("credentials: {t}: {s}\n", .{ err, auth_diagnostics.message() });
        return 1;
    };
    defer adc.deinit();
    var clients = try Clients.init(.{ .gpa = init.gpa, .io = init.io, .credentials = adc.credentials() });
    defer clients.deinit();

    var diagnostics: gax.Diagnostics = .init(init.gpa);
    defer diagnostics.deinit();
    run(init.arena.allocator(), init.io, &clients, args[1], &diagnostics) catch |err| {
        std.debug.print("FAILED: {t}: {s}\n", .{ err, diagnostics.message });
        return 1;
    };
    std.debug.print("live test passed\n", .{});
    return 0;
}

pub fn run(arena: std.mem.Allocator, io: std.Io, clients: *Clients, project: []const u8, diagnostics: *gax.Diagnostics) !void {
    const options: gax.CallOptions = .{ .diagnostics = diagnostics };
    const publisher = &clients.publisher;
    const subscriber = &clients.subscriber;
    var random: [8]u8 = undefined;
    io.random(&random);
    const id = try std.fmt.allocPrint(arena, "zig-live-{x:0>16}", .{std.mem.readInt(u64, &random, .little)});
    const topic = try std.fmt.allocPrint(arena, "projects/{s}/topics/{s}", .{ project, id });
    const subscription = try std.fmt.allocPrint(arena, "projects/{s}/subscriptions/{s}", .{ project, id });

    std.debug.print("1. check a schema, without creating it\n", .{});
    const parent = try std.fmt.allocPrint(arena, "projects/{s}", .{project});
    var valid = try clients.schemas.validateSchema(.{ .parent = parent, .schema = .{
        .type = .avro,
        .definition = "{\"type\":\"record\",\"name\":\"R\",\"fields\":[{\"name\":\"text\",\"type\":\"string\"}]}",
    } }, options);
    valid.deinit();

    std.debug.print("2. create {s}\n", .{topic});
    // Registered first, because a create that fails here may still succeed on
    // the server.
    var topic_remains = true;
    defer if (topic_remains) {
        if (publisher.deleteTopic(.{ .topic = topic }, .{})) {
            std.debug.print("deleted the topic\n", .{});
        } else |err| std.debug.print("could not delete the topic: {t}. If it exists, remove it with:\n" ++
            "  gcloud pubsub topics delete {s} --project={s}\n", .{ err, id, project });
    };
    var created = createTopic(publisher, topic, options) catch |err| switch (err) {
        // The first attempt worked, but its reply was lost.
        error.AlreadyExists => try publisher.getTopic(.{ .topic = topic }, options),
        else => |e| return e,
    };
    defer created.deinit();
    if (!std.mem.endsWith(u8, created.value.name, id)) return error.WrongName;

    std.debug.print("3. update its labels\n", .{});
    var updated = try publisher.updateTopic(.{
        .topic = .{ .name = topic, .labels = .{ .entries = &.{.{ .key = "purpose", .value = "updated" }} } },
        .update_mask = .{ .paths = &.{"labels"} },
    }, options);
    defer updated.deinit();
    if (!std.mem.eql(u8, updated.value.labels.get("purpose") orelse "", "updated")) return error.WrongLabel;

    std.debug.print("4. create {s}\n", .{subscription});
    var subscription_remains = true;
    defer if (subscription_remains) {
        if (subscriber.deleteSubscription(.{ .subscription = subscription }, .{})) {
            std.debug.print("deleted the subscription\n", .{});
        } else |err| std.debug.print("could not delete the subscription: {t}. If it exists, remove it with:\n" ++
            "  gcloud pubsub subscriptions delete {s} --project={s}\n", .{ err, id, project });
    };
    const subscribing: Settling = .init(io);
    while (true) {
        var subscribed = subscriber.createSubscription(.{ .name = subscription, .topic = topic, .ack_deadline_seconds = 60 }, options) catch |err| switch (err) {
            error.AlreadyExists => break,
            // The new topic may not be known everywhere yet.
            error.NotFound => if (try subscribing.pause()) continue else return err,
            else => |e| return e,
        };
        defer subscribed.deinit();
        if (!std.mem.endsWith(u8, subscribed.value.topic, id)) return error.WrongTopic;
        break;
    }

    std.debug.print("5. publish {d} messages\n", .{contents.len});
    var messages: [contents.len]pubsub.PubsubMessage = undefined;
    for (&messages, contents, [_][]const u8{ "0", "1", "2" }) |*message, data, index| {
        const entries = try arena.alloc(wkt.Map([]const u8).Entry, 1);
        entries[0] = .{ .key = "index", .value = index };
        message.* = .{ .data = data, .attributes = .{ .entries = entries } };
    }
    var published = try publisher.publish(.{ .topic = topic, .messages = &messages }, options);
    defer published.deinit();
    if (published.value.message_ids.len != contents.len) return error.WrongMessageCount;

    std.debug.print("6. pull and acknowledge them\n", .{});
    var seen: [contents.len]bool = @splat(false);
    const delivery: Settling = .init(io);
    while (std.mem.findScalar(bool, &seen, false) != null) {
        if (try receive(arena, subscriber, subscription, &seen, options) == 0 and !try delivery.pause()) return error.MissingMessage;
    }

    std.debug.print("7. detach the subscription from the topic\n", .{});
    var detached = try publisher.detachSubscription(.{ .subscription = subscription }, options);
    detached.deinit();
    const detaching: Settling = .init(io);
    while (true) {
        var read = try subscriber.getSubscription(.{ .subscription = subscription }, options);
        defer read.deinit();
        if (read.value.detached) break;
        if (!try detaching.pause()) return error.StillAttached;
    }

    std.debug.print("8. delete the subscription and the topic\n", .{});
    // Both retry by default, and a retry finds nothing if the first attempt
    // worked but its reply was lost.
    subscriber.deleteSubscription(.{ .subscription = subscription }, options) catch |err| if (err != error.NotFound) return err;
    subscription_remains = false;
    publisher.deleteTopic(.{ .topic = topic }, options) catch |err| if (err != error.NotFound) return err;
    topic_remains = false;
}

fn createTopic(publisher: *pubsub.Publisher, topic: []const u8, options: gax.CallOptions) !gax.Response(pubsub.Topic) {
    return publisher.createTopic(.{
        .name = topic,
        .labels = .{ .entries = &.{.{ .key = "purpose", .value = "live-test" }} },
    }, options);
}

/// Pulls once, checks and acknowledges what arrives, and returns how many
/// messages that was. Pub/Sub may deliver a message more than once.
fn receive(
    arena: std.mem.Allocator,
    subscriber: *pubsub.Subscriber,
    subscription: []const u8,
    seen: *[contents.len]bool,
    options: gax.CallOptions,
) !usize {
    // The server waits for a message, for longer than this if there is none.
    const pull_options: gax.CallOptions = .{ .timeout = .fromSeconds(15), .diagnostics = options.diagnostics };
    var pulled = subscriber.pull(.{ .subscription = subscription, .max_messages = 10 }, pull_options) catch |err| switch (err) {
        error.DeadlineExceeded => return 0,
        else => |e| return e,
    };
    defer pulled.deinit();
    const received = pulled.value.received_messages;
    if (received.len == 0) return 0;

    const ack_ids = try arena.alloc([]const u8, received.len);
    for (ack_ids, received) |*ack_id, item| {
        ack_id.* = item.ack_id;
        const message = item.message orelse return error.MissingMessage;
        const index = try std.fmt.parseInt(usize, message.attributes.get("index") orelse return error.MissingAttribute, 10);
        if (index >= contents.len or !std.mem.eql(u8, message.data, contents[index])) return error.WrongData;
        if (message.message_id.len == 0 or message.publish_time == null) return error.MissingMetadata;
        std.debug.print("   message {d}: {d} bytes\n", .{ index, message.data.len });
        seen[index] = true;
    }
    try subscriber.modifyAckDeadline(.{ .subscription = subscription, .ack_ids = ack_ids, .ack_deadline_seconds = 120 }, options);
    try subscriber.acknowledge(.{ .subscription = subscription, .ack_ids = ack_ids }, options);
    return received.len;
}
