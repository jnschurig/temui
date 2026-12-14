//! The save-state file format (D11). Little-endian:
//!
//!     "TEMUISTA"          magic, 8 bytes
//!     u32                 format version (1)
//!     u32                 header length, from the start of the file
//!     i64                 save time, Unix seconds
//!     u64                 ROM hash (`rom_hash.zig`)
//!     u64                 payload length
//!     u16 + bytes         core name
//!     u16 + bytes         core version
//!     payload             `retro_serialize` output, from the header length on
//!
//! The header length lets a later version add fields an older temui skips.

const std = @import("std");
const Io = std.Io;

pub const magic = "TEMUISTA";
pub const version: u32 = 1;

/// Magic to payload length.
const fixed_len = magic.len + 4 + 4 + 8 + 8 + 8;
/// Core names and versions longer than this are cut short.
pub const max_text = 255;
/// The longest version-1 header.
pub const max_header = fixed_len + 2 * (2 + max_text);
/// Headers longer than this are refused as bad (a corrupt length).
const max_header_read = 64 * 1024;

pub const Header = struct {
    time: i64,
    rom_hash: u64,
    payload_len: u64,
    core_name: []const u8,
    core_version: []const u8,
};

/// Writes `h`'s header (its `payload_len` is `payload.len`) then `payload`.
pub fn encode(w: *Io.Writer, h: Header, payload: []const u8) Io.Writer.Error!void {
    var hp = h;
    hp.payload_len = payload.len;
    try encodeHeader(w, hp);
    try w.writeAll(payload);
}

/// Writes `h`'s header only, `h.payload_len` included: `headerLen(h)` bytes.
pub fn encodeHeader(w: *Io.Writer, h: Header) Io.Writer.Error!void {
    const name = h.core_name[0..@min(h.core_name.len, max_text)];
    const ver = h.core_version[0..@min(h.core_version.len, max_text)];
    try w.writeAll(magic);
    try w.writeInt(u32, version, .little);
    try w.writeInt(u32, @intCast(headerLen(h)), .little);
    try w.writeInt(i64, h.time, .little);
    try w.writeInt(u64, h.rom_hash, .little);
    try w.writeInt(u64, h.payload_len, .little);
    try w.writeInt(u16, @intCast(name.len), .little);
    try w.writeAll(name);
    try w.writeInt(u16, @intCast(ver.len), .little);
    try w.writeAll(ver);
}

/// The encoded header's length for `h`'s core strings.
pub fn headerLen(h: Header) usize {
    return encodedLen(h, 0);
}

/// The encoded size of a state with `h`'s core strings and `payload_len`.
pub fn encodedLen(h: Header, payload_len: usize) usize {
    return fixed_len + 2 + @min(h.core_name.len, max_text) + 2 + @min(h.core_version.len, max_text) + payload_len;
}

/// Encodes into a new buffer owned by the caller.
pub fn encodeAlloc(gpa: std.mem.Allocator, h: Header, payload: []const u8) error{OutOfMemory}![]u8 {
    const buf = try gpa.alloc(u8, encodedLen(h, payload.len));
    var w: Io.Writer = .fixed(buf);
    encode(&w, h, payload) catch unreachable;
    std.debug.assert(w.end == buf.len);
    return buf;
}

pub const DecodeError = error{ BadHeader, Truncated };

pub const Decoded = struct {
    header: Header,
    /// Where the payload starts.
    header_len: u32,
};

/// Reads the header from a file's first bytes (`bytes` may hold all of it,
/// or only the start: at least `max_header` bytes, or the whole file if
/// shorter). Core strings point into `bytes`. `Truncated` means the header
/// itself is cut short; `checkLength` checks the payload.
pub fn decodeHeader(bytes: []const u8) DecodeError!Decoded {
    if (bytes.len < magic.len) return if (std.mem.startsWith(u8, magic, bytes) and bytes.len > 0) error.Truncated else error.BadHeader;
    if (!std.mem.eql(u8, bytes[0..magic.len], magic)) return error.BadHeader;
    if (bytes.len < fixed_len) return error.Truncated;
    var r: Io.Reader = .fixed(bytes);
    r.toss(magic.len);
    const ver = r.takeInt(u32, .little) catch unreachable;
    if (ver == 0) return error.BadHeader;
    const header_len = r.takeInt(u32, .little) catch unreachable;
    const time = r.takeInt(i64, .little) catch unreachable;
    const rom_hash = r.takeInt(u64, .little) catch unreachable;
    const payload_len = r.takeInt(u64, .little) catch unreachable;
    if (header_len < fixed_len + 4 or header_len > max_header_read) return error.BadHeader;
    const name = try takeText(&r);
    const core_version = try takeText(&r);
    if (r.seek > header_len) return error.BadHeader;
    if (bytes.len < header_len) return error.Truncated;
    return .{
        .header = .{ .time = time, .rom_hash = rom_hash, .payload_len = payload_len, .core_name = name, .core_version = core_version },
        .header_len = header_len,
    };
}

fn takeText(r: *Io.Reader) DecodeError![]const u8 {
    const n = r.takeInt(u16, .little) catch return error.Truncated;
    return r.take(n) catch error.Truncated;
}

/// Whether a file of `file_len` bytes holds all of `d`'s payload. A longer
/// file is refused too: it isn't what was written.
pub fn checkLength(d: Decoded, file_len: u64) DecodeError!void {
    const want = @as(u64, d.header_len) +| d.header.payload_len;
    if (file_len < want) return error.Truncated;
    if (file_len > want) return error.BadHeader;
}

/// What a state must match to be loaded.
pub const Expected = struct {
    rom_hash: u64,
    core_name: []const u8,
    core_version: []const u8,
};

