//! Compiled once for each generated module, as "module". Lets
//! tests/conformance/check.py compare this library with Google's reference
//! implementations. Reads one case a line from stdin and writes one answer a line:
//!
//!   "list"                      -> "M <type> <fields>" per message and
//!                                  "R <Service.Method> <numbers|names>" per method
//!   "M <type> <ProtoJSON>"      -> the message decoded and encoded again
//!   "R <Service.Method> <JSON>" -> {"url":..., "body":...} for the request
//!
//! A failure is answered with "ERR <reason>". Type names are relative to the
//! module's package, such as "Secret" or "Secret.Nested".

const std = @import("std");
const module = @import("module");
const gax = @import("google_cloud_gax");
const wkt = @import("google_cloud_wkt");
const Allocator = std.mem.Allocator;

const Entry = struct {
    kind: u8,
    name: []const u8,
    /// The message's field count, or the method's enum mode.
    info: []const u8,
    run: *const fn (Allocator, []const u8) anyerror![]const u8,
};

const entries: []const Entry = blk: {
    @setEvalBranchQuota(100_000_000);
    var list: []const Entry = &.{};
    for (std.meta.declarations(module)) |name| {
        const T = @field(module, name);
        if (@TypeOf(T) != type) continue;
        if (isClient(T)) {
            list = list ++ methodEntries(T, name);
        } else if (@typeInfo(T) == .@"struct") {
            list = list ++ messageEntries(T, name);
        }
    }
    break :blk list;
};

fn isClient(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "methods") and @hasDecl(T, "init");
}

fn messageEntries(comptime T: type, comptime name: []const u8) []const Entry {
    var list: []const Entry = &.{.{
        .kind = 'M',
        .name = name,
        .info = std.fmt.comptimePrint("{d}", .{@typeInfo(T).@"struct".field_names.len}),
        .run = Message(T).run,
    }};
    for (std.meta.declarations(T)) |decl| {
        const D = @field(T, decl);
        if (@TypeOf(D) == type and @typeInfo(D) == .@"struct") list = list ++ messageEntries(D, name ++ "." ++ decl);
    }
    return list;
}

fn Message(comptime T: type) type {
    return struct {
        fn run(arena: Allocator, text: []const u8) anyerror![]const u8 {
            const value = try wkt.json.decode(T, arena, text);
            return wkt.json.encodeAlloc(arena, value);
        }
    };
}

fn methodEntries(comptime Client: type, comptime service: []const u8) []const Entry {
    var list: []const Entry = &.{};
    for (std.meta.declarations(Client.methods)) |constant| {
        const method: gax.Method = @field(Client.methods, constant);
        const function = findFunction(Client, method.name) orelse continue;
        const Request = @typeInfo(@TypeOf(@field(Client, function))).@"fn".param_types[1].?;
        list = list ++ &[_]Entry{.{
            .kind = 'R',
            .name = service ++ "." ++ method.name,
            .info = @tagName(method.enums),
            .run = Call(method, Request).run,
        }};
    }
    return list;
}

/// The client's function for a method, named like it in lowerCamelCase.
fn findFunction(comptime Client: type, comptime method_name: []const u8) ?[]const u8 {
    for (std.meta.declarations(Client)) |decl| {
        if (std.ascii.eqlIgnoreCase(decl, method_name) and @typeInfo(@TypeOf(@field(Client, decl))) == .@"fn") return decl;
    }
    return null;
}

fn Call(comptime method: gax.Method, comptime Request: type) type {
    return struct {
        fn run(arena: Allocator, text: []const u8) anyerror![]const u8 {
            const request = try wkt.json.decode(Request, arena, text);
            const result = try gax.internal.bind(arena, method, "https://x", request);
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            switch (result) {
                .invalid => |reason| {
                    try jw.beginObject();
                    try jw.objectField("invalid");
                    try jw.write(reason);
                    try jw.endObject();
                },
                .bound => |bound| {
                    try jw.beginObject();
                    try jw.objectField("method");
                    try jw.write(@tagName(bound.http_method));
                    try jw.objectField("url");
                    try jw.write(bound.url);
                    try jw.objectField("body");
                    if (bound.body) |body| try jw.write(body) else try jw.write(null);
                    if (bound.raw) |raw| {
                        // Sent as the body, with its own content type.
                        try jw.objectField("raw");
                        try jw.write(try wkt.json.encodeAlloc(arena, raw));
                    }
                    try jw.endObject();
                },
            }
            return out.written();
        }
    };
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    // Some sample messages are several megabytes long.
    const in_buffer = try init.gpa.alloc(u8, 64 << 20);
    defer init.gpa.free(in_buffer);
    var stdin = std.Io.File.stdin().reader(io, in_buffer);
    var out_buffer: [1 << 16]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buffer);
    const out = &stdout.interface;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();

    while (true) {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const line = stdin.interface.takeDelimiterExclusive('\n') catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        stdin.interface.toss(1);
        if (std.mem.eql(u8, line, "list")) {
            for (entries) |entry| try out.print("{c} {s} {s}\n", .{ entry.kind, entry.name, entry.info });
            try out.writeAll("END\n");
        } else {
            try out.writeAll(answer(arena, line));
            try out.writeByte('\n');
        }
        try out.flush();
    }
}

fn answer(arena: Allocator, line: []const u8) []const u8 {
    var parts = std.mem.splitScalar(u8, line, ' ');
    const kind = parts.next() orelse return "ERR empty line";
    const name = parts.next() orelse return "ERR no name";
    const text = parts.rest();
    for (entries) |entry| {
        if (entry.kind != kind[0] or !std.mem.eql(u8, entry.name, name)) continue;
        return entry.run(arena, text) catch |err| std.fmt.allocPrint(arena, "ERR {s}", .{@errorName(err)}) catch "ERR OutOfMemory";
    }
    return "ERR unknown name";
}
