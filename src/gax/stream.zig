const std = @import("std");
const auth = @import("google_cloud_auth");
const wkt = @import("google_cloud_wkt");
const errors = @import("errors.zig");
const options_ = @import("options.zig");
const Transport = @import("Transport.zig");
const http = auth.internal.http;
const Allocator = std.mem.Allocator;
const Error = errors.Error;
const Failure = errors.Failure;

/// The responses of a method that sends many, in the order in which they
/// arrive. Client methods return it. The client must outlive it and must not
/// move. Do not use one from several tasks at once.
///
/// CallOptions.diagnostics must outlive the stream too, and serve no other call
/// meanwhile.
///
/// The call's time limit applies to the wait for the first response, and then
/// to each wait for another one, so it does not limit the stream as a whole.
/// Only failures before the first response are retried.
pub fn Stream(comptime T: type) type {
    return struct {
        incoming: *Incoming,

        const Self = @This();

        /// Sends the request, and waits for the first response or the end of the
        /// stream. For generated code.
        pub fn start(transport: *Transport, comptime method: options_.Method, request: anytype, options: options_.CallOptions) Error!Self {
            const incoming = try Incoming.create(transport, .{
                .timeout = options.timeout orelse transport.timeout orelse method.timeout,
                .diagnostics = options.diagnostics,
                .ambiguous_error = mayHoldError(T),
            });
            errdefer incoming.destroy();
            const success = try transport.execute(incoming.request_arena.allocator(), method, request, options, incoming);
            incoming.first = success.body;
            return .{ .incoming = incoming };
        }

        /// Closes the connection if responses are still to come.
        pub fn deinit(stream: *Self) void {
            stream.incoming.destroy();
            stream.* = undefined;
        }

        /// Waits for the next response, and returns null after the last one. The
        /// response is valid until the next call or deinit. An error ends the
        /// stream: later calls return it again.
        pub fn next(stream: *Self) Error!?*const T {
            const incoming = stream.incoming;
            if (incoming.failed) |err| return err;
            return stream.nextOrFail() catch |err| {
                incoming.failed = err;
                return err;
            };
        }

        fn nextOrFail(stream: *Self) Error!?*const T {
            const incoming = stream.incoming;
            const text = try incoming.nextText() orelse return null;
            const arena = incoming.arena.allocator();
            const response = try arena.create(T);
            response.* = wkt.json.decode(T, arena, text) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.InvalidProtoJson => {
                    incoming.report().record(.{
                        .code = .internal,
                        .http_status = incoming.http_status,
                        .message = "a response in the stream is not valid ProtoJSON",
                    });
                    return error.InvalidResponse;
                },
            };
            return response;
        }
    };
}

/// The data that a method sends little by little, such as the events of a model's
/// answer. Client methods return it. The rules of Stream apply, with a piece of
/// data in place of a response.
pub const RawStream = struct {
    incoming: *Incoming,

    /// Sends the request, and waits for the first data or the end of the stream.
    /// For generated code.
    pub fn start(transport: *Transport, comptime method: options_.Method, request: anytype, options: options_.CallOptions) Error!RawStream {
        const incoming = try Incoming.create(transport, .{
            .timeout = options.timeout orelse transport.timeout orelse method.timeout,
            .diagnostics = options.diagnostics,
            .ambiguous_error = true,
            .raw = true,
        });
        errdefer incoming.destroy();
        const success = try transport.execute(incoming.request_arena.allocator(), method, request, options, incoming);
        incoming.first = success.body;
        return .{ .incoming = incoming };
    }

    /// Closes the connection if data is still to come.
    pub fn deinit(stream: *RawStream) void {
        stream.incoming.destroy();
        stream.* = undefined;
    }

    /// Waits for more data, and returns null after the last. Pieces are never
    /// empty, but can begin and end anywhere, even inside a character. The data is
    /// valid until the next call or deinit. An error ends the stream: later calls
    /// return it again.
    pub fn next(stream: *RawStream) Error!?[]const u8 {
        const incoming = stream.incoming;
        if (incoming.failed) |err| return err;
        return incoming.nextText() catch |err| {
            incoming.failed = err;
            return err;
        };
    }

    /// Such as "text/event-stream". Empty if the service did not say.
    pub fn contentType(stream: *const RawStream) []const u8 {
        return stream.header("content-type") orelse "";
    }

    /// Returns the value of a response header, in any case, or null.
    pub fn header(stream: *const RawStream, name: []const u8) ?[]const u8 {
        return @import("headers.zig").find(stream.incoming.headers, name);
    }
};

