const std = @import("std");
const wkt = @import("google_cloud_wkt");
const testing = std.testing;
const bind = @import("binding.zig").bind;
const Method = @import("options.zig").Method;

const Color = enum(i32) { none = 0, red = 1, _ };
const Thing = struct { name: []const u8 = "", labels: wkt.Map([]const u8) = .{} };
const Nested = struct { version: i32 = 0, tags: []const []const u8 = &.{} };
const Request = struct {
    name: []const u8 = "",
    thing: ?Thing = null,
    page_size: i32 = 0,
    filter: []const u8 = "",
    data: []const u8 = "",
    color: Color = .none,
    deep: bool = false,
    options: ?Nested = null,
    update_mask: ?wkt.FieldMask = null,
    since: ?wkt.Timestamp = null,
    things: []const Thing = &.{},
    choice: ?ChoiceOneof = null,

    pub const ChoiceOneof = union(enum) { pick_a: i64, pick_b: []const u8 };
    pub const proto_meta: wkt.Meta = .{ .bytes = &.{"data"} };
};

const alt = "%24alt=json%3Benum-encoding%3Dint";

fn method(comptime bindings: []const Method.Binding) Method {
    return .{ .name = "DoThing", .http_method = .GET, .bindings = bindings, .timeout = .fromSeconds(60) };
}

fn expectBound(comptime m: Method, request: Request, url: []const u8, body: ?[]const u8) !void {
    return expectBoundAs(Request, m, request, url, body);
}

fn expectBoundAs(comptime T: type, comptime m: Method, request: T, url: []const u8, body: ?[]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const result = try bind(arena.allocator(), m, "https://x", request);
    if (result == .invalid) {
        std.debug.print("{s}\n", .{result.invalid});
        return error.UnexpectedInvalid;
    }
    try testing.expectEqualStrings(url, result.bound.url);
    if (body) |expected| try testing.expectEqualStrings(expected, result.bound.body.?) else try testing.expectEqual(null, result.bound.body);
}

fn expectInvalid(comptime m: Method, request: Request, message_part: []const u8) !void {
    return expectInvalidAs(Request, m, request, message_part);
}

fn expectInvalidAs(comptime T: type, comptime m: Method, request: T, message_part: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const result = try bind(arena.allocator(), m, "https://x", request);
    try testing.expect(std.mem.find(u8, result.invalid, message_part) != null);
}

const get = method(&.{
    .{ .path = "/v1/{name=projects/*/things/*}:go" },
    .{ .path = "/v1/{name=projects/*/locations/*/things/*}:go" },
});

test "the first matching binding is used" {
    try expectBound(get, .{ .name = "projects/p/things/t" }, "https://x/v1/projects/p/things/t:go?" ++ alt, null);
    try expectBound(get, .{ .name = "projects/p/locations/l/things/t" }, "https://x/v1/projects/p/locations/l/things/t:go?" ++ alt, null);
}

test "a name that matches no binding is invalid, and the message names the field" {
    for ([_][]const u8{
        "",                     "projects/p",           "projects//things/t", "projects/p/things/t/", "/projects/p/things/t",
        "projects/p/things/..", "projects/../things/t", "projects/p/other/t",
    }) |name| try expectInvalid(get, .{ .name = name }, "name like \"projects/*/things/*\"");
}

test "a binding can have a verb of its own" {
    const mixed = comptime method(&.{
        .{ .path = "/v1/{name=projects/*}" },
        .{ .http_method = .POST, .path = "/v1/{name=things/*}", .body = .all },
    });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const first = try bind(arena.allocator(), mixed, "https://x", Request{ .name = "projects/p" });
    try testing.expectEqual(.GET, first.bound.http_method);
    const second = try bind(arena.allocator(), mixed, "https://x", Request{ .name = "things/t" });
    try testing.expectEqual(.POST, second.bound.http_method);
    try testing.expectEqualStrings("{}", second.bound.body.?);
}

