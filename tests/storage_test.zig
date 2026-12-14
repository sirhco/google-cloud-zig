const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const storage = @import("google_cloud_storage");
const fake = @import("fake_server");
const lossy = @import("lossy_allocator");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const gpa = testing.allocator;
const io = testing.io;

const piece = 256 * 1024;
const fast: gax.RetryPolicy = .{
    .max_attempts = 3,
    .initial_backoff = .fromMilliseconds(1),
    .max_backoff = .fromMilliseconds(2),
    .retryable = &.{ .unavailable, .resource_exhausted, .internal, .deadline_exceeded },
};

const Token = struct {
    fn credentials(token: *const Token) auth.Credentials {
        return .{ .context = @constCast(token), .vtable = &.{ .getHeaders = getHeaders } };
    }

    fn getHeaders(_: *anyopaque, arena: Allocator, _: ?*auth.Diagnostics) auth.Error![]const std.http.Header {
        return arena.dupe(std.http.Header, &.{.{ .name = "authorization", .value = "Bearer t" }});
    }
};

/// A server that gives one reply after another.
const Fixture = struct {
    script: *Script,
    server: *fake.FakeServer,
    client: storage.Client,
    diagnostics: gax.Diagnostics,

    const Script = struct { replies: []const fake.Reply, server: *fake.FakeServer = undefined };

    fn init(replies: []const fake.Reply) !Fixture {
        fillLarge();
        const script = try gpa.create(Script);
        errdefer gpa.destroy(script);
        script.* = .{ .replies = replies };
        const server = try fake.FakeServer.create(gpa, io, script, handle);
        errdefer server.destroy();
        script.server = server;
        return .{
            .script = script,
            .server = server,
            .client = try .init(.{
                .gpa = gpa,
                .io = io,
                .credentials = auth.anonymous,
                .endpoint = try server.url(""),
            }),
            .diagnostics = .init(gpa),
        };
    }

    fn deinit(f: *Fixture) void {
        f.diagnostics.deinit();
        f.client.deinit();
        f.server.destroy();
        gpa.destroy(f.script);
    }

    /// Completes a "location" header that is only a path.
    fn handle(context: ?*anyopaque, arena: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
        const script: *Script = @ptrCast(@alignCast(context));
        if (index >= script.replies.len) return .{ .status = .teapot };
        var reply = script.replies[index];
        const headers = try arena.dupe(std.http.Header, reply.headers);
        for (headers) |*h| if (std.mem.eql(u8, h.name, "location") and h.value[0] == '/') {
            const port = script.server.listener.socket.address.getPort();
            h.value = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}{s}", .{ port, h.value });
        };
        reply.headers = headers;
        return reply;
    }

    fn expectMessage(f: *Fixture, message: []const u8) !void {
        try testing.expectEqualStrings(message, f.diagnostics.message);
    }

    // Downloads

    fn download(f: *Fixture, out: *Io.Writer, options: storage.DownloadOptions) !storage.Downloaded {
        var complete = options;
        complete.diagnostics = &f.diagnostics;
        complete.retry = options.retry orelse fast;
        return storage.download(&f.client, .{ .bucket = "b", .object = "a/ü.txt" }, out, complete);
    }

    fn expectDownload(f: *Fixture, content: []const u8, options: storage.DownloadOptions) !storage.Downloaded {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const result = try f.download(&out.writer, options);
        try testing.expectEqualStrings(content, out.written());
        try testing.expectEqual(content.len, result.size);
        return result;
    }

    fn expectDownloadError(f: *Fixture, expected: anyerror, message: []const u8, options: storage.DownloadOptions) !void {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try testing.expectError(expected, f.download(&out.writer, options));
        try f.expectMessage(message);
    }

    // Uploads

    fn upload(f: *Fixture, request: storage.v1.ObjectsInsertRequest, content: []const u8) !void {
        var reader: Io.Reader = .fixed(content);
        var response = try storage.upload(&f.client, request, &reader, .{ .chunk_size = piece, .retry = fast, .diagnostics = &f.diagnostics });
        defer response.deinit();
        try testing.expectEqualStrings("o", response.value.name);
    }

    /// Checks that request "index" sent these bytes of "content".
    fn expectPiece(f: *Fixture, index: usize, range: []const u8, bytes: []const u8) !void {
        const sent = f.server.request(index);
        try testing.expectEqual(.PUT, sent.method);
        try testing.expectEqualStrings("/session?id=1", sent.target);
        try testing.expectEqualStrings(range, sent.header("content-range").?);
        try testing.expect(std.mem.eql(u8, bytes, sent.body));
        try testing.expectEqual(null, sent.header("authorization"));
    }
};

fn crcHeader(comptime content: []const u8) std.http.Header {
    return .{ .name = "x-goog-hash", .value = comptime "crc32c=" ++ crc(content) ++ ",md5=XrY7u+Ae7tCTyyK7j1rNww==" };
}

