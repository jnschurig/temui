//! Key names, as config and flags spell them: `space`, one printable
//! character (`,`, `q`, `Q`), `f1`–`f12`, `ctrl-<key>` or `ctrl-<name>`
//! (`ctrl-tab`, `ctrl-enter`, `ctrl-backspace`, `ctrl-esc`). Used by
//! `input.leader`, `input.mode_key`, `input.quick_save` and
//! `input.quick_load`. Words are case-insensitive (`Space`, `F1`, `Ctrl-G`,
//! `CTRL+TAB`); a single character is taken as is. `ctrl+` reads as
//! `ctrl-`.

const std = @import("std");
const keys = @import("../term/keys.zig");
const term_text = @import("../term/text.zig");

/// The named keys a Ctrl chord can take.
pub const Named = enum {
    tab,
    enter,
    backspace,
    esc,

    /// The key it names.
    pub fn key(n: Named) keys.Named {
        return switch (n) {
            .tab => .tab,
            .enter => .enter,
            .backspace => .backspace,
            .esc => .escape,
        };
    }
};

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

// ---- Game keys (item 11) ------------------------------------------------------
//
// A game binding is a plain key, `keys.Key`: never a chord. Names are
// `space`, one printable character (a letter is lowercased, as keys match
// with Shift ignored), or a word: the words below, `f1`–`f12`, `lshift`,
// `rshift`, and `esc` (which parses only so validation can say why it is
// refused). Words are case-insensitive.

/// What `parseGame` accepts, for messages: `space`, a character, and the
/// first spelling of each bindable word, with `f1`–`f12` before the shift
/// keys.
pub const expected_game = blk: {
    var list: []const []const u8 = &.{ "\"space\"", "one printable character" };
    var seen: []const keys.Named = &.{.escape}; // parses, but can't be bound
    for (game_words) |g| {
        if (std.mem.indexOfScalar(keys.Named, seen, g[1]) != null) continue;
        seen = seen ++ &[_]keys.Named{g[1]};
        if (g[1] == .left_shift) list = list ++ &[_][]const u8{"\"f1\" to \"f12\""};
        list = list ++ &[_][]const u8{"\"" ++ g[0] ++ "\""};
    }
    break :blk "a key name: " ++ term_text.joinList(list, " or ");
};

/// Game key words, by every spelling `parseGame` takes; the first spelling
/// of each key is the one `formatGame` writes.
const game_words = [_]struct { []const u8, keys.Named }{
    .{ "enter", .enter },
    .{ "tab", .tab },
    .{ "backspace", .backspace },
    .{ "esc", .escape },
    .{ "escape", .escape },
    .{ "up", .up },
    .{ "down", .down },
    .{ "left", .left },
    .{ "right", .right },
    .{ "home", .home },
    .{ "end", .end },
    .{ "pageup", .page_up },
    .{ "pagedown", .page_down },
    .{ "insert", .insert },
    .{ "delete", .delete },
    .{ "lshift", .left_shift },
    .{ "rshift", .right_shift },
};

/// A game key from its name, or null.
pub fn parseGame(text: []const u8) ?keys.Key {
    if (std.ascii.eqlIgnoreCase(text, "space")) return .{ .char = ' ' };
    const n = std.unicode.utf8ByteSequenceLength(if (text.len > 0) text[0] else 0) catch 0;
    if (n > 0 and n == text.len) {
        const c = std.unicode.utf8Decode(text) catch return null;
        return if (printable(c)) .{ .char = keys.lower(c) } else null;
    }
    for (game_words) |g| if (std.ascii.eqlIgnoreCase(text, g[0])) return .{ .named = g[1] };
    if (parse(text)) |p| if (p == .function) return .{ .named = keys.Named.f(p.function - 1) };
    return null;
}

/// A printable character: not a control, not Space (which is `space`).
fn printable(c: u21) bool {
    return c > ' ' and c != 0x7f and !(c >= 0x80 and c < 0xa0);
}

/// The name `parseGame` reads back: `space`, `l`, `;`, `enter`, `f5`,
/// `lshift`. Keys that can't be bound get a name for messages
/// (`left_ctrl`, `U+0007`).
pub fn formatGame(k: keys.Key, w: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (k) {
        .char => |c| if (c == ' ')
            try w.writeAll("space")
        else if (printable(c))
            try w.print("{u}", .{c})
        else
            try w.print("U+{X:0>4}", .{c}),
        .named => |n| {
            for (game_words) |g| if (g[1] == n) return w.writeAll(g[0]);
            const f1 = @backingInt(keys.Named.f1);
            const i = @backingInt(n);
            if (i >= f1 and i < f1 + 12) return w.print("f{d}", .{i - f1 + 1});
            try w.writeAll(@tagName(n));
        },
    }
}

