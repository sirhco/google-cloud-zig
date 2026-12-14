const std = @import("std");
const testing = std.testing;
const api = @import("api.zig");
const json = @import("json.zig");

test "descriptions of an API are read from ProtoJSON and written back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const service =
        \\{"name":"a.v1.S","methods":[{"name":"Get","requestTypeUrl":"x/a.v1.R","responseStreaming":true}],"options":[{"name":"deprecated","value":{"@type":"x/google.protobuf.BoolValue","value":true}}],"version":"v1","sourceContext":{"fileName":"a.proto"},"mixins":[{"name":"b.M","root":"v1"}],"syntax":1}
    ;
    const decoded = try json.decode(api.Api, arena.allocator(), service);
    try testing.expectEqualStrings("x/a.v1.R", decoded.methods[0].request_type_url);
    try testing.expectEqualStrings(service, try json.encodeAlloc(arena.allocator(), decoded));

    const message =
        \\{"name":"a.v1.R","fields":[{"kind":14,"cardinality":3,"number":7,"name":"kinds","typeUrl":"x/a.v1.Kind","oneofIndex":1,"packed":true,"jsonName":"kinds","defaultValue":"A"}],"oneofs":["choice"]}
    ;
    const fields = (try json.decode(api.Type, arena.allocator(), message)).fields;
    try testing.expectEqual(.type_enum, fields[0].kind);
    try testing.expectEqual(.cardinality_repeated, fields[0].cardinality);
    try testing.expectEqualStrings(message, try json.encodeAlloc(arena.allocator(), try json.decode(api.Type, arena.allocator(), message)));

    const values =
        \\{"name":"a.v1.Kind","enumvalue":[{"name":"A","number":4}],"syntax":2,"edition":"2023"}
    ;
    try testing.expectEqualStrings(values, try json.encodeAlloc(arena.allocator(), try json.decode(api.Enum, arena.allocator(), values)));
}
