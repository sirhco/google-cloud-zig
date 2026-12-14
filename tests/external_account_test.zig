const std = @import("std");
const auth = @import("google_cloud_auth");
const fake = @import("fake_server");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const gpa = testing.allocator;
const io = testing.io;

const audience = "//iam.googleapis.com/projects/1/locations/global/workloadIdentityPools/pool/providers/github";
const jwt_type = "urn:ietf:params:oauth:token-type:jwt";
const email = "robot@p.iam.gserviceaccount.com";
const scope = "https://www.googleapis.com/auth/cloud-platform";
const impersonation_url = "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/" ++ email ++ ":generateAccessToken";
const sts_body = "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Atoken-exchange" ++
    "&audience=%2F%2Fiam.googleapis.com%2Fprojects%2F1%2Flocations%2Fglobal%2FworkloadIdentityPools%2Fpool%2Fproviders%2Fgithub" ++
    "&scope=https%3A%2F%2Fwww.googleapis.com%2Fauth%2Fcloud-platform" ++
    "&requested_token_type=urn%3Aietf%3Aparams%3Aoauth%3Atoken-type%3Aaccess_token" ++
    "&subject_token_type=urn%3Aietf%3Aparams%3Aoauth%3Atoken-type%3Ajwt" ++
    "&subject_token=";

/// Plays the three servers: the one that supplies the identity token, Google's
/// Security Token Service, and the IAM Credentials API.
const Servers = struct {
    subject: fake.Reply = .{ .body = "{\"count\":1,\"value\":\"identity+1\"}" },
    sts: fake.Reply = .{ .body = "{\"access_token\":\"federated\",\"issued_token_type\":\"t\",\"token_type\":\"Bearer\",\"expires_in\":3600}" },
    iam: fake.Reply = .{ .body = "{\"accessToken\":\"impersonated\",\"expireTime\":\"2030-01-01T00:00:00Z\"}" },
    http: *fake.FakeServer = undefined,

    fn start(s: *Servers) !void {
        s.http = try .create(gpa, io, s, handle);
    }

    fn handle(context: ?*anyopaque, _: Allocator, _: usize, request: fake.Recorded) anyerror!fake.Reply {
        const s: *Servers = @ptrCast(@alignCast(context.?));
        if (std.mem.startsWith(u8, request.target, "/subject")) return s.subject;
        if (std.mem.eql(u8, request.target, "/sts")) return s.sts;
        if (std.mem.startsWith(u8, request.target, "/v1/projects/-/serviceAccounts/")) return s.iam;
        return .{ .status = .not_found };
    }
};

/// A temporary directory with a credential file that the environment points to.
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
        return .{ .env = .init(gpa), .tmp = tmp, .dir = dir };
    }

    fn deinit(f: *Fixture) void {
        f.env.deinit();
        gpa.free(f.dir);
        f.tmp.cleanup();
    }

    /// Writes a credential file. "source" is the JSON of its credential_source,
    /// and "extra" is added to its other members.
    fn writeFile(f: *Fixture, source: []const u8, extra: []const u8) !void {
        const text = try std.fmt.allocPrint(gpa, "{{\"type\":\"external_account\",\"audience\":\"" ++ audience ++
            "\",\"subject_token_type\":\"" ++ jwt_type ++ "\",\"token_url\":\"https://sts.googleapis.com/v1/token\"," ++
            "\"credential_source\":{s}{s}}}", .{ source, extra });
        defer gpa.free(text);
        try f.writeText(text);
    }

    fn writeText(f: *Fixture, text: []const u8) !void {
        try f.tmp.dir.writeFile(io, .{ .sub_path = "credentials.json", .data = text });
        const path = try std.fs.path.join(gpa, &.{ f.dir, "credentials.json" });
        defer gpa.free(path);
        try f.env.put("GOOGLE_APPLICATION_CREDENTIALS", path);
    }

    fn lookup(f: *Fixture, allocator: Allocator, servers: ?*Servers) !auth.ApplicationDefault {
        return .init(allocator, io, &f.env, .{
            .diagnostics = &f.diagnostics,
            .sts_url = if (servers) |s| try s.http.url("/sts") else "http://127.0.0.1:1/sts",
            .iam_url = if (servers) |s| try s.http.url("") else "http://127.0.0.1:1",
        });
    }

    fn expectFailure(f: *Fixture, expected: auth.Error, message_part: []const u8) !void {
        errdefer std.debug.print("wanted \"{s}\", got \"{s}\"\n", .{ message_part, f.diagnostics.message() });
        if (f.lookup(gpa, null)) |found| {
            var adc = found;
            adc.deinit();
            return error.UnexpectedSuccess;
        } else |err| try testing.expectEqual(expected, err);
        try testing.expect(std.mem.find(u8, f.diagnostics.message(), message_part) != null);
        try testing.expect(std.mem.find(u8, f.diagnostics.message(), "SECRET") == null);
    }
};

