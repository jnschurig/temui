//! The pin record: what was installed for one core, and the SHA-256 every
//! later load is checked against (D4). Stored as `{core}.json` beside the
//! library.

const std = @import("std");
const catalog = @import("catalog.zig");

pub const current_version = 1;

pub const Verification = union(enum) {
    /// Verified against the built-in key with this id (16 hex characters).
    signed: []const u8,
    /// Pinned by hash only: macOS, or `--allow-unsigned`.
    unsigned,
};

pub const Pin = struct {
    version: u32 = current_version,
    core: []const u8,
    source_url: []const u8,
    /// Seconds since the Unix epoch, UTC.
    downloaded_at: u64,
    /// Upstream build time in epoch seconds: from the `.sig` when signed,
    /// else the zip's `Last-Modified`, else absent.
    build_time: ?u64 = null,
    /// SHA-256 of the extracted library, 64 lowercase hex characters.
    sha256: []const u8,
    verification: Verification,
    library_name: []const u8,
    library_version: []const u8,

    /// The pinned hash as bytes. Only valid on a record that passed `parse`
    /// (or was built with `hexHash`).
    pub fn hash(p: Pin) [32]u8 {
        var out: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, p.sha256) catch unreachable;
        return out;
    }
};

pub fn hexHash(h: [32]u8) [64]u8 {
    return std.fmt.bytesToHex(h, .lower);
}

/// Caller owns the result.
pub fn stringify(gpa: std.mem.Allocator, p: Pin) error{OutOfMemory}![]u8 {
    return std.json.Stringify.valueAlloc(gpa, p, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
}

/// Parses a record. Anything temui can't use — bad JSON, unknown fields, a
/// version other than 1, a malformed hash or key id, a core name that isn't
/// valid — is `BrokenRecord`. Call `deinit` on the result.
pub fn parse(gpa: std.mem.Allocator, bytes: []const u8) error{ OutOfMemory, BrokenRecord }!std.json.Parsed(Pin) {
    const parsed = std.json.parseFromSlice(Pin, gpa, bytes, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BrokenRecord,
    };
    errdefer parsed.deinit();
    const p = parsed.value;
    if (p.version != current_version) return error.BrokenRecord;
    if (!catalog.validCoreName(p.core)) return error.BrokenRecord;
    if (!isHex(p.sha256, 64)) return error.BrokenRecord;
    switch (p.verification) {
        .signed => |id| if (!isHex(id, 16)) return error.BrokenRecord,
        .unsigned => {},
    }
    return parsed;
}

fn isHex(s: []const u8, len: usize) bool {
    if (s.len != len) return false;
    for (s) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;

pub fn testPin(sha256: []const u8) Pin {
    return .{
        .core = "snes9x",
        .source_url = "https://buildbot.libretro.com/nightly/linux/x86_64/latest/snes9x_libretro.so.zip",
        .downloaded_at = 1_795_000_100,
        .build_time = 1_795_000_000,
        .sha256 = sha256,
        .verification = .{ .signed = "d28989b6af403a92" },
        .library_name = "Snes9x",
        .library_version = "1.63 abc123",
    };
}

test "round trip" {
    const gpa = testing.allocator;
    const hex = hexHash(@splat(0xab));
    for ([_]Pin{
        testPin(&hex),
        blk: {
            var p = testPin(&hex);
            p.verification = .unsigned;
            p.build_time = null;
            break :blk p;
        },
    }) |want| {
        const json = try stringify(gpa, want);
        defer gpa.free(json);
        const got = try parse(gpa, json);
        defer got.deinit();
        try testing.expectEqualDeep(want, got.value);
        try testing.expectEqual(@as([32]u8, @splat(0xab)), got.value.hash());
    }
}

test "broken records" {
    const gpa = testing.allocator;
    const hex = hexHash(@splat(0));
    const good = try stringify(gpa, testPin(&hex));
    defer gpa.free(good);

    var cases: std.ArrayList([]const u8) = .empty;
    defer {
        for (cases.items) |c| gpa.free(c);
        cases.deinit(gpa);
    }
    try cases.append(gpa, try gpa.dupe(u8, "not json"));
    try cases.append(gpa, try gpa.dupe(u8, good[0 .. good.len / 2]));
    try cases.append(gpa, try std.mem.replaceOwned(u8, gpa, good, "\"version\": 1", "\"version\": 2"));
    try cases.append(gpa, try std.mem.replaceOwned(u8, gpa, good, "\"version\": 1", "\"version\": 1, \"extra\": 0"));
    try cases.append(gpa, try std.mem.replaceOwned(u8, gpa, good, &hex, "00"));
    try cases.append(gpa, try std.mem.replaceOwned(u8, gpa, good, "d28989b6af403a92", "D28989B6AF403A92"));
    try cases.append(gpa, try std.mem.replaceOwned(u8, gpa, good, "\"core\": \"snes9x\"", "\"core\": \"../x\""));
    for (cases.items) |c| {
        try testing.expect(!std.mem.eql(u8, c, good));
        try testing.expectError(error.BrokenRecord, parse(gpa, c));
    }
}