test "an enum in the path is written as its proto name" {
    const by_color = comptime method(&.{.{ .path = "/v1/colors/{color}" }});
    try expectBound(by_color, .{ .color = .red }, "https://x/v1/colors/RED?" ++ alt, null);
    // A value that this version of the library does not know.
    try expectBound(by_color, .{ .color = @fromBackingInt(7) }, "https://x/v1/colors/7?" ++ alt, null);
    try expectInvalid(by_color, .{}, "color like \"*\"");
}

const Item = struct {
    title: []const u8 = "",
    is_open: ?bool = null,
    labels: wkt.Map([]const u8) = .{},
    site: ?Site = null,
    sizes: []const i32 = &.{},
    updated: ?wkt.Timestamp = null,

    const Site = struct { main_page: []const u8 = "", deep: ?Deep = null };
    const Deep = struct { level: ?i32 = null, deeper: ?*const Deep = null };
    pub const proto_meta: wkt.Meta = .{ .json_names = &.{.{ .field = "is_open", .json = "isOPEN" }} };
};
const ItemRequest = struct {
    bucket: []const u8 = "",
    object: []const u8 = "",
    if_match: ?i64 = null,
    body: ?Item = null,
    clear: []const []const u8 = &.{},
};
const patch_item: Method = .{
    .name = "ItemsPatch",
    .http_method = .PATCH,
    .bindings = &.{.{ .path = "/v1/b/{bucket}/o/{object}", .body = .{ .field = "body" } }},
    .timeout = .fromSeconds(60),
    .style = .discovery,
};

test "the discovery style sends a path variable as one segment, and explicit zeros" {
    try expectBoundAs(ItemRequest, patch_item, .{
        .bucket = "b",
        .object = "a/../ü?#%.txt",
        .if_match = 0,
        .body = .{ .is_open = false },
    }, "https://x/v1/b/b/o/a%2F..%2F%C3%BC%3F%23%25.txt?ifMatch=0&prettyPrint=false", "{\"isOPEN\":false}");
    // A proxy could resolve these.
    for ([_][]const u8{ "", ".", ".." }) |object| {
        try expectInvalidAs(ItemRequest, patch_item, .{ .bucket = "b", .object = object }, "object like \"*\"");
    }
    const named = comptime named: {
        var m = patch_item;
        m.bindings = &.{.{ .path = "/v1/{object=**}" }};
        break :named m;
    };
    try expectBoundAs(ItemRequest, named, .{ .object = "a/b c", .bucket = "b" }, "https://x/v1/a/b%20c?bucket=b&prettyPrint=false", null);
    try expectInvalidAs(ItemRequest, named, .{ .object = "a/../b" }, "object like \"**\"");
}

test "cleared fields are sent as null" {
    const url = "https://x/v1/b/b/o/o?prettyPrint=false";
    const base: ItemRequest = .{ .bucket = "b", .object = "o" };
    const cases = [_]struct { ?Item, []const []const u8, []const u8 }{
        .{ null, &.{"is_open"}, "{\"isOPEN\":null}" },
        .{ .{ .title = "t", .sizes = &.{1} }, &.{ "title", "sizes", "updated" }, "{\"title\":null,\"sizes\":null,\"updated\":null}" },
        .{ .{ .labels = .{ .entries = &.{.{ .key = "a", .value = "1" }} } }, &.{"labels.b.c"}, "{\"labels\":{\"a\":\"1\",\"b.c\":null}}" },
        .{ .{ .site = .{ .main_page = "m" } }, &.{"site.deep.level"}, "{\"site\":{\"mainPage\":\"m\",\"deep\":{\"level\":null}}}" },
        .{ null, &.{"site.deep.deeper.deeper.level"}, "{\"site\":{\"deep\":{\"deeper\":{\"deeper\":{\"level\":null}}}}}" },
        .{ null, &.{ "labels", "labels.env", "site", "site.deep.level" }, "{\"labels\":null,\"site\":null}" },
        .{ null, &.{ "site", "labels" }, "{\"site\":null,\"labels\":null}" },
        .{ null, &.{ "site", "site.main_page" }, "{\"site\":null}" },
    };
    for (cases) |case| {
        var request = base;
        request.body, request.clear, const expected = case;
        try expectBoundAs(ItemRequest, patch_item, request, url, expected);
    }
    for ([_][]const u8{ "", "gone", "isOPEN", "title.x", "updated.seconds", "sizes.0", "site.gone", "site." }) |path| {
        var request = base;
        request.clear = &.{path};
        var buffer: [64]u8 = undefined;
        try expectInvalidAs(ItemRequest, patch_item, request, try std.fmt.bufPrint(&buffer, "clear names {s}, which the body does not have", .{path}));
    }
}