/// Written apart from the library, which uses std and special instructions.
fn crc32c(content: []const u8) u32 {
    var state: u32 = 0xffff_ffff;
    for (content) |byte| {
        state ^= byte;
        for (0..8) |_| state = (state >> 1) ^ (0x82f6_3b78 & (0 -% (state & 1)));
    }
    return ~state;
}

fn crc(comptime content: []const u8) []const u8 {
    @setEvalBranchQuota(100_000);
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, crc32c(content), .big);
    var out: [8]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &bytes);
    const final = out;
    return &final;
}

const generation: std.http.Header = .{ .name = "x-goog-generation", .value = "7" };

test "the checksum is CRC32C, in big-endian order" {
    // The published check value of CRC32C, 0xe3069283.
    try testing.expectEqualStrings("4waSgw==", comptime crc("123456789"));
}

test "a download asks for the content and checks it" {
    var f: Fixture = try .init(&.{.{ .body = "hello", .headers = &.{ generation, crcHeader("hello") } }});
    defer f.deinit();
    const result = try f.expectDownload("hello", .{});
    try testing.expectEqual(7, result.generation);
    const sent = f.server.request(0);
    try testing.expectEqualStrings("/storage/v1/b/b/o/a%2F%C3%BC.txt?prettyPrint=false&alt=media", sent.target);
    try testing.expectEqualStrings("gzip", sent.header("accept-encoding").?);
    try testing.expectEqual(null, sent.header("range"));
    try testing.expectEqual(200, f.diagnostics.http_status);
    try testing.expectEqual(1, f.diagnostics.attempts);
}

test "hashes can come in headers of their own, and an object can be empty" {
    var f: Fixture = try .init(&.{
        .{ .body = "", .headers = &.{ generation, .{ .name = "x-goog-hash", .value = "md5=x" }, .{ .name = "X-Goog-Hash", .value = "crc32c=AAAAAA==" } } },
        .{ .body = "x", .headers = &.{ generation, .{ .name = "x-goog-hash", .value = "md5=x" }, .{ .name = "X-Goog-Hash", .value = "crc32c=AAAAAA==" } } },
    });
    defer f.deinit();
    _ = try f.expectDownload("", .{});
    try f.expectDownloadError(error.DataLoss, "the checksum of the content differs from that of the object", .{});
}

test "a download larger than its buffer is complete" {
    const content = try gpa.alloc(u8, 3 * 1024 * 1024 + 17);
    defer gpa.free(content);
    var random: std.Random.DefaultPrng = .init(1);
    random.random().bytes(content);
    const checksum = crc32c(content);
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, checksum, .big);
    var value: [15]u8 = undefined;
    @memcpy(value[0..7], "crc32c=");
    _ = std.base64.standard.Encoder.encode(value[7..], &bytes);
    var f: Fixture = try .init(&.{.{ .body = content, .headers = &.{ generation, .{ .name = "x-goog-hash", .value = &value } } }});
    defer f.deinit();
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const result = try f.download(&out.writer, .{});
    try testing.expectEqual(content.len, result.size);
    try testing.expect(std.mem.eql(u8, content, out.written()));
}

/// A reply that breaks off after "sent" of "length" bytes.
fn broken(comptime sent: []const u8, length: u64, comptime headers: []const std.http.Header) fake.Reply {
    return .{ .pieces = &.{sent}, .framing = .{ .content_length = length }, .disconnect = true, .headers = headers };
}

fn partial(comptime body: []const u8, comptime range: []const u8, comptime version: std.http.Header) fake.Reply {
    return .{ .status = .partial_content, .body = body, .headers = &.{ version, .{ .name = "content-range", .value = range } } };
}

test "a download continues after a failure, with the same version" {
    var f: Fixture = try .init(&.{
        .{ .status = .service_unavailable },
        broken("hel", 11, &.{ generation, crcHeader("hello world") }),
        .{ .status = .too_many_requests },
        .{ .status = .partial_content, .pieces = &.{"lo "}, .framing = .{ .content_length = 8 }, .disconnect = true, .headers = &.{ generation, .{ .name = "content-range", .value = "bytes 3-10/11" } } },
        partial("world", "bytes 6-10/11", generation),
    });
    defer f.deinit();
    const result = try f.expectDownload("hello world", .{});
    try testing.expectEqual(7, result.generation);
    try testing.expectEqual(5, f.server.requestCount());
    try testing.expectEqual(5, f.diagnostics.attempts);
    for ([_]usize{ 2, 3 }) |i| {
        try testing.expectEqualStrings("bytes=3-", f.server.request(i).header("range").?);
        try testing.expect(std.mem.find(u8, f.server.request(i).target, "generation=7&") != null);
    }
    try testing.expectEqualStrings("bytes=6-", f.server.request(4).header("range").?);
}

test "a download that has received nothing can start over with a newer version" {
    const newer: std.http.Header = .{ .name = "x-goog-generation", .value = "8" };
    var f: Fixture = try .init(&.{
        broken("", 11, &.{ generation, crcHeader("hello world") }),
        .{ .body = "hi", .headers = &.{ newer, crcHeader("hi") } },
    });
    defer f.deinit();
    const result = try f.expectDownload("hi", .{});
    try testing.expectEqual(8, result.generation);
}

