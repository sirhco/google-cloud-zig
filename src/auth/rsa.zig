//! Signs with RSA, which std can only verify.

const std = @import("std");
const secureZero = std.crypto.secureZero;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Modulus = std.crypto.ff.Modulus(max_bits);

const min_bits = 2048;
const max_bits = 4096;
const max_len = max_bits / 8;

pub const ParseError = error{
    /// The text is not an RSA private key in PEM format (PKCS #8).
    NotRsaKey,
    /// The key has fewer than 2048 bits or more than 4096.
    UnsupportedKeySize,
};

pub const PrivateKey = struct {
    n: Modulus,
    /// Big-endian.
    e: [4]u8,
    /// Big-endian, and as long as the modulus, so its length reveals nothing.
    d: [max_len]u8,

    /// Reads the format of Google's key files. Whether the numbers belong
    /// together is only checked when signing. Writes the key to "result", so
    /// that no copy is left elsewhere. On error there is nothing to clear.
    pub fn fromPem(result: *PrivateKey, pem: []const u8) ParseError!void {
        // A 4096-bit key takes about 2400 bytes.
        var buffer: [4096]u8 = undefined;
        defer secureZero(u8, &buffer);
        var file: Der = .{ .rest = try decodePem(&buffer, pem) };
        var info: Der = .{ .rest = try file.next(.sequence) };
        _ = try info.next(.integer);
        if (!std.mem.eql(u8, try info.next(.sequence), rsa_algorithm)) return error.NotRsaKey;
        var contents: Der = .{ .rest = try info.next(.octet_string) };

        var key: Der = .{ .rest = try contents.next(.sequence) };
        // Other versions have more than two primes.
        if (!std.mem.eql(u8, try key.next(.integer), &.{0})) return error.NotRsaKey;
        const n = try key.nextUnsigned();
        const e = try key.nextUnsigned();
        const d = try key.nextUnsigned();

        if (n.len == 0) return error.NotRsaKey;
        const bits = n.len * 8 - @clz(n[0]);
        if (bits < min_bits or bits > max_bits) return error.UnsupportedKeySize;
        if (e.len == 0 or e.len > 4 or d.len == 0 or d.len > n.len) return error.NotRsaKey;
        result.n = Modulus.fromBytes(n, .big) catch return error.NotRsaKey;
        result.e = @splat(0);
        @memcpy(result.e[4 - e.len ..], e);
        if (std.mem.readInt(u32, &result.e, .big) < 3 or result.e[3] & 1 == 0) return error.NotRsaKey;
        @memset(&result.d, 0);
        @memcpy(result.d[n.len - d.len ..][0..d.len], d);
    }

    pub fn deinit(key: *PrivateKey) void {
        secureZero(u8, &key.d);
        key.* = undefined;
    }

    /// Returns the RSASSA-PKCS1-v1_5 signature with SHA-256 (RFC 8017, section
    /// 8.2), stored in "buffer". Takes the same time whatever the private
    /// exponent is, unless std.options.side_channels_mitigations is none.
    pub fn sign(key: *const PrivateKey, message: []const u8, buffer: *[max_len]u8) error{DamagedKey}![]const u8 {
        const len = key.n.encodedLen();
        const signature = buffer[0..len];
        encode(signature, message);
        // The first byte is 0, so this is less than the modulus.
        const encoded = Modulus.Fe.fromBytes(key.n, signature, .big) catch unreachable;
        // Not the "Public" variant, whose time would reveal the exponent.
        const signed = key.n.powWithEncodedExponent(encoded, key.d[0..len], .big) catch return error.DamagedKey;
        // A wrong signature can reveal the key, so none may leave this function.
        const opened = key.n.powWithEncodedPublicExponent(signed, &key.e, .big) catch unreachable;
        if (!opened.eql(encoded)) return error.DamagedKey;
        signed.toBytes(signature, .big) catch unreachable;
        return signature;
    }
};

/// Pads the hash of "message" to the size of "out" (RFC 8017, section 9.2).
fn encode(out: []u8, message: []const u8) void {
    const digest_start = out.len - Sha256.digest_length;
    const prefix_start = digest_start - sha256_prefix.len;
    out[0] = 0;
    out[1] = 1;
    @memset(out[2 .. prefix_start - 1], 0xff);
    out[prefix_start - 1] = 0;
    @memcpy(out[prefix_start..digest_start], sha256_prefix);
    Sha256.hash(message, out[digest_start..][0..Sha256.digest_length], .{});
}

/// The DER encoding of a DigestInfo for SHA-256, up to the hash itself.
const sha256_prefix = "\x30\x31\x30\x0d\x06\x09\x60\x86\x48\x01\x65\x03\x04\x02\x01\x05\x00\x04\x20";

/// The DER encoding of the object identifier rsaEncryption and a null.
const rsa_algorithm = "\x06\x09\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01\x05\x00";

fn decodePem(buffer: []u8, pem: []const u8) error{NotRsaKey}![]const u8 {
    const begin = "-----BEGIN PRIVATE KEY-----";
    const start = (std.mem.find(u8, pem, begin) orelse return error.NotRsaKey) + begin.len;
    const len = std.mem.find(u8, pem[start..], "-----END PRIVATE KEY-----") orelse return error.NotRsaKey;
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const decoded_len = decoder.decode(buffer, pem[start..][0..len]) catch return error.NotRsaKey;
    return buffer[0..decoded_len];
}

/// Reads DER elements one after another.
const Der = struct {
    rest: []const u8,

    const Tag = enum(u8) { integer = 0x02, octet_string = 0x04, sequence = 0x30 };

    /// Returns the contents of the next element.
    fn next(der: *Der, tag: Tag) error{NotRsaKey}![]const u8 {
        if (der.rest.len < 2 or der.rest[0] != @backingInt(tag)) return error.NotRsaKey;
        var start: usize = 2;
        var len: usize = der.rest[1];
        if (len >= 0x80) {
            // The length follows, in this many bytes.
            const count = len - 0x80;
            if (count == 0 or count > 2 or der.rest.len < start + count) return error.NotRsaKey;
            len = 0;
            for (der.rest[start..][0..count]) |byte| len = len << 8 | byte;
            start += count;
        }
        if (der.rest.len - start < len) return error.NotRsaKey;
        defer der.rest = der.rest[start + len ..];
        return der.rest[start..][0..len];
    }

    /// Returns an integer that is not negative, without leading zeros.
    fn nextUnsigned(der: *Der) error{NotRsaKey}![]const u8 {
        const bytes = try der.next(.integer);
        if (bytes.len == 0 or bytes[0] >= 0x80) return error.NotRsaKey;
        return std.mem.trimStart(u8, bytes, &.{0});
    }
};