/// Whether the JSON form of a response can have a key "error".
fn mayHoldError(comptime T: type) bool {
    if (T == wkt.Struct or T == wkt.Any) return true;
    if (@hasField(T, "error")) return true;
    inline for (@typeInfo(T).@"struct".field_types) |F| {
        if (@typeInfo(F) != .optional) continue;
        const Child = @typeInfo(F).optional.child;
        if (@typeInfo(Child) == .@"union" and @hasField(Child, "error")) return true;
    }
    return false;
}

/// The part of a stream that does not depend on the type of its responses. The
/// body is a JSON array with one object per response, unless it is raw.
const Incoming = struct {
    transport: *Transport,
    settings: Settings,
    /// Holds the request.
    request_arena: std.heap.ArenaAllocator,
    /// Holds the newest response.
    arena: std.heap.ArenaAllocator,
    /// Undefined unless "is_open".
    exchange: http.Exchange = undefined,
    is_open: bool = false,
    /// Whether the stream has ended as it should.
    at_end: bool = false,
    http_status: u16 = 0,
    splitter: Splitter = .{},
    /// The text of the newest response, as far as it has arrived.
    text: std.ArrayList(u8) = .empty,
    /// The first response, until next returns it. Empty if there is none.
    first: []const u8 = "",
    failed: ?Error = null,
    /// Those of the response, if it is raw.
    headers: []const std.http.Header = &.{},

    const Settings = struct {
        timeout: std.Io.Duration,
        diagnostics: ?*errors.Diagnostics,
        /// Whether a key "error" may belong to a response.
        ambiguous_error: bool,
        /// Whether the body is not JSON. Each piece of it counts as a response.
        raw: bool = false,
    };

    fn create(transport: *Transport, settings: Settings) Allocator.Error!*Incoming {
        const allocator = transport.safe.allocator();
        const in = try allocator.create(Incoming);
        in.* = .{
            .transport = transport,
            .settings = settings,
            .request_arena = .init(allocator),
            .arena = .init(allocator),
        };
        return in;
    }

    fn destroy(in: *Incoming) void {
        in.close();
        in.arena.deinit();
        in.request_arena.deinit();
        in.transport.safe.allocator().destroy(in);
    }

    fn close(in: *Incoming) void {
        if (!in.is_open) return;
        // Keeps the connection only if the body has been read to its end.
        in.exchange.close();
        in.is_open = false;
    }

    fn report(in: *const Incoming) errors.Reporter {
        return .{ .io = in.transport.http_client.io, .diagnostics = in.settings.diagnostics };
    }

    /// Makes one attempt, up to the first response. See Transport.execute.
    pub fn receive(in: *Incoming, t: *Transport, arena: Allocator, request: http.Request) Transport.Outcome {
        in.close();
        in.at_end = false;
        in.splitter = .{};
        in.clearResponse();

        var kept: http.KeptHeaders = .{ .arena = arena };
        var adjusted = request;
        if (in.settings.raw) {
            adjusted.any_content_encoding = true;
            adjusted.keep_headers = &kept;
        }
        in.exchange.open(&t.http_client, adjusted) catch |err| return .fromError(err);
        in.headers = kept.list;
        in.is_open = true;
        in.http_status = @backingInt(in.exchange.status);
        if (in.exchange.status.class() == .success) return in.receiveNext();
        const body = in.exchange.readBody(arena, request.max_response_bytes) catch |err| return .fromError(err);
        const text = body orelse return .{ .too_large = in.http_status };
        return .{ .failure = if (in.settings.raw) .fromRawResponse(arena, in.http_status, text) else .fromResponse(arena, in.http_status, text) };
    }

    /// Returns the JSON text of the next response or the next piece of raw data, or
    /// null at the end.
    fn nextText(in: *Incoming) Error!?[]const u8 {
        if (in.first.len > 0) {
            defer in.first = "";
            return in.first;
        }
        if (in.at_end) return null;
        in.clearResponse();
        const outcome = in.takeBuffered() orelse auth.internal.callWithTimeout(
            in.transport.http_client.io,
            .{ .duration = .{ .raw = in.settings.timeout, .clock = .awake } },
            receiveNext,
            .{in},
        ) catch |err| switch (err) {
            error.Timeout => {
                in.report().record(.{
                    .code = .deadline_exceeded,
                    .http_status = in.http_status,
                    .message = "no response arrived within the time limit",
                });
                return error.DeadlineExceeded;
            },
            error.ConcurrencyUnavailable, error.Canceled => |e| return e,
        };
        return switch (try outcome.check(in.report())) {
            .success => |success| if (success.body.len > 0) success.body else null,
            .failure => |failure| failure.code.toError(),
        };
    }

    fn clearResponse(in: *Incoming) void {
        in.text = .empty;
        _ = in.arena.reset(.{ .retain_with_limit = 1024 * 1024 });
    }

    /// Waits for the next response. At the end of the stream its body is empty.
    fn receiveNext(in: *Incoming) Transport.Outcome {
        while (true) {
            if (in.takeBuffered()) |outcome| return outcome;
            const progress = in.exchange.waitForBody() catch |err| return .fromError(err);
            if (in.settings.raw and progress == .closed) return .unknown_end;
            const may_end = in.settings.raw and progress == .complete or switch (progress) {
                .more => continue,
                // An empty body has no responses.
                .complete => in.splitter.place == .before_array or in.splitter.place == .after_array,
                .closed => in.splitter.place == .after_array,
            };
            if (!may_end) return .{ .malformed = in.http_status };
            in.at_end = true;
            return .{ .success = .{ .http_status = in.http_status, .body = "" } };
        }
    }

    /// Like receiveNext, but never waits. Returns null if it would have to.
    fn takeBuffered(in: *Incoming) ?Transport.Outcome {
        const arena = in.arena.allocator();
        const body = in.exchange.body;
        if (in.settings.raw) {
            if (body.bufferedLen() == 0) return null;
            const piece = arena.dupe(u8, body.buffered()) catch |err| return .{ .fatal = err };
            body.toss(piece.len);
            return .{ .success = .{ .http_status = in.http_status, .body = piece } };
        }
        while (body.bufferedLen() > 0) {
            const bytes = body.buffered();
            const step = in.splitter.advance(bytes) catch return .{ .malformed = in.http_status };
            const part = bytes[step.start..step.end];
            if (in.text.items.len + part.len > Transport.max_response_bytes) return .{ .too_large = in.http_status };
            in.text.appendSlice(arena, part) catch |err| return .{ .fatal = err };
            body.toss(step.end);
            if (!step.complete) continue;
            const text = in.text.items;
            const failure = Failure.fromStream(arena, in.http_status, text, in.settings.ambiguous_error) catch |err| return .{ .fatal = err };
            if (failure) |f| return .{ .failure = f };
            return .{ .success = .{ .http_status = in.http_status, .body = text } };
        }
        return null;
    }
};