test "the checksum covers what arrived before a failure too" {
    var f: Fixture = try .init(&.{
        broken("hel", 5, &.{ generation, crcHeader("hello") }),
        partial("LO", "bytes 3-4/5", generation),
    });
    defer f.deinit();
    try f.expectDownloadError(error.DataLoss, "the checksum of the content differs from that of the object", .{});
}

test "a download does not continue with the wrong bytes" {
    const start = broken("hel", 5, &.{generation});
    const other_generation: std.http.Header = .{ .name = "x-goog-generation", .value = "8" };
    for ([_]struct { fake.Reply, []const u8 }{
        .{ partial("lo", "bytes 3-4/5", other_generation), "the service sent another version of the object" },
        .{ partial("lo", "bytes 2-3/5", generation), "the service sent another part of the object" },
        .{ partial("lo", "bytes x", generation), "the service sent another part of the object" },
        .{ partial("lo!", "bytes 3-5/6", generation), "the size of the object has changed" },
        .{ .{ .body = "hello", .headers = &.{generation} }, "the service sent another part of the object" },
    }) |case| {
        var f: Fixture = try .init(&.{ start, case[0] });
        defer f.deinit();
        try f.expectDownloadError(error.InvalidResponse, case[1], .{});
    }
    // The next version could be another one.
    var f: Fixture = try .init(&.{broken("hel", 5, &.{})});
    defer f.deinit();
    try f.expectDownloadError(error.Unavailable, "the connection failed", .{});
    try testing.expectEqual(1, f.server.requestCount());
}

test "part of an object can be downloaded" {
    var f: Fixture = try .init(&.{
        partial("ell", "bytes 1-3/5", generation),
        partial("llo", "bytes 2-4/5", generation),
        .{ .status = .partial_content, .pieces = &.{"e"}, .framing = .{ .content_length = 3 }, .disconnect = true, .headers = &.{ generation, .{ .name = "content-range", .value = "bytes 1-3/5" } } },
        partial("ll", "bytes 2-3/5", generation),
        .{ .status = .range_not_satisfiable },
        partial("ello", "bytes 1-4/5", generation),
    });
    defer f.deinit();
    _ = try f.expectDownload("ell", .{ .offset = 1, .length = 3 });
    try testing.expectEqualStrings("bytes=1-3", f.server.request(0).header("range").?);
    // The object ends before the range does.
    _ = try f.expectDownload("llo", .{ .offset = 2, .length = 100 });
    _ = try f.expectDownload("ell", .{ .offset = 1, .length = 3 });
    try testing.expectEqualStrings("bytes=2-3", f.server.request(3).header("range").?);
    try f.expectDownloadError(error.OutOfRange, "", .{ .offset = 5 });
    try f.expectDownloadError(error.InvalidResponse, "the service sent another part of the object", .{ .offset = 1, .length = 3 });
    try f.expectDownloadError(error.InvalidRequest, "the length is zero", .{ .length = 0 });
    try f.expectDownloadError(error.InvalidRequest, "the range is too long", .{ .offset = 2, .length = std.math.maxInt(u64) });
    try testing.expectEqual(6, f.server.requestCount());
}

test "a download that stalls continues on another connection" {
    var f: Fixture = try .init(&.{
        .{ .pieces = &.{"hel"}, .framing = .{ .content_length = 5 }, .hang = true, .headers = &.{ generation, crcHeader("hello") } },
        .{ .hang = true },
        partial("lo", "bytes 3-4/5", generation),
    });
    defer f.deinit();
    _ = try f.expectDownload("hello", .{ .timeout = .fromMilliseconds(100) });
}

test "the time limit is for a stall, not for the whole download" {
    var f: Fixture = try .init(&.{.{
        .pieces = &.{ "a", "b", "c", "d", "e", "f", "g", "h" },
        .framing = .{ .content_length = 8 },
        .pause = .fromMilliseconds(60),
        .headers = &.{generation},
    }});
    defer f.deinit();
    _ = try f.expectDownload("abcdefgh", .{ .timeout = .fromMilliseconds(250) });
    try testing.expectEqual(1, f.server.requestCount());
}

test "a download gives up after failures without progress" {
    var f: Fixture = try .init(&.{ .{ .hang = true }, .{ .hang = true }, .{ .hang = true }, .{ .status = .not_found, .body = "No such object" } });
    defer f.deinit();
    try f.expectDownloadError(error.DeadlineExceeded, "the transfer made no progress within the time limit", .{ .timeout = .fromMilliseconds(30) });
    try testing.expectEqual(3, f.server.requestCount());
    try f.expectDownloadError(error.NotFound, "", .{});
    try testing.expectEqual(4, f.server.requestCount());
}