/// The longest text `formatGame` writes: a word, a key's tag name,
/// `U+10FFFF`, or a code point (4 bytes).
pub const max_game_name = blk: {
    var n: usize = "U+10FFFF".len;
    for (game_words) |g| n = @max(n, g[0].len);
    for (std.meta.fieldNames(keys.Named)) |t| n = @max(n, t.len);
    break :blk n;
};

pub fn gameFmt(k: keys.Key) std.fmt.Alt(keys.Key, formatGame) {
    return .{ .data = k };
}

/// Null if `k` can be a game binding, else why not. Esc is left to
/// `reservedWhy`.
pub fn bindable(k: keys.Key) ?[]const u8 {
    return switch (k) {
        .char => |c| if (c == ' ' or printable(c)) null else "not a printable character",
        .named => |n| switch (n) {
            .left_ctrl, .right_ctrl, .left_alt, .right_alt, .left_super, .right_super, .caps_lock => "Ctrl, Alt, Super and Caps Lock can't be bound: holding one turns every other key into a chord, which never reaches the game",
            else => null,
        },
    };
}

/// The keys temui takes before a game binding: the leader, the mode key
/// and the quick save and load keys (the config's `input` section).
pub const Reserved = struct {
    leader: Key = .space,
    /// Always a `.ctrl` chord.
    mode_key: Key = .ctrl_bracket,
    /// A Ctrl chord or a function key: writes the quick save state.
    quick_save: Key = .{ .ctrl = 's' },
    /// A Ctrl chord or a function key: loads the quick save state.
    quick_load: Key = .{ .ctrl = 'l' },

    /// One of the keys, by name (the config path is `input.` and the name).
    pub const Which = std.meta.FieldEnum(Reserved);

    pub fn get(r: Reserved, w: Which) Key {
        return switch (w) {
            inline else => |t| @field(r, @tagName(t)),
        };
    }
};

/// Why a key isn't free for a game binding.
pub const Reason = struct {
    /// To follow "is": "the leader", "a speed key".
    text: []const u8,
    /// The reserved key that takes it; null: Esc or a speed key.
    by: ?Reserved.Which = null,
};

/// Null if `k` is free for a game binding, else what it is, to follow
/// "is": "the leader", "a speed key" (`reservedReason`'s text).
pub fn reservedWhy(k: keys.Key, r: Reserved) ?[]const u8 {
    return (reservedReason(k, r) orelse return null).text;
}

/// Null if `k` is free for a game binding, else why not. A Ctrl key in `r`
/// also takes the plain key it arrives as without the kitty keyboard
/// protocol (Ctrl-I as Tab, Ctrl-H as Backspace, Ctrl-J and Ctrl-M as
/// Enter, Ctrl-[ as Esc). `+`/`=`, `-` and `0` change the speed in game
/// mode (D15).
pub fn reservedReason(k: keys.Key, r: Reserved) ?Reason {
    if (k == .named and k.named == .escape) return .{ .text = "Esc, which leaves game mode and backs out of menus" };
    const named = [_]struct { Reserved.Which, []const u8, []const u8 }{
        .{ .leader, "the leader", "the leader, as it arrives without the kitty keyboard protocol" },
        .{ .mode_key, "the mode key", "the mode key, as it arrives without the kitty keyboard protocol" },
        .{ .quick_save, "the quick-save key", "the quick-save key, as it arrives without the kitty keyboard protocol" },
        .{ .quick_load, "the quick-load key", "the quick-load key, as it arrives without the kitty keyboard protocol" },
    };
    for (named) |n| if (takes(r.get(n[0]), k)) |how| return .{
        .text = switch (how) {
            .itself => n[1],
            .legacy => n[2],
        },
        .by = n[0],
    };
    if (k == .char) switch (k.char) {
        '+', '=', '-', '0' => return .{ .text = "a speed key" },
        else => {},
    };
    return null;
}

/// How the reserved key `r` takes the plain key `k`, if it does.
fn takes(r: Key, k: keys.Key) ?enum { itself, legacy } {
    switch (r) {
        // An uppercase leader is Shift and the letter: the plain letter
        // still reaches the game.
        .char => |c| return if (k == .char and k.char == c) .itself else null,
        .function => |n| return if (k == .named and k.named == keys.Named.f(n - 1)) .itself else null,
        .ctrl => |c| {
            const plain: keys.Named = switch (c) {
                'h' => .backspace,
                'i' => .tab,
                'j', 'm' => .enter,
                '[' => .escape,
                else => return null,
            };
            return if (k == .named and k.named == plain) .legacy else null;
        },
        .ctrl_named => |n| return if (k == .named and k.named == n.key()) .legacy else null,
    }
}

