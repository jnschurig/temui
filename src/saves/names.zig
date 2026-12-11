//! Named save states' names (D11): what the explorer accepts as a name, and
//! how names compare. A name becomes a file name (`<name>.state`), so it is
//! kept to what every OS's file systems take.

const std = @import("std");

/// At most this many characters (code points)…
pub const max_chars = 64;
/// …and this many bytes of UTF-8, so `<name>.state.bak` and the temporary
/// name of `<name>.state` stay under the usual 255-byte file name limit.
pub const max_bytes = 160;

/// Characters no name may hold, for Windows' sake (and `/` everywhere).
pub const forbidden = "/\\:*?\"<>|";

pub const Problem = enum {
    empty,
    too_long,
    not_utf8,
    /// A control character, or one of `forbidden`.
    bad_char,
    leading_dot,
    trailing_space_or_dot,

    pub fn message(p: Problem) []const u8 {
        return switch (p) {
            .empty => "a name is needed",
            .too_long => std.fmt.comptimePrint("at most {d} characters", .{max_chars}),
            .not_utf8 => "not valid UTF-8",
            .bad_char => "names can't contain / \\ : * ? \" < > | or control characters",
            .leading_dot => "names can't start with '.'",
            .trailing_space_or_dot => "names can't end with a space or '.'",
        };
    }
};

/// Why `cp` can never be typed into a name, or null if it can.
pub fn refusedChar(cp: u21) ?[]const u8 {
    if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp < 0xa0)) return "control characters can't be used";
    if (cp < 0x80 and std.mem.indexOfScalar(u8, forbidden, @intCast(cp)) != null) {
        return "names can't contain / \\ : * ? \" < > |";
    }
    return null;
}

/// Null if `name` is a usable state name.
pub fn validate(name: []const u8) ?Problem {
    if (name.len == 0) return .empty;
    if (name.len > max_bytes) return .too_long;
    const view = std.unicode.Utf8View.init(name) catch return .not_utf8;
    var it = view.iterator();
    var n: usize = 0;
    while (it.nextCodepoint()) |cp| {
        n += 1;
        if (refusedChar(cp) != null) return .bad_char;
    }
    if (n > max_chars) return .too_long;
    if (name[0] == '.') return .leading_dot;
    const last = name[name.len - 1];
    if (last == ' ' or last == '.') return .trailing_space_or_dot;
    return null;
}

/// Whether one more character `cp` fits after `name` (typing-time length
/// check): at most `max_chars` characters and `max_bytes` bytes.
pub fn fits(name: []const u8, cp: u21) bool {
    const add = std.unicode.utf8CodepointSequenceLength(cp) catch return false;
    if (name.len + add > max_bytes) return false;
    const chars = std.unicode.utf8CountCodepoints(name) catch return false;
    return chars + 1 <= max_chars;
}

/// Names compare case-insensitively, folding ASCII only, on every OS.
pub fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// `prefix` starts `name`, case-insensitively (ASCII folding).
pub fn startsWithIgnoreCase(name: []const u8, prefix: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(name, prefix);
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;

/// `s` repeated `n` times (test data; Zig 0.17 has no `**`).
fn rep(comptime s: []const u8, comptime n: usize) []const u8 {
    comptime var out: []const u8 = "";
    inline for (0..n) |_| out = out ++ s;
    return out;
}

test "valid names" {
    for ([_][]const u8{ "boss", "Boss fight 2", "état", "ボス", "a", comptime rep("x", max_chars), "a.b", "-", "[x] (y)" }) |n| {
        testing.expectEqual(@as(?Problem, null), validate(n)) catch |e| {
            std.debug.print("refused: {s}\n", .{n});
            return e;
        };
    }
}

test "invalid names" {
    const cases = [_]struct { []const u8, Problem }{
        .{ "", .empty },
        .{ comptime rep("x", max_chars + 1), .too_long },
        // 54 three-byte characters: 54 characters but 162 bytes.
        .{ comptime rep("ボ", 54), .too_long },
        .{ "a\xffb", .not_utf8 },
        .{ "a/b", .bad_char },
        .{ "a\\b", .bad_char },
        .{ "a:b", .bad_char },
        .{ "a*b", .bad_char },
        .{ "a?b", .bad_char },
        .{ "a\"b", .bad_char },
        .{ "a<b", .bad_char },
        .{ "a>b", .bad_char },
        .{ "a|b", .bad_char },
        .{ "a\tb", .bad_char },
        .{ "a\x7fb", .bad_char },
        .{ ".hidden", .leading_dot },
        .{ "trailing ", .trailing_space_or_dot },
        .{ "trailing.", .trailing_space_or_dot },
    };
    for (cases) |c| {
        testing.expectEqual(@as(?Problem, c[1]), validate(c[0])) catch |e| {
            std.debug.print("name: {s}\n", .{c[0]});
            return e;
        };
    }
}

test "characters refused at typing time have a reason" {
    try testing.expect(refusedChar('/') != null);
    try testing.expect(refusedChar('|') != null);
    try testing.expect(refusedChar(0x09) != null);
    try testing.expect(refusedChar(0x85) != null);
    try testing.expectEqual(@as(?[]const u8, null), refusedChar('a'));
    try testing.expectEqual(@as(?[]const u8, null), refusedChar('.'));
    try testing.expectEqual(@as(?[]const u8, null), refusedChar(0x30DC));
}

test "fits counts characters and bytes" {
    try testing.expect(fits("", 'a'));
    try testing.expect(!fits(comptime rep("x", max_chars), 'a'));
    try testing.expect(fits(comptime rep("x", max_chars - 1), 'a'));
    // 53 three-byte characters (159 bytes): one more byte fits, three don't.
    try testing.expect(fits(comptime rep("ボ", 53), 'a'));
    try testing.expect(!fits(comptime rep("ボ", 53), 0x30DC));
}

test "names compare case-insensitively, ASCII only" {
    try testing.expect(eqlIgnoreCase("Boss", "bOSS"));
    try testing.expect(!eqlIgnoreCase("État", "état"));
    try testing.expect(startsWithIgnoreCase("Boss fight", "bo"));
    try testing.expect(!startsWithIgnoreCase("Bo", "boss"));
}
