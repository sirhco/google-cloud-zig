const std = @import("std");
const getBindings = @import("service_yaml.zig").getBindings;
const testing = std.testing;

const selector = "google.longrunning.Operations.GetOperation";

fn expectPaths(text: []const u8, expected: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const bindings = try getBindings(arena.allocator(), text, selector);
    try testing.expectEqual(expected.len, bindings.len);
    for (expected, bindings) |path, binding| {
        try testing.expectEqualStrings("GET", binding.verb);
        try testing.expectEqualStrings(path, binding.path);
        try testing.expectEqualStrings("", binding.body);
    }
}

fn expectInvalid(text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    testing.expectError(error.InvalidServiceYaml, getBindings(arena.allocator(), text, selector)) catch |err| {
        std.debug.print("accepted:\n{s}\n", .{text});
        return err;
    };
}

test "the rule is found among others in the http section" {
    try expectPaths(
        \\type: google.api.Service
        \\documentation:
        \\  rules:
        \\  - selector: google.longrunning.Operations.GetOperation
        \\    description: Not an HTTP rule.
        \\
        \\http:
        \\  rules:
        \\  - selector: google.longrunning.Operations.CancelOperation
        \\    post: '/v1/{name=operations/**}:cancel'
        \\    body: '*'
        \\  - selector: google.longrunning.Operations.GetOperation
        \\    get: '/v1/{name=operations/*}'
        \\  - selector: google.longrunning.Operations.ListOperations
        \\    get: '/v1/{name=operations}'
        \\
        \\authentication:
        \\  rules:
        \\  - selector: google.longrunning.Operations.GetOperation
        \\    oauth: {}
        \\
    , &.{"/v1/{name=operations/*}"});
}

test "additional bindings follow the first one" {
    try expectPaths(
        \\http:
        \\  rules:
        \\  - selector: google.longrunning.Operations.GetOperation
        \\    get: '/v1/{name=a/*}'
        \\    additional_bindings:
        \\    - get: '/v1/{name=b/*}'
        \\    - get: '/v1/{name=c/*}'
        \\authentication:
        \\  rules: []
    , &.{ "/v1/{name=a/*}", "/v1/{name=b/*}", "/v1/{name=c/*}" });
}

test "blank lines in a rule are skipped, and the file can end without a newline" {
    try expectPaths(
        \\http:
        \\  rules:
        \\  - selector: google.longrunning.Operations.GetOperation
        \\
        \\    get: '/v1/{name=a/*}'
        \\
        \\    additional_bindings:
        \\    - get: '/v1/{name=b/*}'
    , &.{ "/v1/{name=a/*}", "/v1/{name=b/*}" });
}

test "** may end a variable" {
    try expectPaths(
        \\http:
        \\  rules:
        \\  - selector: google.longrunning.Operations.GetOperation
        \\    get: '/v1/{name=operations/**}'
        \\    additional_bindings:
        \\    - get: '/v1/operations/{name=**}'
    , &.{ "/v1/{name=operations/**}", "/v1/operations/{name=**}" });
}

test "a rule that is missing or written differently is an error" {
    try expectInvalid("");
    try expectInvalid("http:\n  rules:\n  - selector: google.longrunning.Operations.ListOperations\n    get: '/v1/a'\n");
    const rule = "http:\n  rules:\n  - selector: " ++ selector ++ "\n";
    for ([_][]const u8{
        "",
        "    get: /v1/a\n",
        "    get: \"/v1/a\"\n",
        "    get: ''\n",
        "    get: '/v1/it''s'\n",
        "    get: '/v1/{name=**/operations}'\n",
        "    get: '/v1/**'\n",
        "    post: '/v1/a'\n",
        "    get: '/v1/a'\n    get: '/v1/b'\n",
        "    get: '/v1/a'\n    body: '*'\n",
        "    get: '/v1/a'\n    additional_bindings:\n    - post: '/v1/b'\n",
        "    get: '/v1/a'\n    additional_bindings:\n    - get: '/v1/{name=b/**/c}'\n",
        "    get: '/v1/a'\n    additional_bindings:\n    additional_bindings:\n",
        "    additional_bindings:\n    - get: '/v1/a'\n",
        "    get: '/v1/a'\n# note\n    additional_bindings:\n    - get: '/v1/b'\n",
        "    - get: '/v1/a'\n",
    }) |lines| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try expectInvalid(try std.mem.concat(arena.allocator(), u8, &.{ rule, lines }));
    }
}
