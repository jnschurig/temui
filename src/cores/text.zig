//! Formatting for core-acquisition output: untrusted text made safe to print
//! or log, URLs without credentials, hash prefixes and dates.

const std = @import("std");
const clean = @import("../play/text.zig");

/// Prints `s` with control characters (C0, DEL, C1 including ESC) and
/// invalid UTF-8 replaced by `?`, so text from the network or a core can't
/// inject terminal escape sequences. A raw 0x80–0x9F byte is invalid UTF-8,
/// so it is caught too.
pub const Sanitized = struct {
    s: []const u8,

    pub fn format(self: Sanitized, w: *std.Io.Writer) std.Io.Writer.Error!void {
        _ = try clean.writeClean(w, self.s, std.math.maxInt(usize));
    }
};

pub fn sanitized(s: []const u8) Sanitized {
    return .{ .s = s };
}

/// Prints a URL without its `user:password@` part, sanitized. Used for every
/// URL that is printed or logged (proxy URLs carry credentials).
pub const Redacted = struct {
    url: []const u8,

    pub fn format(self: Redacted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const u = self.url;
        const scheme_end = if (std.mem.indexOf(u8, u, "://")) |i| i + 3 else 0;
        const rest = u[scheme_end..];
        const auth_len = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
        if (std.mem.lastIndexOfScalar(u8, rest[0..auth_len], '@')) |at| {
            try sanitized(u[0..scheme_end]).format(w);
            try sanitized(rest[at + 1 ..]).format(w);
        } else {
            try sanitized(u).format(w);
        }
    }
};

pub fn redacted(url: []const u8) Redacted {
    return .{ .url = url };
}

pub const hex_prefix_len = 12;

/// The first 12 lowercase hex characters of a SHA-256.
pub fn hexPrefix(hash: [32]u8) [hex_prefix_len]u8 {
    return std.fmt.bytesToHex(hash[0 .. hex_prefix_len / 2].*, .lower);
}

/// `YYYY-MM-DD` (UTC) for seconds since the Unix epoch.
pub fn dateOf(epoch_s: u64) [10]u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = epoch_s };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    var buf: [10]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        yd.year,
        md.month.numeric(),
        @as(u8, md.day_index) + 1,
    }) catch unreachable;
    return buf;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn expectFmt(want: []const u8, value: anytype) !void {
    var buf: [256]u8 = undefined;
    const got = try std.fmt.bufPrint(&buf, "{f}", .{value});
    try testing.expectEqualStrings(want, got);
}

test "sanitized replaces escape sequences and control characters" {
    try expectFmt("plain 1.2.3", sanitized("plain 1.2.3"));
    // CSI clear screen.
    try expectFmt("v?[2J1", sanitized("v\x1b[2J1"));
    // OSC 52 (clipboard write), BEL-terminated.
    try expectFmt("?]52;c;aGk=?", sanitized("\x1b]52;c;aGk=\x07"));
    // CR, LF, TAB, DEL.
    try expectFmt("a?b?c?d?", sanitized("a\rb\nc\td\x7f"));
    // C1 CSI as a code point (U+009B) and as a raw byte.
    try expectFmt("??", sanitized("\u{9b}\x9b"));
    // Printable UTF-8 is kept.
    try expectFmt("Gambatte é", sanitized("Gambatte é"));
}

test "redacted drops credentials" {
    try expectFmt("http://proxy:3128", redacted("http://user:pw@proxy:3128"));
    try expectFmt("https://h/p?q=a@b", redacted("https://h/p?q=a@b"));
    try expectFmt("https://h/x", redacted("https://u@h/x"));
    try expectFmt("https://h/x", redacted("https://u:p@a@h/x"));
    try expectFmt("https://buildbot.libretro.com/nightly", redacted("https://buildbot.libretro.com/nightly"));
    try expectFmt("proxy:1", redacted("u:p@proxy:1"));
    // Redirect URLs are untrusted too.
    try expectFmt("https://h/?", redacted("https://h/\x1b"));
}

test "hexPrefix" {
    var h: [32]u8 = @splat(0);
    h[0] = 0x3f;
    h[1] = 0xa1;
    h[5] = 0xff;
    try testing.expectEqualStrings("3fa100000000"[0..10] ++ "ff", &hexPrefix(h));
}

test "dateOf" {
    try testing.expectEqualStrings("1970-01-01", &dateOf(0));
    try testing.expectEqualStrings("2026-11-27", &dateOf(1795737600));
    try testing.expectEqualStrings("2024-02-29", &dateOf(1709164800 + 86399));
}
