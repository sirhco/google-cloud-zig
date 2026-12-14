const std = @import("std");
const discovery = @import("discovery.zig");
const testing = std.testing;

fn expectRejected(text: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var problem: []const u8 = "";
    try testing.expectError(error.Rejected, discovery.read(arena.allocator(), "x.json", "a.v1", text, &problem));
    try testing.expectEqualStrings(expected, problem);
}

/// A document with these schemas and methods.
fn document(comptime schemas: []const u8, comptime methods: []const u8) []const u8 {
    return "{\"name\":\"a\",\"rootUrl\":\"https://a.example.com/\",\"servicePath\":\"v1/\",\"schemas\":{" ++ schemas ++
        "},\"resources\":{\"things\":{\"methods\":{" ++ methods ++ "}}}}";
}

fn property(comptime schema: []const u8) []const u8 {
    return document("\"T\":{\"type\":\"object\",\"properties\":{\"somePart\":" ++ schema ++ "}}", "");
}

fn method(comptime rest: []const u8) []const u8 {
    return document("", "\"get\":{\"httpMethod\":\"GET\",\"path\":\"things/{thingId}\"" ++ rest ++ "}");
}

test "what the generator cannot express is rejected" {
    try expectRejected("[]", "x.json: not a discovery document");
    try expectRejected("{\"name\":\"a\",\"rootUrl\":\"http://a/\",\"servicePath\":\"\"}", "x.json: rootUrl: not an https address");
    try expectRejected(document("\"T\":{\"type\":\"string\"}", ""), "x.json: T: only types with properties are supported");
    try expectRejected(document("\"T\":{\"type\":\"object\",\"additionalProperties\":{\"type\":\"string\"}}", ""), "x.json: T: only types with properties are supported");
    try expectRejected(property("{}"), "x.json: a.v1.T.somePart: the type is missing");
    try expectRejected(property("{\"type\":\"string\",\"format\":\"new\"}"), "x.json: a.v1.T.somePart: the type string with the format \"new\" is not supported");
    try expectRejected(property("{\"$ref\":\"Gone\"}"), "x.json: a.v1.T.somePart: there is no type Gone");
    try expectRejected(property("{\"type\":\"array\"}"), "x.json: a.v1.T.somePart: the array has no item type");
    try expectRejected(property("{\"type\":\"array\",\"items\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}}"), "x.json: a.v1.T.somePart: the type array with the format \"\" is not supported");
    try expectRejected(property("{\"type\":\"array\",\"items\":{\"type\":\"object\",\"additionalProperties\":{\"type\":\"string\"}}}"), "x.json: a.v1.T.somePart: a map in a list or map is not supported");

    try expectRejected(method(",\"response\":{\"type\":\"string\"}"), "x.json: ThingsGet: only types with a name and free-form objects can be sent or returned");
    try expectRejected(method(""), "x.json: ThingsGet: the path variable thingId is not a parameter");
    try expectRejected(method(",\"parameters\":{\"thingId\":{\"type\":\"string\",\"location\":\"query\"}}"), "x.json: ThingsGet: the path variable thingId is not a path parameter");
    try expectRejected(method(",\"parameters\":{\"thingId\":{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\"}}}}"), "x.json: ThingsGet: the parameter thingId is not a simple value");
    try expectRejected(document("", "\"look\":{\"httpMethod\":\"HEAD\",\"path\":\"\"}"), "x.json: ThingsLook: the HTTP verb HEAD is not supported");
    try expectRejected(document("", "\"get\":{\"httpMethod\":\"GET\",\"path\":\"a/{b\"}"), "x.json: ThingsGet: unclosed variable in the path");
    try expectRejected(document("", "\"get\":{\"httpMethod\":\"GET\",\"path\":\"a\",\"response\":{\"$ref\":\"Gone\"}}"), "x.json: ThingsGet: there is no type Gone");
}