/// A symbol typed with Shift on a US layout. Keys match by their unshifted
/// character, so a binding on one fires only where the terminal reports
/// that character unshifted; config warns about it.
pub fn usShifted(k: keys.Key) bool {
    return k == .char and k.char < 0x80 and std.mem.indexOfScalar(u8, "~!@#$%^&*()_+{}|:\"<>?", @intCast(k.char)) != null;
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

fn gameName(k: keys.Key, buf: []u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "{f}", .{gameFmt(k)});
}

test "parseGame and formatGame round-trip" {
    const cases = [_]struct { []const u8, keys.Key, []const u8 }{
        .{ "space", .{ .char = ' ' }, "space" },
        .{ "SPACE", .{ .char = ' ' }, "space" },
        .{ "l", .{ .char = 'l' }, "l" },
        .{ "L", .{ .char = 'l' }, "l" },
        .{ ";", .{ .char = ';' }, ";" },
        .{ "\"", .{ .char = '"' }, "\"" },
        .{ "\\", .{ .char = '\\' }, "\\" },
        .{ "é", .{ .char = 'é' }, "é" },
        .{ "Enter", .{ .named = .enter }, "enter" },
        .{ "tab", .{ .named = .tab }, "tab" },
        .{ "backspace", .{ .named = .backspace }, "backspace" },
        .{ "esc", .{ .named = .escape }, "esc" },
        .{ "Escape", .{ .named = .escape }, "esc" },
        .{ "up", .{ .named = .up }, "up" },
        .{ "down", .{ .named = .down }, "down" },
        .{ "left", .{ .named = .left }, "left" },
        .{ "RIGHT", .{ .named = .right }, "right" },
        .{ "home", .{ .named = .home }, "home" },
        .{ "end", .{ .named = .end }, "end" },
        .{ "pageup", .{ .named = .page_up }, "pageup" },
        .{ "PageDown", .{ .named = .page_down }, "pagedown" },
        .{ "insert", .{ .named = .insert }, "insert" },
        .{ "delete", .{ .named = .delete }, "delete" },
        .{ "f1", .{ .named = .f1 }, "f1" },
        .{ "F12", .{ .named = .f12 }, "f12" },
        .{ "lshift", .{ .named = .left_shift }, "lshift" },
        .{ "RShift", .{ .named = .right_shift }, "rshift" },
    };
    for (cases) |c| {
        const k = parseGame(c[0]) orelse {
            std.debug.print("refused '{s}'\n", .{c[0]});
            return error.TestUnexpectedResult;
        };
        try testing.expect(k.eql(c[1]));
        var buf: [16]u8 = undefined;
        const name = try gameName(k, &buf);
        try testing.expectEqualStrings(c[2], name);
        try testing.expect(parseGame(name).?.eql(k));
    }
}

test "parseGame refuses" {
    for ([_][]const u8{
        "",         " ",        "\t",     "\x7f",   "ab",
        "ée",
        "f0",       "f13",      "ctrl-g", "ctrl-]", "alt-a",
        "capslock", "ctrl",     "shift",  "lctrl",  "spaces",
        "page up",  "\xc2\x85",
    }) |bad| {
        if (parseGame(bad)) |k| {
            std.debug.print("parsed '{s}' as {f}\n", .{ bad, gameFmt(k) });
            return error.TestUnexpectedResult;
        }
    }
}

test "expected_game lists the bindable words" {
    try testing.expectEqualStrings("a key name: \"space\", one printable character, \"enter\", \"tab\", \"backspace\", \"up\", \"down\", \"left\", \"right\", \"home\", \"end\", \"pageup\", \"pagedown\", \"insert\", \"delete\", \"f1\" to \"f12\", \"lshift\" or \"rshift\"", expected_game);
}

test "bindable" {
    try testing.expect(bindable(.{ .char = 'l' }) == null);
    try testing.expect(bindable(.{ .char = ' ' }) == null);
    try testing.expect(bindable(.{ .named = .f5 }) == null);
    try testing.expect(bindable(.{ .named = .left_shift }) == null);
    try testing.expect(bindable(.{ .named = .right_shift }) == null);
    try testing.expect(bindable(.{ .named = .escape }) == null); // reservedWhy's
    for ([_]keys.Named{ .left_ctrl, .right_ctrl, .left_alt, .right_alt, .left_super, .right_super, .caps_lock }) |n|
        try testing.expect(bindable(.{ .named = n }) != null);
    try testing.expect(bindable(.{ .char = 0x07 }) != null);
}