pub const Check = enum {
    ok,
    /// Loads, with a warning.
    core_version_differs,
    other_rom,
    other_core,

    pub fn loads(c: Check) bool {
        return c == .ok or c == .core_version_differs;
    }
};

/// Compares a decoded header with the loaded game. The ROM is checked
/// first: a state from another game says so whatever its core.
pub fn check(h: Header, e: Expected) Check {
    if (h.rom_hash != e.rom_hash) return .other_rom;
    if (!std.mem.eql(u8, h.core_name, e.core_name[0..@min(e.core_name.len, max_text)])) return .other_core;
    if (!std.mem.eql(u8, h.core_version, e.core_version[0..@min(e.core_version.len, max_text)])) return .core_version_differs;
    return .ok;
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;

/// `s` repeated `n` times (test data; Zig 0.17 has no `**`).
fn rep(comptime s: []const u8, comptime n: usize) []const u8 {
    comptime var out: []const u8 = "";
    inline for (0..n) |_| out = out ++ s;
    return out;
}

const sample: Header = .{ .time = 1_765_375_320, .rom_hash = 0x0123_4567_89ab_cdef, .payload_len = 0, .core_name = "snes9x", .core_version = "1.63 abc" };

test "a state round-trips" {
    const gpa = testing.allocator;
    const bytes = try encodeAlloc(gpa, sample, "payload!");
    defer gpa.free(bytes);
    const d = try decodeHeader(bytes);
    try testing.expectEqual(sample.time, d.header.time);
    try testing.expectEqual(sample.rom_hash, d.header.rom_hash);
    try testing.expectEqual(@as(u64, 8), d.header.payload_len);
    try testing.expectEqualStrings("snes9x", d.header.core_name);
    try testing.expectEqualStrings("1.63 abc", d.header.core_version);
    try testing.expectEqualStrings("payload!", bytes[d.header_len..]);
    try checkLength(d, bytes.len);
    // Decoding from the file's start only (the header) works too.
    const d2 = try decodeHeader(bytes[0..d.header_len]);
    try testing.expectEqual(d.header_len, d2.header_len);
}

test "corrupt and short files are refused" {
    const gpa = testing.allocator;
    const bytes = try encodeAlloc(gpa, sample, "payload!");
    defer gpa.free(bytes);
    const d = try decodeHeader(bytes);

    try testing.expectError(error.BadHeader, decodeHeader(""));
    try testing.expectError(error.BadHeader, decodeHeader("not a temui save state at all, sorry"));
    try testing.expectError(error.Truncated, decodeHeader(bytes[0..4]));
    try testing.expectError(error.Truncated, decodeHeader(bytes[0 .. fixed_len - 1]));
    try testing.expectError(error.Truncated, decodeHeader(bytes[0 .. d.header_len - 1]));
    try testing.expectError(error.Truncated, checkLength(d, bytes.len - 1));
    try testing.expectError(error.BadHeader, checkLength(d, bytes.len + 1));

    // A header length past the strings, or absurdly long.
    const bad = try gpa.dupe(u8, bytes);
    defer gpa.free(bad);
    std.mem.writeInt(u32, bad[12..16], 10, .little);
    try testing.expectError(error.BadHeader, decodeHeader(bad));
    std.mem.writeInt(u32, bad[12..16], 1 << 30, .little);
    try testing.expectError(error.BadHeader, decodeHeader(bad));
    // Version 0 is never written.
    @memcpy(bad, bytes);
    std.mem.writeInt(u32, bad[8..12], 0, .little);
    try testing.expectError(error.BadHeader, decodeHeader(bad));
}

test "a longer header from a later version is skipped" {
    const gpa = testing.allocator;
    const bytes = try encodeAlloc(gpa, sample, "data");
    defer gpa.free(bytes);
    const d = try decodeHeader(bytes);
    // Insert 6 bytes of future fields after the strings.
    var later: std.ArrayList(u8) = .empty;
    defer later.deinit(gpa);
    try later.appendSlice(gpa, bytes[0..d.header_len]);
    try later.appendSlice(gpa, "future");
    try later.appendSlice(gpa, "data");
    std.mem.writeInt(u32, later.items[8..12], 2, .little);
    std.mem.writeInt(u32, later.items[12..16], d.header_len + 6, .little);
    const d2 = try decodeHeader(later.items);
    try testing.expectEqualStrings("data", later.items[d2.header_len..]);
    try checkLength(d2, later.items.len);
}

test "check compares ROM, core and version" {
    const e: Expected = .{ .rom_hash = sample.rom_hash, .core_name = "snes9x", .core_version = "1.63 abc" };
    try testing.expectEqual(Check.ok, check(sample, e));
    var other = e;
    other.core_version = "1.64";
    try testing.expectEqual(Check.core_version_differs, check(sample, other));
    try testing.expect(Check.core_version_differs.loads());
    other = e;
    other.core_name = "bsnes";
    try testing.expectEqual(Check.other_core, check(sample, other));
    try testing.expect(!Check.other_core.loads());
    other.rom_hash = 1;
    try testing.expectEqual(Check.other_rom, check(sample, other));
}

test "long core strings are cut to max_text and still match" {
    const gpa = testing.allocator;
    const long = comptime rep("v", max_text + 20);
    var h = sample;
    h.core_version = long;
    const bytes = try encodeAlloc(gpa, h, "");
    defer gpa.free(bytes);
    const d = try decodeHeader(bytes);
    try testing.expectEqual(@as(usize, max_text), d.header.core_version.len);
    try testing.expectEqual(Check.ok, check(d.header, .{ .rom_hash = h.rom_hash, .core_name = h.core_name, .core_version = long }));
    try testing.expect(d.header_len <= max_header);
}