test "** matches the rest of a name, which may be nothing" {
    const file = comptime method(&.{.{ .path = "/v1/{name=repos/*/files/**}:read" }});
    try expectBound(file, .{ .name = "repos/r/files/a" }, "https://x/v1/repos/r/files/a:read?" ++ alt, null);
    try expectBound(file, .{ .name = "repos/r/files/a/b c/d%2Fe" }, "https://x/v1/repos/r/files/a/b%20c/d%252Fe:read?" ++ alt, null);
    try expectBound(file, .{ .name = "repos/r/files" }, "https://x/v1/repos/r/files:read?" ++ alt, null);
    for ([_][]const u8{
        "",                 "repos/r",            "repos/r/other/a",  "repos//files/a",       "repos/r/files/",
        "repos/r/files/a/", "repos/r/files/a//b", "repos/r/files/..", "repos/r/files/a/../b", "repos/r/files/a/.",
        "/repos/r/files/a",
    }) |name| try expectInvalid(file, .{ .name = name }, "name like \"repos/*/files/**\"");

    const any = comptime method(&.{.{ .path = "/v1/{name=**}/versions" }});
    try expectBound(any, .{ .name = "a" }, "https://x/v1/a/versions?" ++ alt, null);
    try expectBound(any, .{ .name = "a/b/c" }, "https://x/v1/a/b/c/versions?" ++ alt, null);
    for ([_][]const u8{ "", "/", "/a", "a/", ".", "a/.." }) |name| try expectInvalid(any, .{ .name = name }, "name like \"**\"");

    // The first binding that fits is used, so a ** can take over later ones.
    const several = comptime method(&.{ .{ .path = "/v1/{name=a/*}" }, .{ .path = "/v2/{name=a/**}" }, .{ .path = "/v3/{name=**}" } });
    try expectBound(several, .{ .name = "a/b" }, "https://x/v1/a/b?" ++ alt, null);
    try expectBound(several, .{ .name = "a/b/c" }, "https://x/v2/a/b/c?" ++ alt, null);
    try expectBound(several, .{ .name = "b/c" }, "https://x/v3/b/c?" ++ alt, null);
}

test "integers can be path variables" {
    const Run = struct { project: []const u8 = "p", id: i64 = 0, size: u64 = 0, inner: ?Numbered = null, wrapped: ?i32 = null };
    const run = comptime method(&.{.{ .path = "/v1/projects/{project}/runs/{id}:go", .body = .all }});
    try expectBoundAs(Run, run, .{ .id = 12, .size = 3 }, "https://x/v1/projects/p/runs/12:go?" ++ alt, "{\"size\":\"3\"}");
    try expectBoundAs(Run, run, .{ .id = std.math.minInt(i64) }, "https://x/v1/projects/p/runs/-9223372036854775808:go?" ++ alt, "{}");
    try expectBoundAs(Run, run, .{}, "https://x/v1/projects/p/runs/0:go?" ++ alt, "{}");

    const size = comptime method(&.{.{ .path = "/v1/{size}" }});
    try expectBoundAs(Run, size, .{ .project = "", .size = std.math.maxInt(u64) }, "https://x/v1/18446744073709551615?" ++ alt, null);
    const nested = comptime method(&.{.{ .path = "/v1/{inner.id}/{wrapped}" }});
    try expectBoundAs(Run, nested, .{ .inner = .{ .id = 7 }, .wrapped = 0 }, "https://x/v1/7/0?project=p&" ++ alt, null);
    try expectInvalidAs(Run, nested, .{ .inner = .{ .id = 7 } }, "wrapped like \"*\"");
    try expectInvalidAs(Run, nested, .{ .wrapped = 0 }, "inner.id like \"*\"");
}