fn expectRequest(request: fake.Recorded, method: std.http.Method, target: []const u8, authorization: ?[]const u8, body: []const u8) !void {
    try testing.expectEqual(method, request.method);
    try testing.expectEqualStrings(target, request.target);
    if (authorization) |expected| {
        try testing.expectEqualStrings(expected, request.header("authorization") orelse "none");
    } else try testing.expectEqual(null, request.header("authorization"));
    try testing.expectEqualStrings(body, request.body);
}

/// The file that the google-github-actions/auth action writes.
fn writeGitHubFile(f: *Fixture, servers: *Servers, extra: []const u8) !void {
    const source = try std.fmt.allocPrint(gpa, "{{\"url\":\"{s}\",\"headers\":{{\"Authorization\":\"Bearer request-token\"}}," ++
        "\"format\":{{\"type\":\"json\",\"subject_token_field_name\":\"value\"}}}}", .{try servers.http.url("/subject?api-version=2.0&audience=a")});
    defer gpa.free(source);
    try f.writeFile(source, extra);
}

test "an identity token from a URL is exchanged and used to act as a service account" {
    var f = try Fixture.init();
    defer f.deinit();
    var servers: Servers = .{};
    try servers.start();
    defer servers.http.destroy();
    try writeGitHubFile(&f, &servers, ",\"quota_project_id\":\"quota\",\"service_account_impersonation_url\":\"" ++ impersonation_url ++ "\"");

    var adc = try f.lookup(gpa, &servers);
    defer adc.deinit();
    try testing.expect(adc.source == .external_account);
    try testing.expect(!adc.credentials().allows_insecure_endpoint);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..2) |_| {
        const headers = try adc.credentials().getHeaders(arena.allocator(), null);
        try testing.expectEqual(2, headers.len);
        try testing.expectEqualStrings("Bearer impersonated", headers[0].value);
        try testing.expectEqualStrings("quota", headers[1].value);
    }

    // The second call used the cached token.
    try testing.expectEqual(3, servers.http.requestCount());
    try expectRequest(servers.http.request(0), .GET, "/subject?api-version=2.0&audience=a", "Bearer request-token", "");
    try expectRequest(servers.http.request(1), .POST, "/sts", null, sts_body ++ "identity%2B1");
    try testing.expectEqualStrings("application/x-www-form-urlencoded", servers.http.request(1).header("content-type").?);
    try expectRequest(servers.http.request(2), .POST, "/v1/projects/-/serviceAccounts/" ++ email ++ ":generateAccessToken", "Bearer federated", "{\"scope\":[\"" ++ scope ++ "\"],\"lifetime\":\"3600s\"}");
}

