//! libretro core signatures (`{core}_libretro.{ext}.sig`), reimplemented from
//! the format's description. All fields are big-endian:
//!
//!     "RACSIG01" (8) | key id (8) | build time, u64 seconds, never 0 (8)
//!     | SHA-256 of the extracted library (32) | name length (1)
//!     | name (1–255) | r ‖ s (64)
//!
//! r ‖ s is a P-256 ECDSA signature (SHA-256) over every byte before it. The
//! key id is the first 8 bytes of SHA-256 of the 65-byte uncompressed key.

const std = @import("std");
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const magic = "RACSIG01";
const head_len = magic.len + 8 + 8 + 32 + 1; // up to and including the name length
const sig_len = Ecdsa.Signature.encoded_length;

/// A parsed `.sig`. `name` points into the bytes it was parsed from.
pub const Sig = struct {
    key_id: [8]u8,
    build_time: u64,
    hash: [32]u8,
    name: []const u8,
    /// Every byte before r ‖ s: what the signature covers.
    signed: []const u8,
    rs: [sig_len]u8,
};

pub const Key = struct {
    id: [8]u8,
    /// 65-byte uncompressed SEC1 point (0x04 ‖ X ‖ Y).
    sec1: [65]u8,
};

pub fn keyId(sec1: [65]u8) [8]u8 {
    var h: [32]u8 = undefined;
    Sha256.hash(&sec1, &h, .{});
    return h[0..8].*;
}

fn key(comptime id_hex: *const [16]u8, comptime sec1: [65]u8) Key {
    var id: [8]u8 = undefined;
    _ = std.fmt.hexToBytes(&id, id_hex) catch unreachable;
    return .{ .id = id, .sec1 = sec1 };
}

/// libretro's two public signing keys, current first (key 2 is the standby,
/// so a rotation keeps working). Data only: copied from RetroArch's
/// `core_signing_keys.h`, no code.
pub const libretro_keys = [_]Key{
    key("d28989b6af403a92", .{
        0x04, 0xf5, 0x34, 0x74, 0x8b, 0x00, 0x9c, 0x94, 0x2e, 0xc7, 0x6a, 0x9a,
        0xda, 0x57, 0x86, 0x6b, 0x03, 0xc4, 0x76, 0x8a, 0xaa, 0xbe, 0xb6, 0xc2,
        0x9d, 0xe0, 0x39, 0xbd, 0x12, 0xc4, 0x40, 0x5c, 0x15, 0x64, 0x45, 0x4a,
        0x94, 0xb2, 0xfb, 0xe9, 0x4f, 0xe8, 0xae, 0x48, 0x60, 0x6a, 0x62, 0x99,
        0x61, 0x36, 0x05, 0x08, 0xd0, 0xb8, 0x7b, 0x37, 0xe8, 0xc7, 0xd3, 0x34,
        0x3c, 0x6e, 0xa1, 0x5e, 0x2b,
    }),
    key("2e4da262818f7488", .{
        0x04, 0x95, 0xf9, 0x69, 0x44, 0x5a, 0xb4, 0xec, 0x4f, 0xb6, 0xb1, 0x0c,
        0xcc, 0x18, 0xae, 0x31, 0x84, 0xf9, 0x3c, 0x9a, 0x25, 0x67, 0xa5, 0xc0,
        0xfb, 0x79, 0x5c, 0xeb, 0xff, 0x64, 0x2c, 0xb7, 0xee, 0x6e, 0xd8, 0xa5,
        0x86, 0xd1, 0x92, 0x99, 0x87, 0x8e, 0xa7, 0xfb, 0xb5, 0xd9, 0xc0, 0x85,
        0xd9, 0x38, 0xbf, 0x0c, 0xd6, 0x2a, 0x6e, 0xc9, 0x6e, 0x1b, 0x5e, 0xb7,
        0x58, 0xa5, 0x18, 0xce, 0x04,
    }),
};

pub const Error = error{ Malformed, UnknownKey, WrongName, Modified, BadSignature };

