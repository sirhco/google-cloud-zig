const std = @import("std");
const auth = @import("google_cloud_auth");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const gpa = testing.allocator;
const io = testing.io;

/// Made with openssl for these tests only. It has never given access to anything.
/// Its private exponent is a byte shorter than the modulus, as in 1 of 256 keys.
const key_pem = @embedFile("support/throwaway_key.pem");
const email = "robot@p.iam.gserviceaccount.com";
const url_safe = std.base64.url_safe_no_pad;

fn fixedTime(_: std.Io) std.Io.Timestamp {
    return .{ .nanoseconds = 1_800_000_000 * std.time.ns_per_s };
}

fn accountWith(private_key: []const u8) auth.Error!auth.ServiceAccount {
    return .init(gpa, io, .{ .client_email = email, .private_key_id = "key-1", .private_key = private_key, .now = fixedTime });
}

fn decodePem(arena: Allocator, pem: []const u8) ![]u8 {
    const start = std.mem.findScalar(u8, pem, '\n').?;
    const end = std.mem.find(u8, pem, "-----END").?;
    const decoder = std.base64.standard.decoderWithIgnore("\n");
    const buffer = try arena.alloc(u8, end - start);
    return buffer[0..try decoder.decode(buffer, pem[start..end])];
}

fn encodePem(arena: Allocator, der: []const u8) ![]u8 {
    const text = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(der.len));
    return std.fmt.allocPrint(arena, "-----BEGIN PRIVATE KEY-----\n{s}\n-----END PRIVATE KEY-----\n", .{std.base64.standard.Encoder.encode(text, der)});
}

const rsa_oid = "\x06\x09\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01";
const public_exponent = "\x01\x00\x01";

/// One DER element.
fn element(arena: Allocator, tag: u8, parts: []const []const u8) ![]u8 {
    const content = try std.mem.concat(arena, u8, parts);
    const length: [2]u8 = .{ @intCast(content.len >> 8), @truncate(content.len) };
    return std.mem.concat(arena, u8, &.{ &.{ tag, 0x82 }, &length, content });
}

/// A PKCS #8 file for a key with these numbers, whose primes are left out.
fn makeKey(arena: Allocator, algorithm: []const u8, version: []const u8, n: []const u8, e: []const u8, d: []const u8) ![]u8 {
    const key = try element(arena, 0x30, &.{
        try element(arena, 0x02, &.{version}),
        try element(arena, 0x02, &.{n}),
        try element(arena, 0x02, &.{e}),
        try element(arena, 0x02, &.{d}),
    });
    return encodePem(arena, try element(arena, 0x30, &.{
        "\x02\x01\x00",
        try element(arena, 0x30, &.{ algorithm, "\x05\x00" }),
        try element(arena, 0x04, &.{key}),
    }));
}

/// The modulus of "key_pem", and its private exponent as it is stored.
fn findNumbers(der: []u8) struct { modulus: *const [256]u8, private_exponent: []u8 } {
    const marker = "\x02\x03" ++ public_exponent;
    const at = std.mem.find(u8, der, marker).?;
    // An integer tag and a length of one byte come first.
    const d = der[at + marker.len ..];
    std.debug.assert(d[0] == 0x02 and d[1] == 0x81 and d[2] == 255);
    return .{ .modulus = der[at - 256 ..][0..256], .private_exponent = d[3..][0..255] };
}

fn decodePart(arena: Allocator, part: []const u8) ![]u8 {
    const buffer = try arena.alloc(u8, try url_safe.Decoder.calcSizeForSlice(part));
    try url_safe.Decoder.decode(buffer, part);
    return buffer;
}