test "an identity token from a file is read again for every refresh" {
    var f = try Fixture.init();
    defer f.deinit();
    // The token is always close to expiry, so every call refreshes it.
    var servers: Servers = .{ .sts = .{ .body = "{\"access_token\":\"federated\",\"expires_in\":100}" } };
    try servers.start();
    defer servers.http.destroy();
    const cases = [_]struct { format: []const u8, contents: [2][]const u8 }{
        .{ .format = "", .contents = .{ "first", "second\n" } },
        .{ .format = ",\"format\":{\"type\":\"text\"}", .contents = .{ "first", "second" } },
        .{
            .format = ",\"format\":{\"type\":\"json\",\"subject_token_field_name\":\"token\"}",
            .contents = .{ "{\"token\":\"first\"}", "{\"other\":[1],\"token\":\"second\"}" },
        },
    };
    for (cases, 0..) |case, i| {
        const source = try std.fmt.allocPrint(gpa, "{{\"file\":\"{s}/token\"{s}}}", .{ f.dir, case.format });
        defer gpa.free(source);
        try f.writeFile(source, "");
        var adc = try f.lookup(gpa, &servers);
        defer adc.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        for (case.contents, [_][]const u8{ "first", "second" }, 0..) |contents, token, j| {
            try f.tmp.dir.writeFile(io, .{ .sub_path = "token", .data = contents });
            const headers = try adc.credentials().getHeaders(arena.allocator(), null);
            try testing.expectEqualStrings("Bearer federated", headers[0].value);
            const expected = try std.mem.concat(arena.allocator(), u8, &.{ sts_body, token });
            try expectRequest(servers.http.request(2 * i + j), .POST, "/sts", null, expected);
        }
    }
}

test "the lifetime of a service account's token can be chosen" {
    var f = try Fixture.init();
    defer f.deinit();
    var servers: Servers = .{};
    try servers.start();
    defer servers.http.destroy();
    const impersonation = ",\"service_account_impersonation_url\":\"" ++ impersonation_url ++ "\",\"service_account_impersonation\":";
    try writeGitHubFile(&f, &servers, impersonation ++ "{\"token_lifetime_seconds\":600}");
    var adc = try f.lookup(gpa, &servers);
    defer adc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = try adc.credentials().getHeaders(arena.allocator(), null);
    try testing.expectEqualStrings("{\"scope\":[\"" ++ scope ++ "\"],\"lifetime\":\"600s\"}", servers.http.request(2).body);

    for ([_][]const u8{ "599", "43201", "-1" }) |seconds| {
        const extra = try std.fmt.allocPrint(arena.allocator(), impersonation ++ "{{\"token_lifetime_seconds\":{s}}}", .{seconds});
        try writeGitHubFile(&f, &servers, extra);
        try f.expectFailure(error.InvalidCredentials, "token_lifetime_seconds");
    }
}

test "a credential file cannot send tokens to other servers" {
    var f = try Fixture.init();
    defer f.deinit();
    const token_urls = [_][]const u8{
        "https://evil.example/v1/token",
        "http://sts.googleapis.com/v1/token",
        "https://sts.googleapis.com.evil.example/v1/token",
        "https://sts.googleapis.com@evil.example/v1/token",
        "https://sts.googleapis.com/v1/token?x=SECRET",
        "",
    };
    for (token_urls) |url| {
        const text = try std.fmt.allocPrint(gpa, "{{\"type\":\"external_account\",\"audience\":\"" ++ audience ++ "\",\"subject_token_type\":\"t\"," ++
            "\"token_url\":\"{s}\",\"credential_source\":{{\"file\":\"/token\"}}}}", .{url});
        defer gpa.free(text);
        try f.writeText(text);
        try f.expectFailure(error.InvalidCredentials, "token_url is not");
    }

    const accounts_url = "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/";
    const impersonation_urls = [_][]const u8{
        "https://evil.example/v1/projects/-/serviceAccounts/" ++ email ++ ":generateAccessToken",
        "http://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/" ++ email ++ ":generateAccessToken",
        accounts_url ++ email ++ ":signBlob",
        accounts_url ++ ":generateAccessToken",
        accounts_url ++ "../../x:generateAccessToken",
        accounts_url ++ "a?b=SECRET:generateAccessToken",
        accounts_url ++ "a%2Fb:generateAccessToken",
        accounts_url ++ "a\\r\\nb:generateAccessToken",
        accounts_url ++ "..:generateAccessToken",
        "",
    };
    for (impersonation_urls) |url| {
        const extra = try std.fmt.allocPrint(gpa, ",\"service_account_impersonation_url\":\"{s}\"", .{url});
        defer gpa.free(extra);
        try f.writeFile("{\"file\":\"/token\"}", extra);
        try f.expectFailure(error.InvalidCredentials, "service_account_impersonation_url is not");
    }

    const source_urls = [_][]const u8{
        "http://evil.example/SECRET",
        "http://127.0.0.1.evil.example/",
        "http://127.0.0.1@evil.example/",
        "http://localhost:80@evil.example/",
        "http://169.254.169.254.evil.example/",
        "http://127.0.0.%31/",
        // std.http.Client cannot connect to these.
        "http://[::1]:5000/token",
        "https://[::1]/token",
        "HTTP://127.0.0.1/",
        "HTTPS://host.example/",
        "https://host_.example:x/",
        "https://user:SECRET@host.example/",
        "https://host.example/a b",
        "https://host.example/\\r\\nx-injected: 1",
        "https:///path",
        "https://",
        "ftp://127.0.0.1/",
        "file:///etc/passwd",
        "SECRET",
        "",
    };
    for (source_urls) |url| {
        const source = try std.fmt.allocPrint(gpa, "{{\"url\":\"{s}\"}}", .{url});
        defer gpa.free(source);
        try f.writeFile(source, "");
        try f.expectFailure(error.InvalidCredentials, "credential_source.url");
    }
}