/// Parses a `.sig`. Anything that isn't exactly one well-formed signature
/// (wrong length, bad magic, a zero build time, an empty name) is `Malformed`.
pub fn parse(bytes: []const u8) error{Malformed}!Sig {
    if (bytes.len < head_len + 1 + sig_len) return error.Malformed;
    if (!std.mem.eql(u8, bytes[0..magic.len], magic)) return error.Malformed;
    const name_len = bytes[head_len - 1];
    if (name_len == 0 or bytes.len != head_len + name_len + sig_len) return error.Malformed;
    const build_time = std.mem.readInt(u64, bytes[16..24], .big);
    if (build_time == 0) return error.Malformed;
    const signed_len = head_len + name_len;
    return .{
        .key_id = bytes[8..16].*,
        .build_time = build_time,
        .hash = bytes[24..56].*,
        .name = bytes[head_len..signed_len],
        .signed = bytes[0..signed_len],
        .rs = bytes[signed_len..][0..sig_len].*,
    };
}

/// Checks a parsed `.sig` against the extracted library. The signature is
/// checked before the name and hash, so a forged file reports `BadSignature`
/// rather than whatever field the forger got wrong; `WrongName` and
/// `Modified` then mean libretro signed something other than what we have.
pub fn verify(sig: Sig, expected_name: []const u8, lib_hash: [32]u8, keys: []const Key) Error!void {
    const k = for (keys) |k| {
        if (std.mem.eql(u8, &k.id, &sig.key_id)) break k;
    } else return error.UnknownKey;
    const pk = Ecdsa.PublicKey.fromSec1(&k.sec1) catch return error.BadSignature;
    Ecdsa.Signature.fromBytes(sig.rs).verify(sig.signed, pk) catch return error.BadSignature;
    if (!std.mem.eql(u8, sig.name, expected_name)) return error.WrongName;
    if (!std.mem.eql(u8, &sig.hash, &lib_hash)) return error.Modified;
}

// ---- Test-only signing -------------------------------------------------

/// RFC 6979 A.2.5's P-256 key (the key RetroArch's own harness uses). Its
/// private half is public, so it is only ever trusted in tests.
pub const test_secret: [32]u8 = .{
    0xc9, 0xaf, 0xa9, 0xd8, 0x45, 0xba, 0x75, 0x16, 0x6b, 0x5c, 0x21, 0x57, 0x67, 0xb1, 0xd6, 0x93,
    0x4e, 0x50, 0xc3, 0xdb, 0x36, 0xe8, 0x9b, 0x12, 0x7b, 0x8a, 0x62, 0x2b, 0x12, 0x0f, 0x67, 0x21,
};

pub fn testKeyPair() Ecdsa.KeyPair {
    const sk = Ecdsa.SecretKey.fromBytes(test_secret) catch unreachable;
    return Ecdsa.KeyPair.fromSecretKey(sk) catch unreachable;
}

pub fn testKey() Key {
    const sec1 = testKeyPair().public_key.toUncompressedSec1();
    return .{ .id = keyId(sec1), .sec1 = sec1 };
}

