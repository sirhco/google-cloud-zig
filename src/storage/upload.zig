const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const wkt = @import("google_cloud_wkt");
const v1 = @import("google_storage_v1");
const Call = @import("Call.zig");
const http = auth.internal.http;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Failure = Call.Failure;

pub const UploadOptions = struct {
    /// Content up to this size is sent in one request, and larger content in
    /// pieces of this size, so that little has to be sent again after a failure.
    /// Must be a multiple of 256 KiB. The upload uses as much memory.
    chunk_size: usize = 16 * 1024 * 1024,
    /// How long the transfer may go without progress, which by default is the
    /// client's setting, or else a minute. It does not limit the transfer as a
    /// whole, but covers the time the service needs to store what it received.
    timeout: ?Io.Duration = null,
    /// By default the client's setting, or else up to 5 attempts in a row that
    /// make no progress, but only one if repeating it could do harm: see upload.
    /// A policy given here applies even then.
    retry: ?gax.RetryPolicy = null,
    diagnostics: ?*gax.Diagnostics = null,
};

pub const UploadError = gax.Error || error{
    /// "content" failed. It keeps the cause, which is error.Canceled if the
    /// caller was cancelled while reading. The object was not stored.
    ReadFailed,
};

/// Stores everything that "content" holds as an object, and returns it. Set
/// "name" in the request, and properties such as content_type in its "body".
///
/// An object of that name is replaced, unless the request says otherwise: with
/// "if_generation_match" zero, the upload fails if there is one, and with its
/// generation, if it has changed.
///
/// Without "if_generation_match", an upload that fits in one request is not
/// repeated after a failure. The first attempt may have succeeded unnoticed, and
/// repeating it could then replace what someone else has stored meanwhile. With
/// it, error.FailedPrecondition after more than one attempt can mean that an
/// earlier one has succeeded.
///
/// The service compares a checksum before it stores the object, or for content
/// sent in pieces, this function does afterwards. A difference is an error.
pub fn upload(client: *v1.Storage, request: v1.ObjectsInsertRequest, content: *Io.Reader, options: UploadOptions) UploadError!gax.Response(v1.Object) {
    const t = &client.transport;
    var call: Call = .init(t, options.timeout, options.retry orelse t.retry orelse Call.safe_retry, options.diagnostics);
    const chunk_size = options.chunk_size;
    if (chunk_size == 0 or chunk_size % (256 * 1024) != 0) return call.invalidRequest("chunk_size is not a multiple of 256 KiB");

    // One byte more than a piece shows whether another one follows.
    const buffer = try call.allocator().alloc(u8, chunk_size + 1);
    defer call.allocator().free(buffer);
    const len = content.readSliceShort(buffer) catch return error.ReadFailed;
    if (len > chunk_size) return uploadPieces(&call, request, content, buffer);
    if (options.retry == null and request.if_generation_match == null) call.retry = .none;
    return uploadWhole(&call, request, buffer[0..len]);
}

const insert_media: gax.Method = .{
    .name = "ObjectsInsert",
    .http_method = .POST,
    .bindings = &.{.{ .path = "/upload/storage/v1/b/{bucket}/o", .body = .{ .field = "body" } }},
    .timeout = .zero, // Unused: see UploadOptions.
    .style = .discovery,
};

