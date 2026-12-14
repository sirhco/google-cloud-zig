const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const wkt = @import("google_cloud_wkt");
const fake = @import("fake_server");
const lossy = @import("lossy_allocator");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const gpa = testing.allocator;
const io = testing.io;

const Book = struct { title: []const u8 = "", pages: i32 = 0 };
const Progress = struct { percent: i32 = 0 };
const Request = struct { name: []const u8 = "" };

const create: gax.Method = .{
    .name = "CreateBook",
    .http_method = .POST,
    .bindings = &.{.{ .path = "/v1/books", .body = .all }},
    .timeout = .fromSeconds(60),
};
const get_operation: gax.Method = .{
    .name = "GetOperation",
    .http_method = .GET,
    .bindings = &.{.{ .path = "/v1/{name=operations/*}" }},
    .timeout = .fromSeconds(10),
    .retry = fast_retry,
};
const fast_retry: gax.RetryPolicy = .{
    .max_attempts = 5,
    .initial_backoff = .fromMilliseconds(1),
    .max_backoff = .fromMilliseconds(2),
    .retryable = &.{.unavailable},
};

const BookOperation = gax.Operation(Book, Progress, get_operation);
const EmptyOperation = gax.Operation(wkt.Empty, Progress, get_operation);

const fast: gax.WaitOptions = .{ .initial_interval = .fromMilliseconds(1), .max_interval = .fromMilliseconds(5) };

const running = "{\"name\":\"operations/a\",\"metadata\":{\"@type\":\"type.googleapis.com/a.Progress\",\"percent\":10}}";
const done = "{\"name\":\"operations/a\",\"metadata\":{\"@type\":\"type.googleapis.com/a.Progress\",\"percent\":100},\"done\":true," ++
    "\"response\":{\"@type\":\"type.googleapis.com/a.Book\",\"title\":\"Zig\",\"pages\":7}}";
const failed = "{\"name\":\"operations/a\",\"done\":true,\"error\":{\"code\":6,\"message\":\"it exists\"," ++
    "\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.ErrorInfo\",\"reason\":\"TAKEN\"}]}}";

/// A server that gives the replies in order and then repeats the last one.
const Fixture = struct {
    script: *Script,
    server: *fake.FakeServer,
    transport: gax.Transport,
    diagnostics: gax.Diagnostics,

    const Script = struct { mutex: Io.Mutex = .init, replies: []const fake.Reply, start: usize = 0 };

    fn init(replies: []const fake.Reply, retry: ?gax.RetryPolicy) !Fixture {
        const script = try gpa.create(Script);
        errdefer gpa.destroy(script);
        script.* = .{ .replies = replies };
        const server = try fake.FakeServer.create(gpa, io, script, handle);
        errdefer server.destroy();
        return .{
            .script = script,
            .server = server,
            .transport = try .init(.{
                .gpa = gpa,
                .io = io,
                .credentials = auth.anonymous,
                .endpoint = try server.url(""),
                .retry = retry,
            }, "https://unused.example.com"),
            .diagnostics = .init(gpa),
        };
    }

    fn deinit(f: *Fixture) void {
        f.diagnostics.deinit();
        f.transport.deinit();
        f.server.destroy();
        gpa.destroy(f.script);
    }

    /// Makes the server give "replies" from the next request on.
    fn replace(f: *Fixture, replies: []const fake.Reply) void {
        f.script.mutex.lockUncancelable(io);
        defer f.script.mutex.unlock(io);
        f.script.start = f.server.requestCount();
        f.script.replies = replies;
    }

    fn handle(context: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
        const script: *Script = @ptrCast(@alignCast(context));
        script.mutex.lockUncancelable(io);
        defer script.mutex.unlock(io);
        return script.replies[@min(index - script.start, script.replies.len - 1)];
    }

    fn start(f: *Fixture) !BookOperation {
        return .start(&f.transport, create, Request{ .name = "b" }, .{ .diagnostics = &f.diagnostics });
    }

    fn waitOptions(f: *Fixture) gax.WaitOptions {
        var options = fast;
        options.diagnostics = &f.diagnostics;
        return options;
    }
};

fn expectBook(operation: *BookOperation, options: gax.WaitOptions) !void {
    var book = try operation.wait(options);
    defer book.deinit();
    try testing.expectEqualStrings("Zig", book.value.title);
    try testing.expectEqual(7, book.value.pages);
}

