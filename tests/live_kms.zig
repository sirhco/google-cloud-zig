//! Exercises the real Cloud KMS API:
//! zig build test-live-kms -Dproject=<id> [-Dlocation=<region>]
//!
//! Key rings and keys cannot be deleted, only the key material in their
//! versions. So the test keeps one key ring, zig-live-test, and adds a key named
//! zig-live-<random> to it on each run. At the end it destroys the key's versions,
//! which takes effect after a day; from then on the key costs nothing. You need
//! permission to create keys and to encrypt and decrypt with them, such as the
//! roles roles/cloudkms.admin and roles/cloudkms.cryptoKeyEncrypterDecrypter.

const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const kms = @import("google_cloud_kms_v1");
const Client = kms.KeyManagementService;
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

const key_ring_id = "zig-live-test";
const plaintext = "hello from google-cloud-zig \x00\xff";
const context = "zig-live-test context";

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or args[1].len == 0 or args[2].len == 0) {
        std.debug.print("usage: zig build test-live-kms -Dproject=<Google Cloud project ID> [-Dlocation=<region>]\n", .{});
        return 2;
    }

    var auth_diagnostics: auth.Diagnostics = .{};
    var adc = auth.ApplicationDefault.init(init.gpa, init.io, init.environ_map, .{ .diagnostics = &auth_diagnostics }) catch |err| {
        std.debug.print("credentials: {t}: {s}\n", .{ err, auth_diagnostics.message() });
        return 1;
    };
    defer adc.deinit();
    var client = try Client.init(.{ .gpa = init.gpa, .io = init.io, .credentials = adc.credentials() });
    defer client.deinit();

    var diagnostics: gax.Diagnostics = .init(init.gpa);
    defer diagnostics.deinit();
    run(init.arena.allocator(), init.io, &client, args[1], args[2], &diagnostics) catch |err| {
        std.debug.print("FAILED: {t}: {s}\n", .{ err, diagnostics.message });
        return 1;
    };
    std.debug.print("live test passed\n", .{});
    return 0;
}