fn uploadWhole(call: *Call, request: v1.ObjectsInsertRequest, content: []const u8) UploadError!gax.Response(v1.Object) {
    var arena_state: std.heap.ArenaAllocator = .init(call.allocator());
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const checksum = Call.encodeCrc(Call.Crc32c.hash(content));
    var described = request;
    var object = request.body orelse v1.Object{};
    try checkExpected(call, object.crc32c, &checksum);
    object.crc32c = &checksum;
    described.body = object;
    const bound = try call.bind(arena, insert_media, described);
    // Must be the same as in the properties.
    const content_type = if (object.content_type.len > 0) object.content_type else "application/octet-stream";
    for (content_type) |c| if (std.ascii.isControl(c)) return call.invalidRequest("content_type holds a control character");

    var random: [16]u8 = undefined;
    call.watch.io.random(&random);
    const boundary = std.fmt.bytesToHex(random, .lower);
    const before = try std.fmt.allocPrint(
        arena,
        "--{s}\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n{s}\r\n--{s}\r\nContent-Type: {s}\r\n\r\n",
        .{ &boundary, bound.body, &boundary, content_type },
    );
    const after = try std.fmt.allocPrint(arena, "\r\n--{s}--\r\n", .{&boundary});
    const http_request: http.Request = .{
        .method = .POST,
        .url = try std.fmt.allocPrint(arena, "{s}&uploadType=multipart", .{bound.url}),
        .content_type = try std.fmt.allocPrint(arena, "multipart/related; boundary={s}", .{&boundary}),
        .parts = &.{ before, content, after },
        .max_response_bytes = gax.Transport.max_response_bytes,
    };
    while (true) {
        const reply = try call.send(arena, http_request, true);
        const failure = switch (reply) {
            .received => |r| if (isSuccess(r.http_status)) return finish(call, r.http_status, r.body, content.len, &checksum) else Failure.fromResponse(arena, r.http_status, r.body),
            .failure => |failure| failure,
        };
        try call.recover(failure);
    }
}

/// Uploads "content" after the first piece and a byte, which "buffer" holds.
fn uploadPieces(call: *Call, request: v1.ObjectsInsertRequest, content: *Io.Reader, buffer: []u8) UploadError!gax.Response(v1.Object) {
    var arena_state: std.heap.ArenaAllocator = .init(call.allocator());
    defer arena_state.deinit();
    var session: Session = .{ .call = call, .url = try startSession(call, arena_state.allocator(), request), .arena = .init(call.allocator()) };
    defer session.arena.deinit();

    const chunk_size = buffer.len - 1;
    var checksum: Call.Crc32c = .init();
    var offset: u64 = 0;
    var len = buffer.len;
    while (len > chunk_size) {
        checksum.update(buffer[0..chunk_size]);
        _ = try session.send(buffer[0..chunk_size], offset, null);
        offset += chunk_size;
        buffer[0] = buffer[chunk_size];
        len = 1 + (content.readSliceShort(buffer[1..]) catch return error.ReadFailed);
    }
    checksum.update(buffer[0..len]);
    const encoded = Call.encodeCrc(checksum.final());
    // Nothing is stored before the last piece has arrived.
    try checkExpected(call, if (request.body) |object| object.crc32c else "", &encoded);
    const stored = (try session.send(buffer[0..len], offset, &encoded)).?;
    return finish(call, stored.http_status, stored.body, offset + len, &encoded);
}

/// Announces an upload in pieces, and returns the address for them. An upload
/// that is never finished does no harm, so this is safe to repeat.
fn startSession(call: *Call, arena: Allocator, request: v1.ObjectsInsertRequest) gax.Error![]const u8 {
    const bound = try call.bind(arena, insert_media, request);
    var captures = [_]http.Capture{.{ .name = "location", .buffer = try arena.alloc(u8, 8 * 1024) }};
    const http_request: http.Request = .{
        .method = .POST,
        .url = try std.fmt.allocPrint(arena, "{s}&uploadType=resumable", .{bound.url}),
        .parts = &.{bound.body},
        .captures = &captures,
        .max_response_bytes = gax.Transport.max_response_bytes,
    };
    while (true) {
        const reply = try call.send(arena, http_request, true);
        const failure = switch (reply) {
            .received => |r| received: {
                if (!isSuccess(r.http_status)) break :received Failure.fromResponse(arena, r.http_status, r.body);
                const url = captures[0].value() orelse return call.invalidResponse(r.http_status, "the service did not say where to send the content");
                if (!isSafeAddress(url, call.transport.endpoint)) return call.invalidResponse(r.http_status, "the address for the content is not an https address");
                call.progress();
                return url;
            },
            .failure => |failure| failure,
        };
        try call.recover(failure);
    }
}

