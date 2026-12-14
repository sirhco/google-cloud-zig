const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const v1 = @import("google_storage_v1");
const Call = @import("Call.zig");
const http = auth.internal.http;
const Io = std.Io;
const Failure = Call.Failure;

pub const DownloadOptions = struct {
    /// Where in the object to start. If the object has no byte there, the error
    /// is error.OutOfRange, also when the object is empty and "length" is set.
    offset: u64 = 0,
    /// How many bytes to download at most. Null means up to the end.
    length: ?u64 = null,
    /// How long the transfer may go without progress, which by default is the
    /// client's setting, or else a minute. It does not limit the transfer as a
    /// whole.
    timeout: ?Io.Duration = null,
    /// By default the client's setting, or else up to 5 attempts in a row that
    /// make no progress.
    retry: ?gax.RetryPolicy = null,
    diagnostics: ?*gax.Diagnostics = null,
};

pub const Downloaded = struct {
    /// The version of the object. Null if the service did not say.
    generation: ?i64,
    /// How many bytes were written.
    size: u64,
};

pub const DownloadError = gax.Error || error{
    /// "destination" failed. It keeps the cause, which is error.Canceled if the
    /// caller was cancelled while writing.
    WriteFailed,
};

/// Writes the content of an object to "destination" and flushes it.
///
/// After a failure, the download continues where it stopped, with the same
/// version of the object even if there is a newer one by then. If that version
/// no longer exists, the error is error.NotFound. The checksum of
/// a whole object is compared at the end; a difference is error.DataLoss.
/// After any error, "destination" may hold part of the content.
///
/// The content arrives as it is stored: that of an object whose
/// content_encoding is "gzip" is still compressed.
pub fn download(client: *v1.Storage, request: v1.ObjectsGetRequest, destination: *Io.Writer, options: DownloadOptions) DownloadError!Downloaded {
    var call: Call = .init(&client.transport, options.timeout, options.retry orelse client.transport.retry orelse Call.safe_retry, options.diagnostics);
    if (options.length) |length| {
        if (length == 0) return call.invalidRequest("the length is zero");
        if (length - 1 > std.math.maxInt(u64) - options.offset) return call.invalidRequest("the range is too long");
    }
    const buffer = try call.allocator().alloc(u8, 1024 * 1024);
    defer call.allocator().free(buffer);
    var incoming: Incoming = .{
        .call = &call,
        .arena = .init(call.allocator()),
        .request = request,
        .options = options,
    };
    defer incoming.deinit();

    var checksum: Call.Crc32c = .init();
    while (true) {
        const failure = step: {
            if (!incoming.is_open) if (try incoming.open()) |failure| break :step failure;
            const end = try incoming.fill(buffer);
            const bytes = buffer[0..incoming.filled];
            if (bytes.len > 0) {
                destination.writeAll(bytes) catch return error.WriteFailed;
                checksum.update(bytes);
                incoming.received += bytes.len;
                call.progress();
            }
            // Nothing is missing, however the connection ended.
            if (incoming.expected != null and incoming.received == incoming.expected.?) break;
            switch (end) {
                .more => continue,
                .complete => if (incoming.expected == null) break else break :step Call.disconnected,
                .failed => |failure| break :step failure,
            }
        };
        incoming.close();
        if (incoming.received == 0) {
            // Nothing ties the download to this version yet.
            incoming.request = request;
            incoming.expected = null;
            incoming.checksum = null;
        }
        if (incoming.received > 0 and incoming.request.generation == null) {
            // The rest could come from another version.
            call.report.record(failure);
            return failure.code.toError();
        }
        try call.recover(failure);
    }
    destination.flush() catch return error.WriteFailed;
    if (incoming.checksum) |expected| {
        if (!std.mem.eql(u8, &expected, &Call.encodeCrc(checksum.final()))) {
            return call.dataLoss("the checksum of the content differs from that of the object");
        }
    }
    call.report.clear(incoming.http_status);
    return .{ .generation = incoming.request.generation, .size = incoming.received };
}

const get_media: gax.Method = .{
    .name = "ObjectsGet",
    .http_method = .GET,
    .bindings = &.{.{ .path = "/storage/v1/b/{bucket}/o/{object}" }},
    .timeout = .zero, // Unused: see DownloadOptions.
    .style = .discovery,
};