test "content that the service compressed is refused, and stored gzip is kept" {
    const compressed: std.http.Header = .{ .name = "content-encoding", .value = "gzip" };
    var f: Fixture = try .init(&.{
        .{ .body = "zzz", .headers = &.{ generation, compressed, .{ .name = "x-goog-stored-content-encoding", .value = "identity" } } },
        .{ .body = "zzz", .headers = &.{ generation, compressed, .{ .name = "x-goog-stored-content-encoding", .value = "gzip" }, crcHeader("zzz") } },
    });
    defer f.deinit();
    try f.expectDownloadError(error.InvalidResponse, "the service compressed the content", .{});
    _ = try f.expectDownload("zzz", .{});
}

test "an object can have any content encoding" {
    var f: Fixture = try .init(&.{.{ .body = "zzz", .headers = &.{
        generation,
        .{ .name = "Content-Encoding", .value = "br" },
        .{ .name = "x-goog-stored-content-encoding", .value = "br" },
        crcHeader("zzz"),
    } }});
    defer f.deinit();
    _ = try f.expectDownload("zzz", .{});
}

test "a destination that fails ends the download" {
    var f: Fixture = try .init(&.{.{ .body = "hello", .headers = &.{generation} }});
    defer f.deinit();
    var buffer: [3]u8 = undefined;
    var out: Io.Writer = .fixed(&buffer);
    try testing.expectError(error.WriteFailed, f.download(&out, .{}));
}

fn storedWith(comptime len: usize) []const u8 {
    return std.fmt.comptimePrint("{{\"name\":\"o\",\"generation\":\"9\",\"size\":\"{d}\"}}", .{len});
}

test "small content is sent in one request, with its checksum" {
    var f: Fixture = try .init(&.{.{ .body = storedWith(5) }});
    defer f.deinit();
    try f.upload(.{ .bucket = "b", .name = "a/b", .if_generation_match = 0, .body = .{ .content_type = "text/plain" } }, "hello");
    const sent = f.server.request(0);
    try testing.expectEqual(.POST, sent.method);
    try testing.expectEqualStrings("/upload/storage/v1/b/b/o?ifGenerationMatch=0&name=a%2Fb&prettyPrint=false&uploadType=multipart", sent.target);
    const content_type = sent.header("content-type").?;
    const boundary = std.mem.cutPrefix(u8, content_type, "multipart/related; boundary=").?;
    const expected = try std.fmt.allocPrint(gpa, "--{0s}\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n" ++
        "{{\"contentType\":\"text/plain\",\"crc32c\":\"" ++ comptime crc("hello") ++ "\"}}\r\n--{0s}\r\nContent-Type: text/plain\r\n\r\nhello\r\n--{0s}--\r\n", .{boundary});
    defer gpa.free(expected);
    try testing.expectEqualStrings(expected, sent.body);
    try testing.expectEqual(1, f.diagnostics.attempts);
}

test "empty content and content without a type can be stored" {
    var f: Fixture = try .init(&.{.{ .body = storedWith(0) }});
    defer f.deinit();
    try f.upload(.{ .bucket = "b", .name = "o" }, "");
    try testing.expect(std.mem.find(u8, f.server.request(0).body, "Content-Type: application/octet-stream\r\n\r\n\r\n--") != null);
    try testing.expect(std.mem.find(u8, f.server.request(0).body, "{\"crc32c\":\"AAAAAA==\"}") != null);
}

test "one request is repeated only if that cannot replace another object" {
    const replies = [_]fake.Reply{ .{ .status = .service_unavailable }, .{ .body = storedWith(5) } };
    for ([_]?i64{ null, 0 }, [_]usize{ 1, 2 }) |match, requests| {
        var f: Fixture = try .init(&replies);
        defer f.deinit();
        var reader: Io.Reader = .fixed("hello");
        const result = storage.upload(&f.client, .{ .bucket = "b", .name = "o", .if_generation_match = match }, &reader, .{});
        if (match == null) {
            try testing.expectError(error.Unavailable, result);
        } else {
            var response = try result;
            response.deinit();
            try testing.expectEqualStrings(f.server.request(0).body, f.server.request(1).body);
        }
        try testing.expectEqual(requests, f.server.requestCount());
    }
}

test "a retry policy of the client does not make an upload repeat that could do harm" {
    for ([_]bool{ false, true }, [_]usize{ 1, 2 }) |for_this_upload, requests| {
        var f: Fixture = try .init(&.{ .{ .status = .service_unavailable }, .{ .body = storedWith(5) } });
        defer f.deinit();
        f.client.transport.retry = fast;
        var reader: Io.Reader = .fixed("hello");
        if (storage.upload(&f.client, .{ .bucket = "b", .name = "o" }, &reader, .{ .retry = if (for_this_upload) fast else null })) |response| {
            var owned = response;
            owned.deinit();
        } else |err| try testing.expectEqual(error.Unavailable, err);
        try testing.expectEqual(requests, f.server.requestCount());
    }
}

