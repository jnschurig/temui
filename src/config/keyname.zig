//! Key names, as config and flags spell them: `space`, one printable
//! character (`,`, `q`, `Q`), `f1`–`f12`, or `ctrl-<key>`. Used by
//! `input.leader` and `input.mode_key`. Words are case-insensitive
//! (`Space`, `F1`, `Ctrl-G`); a single character is taken as is.

const std = @import("std");

pub const Key = union(enum) {
    /// Space (' ') or a printable ASCII character.
    char: u8,
    /// F1–F12.
    function: u4,
    /// A Ctrl chord: the key, lowercase. Never one a legacy terminal sends
    /// as another key (`ctrl_refused`).
    ctrl: u8,

    pub const space: Key = .{ .char = ' ' };
    /// The default mode key, `ctrl-]`.
    pub const ctrl_bracket: Key = .{ .ctrl = ']' };

    pub fn eql(a: Key, b: Key) bool {
        return std.meta.eql(a, b);
    }

    /// The name `parse` reads back: `space`, `,`, `f1`, `ctrl-]`.
    pub fn format(k: Key, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (k) {
            .char => |c| if (c == ' ') try w.writeAll("space") else try w.writeByte(c),
            .function => |n| try w.print("f{d}", .{n}),
            .ctrl => |c| try w.print("ctrl-{c}", .{c}),
        }
    }
};

/// The Ctrl chords refused: Ctrl-C (quit), and those legacy terminals send
/// as other keys: Ctrl-H (Backspace), Ctrl-I (Tab), Ctrl-J and Ctrl-M
/// (Enter), Ctrl-[ (Esc).
pub const ctrl_refused = "chijm[";

/// Why a Ctrl chord `parse` refuses can't be used, for messages: null when
/// `text` isn't one (`ctrl-c`, `ctrl-tab`, …). Named keys are refused with
/// their letters, since legacy terminals send the same bytes for both.
pub fn refusedWhy(text: []const u8) ?[]const u8 {
    if (text.len <= "ctrl-".len or !std.ascii.startsWithIgnoreCase(text, "ctrl-")) return null;
    const k = text["ctrl-".len..];
    const reasons = [_]struct { []const []const u8, []const u8 }{
        .{ &.{"c"}, "Ctrl-C quits" },
        .{ &.{ "h", "backspace" }, "terminals send it as Backspace" },
        .{ &.{ "i", "tab" }, "most terminals send it as Tab, and many use Ctrl-Tab to switch tabs" },
        .{ &.{ "j", "m", "enter", "return" }, "terminals send it as Enter" },
        .{ &.{ "[", "esc", "escape" }, "terminals send it as Esc" },
    };
    for (reasons) |r| for (r[0]) |name| if (std.ascii.eqlIgnoreCase(k, name)) return r[1];
    return null;
}

/// What `parse` accepts, for messages.
pub const expected = "a key name: \"space\", one printable character, \"f1\" to \"f12\", or \"ctrl-<key>\"";

pub fn parse(text: []const u8) ?Key {
    if (std.ascii.eqlIgnoreCase(text, "space")) return Key.space;
    if (text.len == 1) return if (text[0] > ' ' and text[0] < 0x7f) .{ .char = text[0] } else null;
    if (text.len >= 2 and text.len <= 3 and (text[0] == 'f' or text[0] == 'F')) {
        for (text[1..]) |c| if (!std.ascii.isDigit(c)) return null;
        if (text[1] == '0') return null;
        const n = std.fmt.parseInt(u8, text[1..], 10) catch return null;
        return if (n >= 1 and n <= 12) .{ .function = @intCast(n) } else null;
    }
    if (text.len == "ctrl-x".len and std.ascii.startsWithIgnoreCase(text, "ctrl-")) {
        const k = std.ascii.toLower(text[5]);
        if (std.mem.indexOfScalar(u8, ctrl_refused, k) != null) return null;
        return switch (k) {
            'a'...'z', ']', '\\', '^' => .{ .ctrl = k },
            else => null,
        };
    }
    return null;
}

const testing = std.testing;

test "parse and format round-trip" {
    const cases = [_]struct { []const u8, Key, []const u8 }{
        .{ "space", .space, "space" },
        .{ "Space", .space, "space" },
        .{ ",", .{ .char = ',' }, "," },
        .{ "Q", .{ .char = 'Q' }, "Q" },
        .{ "~", .{ .char = '~' }, "~" },
        .{ "f1", .{ .function = 1 }, "f1" },
        .{ "F12", .{ .function = 12 }, "f12" },
        .{ "ctrl-]", .ctrl_bracket, "ctrl-]" },
        .{ "Ctrl-G", .{ .ctrl = 'g' }, "ctrl-g" },
        .{ "CTRL-\\", .{ .ctrl = '\\' }, "ctrl-\\" },
        .{ "ctrl-^", .{ .ctrl = '^' }, "ctrl-^" },
    };
    for (cases) |c| {
        const k = parse(c[0]) orelse return error.TestUnexpectedResult;
        try testing.expect(k.eql(c[1]));
        var buf: [16]u8 = undefined;
        try testing.expectEqualStrings(c[2], try std.fmt.bufPrint(&buf, "{f}", .{k}));
    }
}

test "refusedWhy names the reason for the chords terminals can't tell apart" {
    try testing.expectEqualStrings("most terminals send it as Tab, and many use Ctrl-Tab to switch tabs", refusedWhy("ctrl-tab").?);
    try testing.expectEqualStrings("most terminals send it as Tab, and many use Ctrl-Tab to switch tabs", refusedWhy("Ctrl-I").?);
    try testing.expectEqualStrings("Ctrl-C quits", refusedWhy("ctrl-c").?);
    try testing.expectEqualStrings("terminals send it as Enter", refusedWhy("ctrl-enter").?);
    try testing.expectEqualStrings("terminals send it as Esc", refusedWhy("ctrl-[").?);
    for ([_][]const u8{ "ctrl-g", "ctrl-]", "tab", "ctrl-", "f1", "ctrl-tabs" }) |t| try testing.expect(refusedWhy(t) == null);
    for ([_][]const u8{ "ctrl-tab", "ctrl-backspace", "ctrl-esc", "ctrl-return" }) |t| try testing.expect(parse(t) == null);
}

test "parse refuses" {
    for ([_][]const u8{
        "",       " ",      "\t",      "\x7f",
        "é",
        "f0",     "f13",    "f01",     "fx",
        "ctrl-c", "ctrl-C", "ctrl-h",  "ctrl-i",
        "ctrl-j", "ctrl-m", "ctrl-[",  "ctrl-_",
        "ctrl-1", "ctrl-",  "ctrl-ab", "alt-a",
        "esc",    "enter",  "shift",   "spaces",
    }) |bad| {
        if (parse(bad)) |k| {
            std.debug.print("parsed '{s}' as {f}\n", .{ bad, k });
            return error.TestUnexpectedResult;
        }
    }
}