/// Whether content may be sent to "url". Without encryption, only the host that
/// the caller has chosen to reach that way may get it.
fn isSafeAddress(url: []const u8, endpoint: []const u8) bool {
    const to = std.Uri.parse(url) catch return false;
    const host = to.host orelse return false;
    if (std.ascii.eqlIgnoreCase(to.scheme, "https")) return true;
    const from = std.Uri.parse(endpoint) catch return false;
    if (!std.ascii.eqlIgnoreCase(to.scheme, "http") or !std.ascii.eqlIgnoreCase(from.scheme, "http")) return false;
    const to_name = host.percent_encoded;
    const from_name = (from.host orelse return false).percent_encoded;
    return std.ascii.eqlIgnoreCase(to_name, from_name) or (isThisMachine(to_name) and isThisMachine(from_name));
}

fn isThisMachine(host: []const u8) bool {
    for ([_][]const u8{ "localhost", "127.0.0.1", "[::1]" }) |name| {
        if (std.ascii.eqlIgnoreCase(host, name)) return true;
    }
    return false;
}

test isSafeAddress {
    const t = std.testing;
    try t.expect(isSafeAddress("https://b.example.com/x?y=z", "https://a.example.com"));
    try t.expect(isSafeAddress("HTTP://LOCALHOST:2/x", "http://localhost:1"));
    try t.expect(isSafeAddress("https://b.example.com/x", "http://localhost:1"));
    // Emulators may know themselves by another name.
    try t.expect(isSafeAddress("http://127.0.0.1:2/x", "http://localhost:1"));
    try t.expect(isSafeAddress("http://[::1]:2/x", "http://127.0.0.1:1"));
    try t.expect(!isSafeAddress("http://127.0.0.1/x", "https://localhost:1"));
    try t.expect(!isSafeAddress("http://localhost@b.example.com/x", "http://localhost:1"));
    try t.expect(!isSafeAddress("http://a.example.com/x", "https://a.example.com"));
    try t.expect(!isSafeAddress("http://b.example.com/x", "http://localhost:1"));
    for ([_][]const u8{ "", "/x", "ftp://localhost/x", "https:", "https:/x" }) |url| try t.expect(!isSafeAddress(url, "http://localhost:1"));
}