const Numbered = struct { id: u32 = 0 };

test "path values are percent-encoded" {
    try expectBound(get, .{ .name = "projects/p q/things/a?b#c%" }, "https://x/v1/projects/p%20q/things/a%3Fb%23c%25:go?" ++ alt, null);
}

test "a method of a service that uses enum names does not ask for numbers, and sends names" {
    const Direction = enum(i32) {
        undefined_direction = 0,
        ingress = 516931221,
        _,
        pub const send_names = true;
    };
    const ByDirection = struct { direction: Direction = .undefined_direction, other: Direction = .undefined_direction };
    const m: Method = comptime .{
        .name = "List",
        .http_method = .GET,
        .bindings = &.{.{ .path = "/v1/{direction}" }},
        .timeout = .fromSeconds(60),
        .enums = .names,
    };
    try expectBoundAs(ByDirection, m, .{ .direction = .ingress, .other = .ingress }, "https://x/v1/INGRESS?other=INGRESS&%24alt=json", null);
    try expectBoundAs(ByDirection, m, .{ .direction = .ingress, .other = @fromBackingInt(7) }, "https://x/v1/INGRESS?other=7&%24alt=json", null);
}

test "remaining fields become query parameters" {
    try expectBound(get, .{
        .name = "projects/p/things/t",
        .page_size = 5,
        .filter = "a=b&c",
        .data = "\xfb\xff",
        .color = .red,
        .deep = true,
        .options = .{ .version = 3, .tags = &.{ "x", "y z" } },
        .update_mask = .{ .paths = &.{ "labels", "page_size" } },
        .since = .{ .seconds = 0 },
        .choice = .{ .pick_a = 7 },
    }, "https://x/v1/projects/p/things/t:go?pageSize=5&filter=a%3Db%26c&data=%2B%2F8%3D&color=1&deep=true" ++
        "&options.version=3&options.tags=x&options.tags=y%20z&updateMask=labels%2CpageSize" ++
        "&since=1970-01-01T00%3A00%3A00Z&pickA=7&" ++ alt, null);
}

test "optional fields are sent when set, even to zero" {
    const Optional = struct {
        name: ?[]const u8 = null,
        count: ?u32 = null,
        flag: ?bool = null,
        text: ?[]const u8 = null,
        data: ?[]const u8 = null,
        pub const proto_meta: wkt.Meta = .{ .bytes = &.{"data"} };
    };
    const url = "https://x/v1/projects/p/things/t:go?";
    try expectBoundAs(Optional, get, .{ .name = "projects/p/things/t" }, url ++ alt, null);
    try expectBoundAs(Optional, get, .{
        .name = "projects/p/things/t",
        .count = 0,
        .flag = false,
        .text = "",
        .data = "",
    }, url ++ "count=0&flag=false&text=&data=&" ++ alt, null);
    try expectBoundAs(Optional, get, .{ .name = "projects/p/things/t", .data = "\xfb\xff" }, url ++ "data=%2B%2F8%3D&" ++ alt, null);
    try expectInvalidAs(Optional, get, .{ .count = 1 }, "name like");
}

test "repeated messages cannot be query parameters" {
    try expectInvalid(get, .{ .name = "projects/p/things/t", .things = &.{.{}} }, "query parameter");
}