test "identity tokens can come from https servers, the same machine and the cloud's metadata server" {
    var f = try Fixture.init();
    defer f.deinit();
    const urls = [_][]const u8{
        "https://token.example/path?query=1",
        "https://token.example:8443",
        "http://localhost:5000/token",
        "http://127.0.0.1/token",
        "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01",
    };
    for (urls) |url| {
        const source = try std.fmt.allocPrint(gpa, "{{\"url\":\"{s}\",\"headers\":{{\"Metadata\":\"True\"}}}}", .{url});
        defer gpa.free(source);
        try f.writeFile(source, "");
        var adc = try f.lookup(gpa, null);
        adc.deinit();
    }
}

test "unusable credential files are explained" {
    var f = try Fixture.init();
    defer f.deinit();
    const file = "{\"file\":\"/token\"}";
    const cases = [_]struct { []const u8, []const u8, auth.Error, []const u8 }{
        .{ "{\"environment_id\":\"aws1\",\"url\":\"http://169.254.169.254/\"}", "", error.UnsupportedCredentialType, "AWS" },
        .{ "{\"executable\":{\"command\":\"/SECRET\"}}", "", error.UnsupportedCredentialType, "program" },
        .{ "{\"certificate\":{\"use_default_certificate_config\":true}}", "", error.UnsupportedCredentialType, "certificate" },
        .{ file, ",\"workforce_pool_user_project\":\"p\"", error.UnsupportedCredentialType, "workforce" },
        .{ file, ",\"client_id\":\"SECRET\"", error.UnsupportedCredentialType, "client_id" },
        .{ "{}", "", error.InvalidCredentials, "credential_source" },
        .{ "{\"file\":\"\"}", "", error.InvalidCredentials, "credential_source.file" },
        .{ "[]", "", error.InvalidCredentials, "not a credential file" },
        .{ "{\"file\":\"/token\",\"format\":{\"type\":\"xml\"}}", "", error.InvalidCredentials, "format" },
        .{ "{\"file\":\"/token\",\"format\":{\"type\":\"json\"}}", "", error.InvalidCredentials, "subject_token_field_name" },
        .{ "{\"url\":\"https://host.example/\",\"headers\":{\"Content-Length\":\"5\"}}", "", error.InvalidCredentials, "headers" },
        .{ "{\"url\":\"https://host.example/\",\"headers\":{\"transfer-encoding\":\"chunked\"}}", "", error.InvalidCredentials, "headers" },
        .{ "{\"url\":\"https://host.example/\",\"headers\":{\"HOST\":\"a\"}}", "", error.InvalidCredentials, "headers" },
        .{ "{\"url\":\"https://host.example/\",\"headers\":{\"Connection\":\"close\"}}", "", error.InvalidCredentials, "headers" },
        .{ "{\"url\":\"https://host.example/\",\"headers\":{\"Accept-Encoding\":\"gzip\"}}", "", error.InvalidCredentials, "headers" },
        .{ "{\"url\":\"https://host.example/\",\"headers\":{\"a:b\":\"SECRET\"}}", "", error.InvalidCredentials, "headers" },
        .{ "{\"url\":\"https://host.example/\",\"headers\":{\"\":\"SECRET\"}}", "", error.InvalidCredentials, "headers" },
        .{ "{\"url\":\"https://host.example/\",\"headers\":{\"a\":\"SECRET\\r\\nb: c\"}}", "", error.InvalidCredentials, "headers" },
        .{ file, ",\"quota_project_id\":\"SECRET\\n\"", error.InvalidCredentials, "quota_project_id" },
    };
    for (cases) |case| {
        try f.writeFile(case[0], case[1]);
        try f.expectFailure(case[2], case[3]);
    }
    const incomplete = [_]struct { []const u8, []const u8 }{
        .{ "{\"type\":\"external_account\"}", "audience is missing" },
        .{ "{\"type\":\"external_account\",\"audience\":\"" ++ audience ++ "\"}", "subject_token_type is missing" },
        .{ "{\"type\":\"external_account\",\"audience\":\"" ++ audience ++ "\",\"subject_token_type\":\"t\",\"credential_source\":" ++ file ++ "}", "token_url is not" },
        .{ "{\"type\":\"external_account\",\"audience\":\"" ++ audience ++ "\",\"subject_token_type\":\"t\",\"token_url\":\"https://sts.googleapis.com/v1/token\"}", "credential_source is missing" },
    };
    for (incomplete) |case| {
        try f.writeText(case[0]);
        try f.expectFailure(error.InvalidCredentials, case[1]);
    }
    const prefix = "{\"type\":\"external_account\",\"subject_token_type\":\"t\",";
    // As gcloud writes it for a client certificate.
    try f.writeText(prefix ++ "\"audience\":\"" ++ audience ++ "\",\"token_url\":\"https://sts.mtls.googleapis.com/v1/token\"," ++
        "\"credential_source\":{\"certificate\":{\"use_default_certificate_config\":true}}}");
    try f.expectFailure(error.UnsupportedCredentialType, "certificate");
    const rest = "\",\"token_url\":\"https://sts.googleapis.com/v1/token\",\"credential_source\":" ++ file ++ "}";
    try f.writeText(prefix ++ "\"audience\":\"//iam.googleapis.com/locations/global/workforcePools/p/providers/x" ++ rest);
    try f.expectFailure(error.UnsupportedCredentialType, "workforce");
    // As for Kubernetes clusters in a fleet.
    try f.writeText(prefix ++ "\"audience\":\"identitynamespace:p.svc.id.goog:https://provider" ++ rest);
    var adc = try f.lookup(gpa, null);
    adc.deinit();
}