/// The response that is being received. Must not move while it is open.
const Incoming = struct {
    call: *Call,
    /// Holds the newest request.
    arena: std.heap.ArenaAllocator,
    /// Names the version of the object once that is known.
    request: v1.ObjectsGetRequest,
    options: DownloadOptions,
    /// Undefined unless "is_open".
    exchange: http.Exchange = undefined,
    is_open: bool = false,
    http_status: u16 = 0,
    /// How many bytes have been written to the destination.
    received: u64 = 0,
    /// How many there will be in all.
    expected: ?u64 = null,
    /// That of the whole object, if that is what is being downloaded.
    checksum: ?[Call.encoded_crc_len]u8 = null,
    /// How much of the buffer the last call of "fill" has used.
    filled: usize = 0,

    fn deinit(in: *Incoming) void {
        in.close();
        in.arena.deinit();
    }

    fn close(in: *Incoming) void {
        if (!in.is_open) return;
        in.exchange.close();
        in.is_open = false;
    }

    /// Asks for the bytes that are missing.
    fn open(in: *Incoming) gax.Error!?Failure {
        const call = in.call;
        _ = in.arena.reset(.retain_capacity);
        call.countAttempt();
        return try call.watched(openNow, .{in}) orelse {
            in.close();
            return Call.stalled;
        };
    }

    fn openNow(in: *Incoming) gax.Error!?Failure {
        const call = in.call;
        const t = call.transport;
        const arena = in.arena.allocator();
        const bound = try call.bind(arena, get_media, in.request);

        var headers: std.ArrayList(std.http.Header) = .empty;
        switch (t.authorize(arena)) {
            .headers => |own| try headers.appendSlice(arena, own),
            .failed => |outcome| switch (outcome) {
                .failure => |failure| return failure,
                .fatal => |err| return err,
                .success, .too_large, .malformed => unreachable,
            },
        }
        const start = in.options.offset + in.received;
        const is_range = start > 0 or in.options.length != null;
        if (is_range) try headers.append(arena, .{
            .name = "range",
            .value = if (in.options.length) |length|
                try std.fmt.allocPrint(arena, "bytes={d}-{d}", .{ start, in.options.offset + (length - 1) })
            else
                try std.fmt.allocPrint(arena, "bytes={d}-", .{start}),
        });

        var captures = [_]http.Capture{
            .{ .name = "x-goog-generation", .buffer = try arena.alloc(u8, 32) },
            .{ .name = "x-goog-hash", .buffer = try arena.alloc(u8, 256) },
            .{ .name = "content-range", .buffer = try arena.alloc(u8, 96) },
            .{ .name = "content-length", .buffer = try arena.alloc(u8, 32) },
            .{ .name = "xontent-encoding", .buffer = try arena.alloc(u8, 32) },
            .{ .name = "x-goog-stored-content-encoding", .buffer = try arena.alloc(u8, 32) },
        };
        in.exchange.open(&t.http_client, .{
            .method = .GET,
            .url = try std.fmt.allocPrint(arena, "{s}&alt=media", .{bound.url}),
            .headers = headers.items,
            // Otherwise the service would decompress what is stored compressed,
            // and neither its ranges nor its checksum would fit.
            .accept_encoding = "gzip",
            .any_content_encoding = true,
            .captures = &captures,
            .max_response_bytes = gax.Transport.max_response_bytes,
        }) catch |err| switch (err) {
            error.RequestFailed => return Call.disconnected,
            error.OutOfMemory, error.Canceled => |e| return e,
        };
        in.is_open = true;
        errdefer in.exchange.abandon();
        in.http_status = @backingInt(in.exchange.status);
        if (in.exchange.status.class() != .success) {
            const body = in.exchange.readBody(arena, gax.Transport.max_response_bytes) catch |err| switch (err) {
                error.RequestFailed => return Call.disconnected,
                error.OutOfMemory, error.Canceled => |e| return e,
            };
            return .fromResponse(arena, in.http_status, body orelse "");
        }
        const generation, const hashes, const content_range, const content_length, const encoding, const stored_encoding = values: {
            var values: [captures.len]?[]const u8 = undefined;
            for (&values, &captures) |*value, *capture| value.* = capture.value();
            break :values values;
        };
        try in.check(is_range, start, generation, content_range, content_length);
        if (encoding) |e| if (std.ascii.eqlIgnoreCase(e, "gzip") and !std.ascii.eqlIgnoreCase(stored_encoding orelse "", "gzip")) {
            return call.invalidResponse(in.http_status, "the service compressed the content");
        };
        if (in.options.offset == 0 and in.options.length == null) in.checksum = in.checksum orelse findCrc(hashes orelse "");
        return null;
    }

    /// Checks that the response holds the bytes from "start" of the right
    /// version, and notes which version that is and how many bytes there are.
    fn check(in: *Incoming, is_range: bool, start: u64, generation_text: ?[]const u8, content_range: ?[]const u8, content_length: ?[]const u8) gax.Error!void {
        const call = in.call;
        if (generation_text) |text| {
            const generation = std.fmt.parseInt(i64, text, 10) catch return call.invalidResponse(in.http_status, "the object's generation is not a number");
            if (in.request.generation) |wanted| if (wanted != generation) return call.invalidResponse(in.http_status, "the service sent another version of the object");
            in.request.generation = generation;
        }
        var length: ?u64 = null;
        if (is_range) {
            const range = if (in.http_status == 206) parseContentRange(content_range orelse "") else null;
            if (range == null or range.?.first != start) return call.invalidResponse(in.http_status, "the service sent another part of the object");
            length = range.?.last - range.?.first + 1;
        } else if (in.http_status != 200) {
            return call.invalidResponse(in.http_status, "the service did not send the whole object");
        } else if (content_length) |text| {
            length = std.fmt.parseInt(u64, text, 10) catch null;
        }
        const total = if (length) |n| in.received +| n else return;
        if (in.options.length) |limit| if (total > limit) return call.invalidResponse(in.http_status, "the service sent another part of the object");
        if (in.expected) |before| if (before != total) return call.invalidResponse(in.http_status, "the size of the object has changed");
        in.expected = total;
    }

    const End = union(enum) { more, complete, failed: Failure };

    /// Receives bytes until "buffer" is full or there are no more.
    fn fill(in: *Incoming, buffer: []u8) gax.Error!End {
        in.filled = 0;
        const result = try in.call.watched(fillNow, .{ in, buffer }) orelse {
            in.exchange.abandon();
            return .{ .failed = Call.stalled };
        };
        return result;
    }

    fn fillNow(in: *Incoming, buffer: []u8) gax.Error!End {
        while (in.filled < buffer.len) {
            const arrived = in.exchange.body.buffered();
            const part = arrived[0..@min(arrived.len, buffer.len - in.filled)];
            if (part.len > 0) {
                @memcpy(buffer[in.filled..][0..part.len], part);
                in.exchange.body.toss(part.len);
                in.filled += part.len;
                in.call.watch.touch();
                continue;
            }
            const progress = in.exchange.waitForBody() catch |err| switch (err) {
                error.RequestFailed => {
                    in.exchange.abandon();
                    return .{ .failed = Call.disconnected };
                },
                error.OutOfMemory, error.Canceled => |e| {
                    in.exchange.abandon();
                    return e;
                },
            };
            switch (progress) {
                .more => {},
                .complete => return .complete,
                .closed => return .{ .failed = Call.disconnected },
            }
        }
        return .more;
    }
};

/// Finds the CRC32C in the value of an x-goog-hash header, such as
/// "crc32c=n03x6A==,md5=Ojk9c3dhfxgoKVVHYwFbHQ==".
fn findCrc(hashes: []const u8) ?[Call.encoded_crc_len]u8 {
    var parts = std.mem.tokenizeAny(u8, hashes, ", ");
    while (parts.next()) |part| {
        const value = std.mem.cutPrefix(u8, part, "crc32c=") orelse continue;
        if (value.len == Call.encoded_crc_len) return value[0..Call.encoded_crc_len].*;
    }
    return null;
}

/// Parses a value such as "bytes 0-99/1234".
fn parseContentRange(text: []const u8) ?struct { first: u64, last: u64 } {
    const range = std.mem.cutPrefix(u8, text, "bytes ") orelse return null;
    const dash = std.mem.findScalar(u8, range, '-') orelse return null;
    const slash = std.mem.findScalarPos(u8, range, dash, '/') orelse return null;
    const first = std.fmt.parseInt(u64, range[0..dash], 10) catch return null;
    const last = std.fmt.parseInt(u64, range[dash + 1 .. slash], 10) catch return null;
    if (last < first or last == std.math.maxInt(u64)) return null;
    return .{ .first = first, .last = last };
}