test "ServiceAccount signs its own token, valid for almost an hour" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var account: auth.ServiceAccount = try .init(gpa, io, .{
        .client_email = email,
        .private_key_id = "key-1",
        .private_key = key_pem,
        .quota_project = "quota",
        .now = fixedTime,
    });
    defer account.deinit();
    try testing.expect(!account.credentials().allows_insecure_endpoint);

    const headers = try account.credentials().getHeaders(arena, null);
    try testing.expectEqual(2, headers.len);
    try testing.expectEqualStrings("Authorization", headers[0].name);
    try testing.expectEqualStrings("x-goog-user-project", headers[1].name);
    try testing.expectEqualStrings("quota", headers[1].value);

    const token = std.mem.cutPrefix(u8, headers[0].value, "Bearer ").?;
    var parts = std.mem.splitScalar(u8, token, '.');
    const header = parts.next().?;
    const claims = parts.next().?;
    const signature = try decodePart(arena, parts.next().?);
    try testing.expect(parts.next() == null);
    try testing.expectEqualStrings("{\"alg\":\"RS256\",\"typ\":\"JWT\",\"kid\":\"key-1\"}", try decodePart(arena, header));
    try testing.expectEqualStrings("{\"iss\":\"" ++ email ++ "\",\"sub\":\"" ++ email ++ "\"," ++
        "\"scope\":\"https://www.googleapis.com/auth/cloud-platform\",\"iat\":1799999990,\"exp\":1800003590}", try decodePart(arena, claims));

    // Checked with std's own code, which shares nothing with the signer but std.crypto.ff.
    const rsa = std.crypto.Certificate.rsa;
    const public_key = try rsa.PublicKey.fromBytes(public_exponent, findNumbers(try decodePem(arena, key_pem)).modulus);
    try testing.expectEqual(256, signature.len);
    try rsa.PKCS1v1_5Signature.verify(256, signature[0..256], token[0 .. header.len + 1 + claims.len], public_key, std.crypto.hash.sha2.Sha256);

    // The token is kept, so nothing is signed again.
    const again = try account.credentials().getHeaders(arena, null);
    try testing.expectEqualStrings(headers[0].value, again[0].value);
}

test "ServiceAccount accepts a key without its primes, or with other line ends" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const der = try decodePem(arena, key_pem);
    const numbers = findNumbers(der);
    const windows = try std.mem.replaceOwned(u8, arena, key_pem, "\n", "\r\n");
    for ([_][]const u8{
        try makeKey(arena, rsa_oid, "\x00", try std.mem.concat(arena, u8, &.{ "\x00", numbers.modulus }), public_exponent, numbers.private_exponent),
        windows,
        std.mem.trimEnd(u8, key_pem, "\n"),
    }) |pem| {
        var account = try accountWith(pem);
        defer account.deinit();
        _ = try account.credentials().getHeaders(arena, null);
    }
}

test "ServiceAccount rejects what is not an RSA key, without repeating it" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const odd: [513]u8 = [1]u8{0} ++ @as([512]u8, @splat(0xff));
    const even = odd[0..256] ++ "\xfe";
    const n = odd[0..257];
    const d: []const u8 = &@as([256]u8, @splat(0x11));
    const not_rsa = "private_key is not an RSA private key in PEM format (PKCS #8)";
    const bad_size = "private_key is not an RSA key of 2048 to 4096 bits";
    const ec_oid = "\x06\x07\x2a\x86\x48\xce\x3d\x02\x01";
    const legacy = try std.mem.replaceOwned(u8, arena, key_pem, " PRIVATE", " RSA PRIVATE");
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "", "private_key is missing" },
        .{ "SECRET", not_rsa },
        .{ legacy, not_rsa },
        .{ key_pem[0 .. key_pem.len / 2], not_rsa },
        .{ "-----BEGIN PRIVATE KEY----------END PRIVATE KEY-----", not_rsa },
        .{ "-----BEGIN PRIVATE KEY-----\nSECRET!\n-----END PRIVATE KEY-----", not_rsa },
        .{ try encodePem(arena, &@as([8000]u8, @splat(0x30))), not_rsa },
        .{ try makeKey(arena, ec_oid, "\x00", n, public_exponent, d), not_rsa },
        // More than two primes.
        .{ try makeKey(arena, rsa_oid, "\x01", n, public_exponent, d), not_rsa },
        // Negative, even, or too long for a public exponent.
        .{ try makeKey(arena, rsa_oid, "\x00", odd[1..257], public_exponent, d), not_rsa },
        .{ try makeKey(arena, rsa_oid, "\x00", even, public_exponent, d), not_rsa },
        .{ try makeKey(arena, rsa_oid, "\x00", n, "\x01\x00\x00\x00\x01", d), not_rsa },
        .{ try makeKey(arena, rsa_oid, "\x00", n, "\x04", d), not_rsa },
        .{ try makeKey(arena, rsa_oid, "\x00", n, "\x01", d), not_rsa },
        .{ try makeKey(arena, rsa_oid, "\x00", n, "", d), not_rsa },
        .{ try makeKey(arena, rsa_oid, "\x00", n, public_exponent, "\x00"), not_rsa },
        .{ try makeKey(arena, rsa_oid, "\x00", n, public_exponent, odd[0..258]), not_rsa },
        .{ try makeKey(arena, rsa_oid, "\x00", "\x7f" ++ odd[1..256], public_exponent, d), bad_size },
        .{ try makeKey(arena, rsa_oid, "\x00", "\x01" ++ odd[1..513], public_exponent, d), bad_size },
    };
    for (cases) |case| {
        var diagnostics: auth.Diagnostics = .{};
        try testing.expectError(error.InvalidCredentials, auth.ServiceAccount.init(gpa, io, .{
            .client_email = email,
            .private_key_id = "key-1",
            .private_key = case[0],
            .diagnostics = &diagnostics,
        }));
        try testing.expectEqualStrings(case[1], diagnostics.message());
    }
    // The largest modulus and public exponent.
    var account = try accountWith(try makeKey(arena, rsa_oid, "\x00", &odd, "\x00\xff\xff\xff\xff", d));
    account.deinit();
}