test "failures of each server are classified and explained without leaking tokens" {
    const cases = [_]struct { servers: Servers, requests: usize, expected: auth.Error, message: []const u8 }{
        .{
            .servers = .{ .subject = .{ .status = .forbidden, .body = "SECRET" } },
            .requests = 1,
            .expected = error.TokenRefreshRejected,
            .message = "identity token: HTTP 403",
        },
        .{
            .servers = .{ .subject = .{ .status = .service_unavailable, .body = "SECRET" } },
            .requests = 1,
            .expected = error.TokenRefreshFailed,
            .message = "identity token: HTTP 503",
        },
        .{
            .servers = .{ .subject = .{ .status = .found, .headers = &.{.{ .name = "location", .value = "/subject-elsewhere" }} } },
            .requests = 1,
            .expected = error.TokenRefreshFailed,
            .message = "identity token: HTTP 302",
        },
        .{
            .servers = .{ .subject = .{ .body = "SECRET" } },
            .requests = 1,
            .expected = error.TokenRefreshFailed,
            .message = "not the expected JSON",
        },
        .{
            .servers = .{ .subject = .{ .body = "{\"value\":\"\",\"other\":\"SECRET\"}" } },
            .requests = 1,
            .expected = error.TokenRefreshFailed,
            .message = "identity token is empty",
        },
        .{
            .servers = .{ .sts = .{ .status = .bad_request, .body = "{\"error\":\"invalid_grant\",\"error_description\":\"rejected by the attribute condition\",\"hidden\":\"SECRET\"}" } },
            .requests = 2,
            .expected = error.TokenRefreshRejected,
            .message = "invalid_grant rejected by the attribute condition",
        },
        .{
            .servers = .{ .iam = .{ .status = .forbidden, .body = "{\"error\":{\"code\":403,\"message\":\"permission denied\",\"status\":\"PERMISSION_DENIED\",\"hidden\":\"SECRET\"}}" } },
            .requests = 3,
            .expected = error.TokenRefreshRejected,
            .message = "act as the service account: HTTP 403: permission denied",
        },
        .{
            .servers = .{ .subject = .{ .body = &@as([1024 * 1024 + 1]u8, @splat('a')) } },
            .requests = 1,
            .expected = error.TokenRefreshFailed,
            .message = "larger than",
        },
        .{
            .servers = .{ .sts = .{ .status = .bad_request, .body = "{\"error\":\"invalid_grant\",\"error_description\":\"cannot parse identity+1\"}" } },
            .requests = 2,
            .expected = error.TokenRefreshRejected,
            .message = "withheld",
        },
        .{
            .servers = .{ .sts = .{ .status = .bad_request, .body = "{\"error\":\"bad identity+1\",\"error_description\":\"expired\"}" } },
            .requests = 2,
            .expected = error.TokenRefreshRejected,
            .message = "withheld: it contains a secret) expired",
        },
        .{
            .servers = .{ .iam = .{ .status = .unauthorized, .body = "{\"error\":{\"message\":\"bad token federated\"}}" } },
            .requests = 3,
            .expected = error.TokenRefreshRejected,
            .message = "HTTP 401: (explanation withheld",
        },
        .{
            .servers = .{ .iam = .{ .status = .bad_gateway, .body = "SECRET" } },
            .requests = 3,
            .expected = error.TokenRefreshFailed,
            .message = "act as the service account: HTTP 502",
        },
        .{
            .servers = .{ .iam = .{ .body = "{\"accessToken\":\"SECRET\\r\\nx-injected: 1\"}" } },
            .requests = 3,
            .expected = error.TokenRefreshFailed,
            .message = "malformed",
        },
        .{
            .servers = .{ .iam = .{ .body = "{\"SECRET\":1}" } },
            .requests = 3,
            .expected = error.TokenRefreshFailed,
            .message = "malformed",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.message});
        var f = try Fixture.init();
        defer f.deinit();
        var servers = case.servers;
        try servers.start();
        defer servers.http.destroy();
        try writeGitHubFile(&f, &servers, ",\"service_account_impersonation_url\":\"" ++ impersonation_url ++ "\"");
        var adc = try f.lookup(gpa, &servers);
        defer adc.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var diagnostics: auth.Diagnostics = .{};
        try testing.expectError(case.expected, adc.credentials().getHeaders(arena.allocator(), &diagnostics));
        try testing.expect(std.mem.find(u8, diagnostics.message(), case.message) != null);
        for ([_][]const u8{ "SECRET", "identity+1", "federated", "request-token" }) |secret| {
            try testing.expect(std.mem.find(u8, diagnostics.message(), secret) == null);
        }
        try testing.expectEqual(case.requests, servers.http.requestCount());
    }
}

