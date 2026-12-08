//! The leader key (`input.leader`, D15): which events it is, how the UI
//! names it, and which bindings it shadows. It is checked before every
//! other binding in game mode, TUI mode and the browser, so a key it shares
//! with another binding reaches only the menu; `conflicts` finds those, by
//! running the leader through the real dispatch tables.

const std = @import("std");
const keys = @import("../term/keys.zig");
const keyname = @import("../config/keyname.zig");
const bindings = @import("bindings.zig");
const Modes = @import("Modes.zig");
const Browser = @import("../browse/Browser.zig");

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

/// Where a shadowed binding lives.
pub const Where = enum {
    game,
    tui,
    menu,
    audio_menu,
    browser,
    browser_menu,
    search,
    path_prompt,

    pub fn name(w: Where) []const u8 {
        return switch (w) {
            .game => "game",
            .tui => "TUI",
            .menu => "menu",
            .audio_menu => "audio menu",
            .browser => "browser",
            .browser_menu => "browser menu",
            .search => "search",
            .path_prompt => "path prompt",
        };
    }
};

/// One binding the leader shadows, in every place it has that label.
pub const Conflict = struct {
    label: []const u8,
    where: std.EnumSet(Where) = .empty,
};

pub const max_conflicts = 16;

pub const Conflicts = struct {
    buf: [max_conflicts]Conflict = undefined,
    len: usize = 0,

    pub fn slice(c: *const Conflicts) []const Conflict {
        return c.buf[0..c.len];
    }

    fn add(c: *Conflicts, label: []const u8, where: Where) void {
        for (c.buf[0..c.len]) |*x| if (std.mem.eql(u8, x.label, label)) {
            x.where.insert(where);
            return;
        };
        if (c.len == max_conflicts) return;
        c.buf[c.len] = .{ .label = label };
        c.buf[c.len].where.insert(where);
        c.len += 1;
    }
};

/// The bindings `k` shadows: game mode's speed keys and game bindings
/// (`table`), TUI mode's keys, the leader and audio menus, the browser's
/// keys and menu, and, for a leader that isn't printable, the browser's
/// text prompts (a printable one is typed there).
pub fn conflicts(k: Key, table: []const bindings.Binding) Conflicts {
    var out: Conflicts = .{};
    const e = event(k);
    if (Modes.speedKey(e)) |a| out.add(Modes.labelOf(a), .game);
    if (bindings.lookup(table, e)) |b| out.add(@tagName(b), .game);
    if (!e.mods.chord()) if (e.produced()) |c| {
        for (Modes.all_items) |item| if (Modes.itemMatches(item, c)) {
            if (item.direct) out.add(item.label, .tui);
            out.add(item.label, .menu);
        };
        for (Modes.audio_items) |item| if (Modes.itemMatches(item, c)) out.add(item.label, .audio_menu);
        for (Browser.menu_items_loaded) |item| if (item.key == c) out.add(item.label, .browser_menu);
    };
    if (Browser.bindingFor(&Browser.browse_keys, e)) |b| out.add(b.label, .browser);
    if (!printable(k)) {
        if (Browser.bindingFor(&Browser.search_keys, e)) |b| out.add(b.label, .search);
        if (Browser.bindingFor(&Browser.path_keys, e)) |b| out.add(b.label, .path_prompt);
    }
    return out;
}

/// `Leader , shadows: faster (game, TUI, menu); b (game)`.
pub fn formatConflicts(k: Key, list: []const Conflict, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("Leader {f} shadows: ", .{fmt(k)});
    for (list, 0..) |c, i| {
        if (i > 0) try w.writeAll("; ");
        try formatConflict(c, w);
    }
}

/// `faster (game, TUI, menu)`.
pub fn formatConflict(c: Conflict, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{s} (", .{c.label});
    var it = c.where.iterator();
    var first = true;
    while (it.next()) |where| {
        if (!first) try w.writeAll(", ");
        try w.writeAll(where.name());
        first = false;
    }
    try w.writeByte(')');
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

fn expectConflicts(leader: []const u8, want: []const u8) !void {
    const k = parse(leader);
    const c = conflicts(k, &bindings.default);
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    if (c.len > 0) try formatConflicts(k, c.slice(), &w);
    try testing.expectEqualStrings(want, w.buffered());
}

test "conflicts: what each leader shadows" {
    // The default and a free character shadow nothing.
    try expectConflicts("space", "");
    try expectConflicts(",", "");
    try expectConflicts("f1", "");
    try expectConflicts("ctrl-g", "");
    try expectConflicts("k", "Leader k shadows: b (game); volume up (or ↑) (audio menu); up (browser)");
    try expectConflicts("q", "Leader q shadows: quit (menu, browser menu)");
    try expectConflicts("+", "Leader + shadows: faster (game, TUI, menu)");
    try expectConflicts("=", "Leader = shadows: faster (game, TUI, menu)");
    try expectConflicts("G", "Leader G shadows: select (game); last entry (browser)");
    try expectConflicts("R", "Leader R shadows: re-read directory (browser, browser menu)");
    // A chord shadows prompt keys too, as it opens the menu there.
    try expectConflicts("ctrl-u", "Leader Ctrl-U shadows: page up (browser); clear (search, path prompt)");
    try expectConflicts("ctrl-w", "Leader Ctrl-W shadows: delete a path component (path prompt)");
    // Ctrl with a named key is its own key: plain Tab and Enter stay free.
    for ([_][]const u8{ "ctrl-tab", "ctrl-enter", "ctrl-backspace", "ctrl-esc" }) |k| try expectConflicts(k, "");
}
