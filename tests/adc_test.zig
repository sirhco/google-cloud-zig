const std = @import("std");
const auth = @import("google_cloud_auth");
const fake = @import("fake_server");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const gpa = testing.allocator;
const io = testing.io;

const user_file =
    \\{"type":"authorized_user","client_id":"id","client_secret":"s&cret","refresh_token":"r/1","quota_project_id":"file-project"}
;
const token_reply: fake.Reply = .{ .body =
    \\{"access_token":"token-1","expires_in":3600,"token_type":"Bearer"}
};

fn alwaysToken(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
    return token_reply;
}

/// An environment map plus a temporary directory used as CLOUDSDK_CONFIG.
const Fixture = struct {
    env: std.process.Environ.Map,
    tmp: testing.TmpDir,
    dir: [:0]u8,
    diagnostics: auth.Diagnostics = .{},

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(dir);
        var env: std.process.Environ.Map = .init(gpa);
        errdefer env.deinit();
        try env.put("CLOUDSDK_CONFIG", dir);
        // Nothing listens on this port, so the metadata probe fails quickly.
        try env.put("GCE_METADATA_HOST", "127.0.0.1:1");
        return .{ .env = env, .tmp = tmp, .dir = dir };
    }

    fn deinit(f: *Fixture) void {
        f.env.deinit();
        gpa.free(f.dir);
        f.tmp.cleanup();
    }

    fn writeFile(f: *Fixture, name: []const u8, data: []const u8) !void {
        try f.tmp.dir.writeFile(io, .{ .sub_path = name, .data = data });
    }

    /// Points GOOGLE_APPLICATION_CREDENTIALS at "name" in the temporary directory.
    fn selectFile(f: *Fixture, name: []const u8) !void {
        const path = try std.fs.path.join(gpa, &.{ f.dir, name });
        defer gpa.free(path);
        try f.env.put("GOOGLE_APPLICATION_CREDENTIALS", path);
    }

    fn lookup(f: *Fixture, token_url: []const u8) auth.Error!auth.ApplicationDefault {
        return .init(gpa, io, &f.env, .{ .diagnostics = &f.diagnostics, .token_url = token_url, .probe_limit = .fromMilliseconds(500) });
    }

    fn expectFailure(f: *Fixture, expected: auth.Error, message_part: []const u8) !void {
        try testing.expectError(expected, f.lookup("http://127.0.0.1:1/token"));
        try testing.expect(std.mem.find(u8, f.diagnostics.message(), message_part) != null);
    }
};

fn expectHeader(headers: []const std.http.Header, name: []const u8, expected: ?[]const u8) !void {
    for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) {
        return testing.expectEqualStrings(expected orelse return error.UnexpectedHeader, h.value);
    };
    if (expected != null) return error.MissingHeader;
}

const well_known = "application_default_credentials.json";

test "ADC prefers GOOGLE_APPLICATION_CREDENTIALS over the well-known file" {
    var f = try Fixture.init();
    defer f.deinit();
    const server = try fake.FakeServer.create(gpa, io, null, alwaysToken);
    defer server.destroy();
    try f.writeFile(well_known, "not json");
    try f.writeFile("explicit.json", user_file);
    try f.selectFile("explicit.json");

    var adc = try f.lookup(try server.url("/token"));
    defer adc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const headers = try adc.credentials().getHeaders(arena.allocator(), null);
    try expectHeader(headers, "Authorization", "Bearer token-1");
    try expectHeader(headers, "x-goog-user-project", "file-project");

    const request = server.request(0);
    try testing.expectEqual(.POST, request.method);
    try testing.expectEqualStrings("application/x-www-form-urlencoded", request.header("content-type").?);
    try testing.expectEqualStrings("grant_type=refresh_token&client_id=id&client_secret=s%26cret&refresh_token=r%2F1", request.body);
}

test "ADC uses the well-known file, treating an empty variable as unset" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.env.put("GOOGLE_APPLICATION_CREDENTIALS", "");
    // A null counts as absent, also in members of other types of files.
    try f.writeFile(well_known, "{\"client_email\":null,\"private_key_id\":null,\"private_key\":null,\"universe_domain\":null," ++ user_file[1..]);
    var adc = try f.lookup("http://127.0.0.1:1/token");
    defer adc.deinit();
    try testing.expect(adc.source == .authorized_user);
    try testing.expect(!adc.credentials().allows_insecure_endpoint);
}

test "ADC finds the well-known file under HOME" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.env.put("CLOUDSDK_CONFIG", "");
    try f.env.put("HOME", f.dir);
    try f.tmp.dir.createDirPath(io, ".config/gcloud");
    try f.writeFile(".config/gcloud/" ++ well_known, user_file);
    var adc = try f.lookup("http://127.0.0.1:1/token");
    defer adc.deinit();
    try testing.expect(adc.source == .authorized_user);
}