test "a missing identity token file is explained" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.writeFile("{\"file\":\"/nonexistent/identity-token\"}", "");
    var adc = try f.lookup(gpa, null);
    defer adc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diagnostics: auth.Diagnostics = .{};
    try testing.expectError(error.InvalidCredentials, adc.credentials().getHeaders(arena.allocator(), &diagnostics));
    try testing.expect(std.mem.find(u8, diagnostics.message(), "/nonexistent/identity-token") != null);
}

test "a token given instead of a path is not shown" {
    var f = try Fixture.init();
    defer f.deinit();
    for ([_][]const u8{ "eyJSECRET.x.y", "/a\\tSECRET", "/" ++ @as([256]u8, @splat('a')) ++ "SECRET" }) |path| {
        const source = try std.fmt.allocPrint(gpa, "{{\"file\":\"{s}\"}}", .{path});
        defer gpa.free(source);
        try f.writeFile(source, "");
        var adc = try f.lookup(gpa, null);
        defer adc.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var diagnostics: auth.Diagnostics = .{};
        try testing.expectError(error.InvalidCredentials, adc.credentials().getHeaders(arena.allocator(), &diagnostics));
        try testing.expect(std.mem.find(u8, diagnostics.message(), "credential_source.file") != null);
        try testing.expect(std.mem.find(u8, diagnostics.message(), "SECRET") == null);
    }
}