test "uploads that cannot be right are refused before anything is sent" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    var reader: Io.Reader = .fixed("hello");
    for ([_]usize{ 0, 1, piece + 1 }) |chunk_size| {
        try testing.expectError(error.InvalidRequest, storage.upload(&f.client, .{ .bucket = "b", .name = "o" }, &reader, .{ .chunk_size = chunk_size }));
    }
    try testing.expectError(error.InvalidRequest, f.upload(.{ .bucket = "b", .name = "o", .body = .{ .crc32c = "AAAAAA==" } }, "hello"));
    try f.expectMessage("the content does not have the checksum crc32c");
    try testing.expectError(error.InvalidRequest, f.upload(.{ .bucket = "b", .name = "o", .body = .{ .content_type = "a\r\nb: c" } }, "hello"));
    try f.expectMessage("content_type holds a control character");
    try testing.expectError(error.InvalidRequest, f.upload(.{ .name = "o" }, "hello"));
    try testing.expectEqual(0, f.server.requestCount());
}

test "a stored object with another checksum is an error" {
    var f: Fixture = try .init(&.{ .{ .body = "{\"generation\":\"9\",\"size\":\"5\",\"crc32c\":\"AAAAAA==\"}" }, .{ .body = "x" }, .{ .body = "{}" }, .{ .body = "{\"size\":\"5\"}" }, .{ .body = storedWith(3) } });
    defer f.deinit();
    try testing.expectError(error.DataLoss, f.upload(.{ .bucket = "b", .name = "o" }, "hello"));
    try f.expectMessage("the stored object has another checksum than the content");
    for (0..3) |_| try testing.expectError(error.InvalidResponse, f.upload(.{ .bucket = "b", .name = "o" }, "hello"));
    try testing.expectError(error.DataLoss, f.upload(.{ .bucket = "b", .name = "o" }, "hello"));
    try f.expectMessage("the stored object has another size than the content");
}

/// The content of the tests below: two and a half pieces, all of them different.
var large: [piece * 5 / 2]u8 = undefined;

fn fillLarge() void {
    for (&large, 0..) |*byte, i| byte.* = @truncate(i ^ (i >> 8) ^ (i >> 16));
}

const size = large.len;

fn session(comptime location: []const u8) fake.Reply {
    return .{ .body = "", .headers = &.{.{ .name = "location", .value = location }} };
}
const started = session("/session?id=1");
const nothing: fake.Reply = .{ .status = .permanent_redirect, .body = "" };

/// The reply once "count" bytes are stored.
fn has(comptime count: u64) fake.Reply {
    return .{ .status = .permanent_redirect, .body = "", .headers = &.{.{ .name = "range", .value = std.fmt.comptimePrint("bytes=0-{d}", .{count - 1}) }} };
}

fn span(comptime first: u64, comptime end: u64, comptime total: []const u8) []const u8 {
    return std.fmt.comptimePrint("bytes {d}-{d}/{s}", .{ first, end - 1, total });
}
const total_text = std.fmt.comptimePrint("{d}", .{size});
const question = "bytes */*";
const last_question = "bytes */" ++ total_text;

const large_request: storage.v1.ObjectsInsertRequest = .{ .bucket = "b", .name = "o", .body = .{ .content_type = "text/plain" } };

test "large content is sent in pieces, without credentials" {
    var f: Fixture = try .init(&.{ started, has(piece), has(2 * piece), .{ .body = storedWith(size) } });
    defer f.deinit();
    const token: Token = .{};
    f.client.transport.credentials = token.credentials();
    try f.upload(large_request, &large);
    const start = f.server.request(0);
    try testing.expectEqualStrings("/upload/storage/v1/b/b/o?name=o&prettyPrint=false&uploadType=resumable", start.target);
    try testing.expectEqualStrings("{\"contentType\":\"text/plain\"}", start.body);
    try testing.expectEqualStrings("Bearer t", start.header("authorization").?);
    try f.expectPiece(1, span(0, piece, "*"), large[0..piece]);
    try f.expectPiece(2, span(piece, 2 * piece, "*"), large[piece .. 2 * piece]);
    try f.expectPiece(3, span(2 * piece, size, total_text), large[2 * piece ..]);
    try testing.expectEqual(null, f.server.request(2).header("x-goog-hash"));
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, crc32c(&large), .big);
    var encoded: [8]u8 = undefined;
    try testing.expectEqualStrings(std.base64.standard.Encoder.encode(&encoded, &bytes), f.server.request(3).header("x-goog-hash").?[7..]);
}

test "content that fills its pieces exactly ends with a full one" {
    var f: Fixture = try .init(&.{ .{ .body = storedWith(piece) }, started, has(piece), .{ .body = storedWith(2 * piece) } });
    defer f.deinit();
    try f.upload(large_request, large[0..piece]);
    try f.upload(large_request, large[0 .. 2 * piece]);
    try f.expectPiece(3, span(piece, 2 * piece, std.fmt.comptimePrint("{d}", .{2 * piece})), large[piece .. 2 * piece]);
}