/// Finds the objects in the text of a JSON array that arrives in pieces. Checks
/// only what it needs to; decoding each object checks the rest.
const Splitter = struct {
    place: enum { before_array, before_first, after_object, after_comma, after_array } = .before_array,
    /// How many objects and arrays are open, not counting the outer array.
    depth: usize = 0,
    in_string: bool = false,
    escaped: bool = false,

    const Step = struct {
        /// The part of the bytes that belongs to an object.
        start: usize,
        /// How many bytes were used.
        end: usize,
        /// Whether the object ends here.
        complete: bool,
    };

    /// Uses up "bytes", or as much as completes the next object.
    fn advance(s: *Splitter, bytes: []const u8) error{Malformed}!Step {
        var start: usize = 0;
        if (s.depth == 0) {
            while (try s.skip(bytes[start..])) start += 1;
            if (start == bytes.len) return .{ .start = start, .end = start, .complete = false };
        }
        for (bytes[start..], start..) |c, i| {
            if (s.in_string) {
                if (s.escaped) {
                    s.escaped = false;
                } else switch (c) {
                    '\\' => s.escaped = true,
                    '"' => s.in_string = false,
                    else => {},
                }
            } else switch (c) {
                '"' => s.in_string = true,
                '{', '[' => s.depth += 1,
                '}', ']' => {
                    s.depth -= 1;
                    if (s.depth == 0) return .{ .start = start, .end = i + 1, .complete = true };
                },
                else => {},
            }
        }
        return .{ .start = start, .end = bytes.len, .complete = false };
    }

    /// Whether the first byte lies between objects. False at the start of an
    /// object and if there are no bytes.
    fn skip(s: *Splitter, bytes: []const u8) error{Malformed}!bool {
        if (bytes.len == 0) return false;
        switch (bytes[0]) {
            ' ', '\t', '\r', '\n' => return true,
            '[' => if (s.place != .before_array) return error.Malformed else {
                s.place = .before_first;
            },
            ',' => if (s.place != .after_object) return error.Malformed else {
                s.place = .after_comma;
            },
            ']' => if (s.place != .before_first and s.place != .after_object) return error.Malformed else {
                s.place = .after_array;
            },
            '{' => if (s.place != .before_first and s.place != .after_comma) return error.Malformed else {
                s.place = .after_object;
                return false;
            },
            else => return error.Malformed,
        }
        return true;
    }
};
