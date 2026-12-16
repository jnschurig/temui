//! The leader key (`input.leader`, D15): which events it is and how the UI
//! names it. It is checked before every other binding in game mode, TUI
//! mode and the browser, so a key it shares with another binding reaches
//! only the menu; `config/conflicts.zig` finds those.

const std = @import("std");
const keys = @import("../term/keys.zig");
const keyname = @import("../config/keyname.zig");

pub const Key = keyname.Key;

/// Whether `e` is the leader `k`. A printable leader is the character typed
/// with no Ctrl, Alt or Super (so Shift-, isn't `,`); a function key is that
/// key with no chord modifier; a Ctrl leader is that chord. Also matches
/// the mode key (`input.mode_key`), a `.ctrl` or `.ctrl_named` key.
pub fn matches(k: Key, e: keys.Event) bool {
    return switch (k) {
        .char => |c| !e.mods.chord() and e.produced() == c,
        .function => |n| !e.mods.chord() and e.key == .named and e.key.named == keys.Named.f(n - 1),
        .ctrl => |c| e.isChord(c),
        .ctrl_named => |n| e.mods.ctrl and !e.mods.super and e.key == .named and e.key.named == named(n),
    };
}

fn named(n: keyname.Named) keys.Named {
    return switch (n) {
        .tab => .tab,
        .enter => .enter,
        .backspace => .backspace,
        .esc => .escape,
    };
}

/// A printable leader types itself in the browser's text prompts.
pub fn printable(k: Key) bool {
    return k == .char;
}

/// How the UI names it: `Space`, `,`, `F1`, `Ctrl-G`, `Ctrl-Tab`.
pub fn format(k: Key, w: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (k) {
        .char => |c| if (c == ' ') try w.writeAll("Space") else try w.writeByte(c),
        .function => |n| try w.print("F{d}", .{n}),
        .ctrl => |c| try w.print("Ctrl-{c}", .{std.ascii.toUpper(c)}),
        .ctrl_named => |n| try w.writeAll(switch (n) {
            .tab => "Ctrl-Tab",
            .enter => "Ctrl-Enter",
            .backspace => "Ctrl-Backspace",
            .esc => "Ctrl-Esc",
        }),
    }
}

pub fn fmt(k: Key) std.fmt.Alt(Key, format) {
    return .{ .data = k };
}

/// A press of `k`, as an input path would deliver it.
pub fn event(k: Key) keys.Event {
    return switch (k) {
        .char => |c| if (std.ascii.isUpper(c))
            .{ .key = .{ .char = keys.lower(c) }, .shifted = c, .mods = .{ .shift = true } }
        else
            keys.Event.char(c),
        .function => |n| keys.Event.named(keys.Named.f(n - 1)),
        .ctrl => |c| .{ .key = .{ .char = c }, .mods = .{ .ctrl = true } },
        .ctrl_named => |n| .{ .key = .{ .named = named(n) }, .mods = .{ .ctrl = true } },
    };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn parse(text: []const u8) Key {
    return keyname.parse(text).?;
}

test "matches: each kind of leader, and not its chords" {
    const space = parse("space");
    try testing.expect(matches(space, keys.Event.char(' ')));
    try testing.expect(!matches(space, .{ .key = .{ .char = ' ' }, .mods = .{ .ctrl = true } }));
    try testing.expect(!matches(space, .{ .key = .{ .char = ' ' }, .mods = .{ .alt = true } }));

    const comma = parse(",");
    try testing.expect(matches(comma, keys.Event.char(',')));
    try testing.expect(!matches(comma, keys.Event.char(' ')));
    // Shift-, types `<`.
    try testing.expect(!matches(comma, .{ .key = .{ .char = ',' }, .shifted = '<', .mods = .{ .shift = true } }));

    const upper = parse("Q");
    try testing.expect(matches(upper, .{ .key = .{ .char = 'q' }, .shifted = 'Q', .mods = .{ .shift = true } }));
    try testing.expect(!matches(upper, keys.Event.char('q')));

    const f1 = parse("f1");
    try testing.expect(matches(f1, keys.Event.named(.f1)));
    try testing.expect(!matches(f1, keys.Event.named(.f2)));
    try testing.expect(!matches(f1, .{ .key = .{ .named = .f1 }, .mods = .{ .ctrl = true } }));

    const cg = parse("ctrl-g");
    try testing.expect(matches(cg, .{ .key = .{ .char = 'g' }, .mods = .{ .ctrl = true } }));
    try testing.expect(!matches(cg, keys.Event.char('g')));

    const ctab = parse("ctrl-tab");
    try testing.expect(matches(ctab, .{ .key = .{ .named = .tab }, .mods = .{ .ctrl = true } }));
    try testing.expect(matches(ctab, .{ .key = .{ .named = .tab }, .mods = .{ .ctrl = true, .shift = true } }));
    try testing.expect(!matches(ctab, keys.Event.named(.tab)));
    try testing.expect(!matches(ctab, .{ .key = .{ .named = .tab }, .mods = .{ .ctrl = true, .super = true } }));
    // Kitty's Ctrl-I is `i` with Ctrl, not Ctrl-Tab.
    try testing.expect(!matches(ctab, .{ .key = .{ .char = 'i' }, .mods = .{ .ctrl = true } }));
    try testing.expect(matches(parse("ctrl-i"), .{ .key = .{ .char = 'i' }, .mods = .{ .ctrl = true } }));
    try testing.expect(!matches(parse("ctrl-i"), keys.Event.named(.tab)));
    const cesc = parse("ctrl-esc");
    try testing.expect(matches(cesc, .{ .key = .{ .named = .escape }, .mods = .{ .ctrl = true } }));
    try testing.expect(!matches(cesc, keys.Event.named(.escape)));

    // `event` round-trips through `matches`.
    for ([_]Key{
        space, comma,               upper,                   f1,   cg, parse("f12"), parse("ctrl-]"),
        ctab,  parse("ctrl-enter"), parse("ctrl-backspace"), cesc,
    }) |k| try testing.expect(matches(k, event(k)));
}

test "format: the UI's names" {
    var buf: [16]u8 = undefined;
    for ([_][2][]const u8{
        .{ "space", "Space" },                   .{ ",", "," },                  .{ "Q", "Q" },
        .{ "f1", "F1" },                         .{ "F12", "F12" },              .{ "ctrl-g", "Ctrl-G" },
        .{ "ctrl-]", "Ctrl-]" },                 .{ "ctrl-tab", "Ctrl-Tab" },    .{ "ctrl+enter", "Ctrl-Enter" },
        .{ "ctrl-backspace", "Ctrl-Backspace" }, .{ "ctrl-escape", "Ctrl-Esc" },
    }) |c| try testing.expectEqualStrings(c[1], try std.fmt.bufPrint(&buf, "{f}", .{fmt(parse(c[0]))}));
}