test "wait checks until the operation is done and returns the typed result" {
    var f: Fixture = try .init(&.{
        .{ .body = running }, .{ .body = running }, .{ .body = running }, .{ .body = running },
        .{ .body = running }, .{ .body = running }, .{ .body = done },
    }, null);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    try testing.expectEqualStrings("operations/a", operation.name);
    try testing.expectEqual(10, operation.metadata.?.percent);

    try expectBook(&operation, fast);
    try testing.expectEqual(100, operation.metadata.?.percent);
    try testing.expectEqual(7, f.server.requestCount());
    const sent = f.server.request(1);
    try testing.expectEqual(.GET, sent.method);
    try testing.expectEqualStrings("/v1/operations/a?%24alt=json%3Benum-encoding%3Dint", sent.target);

    // Waiting again decodes another copy without asking the server.
    try expectBook(&operation, fast);
    try testing.expectEqual(7, f.server.requestCount());
}

test "an operation that is done when it starts needs no check" {
    var f: Fixture = try .init(&.{.{ .body = done }}, null);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    try testing.expect(try operation.poll(.{}));
    try expectBook(&operation, .{});
    try testing.expectEqual(1, f.server.requestCount());
}

test "an operation made from its name is checked at once" {
    var f: Fixture = try .init(&.{.{ .body = done }}, null);
    defer f.deinit();
    var name = "operations/a".*;
    var operation: BookOperation = try .fromName(&f.transport, &name);
    defer operation.deinit();
    // The name was copied.
    name[0] = 'x';
    try testing.expectEqual(null, operation.metadata);
    try testing.expectEqual(0, f.server.requestCount());
    // The default first pause would be a second.
    const before = Io.Clock.awake.now(io);
    try expectBook(&operation, .{});
    try testing.expect(before.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 900);
    try testing.expectEqual(1, f.server.requestCount());
}

test "a name that does not fit the address is error.InvalidRequest" {
    var f: Fixture = try .init(&.{.{ .body = done }}, null);
    defer f.deinit();
    var operation: BookOperation = try .fromName(&f.transport, "books/a");
    defer operation.deinit();
    try testing.expectError(error.InvalidRequest, operation.wait(fast));
    try testing.expectEqual(0, f.server.requestCount());
}

test "the result outlives the operation and the transport" {
    var f: Fixture = try .init(&.{.{ .body = done }}, null);
    var book = book: {
        defer f.deinit();
        var operation = try f.start();
        defer operation.deinit();
        break :book try operation.wait(fast);
    };
    defer book.deinit();
    try testing.expectEqualStrings("Zig", book.value.title);
}

test "an operation without a result waits for nothing" {
    for ([_][]const u8{
        "{\"name\":\"operations/a\",\"done\":true}",
        "{\"name\":\"operations/a\",\"done\":true,\"response\":{\"@type\":\"type.googleapis.com/google.protobuf.Empty\",\"value\":{}}}",
    }) |body| {
        var f: Fixture = try .init(&.{ .{ .body = running }, .{ .body = body } }, null);
        defer f.deinit();
        var operation: EmptyOperation = try .start(&f.transport, create, Request{}, .{});
        defer operation.deinit();
        const result: void = try operation.wait(fast);
        _ = result;
        // No metadata came with the last reply.
        try testing.expectEqual(null, operation.metadata);
    }
}

test "free-form metadata and results are read from their value member" {
    const prefix = "{\"@type\":\"type.googleapis.com/google.protobuf.Struct\",\"value\":";
    var f: Fixture = try .init(&.{.{ .body = "{\"name\":\"operations/a\",\"done\":true,\"metadata\":" ++ prefix ++ "{\"step\":2}}," ++
        "\"response\":" ++ prefix ++ "{\"title\":\"Zig\"}}}" }}, null);
    defer f.deinit();
    var operation: gax.Operation(wkt.Struct, wkt.Struct, get_operation) = try .fromName(&f.transport, "operations/a");
    defer operation.deinit();
    var result = try operation.wait(f.waitOptions());
    defer result.deinit();
    try testing.expectEqual(2, operation.metadata.?.get("step").?.number);
    try testing.expectEqualStrings("Zig", result.value.get("title").?.string);
}

test "metadata of an unspecified type is kept as it is" {
    var f: Fixture = try .init(&.{.{ .body = running }}, null);
    defer f.deinit();
    var operation: gax.Operation(Book, wkt.Any, get_operation) = try .start(&f.transport, create, Request{ .name = "b" }, .{});
    defer operation.deinit();
    const progress = try wkt.json.decodeAny(Progress, operation.state.?.arena.allocator(), operation.metadata.?);
    try testing.expectEqual(10, progress.percent);
}

