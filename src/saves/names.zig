const std = @import("std");

pub const max_chars = 64;
pub const max_bytes = 160;

const forbidden = "/\\:*?\"<>|";

pub const Problem = enum {
    empty,
    too_long,
    not_utf8,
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

pub fn refusedChar(cp: u21) ?[]const u8 {
    if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp < 0xa0)) return "control characters can't be used";
    if (cp < 0x80 and std.mem.findScalar(u8, forbidden, @intCast(cp)) != null) {
        return "names can't contain / \\ : * ? \" < > |";
    }
    return null;
}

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

pub fn fits(name: []const u8, cp: u21) bool {
    const add = std.unicode.utf8CodepointSequenceLength(cp) catch return false;
    if (name.len + add > max_bytes) return false;
    const chars = std.unicode.utf8CountCodepoints(name) catch return false;
    return chars + 1 <= max_chars;
}

pub fn startsWithIgnoreCase(name: []const u8, prefix: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(name, prefix);
}

const testing = std.testing;

const rep = @import("../testing/strings.zig").rep;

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
    try testing.expect(fits(comptime rep("ボ", 53), 'a'));
    try testing.expect(!fits(comptime rep("ボ", 53), 0x30DC));
}

test "prefixes match case-insensitively, ASCII only" {
    try testing.expect(startsWithIgnoreCase("Boss", "bOSS"));
    try testing.expect(!startsWithIgnoreCase("État", "ét"));
    try testing.expect(startsWithIgnoreCase("Boss fight", "bo"));
    try testing.expect(!startsWithIgnoreCase("Bo", "boss"));
}