/// Builds a `.sig` for tests and the test server. Caller owns the result.
pub fn sign(gpa: std.mem.Allocator, name: []const u8, lib_hash: [32]u8, build_time: u64, kp: Ecdsa.KeyPair) ![]u8 {
    std.debug.assert(name.len >= 1 and name.len <= 255);
    const out = try gpa.alloc(u8, head_len + name.len + sig_len);
    errdefer gpa.free(out);
    @memcpy(out[0..8], magic);
    out[8..16].* = keyId(kp.public_key.toUncompressedSec1());
    std.mem.writeInt(u64, out[16..24], build_time, .big);
    out[24..56].* = lib_hash;
    out[56] = @intCast(name.len);
    @memcpy(out[head_len..][0..name.len], name);
    const signed_len = head_len + name.len;
    const s = try kp.sign(out[0..signed_len], null);
    out[signed_len..][0..sig_len].* = s.toBytes();
    return out;
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;

fn hashOf(s: []const u8) [32]u8 {
    var h: [32]u8 = undefined;
    Sha256.hash(s, &h, .{});
    return h;
}

test "built-in key ids match their keys and the keys are valid points" {
    for (libretro_keys) |k| {
        try testing.expectEqualSlices(u8, &k.id, &keyId(k.sec1));
        _ = try Ecdsa.PublicKey.fromSec1(&k.sec1);
    }
}

test "test key is RFC 6979 A.2.5's" {
    const sec1 = testKey().sec1;
    var want: [65]u8 = undefined;
    _ = try std.fmt.hexToBytes(&want, "0460fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb6" ++
        "7903fe1008b8bc99a41ae9e95628bc64f2f1b20c2d7e9f5177a3c294d4462299");
    try testing.expectEqualSlices(u8, &want, &sec1);
}

test "round trip with the test key" {
    const gpa = testing.allocator;
    const h = hashOf("library bytes");
    const bytes = try sign(gpa, "snes9x_libretro.so", h, 1_795_000_000, testKeyPair());
    defer gpa.free(bytes);
    try testing.expectEqual(@as(usize, 139), bytes.len);
    const s = try parse(bytes);
    try testing.expectEqual(@as(u64, 1_795_000_000), s.build_time);
    try testing.expectEqualStrings("snes9x_libretro.so", s.name);
    try verify(s, "snes9x_libretro.so", h, &.{testKey()});
}

test "malformed signatures" {
    const gpa = testing.allocator;
    const h = hashOf("lib");
    const good = try sign(gpa, "a_libretro.so", h, 1, testKeyPair());
    defer gpa.free(good);
    _ = try parse(good);

    // Truncated, and one byte too long.
    try testing.expectError(error.Malformed, parse(good[0 .. good.len - 1]));
    try testing.expectError(error.Malformed, parse(good[0..10]));
    try testing.expectError(error.Malformed, parse(""));
    const long = try std.mem.concat(gpa, u8, &.{ good, "x" });
    defer gpa.free(long);
    try testing.expectError(error.Malformed, parse(long));

    const bad = try gpa.dupe(u8, good);
    defer gpa.free(bad);
    // Bad magic.
    bad[7] = '2';
    try testing.expectError(error.Malformed, parse(bad));
    @memcpy(bad, good);
    // Zero build time.
    @memset(bad[16..24], 0);
    try testing.expectError(error.Malformed, parse(bad));
    @memcpy(bad, good);
    // Name length that disagrees with the file length, and zero.
    bad[56] += 1;
    try testing.expectError(error.Malformed, parse(bad));
    bad[56] = 0;
    try testing.expectError(error.Malformed, parse(bad));
}

test "verification failures" {
    const gpa = testing.allocator;
    const h = hashOf("lib");
    const keys: []const Key = &.{testKey()};
    const bytes = try sign(gpa, "a_libretro.so", h, 1, testKeyPair());
    defer gpa.free(bytes);
    const s = try parse(bytes);

    try testing.expectError(error.UnknownKey, verify(s, "a_libretro.so", h, &libretro_keys));
    try testing.expectError(error.WrongName, verify(s, "b_libretro.so", h, keys));
    try testing.expectError(error.Modified, verify(s, "a_libretro.so", hashOf("other"), keys));

    // A flipped bit anywhere the signature covers, or in r ‖ s, fails.
    for ([_]usize{ 20, 30, 60, bytes.len - 1, bytes.len - 40 }) |i| {
        const bad = try gpa.dupe(u8, bytes);
        defer gpa.free(bad);
        bad[i] ^= 0x01;
        const bs = try parse(bad);
        try testing.expectError(error.BadSignature, verify(bs, "a_libretro.so", h, keys));
    }
}

test "real snes9x .sig verifies against libretro key 1" {
    const test_options = @import("test_options");
    const gpa = testing.allocator;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, test_options.sig_vector, gpa, .limited(4096));
    defer gpa.free(bytes);
    try testing.expectEqual(@as(usize, 139), bytes.len);
    const s = try parse(bytes);
    try testing.expectEqualSlices(u8, &libretro_keys[0].id, &s.key_id);
    // The `.sig` signs a hash, not the library, so its own hash stands in.
    try verify(s, "snes9x_libretro.so", s.hash, &libretro_keys);
    try testing.expectError(error.Modified, verify(s, "snes9x_libretro.so", hashOf("x"), &libretro_keys));
}