test "free-form fields cannot be query parameters, but can be a body" {
    const Freeform = struct {
        name: []const u8 = "projects/p/things/t",
        object: ?wkt.Struct = null,
        value: ?wkt.Value = null,
        list: ?wkt.ListValue = null,
        objects: []const wkt.Struct = &.{},
        values: []const wkt.Value = &.{},
        lists: []const wkt.ListValue = &.{},
    };
    for ([_]Freeform{
        .{ .object = .{} }, .{ .value = .null }, .{ .list = &.{} }, .{ .objects = &.{.{}} }, .{ .values = &.{.null} }, .{ .lists = &.{&.{}} },
    }) |request| try expectInvalidAs(Freeform, get, request, "query parameter");
    const m = comptime method(&.{.{ .path = "/v1/{name=projects/*/things/*}", .body = .{ .field = "object" } }});
    const object: wkt.Struct = .{ .entries = &.{.{ .key = "entries", .value = .{ .number = 1 } }} };
    try expectBoundAs(Freeform, m, .{ .object = object }, "https://x/v1/projects/p/things/t?" ++ alt, "{\"entries\":1}");
    try expectBoundAs(Freeform, m, .{}, "https://x/v1/projects/p/things/t?" ++ alt, "{}");
    const list_body = comptime method(&.{.{ .path = "/v1/{name=projects/*/things/*}", .body = .{ .field = "list" } }});
    try expectBoundAs(Freeform, list_body, .{}, "https://x/v1/projects/p/things/t?" ++ alt, "[]");
    // Any body would be a value that the caller did not give.
    const value_body = comptime method(&.{.{ .path = "/v1/{name=projects/*/things/*}", .body = .{ .field = "value" } }});
    try expectBoundAs(Freeform, value_body, .{ .value = .null }, "https://x/v1/projects/p/things/t?" ++ alt, "null");
    try expectInvalidAs(Freeform, value_body, .{}, "field value is not set");
}

test "body * holds every field outside the path" {
    const m = comptime method(&.{.{ .path = "/v1/{name=projects/*}:go", .body = .all }});
    try expectBound(m, .{ .name = "projects/p", .page_size = 5 }, "https://x/v1/projects/p:go?" ++ alt, "{\"pageSize\":5}");
    try expectBound(m, .{ .name = "projects/p" }, "https://x/v1/projects/p:go?" ++ alt, "{}");
}

test "body * leaves out a nested path field but keeps its siblings" {
    const Sized = struct { name: []const u8 = "", size: i32 = 0 };
    const Holder = struct { name: []const u8 = "", thing: ?Sized = null };
    const m = comptime method(&.{.{ .path = "/v1/{thing.name=things/*}", .body = .all }});
    try expectBoundAs(Holder, m, .{ .thing = .{ .name = "things/t", .size = 2 } }, "https://x/v1/things/t?" ++ alt, "{\"thing\":{\"size\":2}}");
    try expectBoundAs(Holder, m, .{ .name = "n", .thing = .{ .name = "things/t" } }, "https://x/v1/things/t?" ++ alt, "{\"name\":\"n\",\"thing\":{}}");
}

test "a named body keeps nested path fields, and the rest go in the query" {
    const m = comptime method(&.{.{ .path = "/v1/{thing.name=things/*}", .body = .{ .field = "thing" } }});
    try expectBound(m, .{
        .thing = .{ .name = "things/t", .labels = .{ .entries = &.{.{ .key = "a", .value = "b" }} } },
        .update_mask = .{ .paths = &.{ "labels", "topics" } },
    }, "https://x/v1/things/t?updateMask=labels%2Ctopics&" ++ alt, "{\"name\":\"things/t\",\"labels\":{\"a\":\"b\"}}");
    try expectInvalid(m, .{}, "thing.name like \"things/*\"");
}

