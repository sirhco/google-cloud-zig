//! Chooses the one read-only call the smoke run makes for a generated module,
//! and fills its request. Everything but fill and expand runs at compile time.

const std = @import("std");
const gax = @import("google_cloud_gax");
const extra = @import("extra.zig");
const Allocator = std.mem.Allocator;

/// Where the calls go.
pub const Place = struct { project: []const u8, location: []const u8, zone: []const u8 };

/// A request field and its text, in which "{project}", "{location}" and "{zone}"
/// are replaced by the place.
pub const Fill = extra.Fill;

pub const Choice = struct {
    Client: type,
    method: gax.Method,
    /// The client's function for the method, such as "listKeyRings".
    function: []const u8,
    Request: type,
    /// T of the function's gax.Response(T).
    Response: type,
    fills: []const Fill,
    /// Whether it comes from the hand table in extra.zig.
    hand: bool,
    /// A host to use instead of the client's default.
    endpoint: ?[]const u8 = null,
};

/// The host the choice's call goes to.
pub fn endpoint(comptime choice: Choice) []const u8 {
    return choice.endpoint orelse choice.Client.default_endpoint;
}

/// The call for the module whose path, without ".zig", is "key"; null if there
/// is none. See the smoke run's spec, R1 to R3.
pub fn choose(comptime Module: type, comptime key: []const u8) ?Choice {
    @setEvalBranchQuota(10_000_000);
    if (extra.exclusionReason(key) != null) return null;
    for (extra.entries) |entry| {
        if (std.mem.eql(u8, entry.key, key)) return handChoice(Module, entry);
    }
    var best: ?Choice = null;
    for (std.meta.declarations(Module)) |name| {
        const Client = @field(Module, name);
        if (@TypeOf(Client) != type or !isClient(Client)) continue;
        for (std.meta.declarations(Client.methods)) |constant| {
            const method: gax.Method = @field(Client.methods, constant);
            if (!isListName(method.name) or !onlyGet(method) or method.raw_response) continue;
            const function = findFunction(Client, method.name) orelse continue;
            const Request = requestType(Client, function);
            const Response = responseType(Client, function) orelse continue;
            const fills = autoFills(Request, method.bindings[0].path) orelse continue;
            const candidate: Choice = .{
                .Client = Client,
                .method = method,
                .function = function,
                .Request = Request,
                .Response = Response,
                .fills = fills,
                .hand = false,
            };
            if (best == null or isBetter(candidate.method, best.?.method)) best = candidate;
        }
    }
    return best;
}

fn handChoice(comptime Module: type, comptime entry: extra.Entry) Choice {
    for (std.meta.declarations(Module)) |name| {
        const Client = @field(Module, name);
        if (@TypeOf(Client) != type or !isClient(Client)) continue;
        for (std.meta.declarations(Client.methods)) |constant| {
            const method: gax.Method = @field(Client.methods, constant);
            if (!std.mem.eql(u8, method.name, entry.method)) continue;
            if (!onlyGet(method)) @compileError(entry.key ++ ": " ++ entry.method ++ " is not a GET method");
            const function = findFunction(Client, method.name) orelse @compileError(entry.key ++ ": no function for " ++ entry.method);
            const Request = requestType(Client, function);
            for (entry.fills) |f| {
                if (!@hasField(Request, f.field) or @FieldType(Request, f.field) != []const u8)
                    @compileError(entry.key ++ ": " ++ entry.method ++ " has no string field " ++ f.field);
            }
            return .{
                .Client = Client,
                .method = method,
                .function = function,
                .Request = Request,
                .Response = responseType(Client, function) orelse @compileError(entry.key ++ ": " ++ entry.method ++ " does not return a decoded response"),
                .fills = entry.fills,
                .hand = true,
                .endpoint = entry.endpoint,
            };
        }
    }
    @compileError(entry.key ++ ": no client has a method " ++ entry.method);
}

/// Whether every URL of the method is a GET.
pub fn onlyGet(comptime method: gax.Method) bool {
    if (method.bindings.len == 0) return false;
    for (method.bindings) |binding| {
        if ((binding.http_method orelse method.http_method) != .GET) return false;
    }
    return true;
}

/// Whether a fill uses the location, which then may be repeated with "global".
pub fn hasLocation(comptime choice: Choice) bool {
    for (choice.fills) |f| {
        if (std.mem.find(u8, f.text, "{location}") != null) return true;
    }
    return false;
}

/// The request for the choice at "place". Strings come from "arena".
pub fn fill(comptime choice: Choice, arena: Allocator, place: Place) Allocator.Error!choice.Request {
    var request: choice.Request = .{};
    inline for (choice.fills) |f| @field(request, f.field) = try expand(arena, f.text, place);
    return request;
}