pub fn run(arena: std.mem.Allocator, io: std.Io, client: *Client, project: []const u8, location: []const u8, diagnostics: *gax.Diagnostics) !void {
    const options: gax.CallOptions = .{ .diagnostics = diagnostics };
    var random: [8]u8 = undefined;
    io.random(&random);
    const key_id = try std.fmt.allocPrint(arena, "zig-live-{x:0>16}", .{std.mem.readInt(u64, &random, .little)});
    const location_name = try std.fmt.allocPrint(arena, "projects/{s}/locations/{s}", .{ project, location });
    const ring = try std.fmt.allocPrint(arena, "{s}/keyRings/{s}", .{ location_name, key_ring_id });
    const key = try std.fmt.allocPrint(arena, "{s}/cryptoKeys/{s}", .{ ring, key_id });

    std.debug.print("1. find or create the key ring {s}\n", .{ring});
    if (client.getKeyRing(.{ .name = ring }, options)) |found| {
        var response = found;
        response.deinit();
    } else |err| {
        if (err != error.NotFound) return err;
        var created: ?gax.Response(kms.KeyRing) = client.createKeyRing(.{ .parent = location_name, .key_ring_id = key_ring_id, .key_ring = .{} }, options) catch |create_err| switch (create_err) {
            // Another run created it in the meantime.
            error.AlreadyExists => null,
            else => |e| return e,
        };
        if (created) |*response| response.deinit();
    }

    std.debug.print("2. create the key {s}\n", .{key_id});
    // Registered first, because a create that fails here may still succeed on
    // the server.
    var key_remains = true;
    defer if (key_remains) {
        if (destroyAll(client, key, .{})) {
            std.debug.print("destroyed the key's versions\n", .{});
        } else |err| std.debug.print("could not destroy the key's versions: {t}. If the key exists, destroy them with\n" ++
            "  gcloud kms keys versions list --key={s} --keyring={s} --location={s} --project={s}\n" ++
            "  gcloud kms keys versions destroy <version> --key={s} --keyring={s} --location={s} --project={s}\n", .{ err, key_id, key_ring_id, location, project, key_id, key_ring_id, location, project });
    };
    var created = try client.createCryptoKey(.{
        .parent = ring,
        .crypto_key_id = key_id,
        .crypto_key = .{
            .purpose = .encrypt_decrypt,
            .version_template = .{ .algorithm = .google_symmetric_encryption, .protection_level = .software },
            .labels = .{ .entries = &.{.{ .key = "created-by", .value = "zig-live-test" }} },
            // The shortest wait allowed before destroyed key material is gone.
            .destroy_scheduled_duration = .fromSeconds(24 * 60 * 60),
        },
    }, options);
    defer created.deinit();
    if (!std.mem.eql(u8, created.value.name, key)) return error.WrongName;
    if (created.value.purpose != .encrypt_decrypt) return error.WrongPurpose;
    const first = created.value.primary orelse return error.NoPrimary;
    if (!std.mem.endsWith(u8, first.name, "/cryptoKeyVersions/1")) return error.WrongVersion;
    if (first.state != .enabled) return error.NotEnabled;
    if ((created.value.destroy_scheduled_duration orelse return error.NoDuration).seconds != 24 * 60 * 60) return error.WrongDuration;

    std.debug.print("3. encrypt, with checksums and additional data\n", .{});
    var encrypted = try client.encrypt(.{
        .name = key,
        .plaintext = plaintext,
        .additional_authenticated_data = context,
        .plaintext_crc32c = Crc32c.hash(plaintext),
        .additional_authenticated_data_crc32c = Crc32c.hash(context),
    }, options);
    defer encrypted.deinit();
    if (!encrypted.value.verified_plaintext_crc32c or !encrypted.value.verified_additional_authenticated_data_crc32c) return error.ChecksumNotVerified;
    if (encrypted.value.ciphertext_crc32c != Crc32c.hash(encrypted.value.ciphertext)) return error.WrongChecksum;
    if (!std.mem.eql(u8, encrypted.value.name, first.name)) return error.WrongVersion;
    std.debug.print("   {d} bytes of ciphertext\n", .{encrypted.value.ciphertext.len});

    std.debug.print("4. decrypt it\n", .{});
    try expectDecrypts(client, key, encrypted.value.ciphertext, true, options);

    std.debug.print("5. decrypting with other additional data fails\n", .{});
    if (client.decrypt(.{ .name = key, .ciphertext = encrypted.value.ciphertext, .additional_authenticated_data = "other" }, options)) |response| {
        var unexpected = response;
        unexpected.deinit();
        return error.DecryptedWithWrongData;
    } else |err| if (err != error.InvalidArgument) return err;

    std.debug.print("6. add a version and make it the primary one\n", .{});
    var added = try client.createCryptoKeyVersion(.{ .parent = key, .crypto_key_version = .{} }, options);
    defer added.deinit();
    const second_id = added.value.name[(std.mem.lastIndexOfScalar(u8, added.value.name, '/') orelse return error.UnexpectedName) + 1 ..];
    if (!std.mem.eql(u8, second_id, "2")) return error.WrongVersion;
    var rotated = try client.updateCryptoKeyPrimaryVersion(.{ .name = key, .crypto_key_version_id = second_id }, options);
    defer rotated.deinit();
    if (!std.mem.eql(u8, (rotated.value.primary orelse return error.NoPrimary).name, added.value.name)) return error.NotRotated;

    std.debug.print("7. the old ciphertext still decrypts, with the old version\n", .{});
    try expectDecrypts(client, key, encrypted.value.ciphertext, false, options);

    std.debug.print("8. change the key's labels\n", .{});
    var updated = try client.updateCryptoKey(.{
        .crypto_key = .{ .name = key, .labels = .{ .entries = &.{.{ .key = "step", .value = "8" }} } },
        .update_mask = .{ .paths = &.{"labels"} },
    }, options);
    defer updated.deinit();
    if (updated.value.labels.entries.len != 1 or !std.mem.eql(u8, updated.value.labels.get("step") orelse "", "8")) return error.WrongLabels;
    if (updated.value.purpose != .encrypt_decrypt) return error.WrongPurpose;

    std.debug.print("9. list the versions, one on a page\n", .{});
    var count: usize = 0;
    {
        var pager = client.listCryptoKeyVersionsPager(.{ .parent = key, .page_size = 1 }, options);
        defer pager.deinit();
        while (try pager.nextItem()) |version| {
            count += 1;
            if (version.state != .enabled) return error.NotEnabled;
        }
    }
    if (count != 2) return error.WrongVersionCount;

    std.debug.print("10. get 32 random bytes from a hardware security module\n", .{});
    var bytes = try client.generateRandomBytes(.{ .location = location_name, .length_bytes = 32, .protection_level = .hsm }, options);
    defer bytes.deinit();
    if (bytes.value.data.len != 32) return error.WrongLength;
    if (bytes.value.data_crc32c != Crc32c.hash(bytes.value.data)) return error.WrongChecksum;

    std.debug.print("11. ask for a key that does not exist\n", .{});
    const missing = try std.fmt.allocPrint(arena, "{s}-missing", .{key});
    if (client.getCryptoKey(.{ .name = missing }, options)) |response| {
        var unexpected = response;
        unexpected.deinit();
        return error.UnexpectedKey;
    } else |err| if (err != error.NotFound) return err;

    std.debug.print("12. destroy the versions\n", .{});
    try destroyAll(client, key, options);
    key_remains = false;
    var pager = client.listCryptoKeyVersionsPager(.{ .parent = key }, options);
    defer pager.deinit();
    while (try pager.nextItem()) |version| {
        if (version.state != .destroy_scheduled) return error.NotDestroyed;
        if (version.destroy_time == null) return error.NoDestroyTime;
    }
}

fn expectDecrypts(client: *Client, key: []const u8, ciphertext: []const u8, primary: bool, options: gax.CallOptions) !void {
    var decrypted = try client.decrypt(.{
        .name = key,
        .ciphertext = ciphertext,
        .additional_authenticated_data = context,
        .ciphertext_crc32c = Crc32c.hash(ciphertext),
        .additional_authenticated_data_crc32c = Crc32c.hash(context),
    }, options);
    defer decrypted.deinit();
    if (!std.mem.eql(u8, decrypted.value.plaintext, plaintext)) return error.WrongPlaintext;
    if (decrypted.value.plaintext_crc32c != Crc32c.hash(plaintext)) return error.WrongChecksum;
    if (decrypted.value.used_primary != primary) return error.WrongVersionUsed;
}

/// Destroys every version of the key that still has key material.
fn destroyAll(client: *Client, key: []const u8, options: gax.CallOptions) !void {
    var pager = client.listCryptoKeyVersionsPager(.{ .parent = key }, options);
    defer pager.deinit();
    while (try pager.nextItem()) |version| {
        switch (version.state) {
            .enabled, .disabled => {
                var destroyed = try client.destroyCryptoKeyVersion(.{ .name = version.name }, options);
                destroyed.deinit();
            },
            else => {},
        }
    }
}