test "only what the service lacks is sent again" {
    const lost: fake.Reply = .{ .pieces = &.{}, .framing = .{ .content_length = 9 }, .disconnect = true };
    var f: Fixture = try .init(&.{
        .{ .status = .service_unavailable },
        started,
        // Stores the first part of a piece.
        has(1000),
        has(piece),
        // Fails, having stored part of it.
        .{ .status = .service_unavailable },
        has(piece + 5),
        has(2 * piece),
        // Fails, having stored nothing.
        lost,
        .{ .status = .too_many_requests },
        has(2 * piece),
        .{ .body = storedWith(size) },
    });
    defer f.deinit();
    try f.upload(large_request, &large);
    try f.expectPiece(2, span(0, piece, "*"), large[0..piece]);
    try f.expectPiece(3, span(1000, piece, "*"), large[1000..piece]);
    try f.expectPiece(4, span(piece, 2 * piece, "*"), large[piece .. 2 * piece]);
    try f.expectPiece(5, question, "");
    try f.expectPiece(6, span(piece + 5, 2 * piece, "*"), large[piece + 5 .. 2 * piece]);
    try f.expectPiece(7, span(2 * piece, size, total_text), large[2 * piece ..]);
    try f.expectPiece(8, last_question, "");
    try f.expectPiece(9, last_question, "");
    try f.expectPiece(10, span(2 * piece, size, total_text), large[2 * piece ..]);
}

test "a piece is sent again if none of it was stored" {
    var f: Fixture = try .init(&.{ started, .{ .status = .internal_server_error }, nothing, has(piece), has(2 * piece), .{ .body = storedWith(size) } });
    defer f.deinit();
    try f.upload(large_request, &large);
    try f.expectPiece(2, question, "");
    try f.expectPiece(3, span(0, piece, "*"), large[0..piece]);
}

test "an upload whose last reply was lost is found to be complete" {
    var f: Fixture = try .init(&.{ started, has(piece), has(2 * piece), .{ .status = .bad_gateway }, .{ .status = .created, .body = storedWith(size) } });
    defer f.deinit();
    try f.upload(large_request, &large);
    try f.expectPiece(4, last_question, "");
    // The service has everything, but has not finished.
    var g: Fixture = try .init(&.{ started, has(piece), has(2 * piece), has(size), .{ .body = storedWith(size) } });
    defer g.deinit();
    try g.upload(large_request, &large);
    try g.expectPiece(4, last_question, "");
}

test "an upload in pieces gives up after failures without progress" {
    const down: fake.Reply = .{ .status = .service_unavailable };
    var f: Fixture = try .init(&.{ started, has(piece), down, down, down });
    defer f.deinit();
    try testing.expectError(error.Unavailable, f.upload(large_request, &large));
    try testing.expectEqual(5, f.server.requestCount());
    // A service that accepts pieces but never stores them.
    var g: Fixture = try .init(&.{ started, nothing, nothing, nothing, nothing, nothing, nothing });
    defer g.deinit();
    try testing.expectError(error.Unavailable, g.upload(large_request, &large));
    try g.expectMessage("the service did not store the content");
    // An upload that no longer exists.
    var h: Fixture = try .init(&.{ started, has(piece), .{ .status = .not_found } });
    defer h.deinit();
    try testing.expectError(error.NotFound, h.upload(large_request, &large));
}

test "replies that cannot be right end an upload" {
    for ([_]struct { []const fake.Reply, anyerror, []const u8 }{
        .{ &.{.{ .body = "" }}, error.InvalidResponse, "the service did not say where to send the content" },
        .{ &.{session("ftp://example.com/")}, error.InvalidResponse, "the address for the content is not an https address" },
        .{ &.{ started, .{ .body = storedWith(size) } }, error.InvalidResponse, "the service ended the upload early" },
        .{ &.{ started, has(piece), has(piece - 1) }, error.DataLoss, "the service has lost content that it had stored" },
        .{ &.{ started, has(piece), nothing }, error.DataLoss, "the service has lost content that it had stored" },
        .{ &.{ started, has(piece + 1) }, error.InvalidResponse, "the service has stored more than was sent" },
        .{ &.{ started, .{ .status = .permanent_redirect, .headers = &.{.{ .name = "range", .value = "bytes=5-9" }} } }, error.InvalidResponse, "the service did not say how much it has stored" },
        .{ &.{ started, has(piece), has(2 * piece), .{ .body = "{\"generation\":\"9\",\"size\":\"" ++ total_text ++ "\",\"crc32c\":\"AAAAAA==\"}" } }, error.DataLoss, "the stored object has another checksum than the content" },
    }) |case| {
        var f: Fixture = try .init(case[0]);
        defer f.deinit();
        try testing.expectError(case[1], f.upload(large_request, &large));
        try f.expectMessage(case[2]);
        try testing.expectEqual(case[0].len, f.server.requestCount());
    }
}

test "a wrong checksum stops an upload in pieces before anything is stored" {
    var f: Fixture = try .init(&.{ started, has(piece), has(2 * piece) });
    defer f.deinit();
    var request = large_request;
    request.body.?.crc32c = "AAAAAA==";
    try testing.expectError(error.InvalidRequest, f.upload(request, &large));
    try testing.expectEqual(3, f.server.requestCount());
}