test "cancelling a refresh is reported as such, whichever server it waits for" {
    const hang: fake.Reply = .{ .hang = true };
    for ([_]Servers{ .{ .subject = hang }, .{ .sts = hang }, .{ .iam = hang } }, 1..) |case, requests| {
        var f = try Fixture.init();
        defer f.deinit();
        var servers = case;
        try servers.start();
        defer servers.http.destroy();
        try writeGitHubFile(&f, &servers, ",\"service_account_impersonation_url\":\"" ++ impersonation_url ++ "\"");
        var adc = try f.lookup(gpa, &servers);
        defer adc.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var future = try io.concurrent(auth.Credentials.getHeaders, .{ adc.credentials(), arena.allocator(), null });
        while (servers.http.requestCount() < requests) try io.sleep(.fromMilliseconds(5), .awake);
        try testing.expectError(error.Canceled, future.cancel(io));
    }
}

fn getHeadersWhileCanceled(credentials: auth.Credentials, arena: Allocator) auth.Error!void {
    // Taking the request and handing it back leaves it pending for certain.
    if (io.sleep(.fromSeconds(60), .awake)) |_| return else |_| io.recancel();
    _ = try credentials.getHeaders(arena, null);
}

test "cancelling while the identity token file is read is reported as such" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.writeFile("{\"file\":\"/nonexistent/identity-token\"}", "");
    var adc = try f.lookup(gpa, null);
    defer adc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var future = try io.concurrent(getHeadersWhileCanceled, .{ adc.credentials(), arena.allocator() });
    try testing.expectError(error.Canceled, future.cancel(io));
}

test "running out of memory is reported as such" {
    const refusal: fake.Reply = .{ .status = .bad_request, .body = "{\"error\":\"invalid_grant\",\"error_description\":\"expired\"}" };
    const iam_refusal: fake.Reply = .{ .status = .forbidden, .body = "{\"error\":{\"message\":\"denied\"}}" };
    for ([_]Servers{ .{}, .{ .sts = refusal }, .{ .iam = iam_refusal } }) |servers| try checkOutOfMemory(servers);
}

fn checkOutOfMemory(case: Servers) !void {
    var f = try Fixture.init();
    defer f.deinit();
    var servers = case;
    try servers.start();
    defer servers.http.destroy();
    try writeGitHubFile(&f, &servers, ",\"service_account_impersonation_url\":\"" ++ impersonation_url ++ "\"");

    var init_failures: usize = 0;
    while (true) : (init_failures += 1) {
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = init_failures });
        if (f.lookup(failing.allocator(), &servers)) |found| {
            var adc = found;
            adc.deinit();
            break;
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
    }
    try testing.expect(init_failures > 0);

    var fetch_failures: usize = 0;
    while (true) : (fetch_failures += 1) {
        var adc = try f.lookup(gpa, &servers);
        defer adc.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var failing: testing.FailingAllocator = .init(arena.allocator(), .{ .fail_index = fetch_failures });
        const result = adc.credentials().getHeaders(failing.allocator(), null);
        if (!failing.has_induced_failure) {
            const refused = case.sts.status != .ok or case.iam.status != .ok;
            if (refused) try testing.expectError(error.TokenRefreshRejected, result) else _ = try result;
            break;
        }
        try testing.expectError(error.OutOfMemory, result);
    }
    try testing.expect(fetch_failures > 0);
}

test "ExternalAccount checks options given in code too" {
    var diagnostics: auth.Diagnostics = .{};
    try testing.expectError(error.InvalidCredentials, auth.ExternalAccount.init(gpa, io, .{
        .audience = audience,
        .subject_token_type = jwt_type,
        .subject_token = .{ .source = .{ .url = .{ .url = "http://evil.example/" } } },
        .diagnostics = &diagnostics,
    }));
    try testing.expect(std.mem.find(u8, diagnostics.message(), "credential_source.url") != null);
    try testing.expectError(error.InvalidCredentials, auth.ExternalAccount.init(gpa, io, .{
        .audience = audience,
        .subject_token_type = jwt_type,
        .subject_token = .{ .source = .{ .file = "/token" } },
        .service_account = "../x",
    }));
}