test "ServiceAccount rejects a truncated key wherever it ends" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const der = try decodePem(arena, key_pem);
    for (0..der.len) |len| {
        try testing.expectError(error.InvalidCredentials, accountWith(try encodePem(arena, der[0..len])));
    }
}

test "ServiceAccount rejects an email address or key ID that is missing or not printable" {
    const Case = struct { []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ "", "key-1", "client_email is missing or not valid" },
        .{ "SECRET\n", "key-1", "client_email is missing or not valid" },
        .{ email, "", "private_key_id is missing or not valid" },
        .{ email, "SECRET\xff", "private_key_id is missing or not valid" },
    }) |case| {
        var diagnostics: auth.Diagnostics = .{};
        try testing.expectError(error.InvalidCredentials, auth.ServiceAccount.init(gpa, io, .{
            .client_email = case[0],
            .private_key_id = case[1],
            .private_key = key_pem,
            .diagnostics = &diagnostics,
        }));
        try testing.expectEqualStrings(case[2], diagnostics.message());
    }
}

test "ServiceAccount never sends a signature that its key does not match" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const der = try decodePem(arena, key_pem);
    findNumbers(der).private_exponent[100] ^= 1;
    var account = try accountWith(try encodePem(arena, der));
    defer account.deinit();
    var diagnostics: auth.Diagnostics = .{};
    try testing.expectError(error.InvalidCredentials, account.credentials().getHeaders(arena, &diagnostics));
    try testing.expectEqualStrings("the service account's private key is damaged", diagnostics.message());
}

test "ServiceAccount reports running out of memory" {
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
        const result = signOnce(failing.allocator());
        if (!failing.has_induced_failure) {
            try result;
            break;
        }
        try testing.expectError(error.OutOfMemory, result);
    }
    try testing.expect(fail_index > 1);
}

fn signOnce(allocator: Allocator) !void {
    // The long project makes init allocate more than once.
    const project: [10_000]u8 = @splat('p');
    var account: auth.ServiceAccount = try .init(allocator, io, .{
        .client_email = email,
        .private_key_id = "key-1",
        .private_key = key_pem,
        .quota_project = &project,
    });
    defer account.deinit();
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    _ = try account.credentials().getHeaders(arena.allocator(), null);
}

var fake_boot: std.Io.Timestamp = .zero;

fn readFakeBoot(_: std.Io) std.Io.Timestamp {
    return fake_boot;
}