test "a source that fails ends an upload before anything is stored" {
    const Failing = struct {
        reader: Io.Reader,
        left: usize,

        fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
            const source: *@This() = @fieldParentPtr("reader", r);
            if (source.left == 0) return error.ReadFailed;
            const n = try w.write(limit.sliceConst(large[0..@min(source.left, 4096)]));
            source.left -= n;
            return n;
        }
    };
    for ([_]usize{ 10, piece + 10 }, [_]usize{ 0, 2 }) |len, requests| {
        var f: Fixture = try .init(&.{ started, has(piece) });
        defer f.deinit();
        var buffer: [64]u8 = undefined;
        var source: Failing = .{ .reader = .{ .vtable = &.{ .stream = Failing.stream }, .buffer = &buffer, .seek = 0, .end = 0 }, .left = len };
        try testing.expectError(error.ReadFailed, storage.upload(&f.client, large_request, &source.reader, .{ .chunk_size = piece }));
        try testing.expectEqual(requests, f.server.requestCount());
    }
}

test "an upload that stalls continues on another connection" {
    var f: Fixture = try .init(&.{ started, .{ .hang = true }, has(piece), has(2 * piece), .{ .body = storedWith(size) } });
    defer f.deinit();
    var reader: Io.Reader = .fixed(&large);
    var response = try storage.upload(&f.client, large_request, &reader, .{ .chunk_size = piece, .retry = fast, .timeout = .fromMilliseconds(200) });
    defer response.deinit();
    try f.expectPiece(2, question, "");
}

test "running out of memory is an error, not a leak" {
    const Case = struct {
        fn transfer(allocator: Allocator, endpoint: []const u8) !void {
            var client: storage.Client = try .init(.{ .gpa = allocator, .io = io, .credentials = auth.anonymous, .endpoint = endpoint });
            defer client.deinit();
            var reader: Io.Reader = .fixed("hello");
            var response = try storage.upload(&client, .{ .bucket = "b", .name = "o" }, &reader, .{ .chunk_size = piece });
            response.deinit();
            var buffer: [100]u8 = undefined;
            var out: Io.Writer = .fixed(&buffer);
            _ = try storage.download(&client, .{ .bucket = "b", .object = "o" }, &out, .{});
        }

        fn reply(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{ .body = storedWith(5), .headers = &.{generation} };
        }
    };
    const server = try fake.FakeServer.create(gpa, io, null, Case.reply);
    defer server.destroy();
    try testing.checkAllAllocationFailures(gpa, Case.transfer, .{try server.url("")});
}

test "the generated client sends object names and cleared fields as Cloud Storage expects" {
    var f: Fixture = try .init(&.{ .{ .body = storedWith(5) }, .{ .status = .no_content, .body = "" }, .{ .body = "{\"items\":[{\"name\":\"o\",\"size\":\"18446744073709551615\"}]}" } });
    defer f.deinit();
    var patched = try f.client.objectsPatch(.{
        .bucket = "b",
        .object = "a/b c",
        .if_metageneration_match = 3,
        .body = .{ .temporary_hold = false },
        .clear = &.{ "custom_time", "metadata.my.key" },
    }, .{});
    defer patched.deinit();
    const sent = f.server.request(0);
    try testing.expectEqual(.PATCH, sent.method);
    try testing.expectEqualStrings("/storage/v1/b/b/o/a%2Fb%20c?ifMetagenerationMatch=3&prettyPrint=false", sent.target);
    try testing.expectEqualStrings("{\"temporaryHold\":false,\"customTime\":null,\"metadata\":{\"my.key\":null}}", sent.body);

    try f.client.objectsDelete(.{ .bucket = "b", .object = "o" }, .{});
    try testing.expectEqual(.DELETE, f.server.request(1).method);

    var pager = f.client.objectsListPager(.{ .bucket = "b", .max_results = 5 }, .{});
    defer pager.deinit();
    try testing.expectEqual(std.math.maxInt(u64), (try pager.nextItem()).?.size);
    try testing.expectEqual(null, try pager.nextItem());
}

test "every request but those to the session address says who the caller is" {
    var f: Fixture = try .init(&.{ .{ .body = storedWith(5) }, .{ .body = "hello", .headers = &.{generation} } });
    defer f.deinit();
    const token: Token = .{};
    f.client.transport.credentials = token.credentials();
    try f.upload(.{ .bucket = "b", .name = "o" }, "hello");
    _ = try f.expectDownload("hello", .{});
    for (0..2) |i| try testing.expectEqualStrings("Bearer t", f.server.request(i).header("authorization").?);
}

test "only a whole object counts as one" {
    var f: Fixture = try .init(&.{
        partial("hel", "bytes 0-2/5", generation),
        .{ .status = .no_content, .body = "", .headers = &.{generation} },
    });
    defer f.deinit();
    for (0..2) |_| try f.expectDownloadError(error.InvalidResponse, "the service did not send the whole object", .{});
}