/// "text" with "{project}", "{location}" and "{zone}" replaced.
pub fn expand(arena: Allocator, text: []const u8, place: Place) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.findScalar(u8, rest, '{')) |open| {
        const close = std.mem.findScalarPos(u8, rest, open, '}') orelse break;
        try out.appendSlice(arena, rest[0..open]);
        const name = rest[open + 1 .. close];
        const value = if (std.mem.eql(u8, name, "project"))
            place.project
        else if (std.mem.eql(u8, name, "location"))
            place.location
        else if (std.mem.eql(u8, name, "zone"))
            place.zone
        else
            rest[open .. close + 1];
        try out.appendSlice(arena, value);
        rest = rest[close + 1 ..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

fn isClient(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "methods") and @hasDecl(T, "init");
}

fn isListName(comptime name: []const u8) bool {
    return std.mem.startsWith(u8, name, "List") or std.mem.startsWith(u8, name, "AggregatedList") or std.mem.endsWith(u8, name, "List");
}

/// Shorter first paths win; then the name first in alphabetical order.
fn isBetter(comptime a: gax.Method, comptime b: gax.Method) bool {
    const a_len = a.bindings[0].path.len;
    const b_len = b.bindings[0].path.len;
    if (a_len != b_len) return a_len < b_len;
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// The client's function for a method, named like it in lowerCamelCase, that
/// takes a client, a request and options.
fn findFunction(comptime Client: type, comptime method_name: []const u8) ?[]const u8 {
    for (std.meta.declarations(Client)) |decl| {
        if (!std.ascii.eqlIgnoreCase(decl, method_name)) continue;
        const info = @typeInfo(@TypeOf(@field(Client, decl)));
        if (info == .@"fn" and info.@"fn".param_types.len == 3) return decl;
    }
    return null;
}

fn requestType(comptime Client: type, comptime function: []const u8) type {
    return @typeInfo(@TypeOf(@field(Client, function))).@"fn".param_types[1].?;
}

fn responseType(comptime Client: type, comptime function: []const u8) ?type {
    const Return = @typeInfo(@TypeOf(@field(Client, function))).@"fn".return_type.?;
    if (@typeInfo(Return) != .error_union) return null;
    const Payload = @typeInfo(Return).error_union.payload;
    if (@typeInfo(Payload) != .@"struct" or !@hasField(Payload, "value") or !@hasField(Payload, "arena")) return null;
    return @FieldType(Payload, "value");
}

/// How to fill each variable of "path", or null if one cannot be filled.
fn autoFills(comptime Request: type, comptime path: []const u8) ?[]const Fill {
    var fills: []const Fill = &.{};
    if (std.mem.findScalar(u8, path, '{') == null) {
        // A path without variables may still need the project in its query.
        inline for (query_fills) |q| {
            if (@hasField(Request, q.field) and @FieldType(Request, q.field) == []const u8) fills = fills ++ &[_]Fill{q};
        }
        return fills;
    }
    var rest = path;
    while (std.mem.findScalar(u8, rest, '{')) |open| {
        const close = std.mem.findScalarPos(u8, rest, open, '}') orelse return null;
        const inside = rest[open + 1 .. close];
        rest = rest[close + 1 ..];
        const equals = std.mem.findScalar(u8, inside, '=');
        const field = inside[0 .. equals orelse inside.len];
        if (std.mem.findScalar(u8, field, '.') != null) return null;
        if (!@hasField(Request, field) or @FieldType(Request, field) != []const u8) return null;
        const text = (if (equals) |i| patternText(inside[i + 1 ..]) else bareText(field)) orelse return null;
        fills = fills ++ &[_]Fill{.{ .field = field, .text = text }};
    }
    return fills;
}

/// Request fields that carry the project in the query of a path without variables.
const query_fills = [_]Fill{
    .{ .field = "project", .text = "{project}" },
    .{ .field = "project_id", .text = "{project}" },
    .{ .field = "parent", .text = "projects/{project}" },
    .{ .field = "monitored_resource_container", .text = "projects/{project}" },
};

/// "*/*" is a project; otherwise collections of projects, locations, regions and
/// zones, each followed by "*", starting with projects.
fn patternText(comptime pattern: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, pattern, "*/*")) return "projects/{project}";
    var text: []const u8 = "";
    var parts = std.mem.splitScalar(u8, pattern, '/');
    var first = true;
    while (parts.next()) |collection| {
        const id = parts.next() orelse return null;
        if (!std.mem.eql(u8, id, "*")) return null;
        if (first and !std.mem.eql(u8, collection, "projects")) return null;
        const placeholder = if (std.mem.eql(u8, collection, "projects"))
            "{project}"
        else if (std.mem.eql(u8, collection, "locations") or std.mem.eql(u8, collection, "regions"))
            "{location}"
        else if (std.mem.eql(u8, collection, "zones"))
            "{zone}"
        else
            return null;
        text = text ++ (if (first) "" else "/") ++ collection ++ "/" ++ placeholder;
        first = false;
    }
    return text;
}

const project_names = [_][]const u8{ "project", "projectId", "project_id", "projectsId", "projects_id" };
const location_names = [_][]const u8{ "location", "locationsId", "locations_id", "location_id", "region" };

/// A variable without a pattern, by its name.
fn bareText(comptime field: []const u8) ?[]const u8 {
    for (project_names) |name| if (std.mem.eql(u8, field, name)) return "{project}";
    for (location_names) |name| if (std.mem.eql(u8, field, name)) return "{location}";
    if (std.mem.eql(u8, field, "zone")) return "{zone}";
    return null;
}