test "ADC never falls through from a bad file" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.writeFile(well_known, user_file);

    try f.selectFile("missing.json");
    try f.expectFailure(error.InvalidCredentials, "missing.json");

    try f.writeFile("broken.json", "{");
    try f.selectFile("broken.json");
    try f.expectFailure(error.InvalidCredentials, "broken.json");

    try f.writeFile("incomplete.json", "{\"type\":\"authorized_user\",\"client_id\":\"id\",\"client_secret\":\"s\"}");
    try f.selectFile("incomplete.json");
    try f.expectFailure(error.InvalidCredentials, "refresh_token is missing");

    try f.writeFile("key.json", "{\"type\":\"gdch_service_account\",\"private_key\":\"SECRET\"}");
    try f.selectFile("key.json");
    try f.expectFailure(error.UnsupportedCredentialType, "gdch_service_account");
    try testing.expect(std.mem.find(u8, f.diagnostics.message(), "SECRET") == null);

    try f.env.put("GOOGLE_APPLICATION_CREDENTIALS", "");
    try f.writeFile(well_known, "[]");
    try f.expectFailure(error.InvalidCredentials, well_known);
}

test "ADC reports that nothing was found" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.expectFailure(error.CredentialsUnavailable, "gcloud auth application-default login");
}

fn metadataHandler(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
    return .{ .body = token_reply.body, .headers = &.{.{ .name = "Metadata-Flavor", .value = "Google" }} };
}

test "ADC uses the metadata server when there is no file" {
    var f = try Fixture.init();
    defer f.deinit();
    const server = try fake.FakeServer.create(gpa, io, null, metadataHandler);
    defer server.destroy();
    try f.env.put("GCE_METADATA_HOST", try server.host());
    var adc = try f.lookup("unused");
    defer adc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const headers = try adc.credentials().getHeaders(arena.allocator(), null);
    try expectHeader(headers, "Authorization", "Bearer token-1");
    try expectHeader(headers, "x-goog-user-project", null);
    const request = server.request(1);
    try testing.expectEqualStrings("/computeMetadata/v1/instance/service-accounts/default/token", request.target);
    try testing.expectEqualStrings("Google", request.header("metadata-flavor").?);
}

test "ADC ignores a server without the metadata header, and one that hangs" {
    var f = try Fixture.init();
    defer f.deinit();
    const impostor = try fake.FakeServer.create(gpa, io, null, alwaysToken);
    defer impostor.destroy();
    try f.env.put("GCE_METADATA_HOST", try impostor.host());
    try f.expectFailure(error.CredentialsUnavailable, "no credentials found");

    const silent = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{ .hang = true };
        }
    }.handle);
    defer silent.destroy();
    try f.env.put("GCE_METADATA_HOST", try silent.host());
    try f.expectFailure(error.CredentialsUnavailable, "no credentials found");
}

test "GOOGLE_CLOUD_QUOTA_PROJECT overrides the file" {
    var f = try Fixture.init();
    defer f.deinit();
    const server = try fake.FakeServer.create(gpa, io, null, alwaysToken);
    defer server.destroy();
    try f.writeFile(well_known, user_file);
    try f.env.put("GOOGLE_CLOUD_QUOTA_PROJECT", "env-project");
    var adc = try f.lookup(try server.url("/token"));
    defer adc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try expectHeader(try adc.credentials().getHeaders(arena.allocator(), null), "x-goog-user-project", "env-project");
}

test "ADC rejects a quota project that cannot be sent in a header" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.writeFile(well_known,
        \\{"type":"authorized_user","client_id":"id","client_secret":"s","refresh_token":"r","quota_project_id":"p\r\nx-injected: 1"}
    );
    try f.expectFailure(error.InvalidCredentials, "quota_project_id");
    try testing.expect(std.mem.find(u8, f.diagnostics.message(), "x-injected") == null);

    // The override replaces the file's value, so only the override has to be valid.
    try f.env.put("GOOGLE_CLOUD_QUOTA_PROJECT", "env-project");
    var adc = try f.lookup("http://127.0.0.1:1/token");
    adc.deinit();

    try f.env.put("GOOGLE_CLOUD_QUOTA_PROJECT", "p\nx-injected: 1");
    try f.expectFailure(error.InvalidCredentials, "GOOGLE_CLOUD_QUOTA_PROJECT");
    try testing.expect(std.mem.find(u8, f.diagnostics.message(), "x-injected") == null);
}

test "ADC treats an empty quota project in the file as unknown" {
    var f = try Fixture.init();
    defer f.deinit();
    const server = try fake.FakeServer.create(gpa, io, null, alwaysToken);
    defer server.destroy();
    try f.writeFile(well_known,
        \\{"type":"authorized_user","client_id":"id","client_secret":"s","refresh_token":"r","quota_project_id":""}
    );
    var adc = try f.lookup(try server.url("/token"));
    defer adc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try expectHeader(try adc.credentials().getHeaders(arena.allocator(), null), "x-goog-user-project", null);
}

test "ADC tries the metadata server when the gcloud directory cannot exist" {
    var f = try Fixture.init();
    defer f.deinit();
    // Containers often set HOME to /dev/null.
    try f.env.put("CLOUDSDK_CONFIG", "");
    try f.env.put("HOME", "/dev/null");
    try f.expectFailure(error.CredentialsUnavailable, "no credentials found");
}