test "reservedWhy: Esc, the leader, the mode key, the speed keys" {
    const space: Key = .space;
    const cb: Key = .ctrl_bracket;
    try testing.expectEqualStrings("the leader", reservedWhy(.{ .char = ' ' }, .{ .leader = space, .mode_key = cb }).?);
    try testing.expect(reservedWhy(.{ .named = .escape }, .{ .leader = space, .mode_key = cb }) != null);
    for ("+=-0") |c| try testing.expectEqualStrings("a speed key", reservedWhy(.{ .char = c }, .{ .leader = space, .mode_key = cb }).?);
    try testing.expect(reservedWhy(.{ .char = 'l' }, .{ .leader = space, .mode_key = cb }) == null);
    try testing.expect(reservedWhy(.{ .named = .enter }, .{ .leader = space, .mode_key = cb }) == null);
    try testing.expect(reservedWhy(.{ .named = .tab }, .{ .leader = space, .mode_key = cb }) == null);

    // Another leader frees Space and takes its own key.
    const comma: Key = .{ .char = ',' };
    try testing.expect(reservedWhy(.{ .char = ' ' }, .{ .leader = comma, .mode_key = cb }) == null);
    try testing.expectEqualStrings("the leader", reservedWhy(.{ .char = ',' }, .{ .leader = comma, .mode_key = cb }).?);
    try testing.expectEqualStrings("the leader", reservedWhy(.{ .named = .f1 }, .{ .leader = .{ .function = 1 }, .mode_key = cb }).?);
    try testing.expect(reservedWhy(.{ .named = .f2 }, .{ .leader = .{ .function = 1 }, .mode_key = cb }) == null);
    // An uppercase leader is Shift and the letter; the plain letter is free.
    try testing.expect(reservedWhy(.{ .char = 'q' }, .{ .leader = .{ .char = 'Q' }, .mode_key = cb }) == null);
    // A Ctrl leader takes nothing plain, unless it arrives as a named key.
    try testing.expect(reservedWhy(.{ .char = 'g' }, .{ .leader = .{ .ctrl = 'g' }, .mode_key = cb }) == null);
}

test "reservedWhy: a Ctrl key that arrives as a plain key without the kitty protocol" {
    const space: Key = .space;
    const cases = [_]struct { Key, keys.Named }{
        .{ .{ .ctrl = 'i' }, .tab },
        .{ .{ .ctrl = 'h' }, .backspace },
        .{ .{ .ctrl = 'j' }, .enter },
        .{ .{ .ctrl = 'm' }, .enter },
        .{ .{ .ctrl = '[' }, .escape },
        .{ .{ .ctrl_named = .tab }, .tab },
        .{ .{ .ctrl_named = .enter }, .enter },
        .{ .{ .ctrl_named = .backspace }, .backspace },
    };
    for (cases) |c| {
        const why = reservedWhy(.{ .named = c[1] }, .{ .leader = space, .mode_key = c[0] }) orelse return error.TestUnexpectedResult;
        if (c[1] != .escape) try testing.expectEqualStrings("the mode key, as it arrives without the kitty keyboard protocol", why);
    }
    try testing.expectEqualStrings("the leader, as it arrives without the kitty keyboard protocol", reservedWhy(.{ .named = .tab }, .{ .leader = .{ .ctrl = 'i' }, .mode_key = .ctrl_bracket }).?);
    // The default mode key takes no plain key.
    try testing.expect(reservedWhy(.{ .char = ']' }, .{ .leader = space, .mode_key = .ctrl_bracket }) == null);
}

test "reservedWhy: the quick save and load keys" {
    // The defaults (Ctrl-S, Ctrl-L) take no plain key: `s` and `l` stay free.
    try testing.expect(reservedWhy(.{ .char = 's' }, .{}) == null);
    try testing.expect(reservedWhy(.{ .char = 'l' }, .{}) == null);
    try testing.expectEqualStrings("the quick-save key", reservedWhy(.{ .named = .f5 }, .{ .quick_save = .{ .function = 5 } }).?);
    try testing.expectEqualStrings("the quick-load key", reservedWhy(.{ .named = .f9 }, .{ .quick_load = .{ .function = 9 } }).?);
    try testing.expectEqualStrings("the quick-save key, as it arrives without the kitty keyboard protocol", reservedWhy(.{ .named = .tab }, .{ .quick_save = .{ .ctrl = 'i' } }).?);
    try testing.expectEqualStrings("the quick-load key, as it arrives without the kitty keyboard protocol", reservedWhy(.{ .named = .backspace }, .{ .quick_load = .{ .ctrl_named = .backspace } }).?);
    // The leader is named first when keys overlap.
    try testing.expectEqualStrings("the leader", reservedWhy(.{ .named = .f5 }, .{ .leader = .{ .function = 5 }, .quick_save = .{ .function = 5 } }).?);
}

test "usShifted" {
    for ("~!@#$%^&*()_+{}|:\"<>?") |c| try testing.expect(usShifted(.{ .char = c }));
    for ("`1234567890-=[]\\;',./l") |c| try testing.expect(!usShifted(.{ .char = c }));
    try testing.expect(!usShifted(.{ .named = .enter }));
}