test "poll checks once and keeps the latest metadata" {
    var f: Fixture = try .init(&.{
        .{ .body = running },
        .{ .body = "{\"name\":\"operations/other\",\"metadata\":{\"percent\":50}}" },
        .{ .body = done },
    }, null);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    try testing.expect(!try operation.poll(.{}));
    try testing.expectEqual(50, operation.metadata.?.percent);
    // Later replies do not change the name.
    try testing.expectEqualStrings("operations/a", operation.name);
    try testing.expect(try operation.poll(.{}));
    try testing.expectEqual(100, operation.metadata.?.percent);
    try testing.expectEqual(3, f.server.requestCount());
}

test "a failed operation gives the error for its code" {
    var f: Fixture = try .init(&.{ .{ .body = running }, .{ .body = failed } }, null);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    try testing.expectError(error.AlreadyExists, operation.wait(f.waitOptions()));
    try testing.expectEqualStrings("it exists", f.diagnostics.message);
    try testing.expectEqual(1, f.diagnostics.details.len);
    try testing.expect(std.mem.find(u8, f.diagnostics.details[0].json, "TAKEN") != null);
    try testing.expectEqual(200, f.diagnostics.http_status);

    // The second time there is no check, so there is no HTTP status.
    try testing.expect(try operation.poll(.{}));
    try testing.expectError(error.AlreadyExists, operation.wait(f.waitOptions()));
    try testing.expectEqualStrings("it exists", f.diagnostics.message);
    try testing.expectEqual(null, f.diagnostics.http_status);
    try testing.expectEqual(2, f.server.requestCount());
}

test "a failed operation with an unknown code is error.Unknown" {
    var f: Fixture = try .init(&.{.{ .body = "{\"done\":true,\"error\":{\"code\":99}}" }}, null);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    try testing.expectError(error.Unknown, operation.wait(fast));
}

test "replies that break the protocol are error.InvalidResponse" {
    // The operation says it is done, but its result is unusable.
    for ([_][]const u8{
        "{\"name\":\"operations/a\",\"done\":true}",
        "{\"name\":\"operations/a\",\"done\":true,\"response\":{\"pages\":\"many\"}}",
    }) |body| {
        var f: Fixture = try .init(&.{ .{ .body = running }, .{ .body = body } }, null);
        defer f.deinit();
        var operation = try f.start();
        defer operation.deinit();
        try testing.expect(try operation.poll(.{}));
        try testing.expectError(error.InvalidResponse, operation.wait(f.waitOptions()));
        try testing.expect(f.diagnostics.message.len > 0);
    }
    // The check itself is unusable, so the old state stays.
    for ([_][]const u8{ "[]", "{\"done\":true,\"metadata\":{\"percent\":\"half\"}}" }) |body| {
        var f: Fixture = try .init(&.{ .{ .body = running }, .{ .body = body } }, null);
        defer f.deinit();
        var operation = try f.start();
        defer operation.deinit();
        try testing.expectError(error.InvalidResponse, operation.poll(.{ .diagnostics = &f.diagnostics }));
        try testing.expect(f.diagnostics.message.len > 0);
        try testing.expectError(error.InvalidResponse, operation.wait(fast));
        try testing.expectEqual(10, operation.metadata.?.percent);
    }
    // A running operation without a name could never be checked.
    var f: Fixture = try .init(&.{.{ .body = "{}" }}, null);
    defer f.deinit();
    try testing.expectError(error.InvalidResponse, f.start());
    try testing.expectEqualStrings("the started operation has no name", f.diagnostics.message);
}

test "a time limit stops the wait but not the operation" {
    var f: Fixture = try .init(&.{.{ .body = running }}, null);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    var options = f.waitOptions();
    options.timeout = .fromMilliseconds(200);
    const before = Io.Clock.awake.now(io);
    try testing.expectError(error.DeadlineExceeded, operation.wait(options));
    const elapsed = before.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
    try testing.expect(elapsed >= 200 and elapsed < 2000);

    // An interval longer than the limit is cut short.
    options.initial_interval = .fromSeconds(20);
    options.max_interval = .fromSeconds(20);
    const again = Io.Clock.awake.now(io);
    try testing.expectError(error.DeadlineExceeded, operation.wait(options));
    try testing.expect(again.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 2000);
    try testing.expectEqualStrings("the operation is still running", f.diagnostics.message);

    f.replace(&.{.{ .body = done }});
    try expectBook(&operation, fast);
}