test "the metadata token request does not reuse the probe's connection" {
    var f = try Fixture.init();
    defer f.deinit();
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(context: ?*anyopaque, arena: Allocator, index: usize, request: fake.Recorded) anyerror!fake.Reply {
            var reply = try metadataHandler(context, arena, index, request);
            reply.disconnect = true;
            return reply;
        }
    }.handle);
    defer server.destroy();
    try f.env.put("GCE_METADATA_HOST", try server.host());
    var adc = try f.lookup("unused");
    defer adc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const headers = try adc.credentials().getHeaders(arena.allocator(), null);
    try expectHeader(headers, "Authorization", "Bearer token-1");
}

test "ADC does not mistake running out of memory for missing credentials" {
    var f = try Fixture.init();
    defer f.deinit();
    const server = try fake.FakeServer.create(gpa, io, null, metadataHandler);
    defer server.destroy();
    try f.env.put("GCE_METADATA_HOST", try server.host());
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
        const result = auth.ApplicationDefault.init(failing.allocator(), io, &f.env, .{});
        if (!failing.has_induced_failure) {
            var adc = try result;
            adc.deinit();
            break;
        }
        try testing.expectError(error.OutOfMemory, result);
    }
    try testing.expect(fail_index > 0);
}

test "ADC does not repeat a GOOGLE_APPLICATION_CREDENTIALS value that is not a path" {
    var f = try Fixture.init();
    defer f.deinit();
    const values = [_][]const u8{
        "{\"private_key\":\"SECRET\"}",
        "SECRET\nSECRET",
        "SECRET\x7f",
        &@as([300]u8, @splat('a')) ++ "SECRET",
    };
    for (values) |value| {
        try f.env.put("GOOGLE_APPLICATION_CREDENTIALS", value);
        try f.expectFailure(error.InvalidCredentials, "GOOGLE_APPLICATION_CREDENTIALS");
        try testing.expect(std.mem.find(u8, f.diagnostics.message(), "SECRET") == null);
    }
    // A file with such a name still works, and its problems are still reported.
    try f.writeFile("{SECRET}.json", "{\"type\":\"gdch_service_account\"}");
    try f.selectFile("{SECRET}.json");
    try f.expectFailure(error.UnsupportedCredentialType, "gdch_service_account");
    try testing.expect(std.mem.find(u8, f.diagnostics.message(), "SECRET") == null);
}

const bad_hosts = [_][]const u8{
    "host\r\nx-injected: 1",
    "host/path",
    "host?query",
    "host#fragment",
    "user@host",
    "host name",
    "host:",
    "host:+80",
    "host:8_0",
    "host:65536",
    "host:80:80",
    "host%41",
    ":80",
    "::1",
    "[::1",
    "[::1]80",
    "[::1%lo0]",
    "[host]",
};

test "ADC rejects a GCE_METADATA_HOST that is not a host" {
    var f = try Fixture.init();
    defer f.deinit();
    for (bad_hosts) |host| {
        try f.env.put("GCE_METADATA_HOST", host);
        try f.expectFailure(error.InvalidCredentials, "GCE_METADATA_HOST is not a host name or address");
    }
}

test "MetadataServer rejects a host that could change its requests" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (bad_hosts ++ .{""}) |host| {
        var server = try auth.MetadataServer.init(gpa, io, .{ .host = host });
        defer server.deinit();
        try testing.expectError(error.InvalidCredentials, server.probe(.fromMilliseconds(500)));
        var diagnostics: auth.Diagnostics = .{};
        try testing.expectError(error.InvalidCredentials, server.credentials().getHeaders(arena.allocator(), &diagnostics));
        try testing.expect(std.mem.find(u8, diagnostics.message(), "not a host name or address") != null);
    }
    // These are valid, but nothing answers there.
    for ([_][]const u8{ "127.0.0.1:1", "localhost:1", "[::1]:1", "[::ffff:127.0.0.1]:1" }) |host| {
        var server = try auth.MetadataServer.init(gpa, io, .{ .host = host });
        defer server.deinit();
        try testing.expect(!try server.probe(.fromMilliseconds(500)));
    }
}

test "credentials reject a quota project that cannot be sent in a header" {
    const server = try fake.FakeServer.create(gpa, io, null, alwaysToken);
    defer server.destroy();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for ([_][]const u8{ "p\r\nx-injected: 1", "" }) |project| {
        var user = try auth.AuthorizedUser.init(gpa, io, .{
            .client_id = "id",
            .client_secret = "s",
            .refresh_token = "r",
            .quota_project = project,
            .token_url = try server.url("/token"),
        });
        defer user.deinit();
        var metadata = try auth.MetadataServer.init(gpa, io, .{ .host = try server.host(), .quota_project = project });
        defer metadata.deinit();
        for ([_]auth.Credentials{ user.credentials(), metadata.credentials() }) |credentials| {
            var diagnostics: auth.Diagnostics = .{};
            try testing.expectError(error.InvalidCredentials, credentials.getHeaders(arena.allocator(), &diagnostics));
            try testing.expectEqualStrings("the quota project is not a valid project", diagnostics.message());
        }
    }
}