test "a connection that closes is not mistaken for the end of an object" {
    var f: Fixture = try .init(&.{
        .{ .pieces = &.{"hel"}, .framing = .close, .disconnect = true, .headers = &.{ generation, crcHeader("hello") } },
        partial("lo", "bytes 3-4/5", generation),
    });
    defer f.deinit();
    _ = try f.expectDownload("hello", .{});
}

test "a connection that the service wants to close is not used again" {
    const reply: fake.Reply = .{ .raw = "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 5\r\nx-goog-generation: 7\r\n\r\nhello" };
    var f: Fixture = try .init(&.{ reply, reply });
    defer f.deinit();
    for (0..2) |_| _ = try f.expectDownload("hello", .{});
    try testing.expectEqual(2, f.server.connections.load(.monotonic));
}

test "an object can have much metadata" {
    var f: Fixture = try .init(&.{.{ .body = "hello", .headers = &.{ generation, .{ .name = "x-goog-meta-a", .value = &@as([12_000]u8, @splat('v')) } } }});
    defer f.deinit();
    _ = try f.expectDownload("hello", .{});
}

test "the client's time limit applies to transfers" {
    var f: Fixture = try .init(&.{ .{ .hang = true }, .{ .hang = true }, .{ .hang = true }, .{ .hang = true } });
    defer f.deinit();
    f.client.transport.timeout = .fromMilliseconds(30);
    try f.expectDownloadError(error.DeadlineExceeded, "the transfer made no progress within the time limit", .{});
    var reader: Io.Reader = .fixed("hello");
    try testing.expectError(error.DeadlineExceeded, storage.upload(&f.client, .{ .bucket = "b", .name = "o" }, &reader, .{}));
}

test "the result of an upload outlives its client" {
    var f: Fixture = try .init(&.{.{ .body = storedWith(5) }});
    defer f.deinit();
    var client: storage.Client = try .init(.{ .gpa = gpa, .io = io, .credentials = auth.anonymous, .endpoint = f.client.transport.endpoint });
    var reader: Io.Reader = .fixed("hello");
    const result = storage.upload(&client, .{ .bucket = "b", .name = "o" }, &reader, .{});
    client.deinit();
    var response = try result;
    defer response.deinit();
    try testing.expectEqualStrings("o", response.value.name);
}

const Task = struct {
    fn upload(client: *storage.Client, retry: gax.RetryPolicy) storage.UploadError!void {
        var reader: Io.Reader = .fixed(&large);
        var response = try storage.upload(client, large_request, &reader, .{ .chunk_size = piece, .retry = retry });
        response.deinit();
    }

    fn download(client: *storage.Client, retry: gax.RetryPolicy) storage.DownloadError!void {
        var buffer: [10]u8 = undefined;
        var out: Io.Writer = .fixed(&buffer);
        _ = try storage.download(client, .{ .bucket = "b", .object = "o" }, &out, .{ .retry = retry });
    }
};

test "cancelling the caller ends a transfer, also between attempts" {
    const slow: gax.RetryPolicy = .{ .max_attempts = 5, .initial_backoff = .fromSeconds(60), .max_backoff = .fromSeconds(60), .retryable = &.{.unavailable} };
    const down: fake.Reply = .{ .status = .service_unavailable };
    for ([_][]const fake.Reply{ &.{down}, &.{.{ .hang = true }}, &.{ started, down }, &.{ started, .{ .hang = true } } }, 0..) |replies, i| {
        inline for (.{ Task.upload, Task.download }, 0..) |task, kind| {
            // Downloads have no session.
            if (kind == 0 or i < 2) {
                var f: Fixture = try .init(replies);
                defer f.deinit();
                var running = try io.concurrent(task, .{ &f.client, slow });
                while (f.server.requestCount() < replies.len) try io.sleep(.fromMilliseconds(1), .awake);
                // Lets the reply arrive.
                try io.sleep(.fromMilliseconds(30), .awake);
                const start = Io.Clock.awake.now(io);
                try testing.expectError(error.Canceled, running.cancel(io));
                try testing.expect(start.durationTo(Io.Clock.awake.now(io)).toSeconds() < 5);
                try testing.expectEqual(replies.len, f.server.requestCount());
            }
        }
    }
}

test "a time limit holds when the allocator loses cancellations" {
    var threaded: Io.Threaded = .init(lossy.allocator, .{});
    defer threaded.deinit();
    const address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var rescue = try io.concurrent(lossy.disconnectLate, .{&listener});
    defer rescue.cancel(io);
    var buffer: [64]u8 = undefined;
    var client: storage.Client = try .init(.{
        .gpa = lossy.allocator,
        .io = threaded.io(),
        .credentials = auth.anonymous,
        .endpoint = try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()}),
    });
    defer client.deinit();
    for (0..12) |i| {
        client.transport.timeout = .fromMilliseconds(@intCast(1 + 6 * i));
        const start = Io.Clock.awake.now(io);
        try testing.expectError(error.DeadlineExceeded, Task.download(&client, .none));
        try testing.expectError(error.DeadlineExceeded, Task.upload(&client, .none));
        try testing.expect(start.durationTo(Io.Clock.awake.now(io)).toSeconds() < 5);
    }
}