test "a time limit also stops a check that is never answered" {
    var f: Fixture = try .init(&.{ .{ .body = running }, .{ .hang = true } }, null);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    var options = fast;
    options.timeout = .fromMilliseconds(200);
    const before = Io.Clock.awake.now(io);
    try testing.expectError(error.DeadlineExceeded, operation.wait(options));
    try testing.expect(before.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 2000);
    f.replace(&.{.{ .body = done }});
    try expectBook(&operation, fast);
}

test "the client's time limit applies to each check" {
    var f: Fixture = try .init(&.{ .{ .body = running }, .{ .hang = true } }, null);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    f.transport.timeout = .fromMilliseconds(200);
    const before = Io.Clock.awake.now(io);
    try testing.expectError(error.DeadlineExceeded, operation.wait(fast));
    try testing.expect(before.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 2000);
}

test "a check that keeps failing ends the wait but not the operation" {
    var f: Fixture = try .init(&.{ .{ .body = running }, .{ .status = .service_unavailable }, .{ .body = done } }, gax.RetryPolicy.none);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    try testing.expectError(error.Unavailable, operation.wait(fast));
    try testing.expectEqual(2, f.server.requestCount());
    try expectBook(&operation, fast);
}

test "a check is retried by the method's policy" {
    var f: Fixture = try .init(&.{ .{ .body = running }, .{ .status = .service_unavailable }, .{ .body = done } }, null);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    try expectBook(&operation, fast);
    try testing.expectEqual(3, f.server.requestCount());
}

fn waitForBook(operation: *BookOperation, options: gax.WaitOptions) gax.Error!void {
    var book = try operation.wait(options);
    book.deinit();
}

test "cancelling the task stops the wait" {
    const cases = [_]struct { reply: fake.Reply, options: gax.WaitOptions }{
        // Between checks.
        .{ .reply = .{ .body = running }, .options = .{ .initial_interval = .fromSeconds(20) } },
        // During a check.
        .{ .reply = .{ .hang = true }, .options = fast },
    };
    for (cases) |case| {
        var f: Fixture = try .init(&.{ .{ .body = running }, case.reply }, null);
        defer f.deinit();
        var operation = try f.start();
        defer operation.deinit();
        var task = try io.concurrent(waitForBook, .{ &operation, case.options });
        try io.sleep(.fromMilliseconds(100), .awake);
        const before = Io.Clock.awake.now(io);
        try testing.expectError(error.Canceled, task.cancel(io));
        try testing.expect(before.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 2000);
        f.replace(&.{.{ .body = done }});
        try expectBook(&operation, fast);
    }
}

test "a wait can be cancelled at any moment when the allocator loses cancellations" {
    const Server = struct {
        /// Some checks succeed only when they are retried.
        fn handle(_: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
            if (index % 4 == 2) return .{
                .status = .service_unavailable,
                .body = "{\"error\":{\"message\":\"busy\",\"status\":\"UNAVAILABLE\",\"details\":[{\"@type\":\"a\"}]}}",
            };
            return .{ .body = running };
        }
    };
    const server = try fake.FakeServer.create(gpa, io, null, Server.handle);
    defer server.destroy();
    var threaded: Io.Threaded = .init(lossy.allocator, .{});
    defer threaded.deinit();
    const lossy_io = threaded.io();
    var transport: gax.Transport = try .init(.{
        .gpa = lossy.allocator,
        .io = lossy_io,
        .credentials = auth.anonymous,
        .endpoint = try server.url(""),
    }, "https://unused.example.com");
    defer transport.deinit();

    for (0..20) |i| {
        var diagnostics: gax.Diagnostics = .init(lossy.allocator);
        defer diagnostics.deinit();
        var operation: BookOperation = try .fromName(&transport, "operations/a");
        defer operation.deinit();
        // A lost cancellation ends as error.DeadlineExceeded.
        var task = try lossy_io.concurrent(waitForBook, .{ &operation, gax.WaitOptions{
            .timeout = .fromSeconds(10),
            .initial_interval = .fromMilliseconds(1),
            .max_interval = .fromMilliseconds(1),
            .diagnostics = &diagnostics,
        } });
        try io.sleep(.fromMilliseconds(@intCast(250 + 13 * i)), .awake);
        const before = Io.Clock.awake.now(io);
        try testing.expectError(error.Canceled, task.cancel(lossy_io));
        try testing.expect(before.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 2000);
    }
}
