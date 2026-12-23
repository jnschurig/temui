//! Which bindings the leader (`input.leader`) shadows, for the config
//! check at startup. The leader is checked before every other binding in
//! game mode, TUI mode and the browser, so a key it shares with another
//! binding reaches only the menu; `find` lists those, running the leader
//! through the real dispatch tables.

const std = @import("std");
const keyname = @import("keyname.zig");
const map = @import("../controls/map.zig");
const leader = @import("../ui/leader.zig");
const Modes = @import("../play/Modes.zig");
const Browser = @import("../browse/Browser.zig");

const Key = keyname.Key;

/// Where a shadowed binding lives.
pub const Where = enum {
    game,
    tui,
    menu,
    framerate_menu,
    audio_menu,
    state_menu,
    quit_menu,
    browser,
    browser_menu,
    search,
    path_prompt,

    pub fn name(w: Where) []const u8 {
        return switch (w) {
            .game => "game",
            .tui => "TUI",
            .menu => "menu",
            .framerate_menu => "framerate menu",
            .audio_menu => "audio menu",
            .state_menu => "state menu",
            .quit_menu => "quit menu",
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
    /// A game binding: its controller (0-based) and the systems whose
    /// mapping has it there.
    port: u8 = 0,
    systems: std.EnumSet(map.System) = .empty,
};

const max_conflicts = 16;

pub const Conflicts = struct {
    buf: [max_conflicts]Conflict = undefined,
    len: usize = 0,

    pub fn slice(c: *const Conflicts) []const Conflict {
        return c.buf[0..c.len];
    }

    fn add(c: *Conflicts, label: []const u8, where: Where) void {
        _ = c.entry(label, 0, where);
    }

    /// A game binding of `system`.
    fn addGame(c: *Conflicts, s: map.Slot, system: map.System) void {
        if (c.entry(@tagName(s.button), s.port, .game)) |x| x.systems.insert(system);
    }

    fn entry(c: *Conflicts, label: []const u8, port: u8, where: Where) ?*Conflict {
        for (c.buf[0..c.len]) |*x| if (x.port == port and std.mem.eql(u8, x.label, label)) {
            x.where.insert(where);
            return x;
        };
        if (c.len == max_conflicts) return null;
        c.buf[c.len] = .{ .label = label, .port = port };
        c.buf[c.len].where.insert(where);
        c.len += 1;
        return &c.buf[c.len - 1];
    }
};

/// The bindings `k` shadows: the speed keys and every system's game bindings
/// (`mappings`), TUI mode's keys, the leader, framerate, audio, state and
/// quit menus, the browser's keys and menu, and, for a leader that isn't
/// printable, the browser's text prompts (a printable one is typed there).
pub fn find(k: Key, mappings: *const map.Mappings) Conflicts {
    var out: Conflicts = .{};
    const e = leader.event(k);
    if (Modes.speedKey(e)) |a| {
        out.add(Modes.labelOf(a), .game);
        out.add(Modes.labelOf(a), .tui);
    }
    for (std.enums.values(map.System)) |s| {
        if (mappings.getPtrConst(s).lookup(e)) |slot| out.addGame(slot, s);
    }
    if (!e.mods.chord()) if (e.produced()) |c| {
        for (Modes.all_items) |item| if (Modes.itemMatches(item, c)) {
            if (item.direct) out.add(item.label, .tui);
            out.add(item.label, .menu);
        };
        // The sync menu's keys are among them.
        for (Modes.framerate_items) |item| if (Modes.itemMatches(item, c)) out.add(item.label, .framerate_menu);
        for (Modes.audio_items) |item| if (Modes.itemMatches(item, c)) out.add(item.label, .audio_menu);
        for (Modes.state_items) |item| if (Modes.itemMatches(item, c)) out.add(item.label, .state_menu);
        for (Modes.quit_items_browser) |item| if (Modes.itemMatches(item, c)) out.add(item.label, .quit_menu);
        for (Browser.menu_items_loaded) |item| if (item.key == c) out.add(item.label, .browser_menu);
    };
    if (Browser.bindingFor(&Browser.browse_keys, e)) |b| out.add(b.label, .browser);
    if (!leader.printable(k)) {
        if (Browser.bindingFor(&Browser.search_keys, e)) |b| out.add(b.label, .search);
        if (Browser.bindingFor(&Browser.path_keys, e)) |b| out.add(b.label, .path_prompt);
    }
    return out;
}

/// `Leader , shadows: faster (game, TUI, framerate menu); b (game)`.
pub fn formatConflicts(k: Key, list: []const Conflict, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("Leader {f} shadows: ", .{leader.fmt(k)});
    for (list, 0..) |c, i| {
        if (i > 0) try w.writeAll("; ");
        try formatConflict(c, w);
    }
}

/// `faster (game, TUI, framerate menu)`. A game binding names its controller past
/// the first, and its systems unless every system has it:
/// `controller 2 a (game: snes, nes)`.
pub fn formatConflict(c: Conflict, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (c.port > 0) try w.print("controller {d} ", .{c.port + 1});
    try w.print("{s} (", .{c.label});
    var it = c.where.iterator();
    var first = true;
    while (it.next()) |where| {
        if (!first) try w.writeAll(", ");
        try w.writeAll(where.name());
        if (where == .game and c.systems.count() > 0 and c.systems.count() < std.enums.values(map.System).len) {
            var sys = c.systems.iterator();
            var sep: []const u8 = ": ";
            while (sys.next()) |s| {
                try w.print("{s}{t}", .{ sep, s });
                sep = ", ";
            }
        }
        first = false;
    }
    try w.writeByte(')');
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn parse(text: []const u8) Key {
    return keyname.parse(text).?;
}

fn expectConflicts(lead: []const u8, want: []const u8) !void {
    const all = map.defaultMappings();
    return expectConflictsIn(lead, &all, want);
}

fn expectConflictsIn(lead: []const u8, all: *const map.Mappings, want: []const u8) !void {
    const k = parse(lead);
    const c = find(k, all);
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
    try expectConflicts("q", "Leader q shadows: quit / close (menu); quit temui (quit menu); quit (browser menu)");
    try expectConflicts("c", "Leader c shadows: controls (menu, browser menu)");
    try expectConflicts("s", "Leader s shadows: left (game); save state (menu); sync all (framerate menu)");
    try expectConflicts("l", "Leader l shadows: a (game); load state (menu); into directory (browser)");
    try expectConflicts("1", "Leader 1 shadows: slot 1 (state menu)");
    try expectConflicts("e", "Leader e shadows: up (game); ROM browser (TUI, menu); named states… (state menu)");
    try expectConflicts("+", "Leader + shadows: faster (game, TUI, framerate menu)");
    try expectConflicts("=", "Leader = shadows: faster (game, TUI, framerate menu)");
    try expectConflicts("G", "Leader G shadows: select (game); last entry (browser)");
    try expectConflicts("R", "Leader R shadows: re-read directory (browser, browser menu)");
    // A chord shadows prompt keys too, as it opens the menu there.
    try expectConflicts("ctrl-u", "Leader Ctrl-U shadows: page up (browser); clear (search, path prompt)");
    try expectConflicts("ctrl-w", "Leader Ctrl-W shadows: delete a path component (path prompt)");
    // Ctrl with a named key is its own key: plain Tab and Enter stay free.
    for ([_][]const u8{ "ctrl-tab", "ctrl-enter", "ctrl-backspace", "ctrl-esc" }) |k| try expectConflicts(k, "");
}

test "conflicts: per system and per controller" {
    // `;` is R on SNES and the RetroPad only.
    try expectConflicts(";", "Leader ; shadows: r (game: snes, retropad)");
    var all = map.defaultMappings();
    // NES controller 2 A on `,`, and SNES's `k` moved to controller 2.
    _ = all.getPtr(.nes).bind(.{ .port = 1, .button = .a }, .{ .char = ',' });
    try expectConflictsIn(",", &all, "Leader , shadows: controller 2 a (game: nes)");
    _ = all.getPtr(.snes).bind(.{ .port = 1, .button = .b }, .{ .char = 'k' });
    try expectConflictsIn("k", &all, "Leader k shadows: controller 2 b (game: snes); b (game: nes, gb, retropad); volume up (or ↑) (audio menu); up (browser)");
}
