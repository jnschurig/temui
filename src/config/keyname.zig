//! Key names, as config and flags spell them: `space`, one printable
//! character (`,`, `q`, `Q`), `f1`–`f12`, `ctrl-<key>` or `ctrl-<name>`
//! (`ctrl-tab`, `ctrl-enter`, `ctrl-backspace`, `ctrl-esc`). Used by
//! `input.leader` and `input.mode_key`. Words are case-insensitive
//! (`Space`, `F1`, `Ctrl-G`, `CTRL+TAB`); a single character is taken as
//! is. `ctrl+` reads as `ctrl-`.

const std = @import("std");

/// The named keys a Ctrl chord can take.
pub const Named = enum { tab, enter, backspace, esc };

pub const Key = union(enum) {
    /// Space (' ') or a printable ASCII character.
    char: u8,
    /// F1–F12.
    function: u4,
    /// A Ctrl chord: the key, lowercase. Never Ctrl-C (quit). Ctrl-H, -I,
    /// -J, -M and -[ arrive as Backspace, Tab, Enter and Esc where the
    /// kitty keyboard protocol is off.
    ctrl: u8,
    /// Ctrl with a named key. Arrives as the plain key where the kitty
    /// keyboard protocol is off.
    ctrl_named: Named,

    pub const space: Key = .{ .char = ' ' };
    /// The default mode key, `ctrl-]`.
    pub const ctrl_bracket: Key = .{ .ctrl = ']' };

    pub fn eql(a: Key, b: Key) bool {
        return std.meta.eql(a, b);
    }

    /// The name `parse` reads back: `space`, `,`, `f1`, `ctrl-]`, `ctrl-tab`.
    pub fn format(k: Key, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (k) {
            .char => |c| if (c == ' ') try w.writeAll("space") else try w.writeByte(c),
            .function => |n| try w.print("f{d}", .{n}),
            .ctrl => |c| try w.print("ctrl-{c}", .{c}),
            .ctrl_named => |n| try w.print("ctrl-{t}", .{n}),
        }
    }
};

/// Why `text` is refused, for messages: null unless it is Ctrl-C.
pub fn refusedWhy(text: []const u8) ?[]const u8 {
    const k = ctrlRest(text) orelse return null;
    return if (std.ascii.eqlIgnoreCase(k, "c")) "reserved for quitting; it can't be used" else null;
}

/// What `parse` accepts, for messages.
pub const expected = "a key name: \"space\", one printable character, \"f1\" to \"f12\", \"ctrl-<key>\" or \"ctrl-<tab|enter|backspace|esc>\"";

/// What follows `ctrl-` or `ctrl+` (any case), when `text` starts so.
fn ctrlRest(text: []const u8) ?[]const u8 {
    const p = "ctrl-";
    if (text.len <= p.len or !std.ascii.startsWithIgnoreCase(text[0..4], "ctrl")) return null;
    if (text[4] != '-' and text[4] != '+') return null;
    return text[p.len..];
}

/// Named keys by every spelling `parse` takes.
const names = [_]struct { []const u8, Named }{
    .{ "tab", .tab },
    .{ "enter", .enter },
    .{ "return", .enter },
    .{ "backspace", .backspace },
    .{ "esc", .esc },
    .{ "escape", .esc },
};

pub fn parse(text: []const u8) ?Key {
    if (std.ascii.eqlIgnoreCase(text, "space")) return Key.space;
    if (text.len == 1) return if (text[0] > ' ' and text[0] < 0x7f) .{ .char = text[0] } else null;
    if (text.len >= 2 and text.len <= 3 and (text[0] == 'f' or text[0] == 'F')) {
        for (text[1..]) |c| if (!std.ascii.isDigit(c)) return null;
        if (text[1] == '0') return null;
        const n = std.fmt.parseInt(u8, text[1..], 10) catch return null;
        return if (n >= 1 and n <= 12) .{ .function = @intCast(n) } else null;
    }
    const rest = ctrlRest(text) orelse return null;
    if (rest.len == 1) {
        const k = std.ascii.toLower(rest[0]);
        return switch (k) {
            'c' => null,
            'a', 'b', 'd'...'z', '[', ']', '\\', '^' => .{ .ctrl = k },
            else => null,
        };
    }
    for (names) |n| if (std.ascii.eqlIgnoreCase(rest, n[0])) return .{ .ctrl_named = n[1] };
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

test "ctrl+ and named keys" {
    const cases = [_]struct { []const u8, Key, []const u8 }{
        .{ "ctrl+g", .{ .ctrl = 'g' }, "ctrl-g" },
        .{ "CTRL+]", .ctrl_bracket, "ctrl-]" },
        .{ "ctrl-i", .{ .ctrl = 'i' }, "ctrl-i" },
        .{ "ctrl-H", .{ .ctrl = 'h' }, "ctrl-h" },
        .{ "ctrl-j", .{ .ctrl = 'j' }, "ctrl-j" },
        .{ "ctrl-m", .{ .ctrl = 'm' }, "ctrl-m" },
        .{ "ctrl-[", .{ .ctrl = '[' }, "ctrl-[" },
        .{ "ctrl-tab", .{ .ctrl_named = .tab }, "ctrl-tab" },
        .{ "Ctrl+Tab", .{ .ctrl_named = .tab }, "ctrl-tab" },
        .{ "ctrl-enter", .{ .ctrl_named = .enter }, "ctrl-enter" },
        .{ "ctrl-Return", .{ .ctrl_named = .enter }, "ctrl-enter" },
        .{ "ctrl-backspace", .{ .ctrl_named = .backspace }, "ctrl-backspace" },
        .{ "ctrl-esc", .{ .ctrl_named = .esc }, "ctrl-esc" },
        .{ "CTRL-ESCAPE", .{ .ctrl_named = .esc }, "ctrl-esc" },
    };
    for (cases) |c| {
        const k = parse(c[0]) orelse {
            std.debug.print("refused '{s}'\n", .{c[0]});
            return error.TestUnexpectedResult;
        };
        try testing.expect(k.eql(c[1]));
        var buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "{f}", .{k});
        try testing.expectEqualStrings(c[2], name);
        try testing.expect(parse(name).?.eql(k));
    }
}

test "refusedWhy: only Ctrl-C" {
    for ([_][]const u8{ "ctrl-c", "Ctrl-C", "ctrl+c" }) |t| {
        try testing.expectEqualStrings("reserved for quitting; it can't be used", refusedWhy(t).?);
        try testing.expect(parse(t) == null);
    }
    for ([_][]const u8{ "ctrl-g", "ctrl-tab", "ctrl-i", "c", "ctrl-", "ctrl-cc", "ctrlxc" }) |t| try testing.expect(refusedWhy(t) == null);
}

test "parse refuses" {
    for ([_][]const u8{
        "",        " ",          "\t",     "\x7f",
        "é",
        "f0",      "f13",        "f01",    "fx",
        "ctrl-c",  "ctrl-C",     "ctrl+c", "ctrl-_",
        "ctrl-1",  "ctrl-",      "ctrl+",  "ctrl-ab",
        "alt-a",   "ctrl_g",     "ctrl=g", "ctrl-tabs",
        "ctrl-f1", "ctrl-space", "ctrl--", "ctrl++",
        "esc",     "enter",      "shift",  "spaces",
        "tab",
    }) |bad| {
        if (parse(bad)) |k| {
            std.debug.print("parsed '{s}' as {f}\n", .{ bad, k });
            return error.TestUnexpectedResult;
        }
    }
}