test "non-finite numbers use their JSON names" {
    const Numbers = struct { name: []const u8 = "", a: f64 = 0, b: f32 = 0, c: f64 = 0, d: f64 = 0 };
    try expectBoundAs(Numbers, get, .{
        .name = "projects/p/things/t",
        .a = std.math.nan(f64),
        .b = std.math.inf(f32),
        .c = -std.math.inf(f64),
        .d = 1.5,
    }, "https://x/v1/projects/p/things/t:go?a=NaN&b=Infinity&c=-Infinity&d=1.5&" ++ alt, null);
}

test "very large and very small numbers are sent in exponent form" {
    const Numbers = struct { name: []const u8 = "", a: f64 = 0, b: f32 = 0 };
    try expectBoundAs(Numbers, get, .{
        .name = "projects/p/things/t",
        .a = -1.5e300,
        .b = 1e-7,
    }, "https://x/v1/projects/p/things/t:go?a=-1.5e300&b=1e-7&" ++ alt, null);
}

test "parameter names are percent-encoded" {
    const Inner = struct {
        ref: []const u8 = "",
        pub const proto_meta: wkt.Meta = .{ .json_names = &.{.{ .field = "ref", .json = "$ref" }} };
    };
    const Outer = struct {
        name: []const u8 = "",
        inner: ?Inner = null,
        pub const proto_meta: wkt.Meta = .{ .json_names = &.{.{ .field = "inner", .json = "a&b" }} };
    };
    try expectBoundAs(Outer, get, .{ .name = "projects/p/things/t", .inner = .{ .ref = "r" } }, "https://x/v1/projects/p/things/t:go?a%26b.%24ref=r&" ++ alt, null);
}

test "Any cannot be a query parameter" {
    const Holder = struct { name: []const u8 = "", detail: ?wkt.Any = null };
    try expectInvalidAs(Holder, get, .{ .name = "projects/p/things/t", .detail = .{} }, "query parameter");
}

test "long paths and large messages compile" {
    const Large = struct {
        a_rather_long_parent_field_name: ?Parent = null,
        another_rather_long_field_name_1: []const u8 = "",
        another_rather_long_field_name_2: []const u8 = "",
        another_rather_long_field_name_3: []const u8 = "",
        another_rather_long_field_name_4: []const u8 = "",
        another_rather_long_field_name_5: []const u8 = "",
        another_rather_long_field_name_6: []const u8 = "",
        another_rather_long_field_name_7: []const u8 = "",
        another_rather_long_field_name_8: []const u8 = "",

        const Parent = struct { a_rather_long_resource_name: []const u8 = "" };
    };
    const pattern = "organizations/*/locations/*/environments/*/collections/*/repositories/*/packages/*/versions/*";
    const m = comptime method(&.{
        .{ .path = "/v1/{a_rather_long_parent_field_name.a_rather_long_resource_name=projects/*/" ++ pattern ++ "}:doSomethingWithAVeryLongVerb" },
        .{ .path = "/v1/{a_rather_long_parent_field_name.a_rather_long_resource_name=folders/*/" ++ pattern ++ "}:doSomethingWithAVeryLongVerb" },
        .{ .path = "/v1/{a_rather_long_parent_field_name.a_rather_long_resource_name=" ++ pattern ++ "}:doSomethingWithAVeryLongVerb" },
    });
    const name = "organizations/o/locations/l/environments/e/collections/c/repositories/r/packages/p/versions/v";
    try expectBoundAs(
        Large,
        m,
        .{ .a_rather_long_parent_field_name = .{ .a_rather_long_resource_name = name }, .another_rather_long_field_name_8 = "x" },
        "https://x/v1/" ++ name ++ ":doSomethingWithAVeryLongVerb?anotherRatherLongFieldName8=x&" ++ alt,
        null,
    );
    try expectInvalidAs(Large, m, .{}, "a_rather_long_resource_name like \"projects/*/organizations/*");
}

test "values that JSON cannot represent are refused" {
    try expectInvalid(get, .{ .name = "projects/p/things/t", .filter = "\xff" }, "field filter holds a value");
    try expectInvalid(get, .{ .name = "projects/p/things/t", .since = .{ .nanos = -5 } }, "field since holds a value");
}