/// An upload in pieces that has been announced.
const Session = struct {
    call: *Call,
    /// Whoever knows it can upload, so it is sent without credentials.
    url: []const u8,
    /// Holds the newest request and reply.
    arena: std.heap.ArenaAllocator,

    const Stored = struct { http_status: u16, body: []const u8 };

    /// Sends the piece that starts at "offset". The last piece comes with the
    /// checksum of the whole content, and returns the object, which is valid
    /// until the next call. Other pieces return null.
    fn send(session: *Session, piece: []const u8, offset: u64, checksum: ?*const [Call.encoded_crc_len]u8) gax.Error!?Stored {
        const call = session.call;
        const end = offset + piece.len;
        // How much of the piece the service has stored.
        var done: usize = 0;
        // Set after a failure, when it is unknown how much has arrived.
        var must_ask = false;
        while (true) {
            _ = session.arena.reset(.retain_capacity);
            const arena = session.arena.allocator();
            const failure = attempt: {
                const is_question = must_ask or done == piece.len;
                const reply = try session.put(arena, if (is_question) "" else piece[done..], offset + done, end, checksum);
                const received = switch (reply.reply) {
                    .received => |received| received,
                    .failure => |failure| break :attempt failure,
                };
                if (isSuccess(received.http_status)) {
                    if (checksum == null) return call.invalidResponse(received.http_status, "the service ended the upload early");
                    call.progress();
                    return .{ .http_status = received.http_status, .body = received.body };
                }
                if (received.http_status != 308) break :attempt Failure.fromResponse(arena, received.http_status, received.body);

                const stored = if (reply.range) |range| parseRange(range) orelse
                    return call.invalidResponse(received.http_status, "the service did not say how much it has stored") else 0;
                if (stored < offset + done) return call.dataLoss("the service has lost content that it had stored");
                if (stored > end) return call.invalidResponse(received.http_status, "the service has stored more than was sent");
                const progressed = stored > offset + done;
                done = @intCast(stored - offset);
                must_ask = false;
                if (progressed) call.progress();
                if (done == piece.len and checksum == null) return null;
                if (progressed or (is_question and done < piece.len)) continue;
                break :attempt Failure{ .code = .unavailable, .http_status = 308, .message = "the service did not store the content" };
            };
            try call.recover(failure);
            must_ask = true;
        }
    }

    const Reply = struct { reply: Call.Reply, range: ?[]const u8 };

    /// Sends "bytes", which start at "start", or asks what has arrived if there
    /// are none. "end" is where the piece ends.
    fn put(session: *Session, arena: Allocator, bytes: []const u8, start: u64, end: u64, checksum: ?*const [Call.encoded_crc_len]u8) gax.Error!Reply {
        var total_buffer: [20]u8 = undefined;
        // Only the last piece knows the total.
        const total = if (checksum != null) std.fmt.bufPrint(&total_buffer, "{d}", .{end}) catch unreachable else "*";
        var headers: std.ArrayList(std.http.Header) = .empty;
        try headers.append(arena, .{
            .name = "content-range",
            .value = if (bytes.len > 0)
                try std.fmt.allocPrint(arena, "bytes {d}-{d}/{s}", .{ start, end - 1, total })
            else
                try std.fmt.allocPrint(arena, "bytes */{s}", .{total}),
        });
        if (checksum) |crc| try headers.append(arena, .{ .name = "x-goog-hash", .value = try std.fmt.allocPrint(arena, "crc32c={s}", .{crc}) });
        const captures = try arena.dupe(http.Capture, &.{.{ .name = "range", .buffer = try arena.alloc(u8, 64) }});
        const reply = try session.call.send(arena, .{
            .method = .PUT,
            .url = session.url,
            .headers = headers.items,
            .content_type = "application/octet-stream",
            .parts = &.{bytes},
            .captures = captures,
            .max_response_bytes = gax.Transport.max_response_bytes,
        }, false);
        if (captures[0].state == .too_long) return session.call.invalidResponse(308, "the service did not say how much it has stored");
        return .{ .reply = reply, .range = captures[0].value() };
    }
};

fn isSuccess(http_status: u16) bool {
    return http_status >= 200 and http_status < 300;
}

/// Compares the checksum that the caller gave, if any, before anything is stored.
fn checkExpected(call: *const Call, expected: []const u8, actual: []const u8) error{InvalidRequest}!void {
    if (expected.len > 0 and !std.mem.eql(u8, expected, actual)) return call.invalidRequest("the content does not have the checksum crc32c");
}

/// Reads the stored object from the reply.
fn finish(call: *const Call, http_status: u16, body: []const u8, size: u64, checksum: []const u8) gax.Error!gax.Response(v1.Object) {
    var arena: std.heap.ArenaAllocator = .init(call.allocator());
    errdefer arena.deinit();
    const object = wkt.json.decode(v1.Object, arena.allocator(), body) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidProtoJson => return call.invalidResponse(http_status, "the content was stored, but the reply is not a valid object"),
    };
    if (object.generation == null or object.size == null) return call.invalidResponse(http_status, "the reply does not describe the stored object");
    if (object.size.? != size) return call.dataLoss("the stored object has another size than the content");
    if (object.crc32c.len > 0 and !std.mem.eql(u8, object.crc32c, checksum)) {
        return call.dataLoss("the stored object has another checksum than the content");
    }
    call.report.clear(http_status);
    // The response may outlive the transport.
    arena.child_allocator = call.transport.gpa;
    return .{ .value = object, .arena = arena };
}

/// Returns how many bytes a value such as "bytes=0-99" covers.
fn parseRange(text: []const u8) ?u64 {
    const last = std.mem.cutPrefix(u8, text, "bytes=0-") orelse return null;
    return std.math.add(u64, std.fmt.parseInt(u64, last, 10) catch return null, 1) catch null;
}