test "ServiceAccount reads the real time, and signs a new token before the old one expires" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var account: auth.ServiceAccount = try .init(gpa, io, .{ .client_email = email, .private_key_id = "key-1", .private_key = key_pem });
    defer account.deinit();
    fake_boot = .zero;
    account.cache.now = readFakeBoot;
    const first = (try account.credentials().getHeaders(arena, null))[0].value;

    var parts = std.mem.splitScalar(u8, first, '.');
    _ = parts.next();
    const Claims = struct { iat: i64, exp: i64 };
    const claims = try std.json.parseFromSliceLeaky(Claims, arena, try decodePart(arena, parts.next().?), .{ .ignore_unknown_fields = true });
    const now = std.Io.Clock.real.now(io).toSeconds();
    try testing.expect(claims.iat < now and claims.iat > now - 60);
    try testing.expectEqual(3600, claims.exp - claims.iat);

    account.now = fixedTime;
    const validity = 3590;
    fake_boot = .{ .nanoseconds = (validity - 225) * std.time.ns_per_s };
    try testing.expectEqualStrings(first, (try account.credentials().getHeaders(arena, null))[0].value);
    fake_boot = .{ .nanoseconds = (validity - 224) * std.time.ns_per_s };
    const second = (try account.credentials().getHeaders(arena, null))[0].value;
    try testing.expect(!std.mem.eql(u8, first, second));
}

/// Looks up credentials in a service account file with these members.
fn lookUp(arena: Allocator, file: anytype, diagnostics: *auth.Diagnostics) !auth.ApplicationDefault {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "key.json", .data = try std.json.Stringify.valueAlloc(arena, file, .{}) });
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("GOOGLE_APPLICATION_CREDENTIALS", try tmp.dir.realPathFileAlloc(io, "key.json", arena));
    return auth.ApplicationDefault.init(gpa, io, &env, .{ .diagnostics = diagnostics });
}

test "ADC signs in with a service account key file" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostics: auth.Diagnostics = .{};
    // The members of a real file. Its token_uri is not used.
    var adc = try lookUp(arena, .{
        .type = "service_account",
        .project_id = "p",
        .private_key_id = "key-1",
        .private_key = key_pem,
        .client_email = email,
        .client_id = "1",
        .auth_uri = "https://accounts.google.com/o/oauth2/auth",
        .token_uri = "https://example.com/token",
        .universe_domain = "googleapis.com",
        .quota_project_id = "quota",
    }, &diagnostics);
    defer adc.deinit();
    try testing.expect(adc.source == .service_account);
    const headers = try adc.credentials().getHeaders(arena, null);
    try testing.expect(std.mem.startsWith(u8, headers[0].value, "Bearer ey"));
    try testing.expectEqualStrings("quota", headers[1].value);
}

test "ADC explains what is wrong with a service account key file" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const File = struct {
        type: []const u8 = "service_account",
        client_email: ?[]const u8 = email,
        private_key_id: ?[]const u8 = "key-1",
        private_key: ?[]const u8 = key_pem,
        universe_domain: ?[]const u8 = null,
    };
    for ([_]struct { File, auth.Error, []const u8 }{
        .{ .{ .client_email = null }, error.InvalidCredentials, "client_email is missing" },
        .{ .{ .private_key_id = null }, error.InvalidCredentials, "private_key_id is missing" },
        .{ .{ .private_key = null }, error.InvalidCredentials, "private_key is missing" },
        .{ .{ .private_key = "" }, error.InvalidCredentials, "private_key is missing" },
        .{ .{ .private_key = "SECRET" }, error.InvalidCredentials, "private_key is not an RSA private key" },
        .{ .{ .universe_domain = "example.com" }, error.UnsupportedCredentialType, "universe_domain" },
    }) |case| {
        var diagnostics: auth.Diagnostics = .{};
        try testing.expectError(case[1], lookUp(arena, case[0], &diagnostics));
        try testing.expect(std.mem.find(u8, diagnostics.message(), "key.json: ") != null);
        try testing.expect(std.mem.find(u8, diagnostics.message(), case[2]) != null);
        try testing.expect(std.mem.find(u8, diagnostics.message(), "SECRET") == null);
    }
}
