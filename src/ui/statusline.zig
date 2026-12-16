//! The status line on the window's bottom row (D13), lualine-style: a left,
//! a center and a right segment, each built from a list of components so
//! item 10's config can rearrange them.
//!
//!   ` TUI  LEGACY  Space: menu    Super Metroid · Snes9x 1.63    vol 80%  60.0 fps · 1× `
//!   ` BROWSE  ?: help  Space: menu        Super Metroid · paused         12/40 `
//!
//! On a narrow window the center is cut first, then the right; the left is
//! cut only by the window's edge. Drawing it is the viewer's job; this only
//! builds the row, padded to exactly the window's width, and says which
//! bytes of it are an alert (`GAME MODE DISABLED`, drawn white on red) and
//! which are struck through (the kept volume in `mute 60%`).
//!
//! The layouts come from `status_line.game` and `.browser`; with Nerd Font
//! icons (`status_line.icons`) the audio item reads `󰕾 60%` / `󰖁 60%`.

const std = @import("std");
const sgr = @import("../render/sgr.zig");
const Modes = @import("../play/Modes.zig");
const boxes = @import("boxes.zig");
const stats_line = @import("../play/stats_line.zig");
const text = @import("../term/text.zig");
const leader = @import("leader.zig");

/// The mode's name, first on the line.
pub const Label = enum {
    browse,
    search,
    path,
    game,
    tui,
    /// The controls screen (item 11).
    controls,
    /// The named-state explorer (item 25).
    states,

    pub fn fromMode(m: Modes.Mode) Label {
        return switch (m) {
            .game => .game,
            .tui => .tui,
        };
    }
};

pub const Component = enum {
    /// `GAME`, `TUI`, `BROWSE`, `SEARCH`, `PATH`, `CONTROLS` or `STATES`.
    mode,
    /// `LEGACY` on the fixed-hold path, or `GAME MODE DISABLED` (an alert)
    /// with game input disabled.
    flags,
    /// `vol 60%`; `mute 60%` with the `60%` struck through; or `no audio`
    /// when the game has no audio output. Nothing in the browser. With
    /// Nerd Font icons, `󰕾 60%` and `󰖁 60%`.
    audio,
    /// A box's text when the window is too small for the box, or a
    /// notice; else `Space: menu` in TUI mode, `?: help  Space: menu` in
    /// the browser, `?: help  Esc: back  Space: close` on the controls
    /// screen and the explorer (the leader's name in place of Space).
    hint,
    /// The ROM and core, e.g. `Super Metroid · Snes9x 1.63`, or the loaded
    /// game in the browser; hidden while the detailed stats are on.
    game,
    /// The browser's entries: `shown/total`.
    counts,
    /// The stats line (`stats_line.writeDetailed`): all but emulated fps
    /// and speed; only while on.
    detailed_stats,
    /// `60.0 fps · 1×`, `paused`, or `paused (p)` for a pause that lasts
    /// into game mode.
    basic_stats,
};

pub const Layout = struct {
    left: []const Component,
    center: []const Component,
    right: []const Component,
};

pub const default_layout: Layout = .{
    .left = &.{ .mode, .flags, .hint },
    .center = &.{ .game, .detailed_stats },
    .right = &.{ .audio, .basic_stats },
};

/// The browse layout: no stats, the entry counts on the right.
pub const browser_layout: Layout = .{
    .left = &.{ .mode, .flags, .hint },
    .center = &.{.game},
    .right = &.{.counts},
};

pub const Counts = struct { shown: usize, total: usize };

/// How the audio item is drawn: words, or Nerd Font symbols.
pub const Icons = enum { ascii, nerdfont };

/// Nerd Font's `nf-md-volume_high` (U+F057E) and `nf-md-volume_off`
/// (U+F0581), each one cell.
pub const volume_icon = "\u{F057E}";
pub const mute_icon = "\u{F0581}";

/// The terminal that ships Nerd Font symbols, by XTVERSION (`ghostty
/// 1.2.3`, `kitty(0.39.1)`) and then `TERM_PROGRAM`, or null. Kitty
/// counts from 0.36, so only by XTVERSION, which has its version.
pub fn nerdFontTerminal(xtversion: ?[]const u8, term_program: ?[]const u8) ?[]const u8 {
    if (xtversion) |v| {
        var it = std.mem.tokenizeAny(u8, v, " (");
        if (it.next()) |name| {
            if (shipsNerdFont(name)) return name;
            if (std.ascii.eqlIgnoreCase(name, "kitty") and kittyHasNerdFont(it.rest())) return name;
        }
    }
    if (term_program) |n| if (shipsNerdFont(n)) return n;
    return null;
}

fn shipsNerdFont(name: []const u8) bool {
    for ([_][]const u8{ "ghostty", "rex", "wezterm" }) |t| if (std.ascii.eqlIgnoreCase(name, t)) return true;
    return false;
}

/// `0.39.1)` (after `kitty(`) is 0.36 or later.
fn kittyHasNerdFont(version: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, version, ".)");
    const major = std.fmt.parseInt(u32, it.next() orelse return false, 10) catch return false;
    const minor = std.fmt.parseInt(u32, it.next() orelse return false, 10) catch return false;
    return major > 0 or minor >= 36;
}

/// The audio setting, not what is audible: paused or fast, it still
/// reads `vol 60%`.
pub const Audio = union(enum) {
    /// No item (the browser).
    hidden,
    /// No audio output: `no audio`.
    none,
    on: struct { volume: u8, muted: bool },
};

pub const State = struct {
    mode: Label,
    flag: Modes.Flag = .none,
    /// Named in the hint.
    leader: leader.Key = .space,
    /// A box that didn't fit, or a notice; its lines are joined with
    /// spaces. Names in it are escaped.
    message: []const []const u8 = &.{},
    /// Escaped (plain), since it holds a ROM's name.
    game: []const u8 = "",
    detailed: bool = false,
    /// The game's stats; null in the browser.
    stats: ?stats_line.State = null,
    /// A pause that lasts into game mode (`p`): `paused (p)`.
    held_pause: bool = false,
    audio: Audio = .hidden,
    icons: Icons = .ascii,
    counts: ?Counts = null,
};

/// Wider windows get a line this wide; the rest of the row is left alone.
pub const max_cols = 1024;
const seg_cap = 512;
/// Large enough for any line `format` builds.
pub const max_len = 3 * seg_cap + max_cols;

const component_sep = "  ";

/// Byte offsets, `start` inclusive and `end` exclusive.
pub const Range = struct { start: usize, end: usize };

pub const Row = struct {
    text: []const u8,
    /// The bytes of `text` to draw as an alert, if any show.
    alert: ?Range = null,
    /// The bytes of `text` to draw struck through, if any show.
    strike: ?Range = null,
};

/// Builds the row in `buf`: exactly `@min(cols, max_cols)` cells.
pub fn format(buf: *[max_len]u8, st: State, layout: Layout, cols: u32) Row {
    var segs: [3][seg_cap]u8 = undefined;
    const left = segment(&segs[0], st, layout.left);
    const center = segment(&segs[1], st, layout.center);
    const right = segment(&segs[2], st, layout.right);

    var w: std.Io.Writer = .fixed(buf);
    var row: Row = .{ .text = "" };
    compose(&w, left, center, right, @min(cols, max_cols), &row) catch unreachable; // max_len fits
    row.text = w.buffered();
    return row;
}

const Segment = struct {
    text: []const u8,
    /// Within `text`.
    alert: ?Range = null,
    strike: ?Range = null,
};

/// The segment's components that show, joined and cleaned.
fn segment(buf: *[seg_cap]u8, st: State, list: []const Component) Segment {
    var w: std.Io.Writer = .fixed(buf);
    var alert: ?Range = null;
    var strike: ?Range = null;
    for (list) |c| {
        var tmp: [seg_cap]u8 = undefined;
        var tw: std.Io.Writer = .fixed(&tmp);
        // A component longer than the segment is cut, not an error.
        writeComponent(&tw, st, c) catch {};
        if (tw.end == 0) continue;
        if (w.end > 0) _ = text.writeCleanFit(&w, component_sep, seg_cap);
        const start = w.end;
        _ = text.writeCleanFit(&w, tw.buffered(), seg_cap);
        if (c == .flags and st.flag == .game_disabled and w.end > start) alert = .{ .start = start, .end = w.end };
        // The kept volume, after `mute ` or the icon.
        const lead = mutePrefix(st.icons).len;
        if (c == .audio and st.audio == .on and st.audio.on.muted and w.end > start + lead)
            strike = .{ .start = start + lead, .end = w.end };
    }
    return .{ .text = w.buffered(), .alert = alert, .strike = strike };
}

fn writeComponent(w: *std.Io.Writer, st: State, c: Component) std.Io.Writer.Error!void {
    switch (c) {
        .mode => try w.writeAll(switch (st.mode) {
            .game => "GAME",
            .tui => "TUI",
            .browse => "BROWSE",
            .search => "SEARCH",
            .path => "PATH",
            .controls => "CONTROLS",
            .states => "STATES",
        }),
        .flags => try w.writeAll(switch (st.flag) {
            .none => "",
            .legacy => "LEGACY",
            .game_disabled => "GAME MODE DISABLED",
        }),
        .audio => switch (st.audio) {
            .hidden => {},
            .none => try w.writeAll("no audio"),
            .on => |a| try w.print("{s}{d}%", .{ if (a.muted) mutePrefix(st.icons) else volumePrefix(st.icons), a.volume }),
        },
        .hint => if (st.message.len > 0) {
            var first = true;
            for (st.message) |line| {
                if (line.len == 0) continue;
                if (!first) try w.writeByte(' ');
                _ = try text.writeEscaped(w, line, std.math.maxInt(usize), .{ .plain = true });
                first = false;
            }
        } else switch (st.mode) {
            .tui => try w.print("{f}: menu", .{leader.fmt(st.leader)}),
            .browse => try w.print("?: help  {f}: menu", .{leader.fmt(st.leader)}),
            .controls, .states => try w.print("?: help  Esc: back  {f}: close", .{leader.fmt(st.leader)}),
            .game, .search, .path => {},
        },
        .game => if (!st.detailed) {
            _ = try text.writeEscaped(w, st.game, std.math.maxInt(usize), .{ .plain = true });
        },
        .counts => if (st.counts) |n| try w.print("{d}/{d}", .{ n.shown, n.total }),
        .detailed_stats => if (st.detailed) if (st.stats) |s| try stats_line.writeDetailed(w, s),
        .basic_stats => if (st.stats) |s| {
            try stats_line.writeBasic(w, s);
            if (s.paused and st.held_pause) try w.writeAll(" (p)");
        },
    }
}

fn mutePrefix(icons: Icons) []const u8 {
    return switch (icons) {
        .ascii => "mute ",
        .nerdfont => mute_icon ++ " ",
    };
}

fn volumePrefix(icons: Icons) []const u8 {
    return switch (icons) {
        .ascii => "vol ",
        .nerdfont => volume_icon ++ " ",
    };
}

/// Draws `row` (from `format`) on screen row `at`, in the boxes' colours,
/// with its alert white on red and its strike range struck through. Ends
/// with SGR reset.
pub fn draw(w: *std.Io.Writer, at: u32, row: Row, basic_color: bool) std.Io.Writer.Error!void {
    const line = row.text;
    try sgr.cup(w, at, 1);
    const style = boxes.style(basic_color);
    try w.writeAll(style);
    // The two ranges never overlap: they come from different components.
    // `restyle`: the off sequence is a reset, so the line's style is set
    // again after it.
    const Span = struct { r: Range, on: []const u8, off: []const u8, restyle: bool };
    var spans: [2]Span = undefined;
    var n: usize = 0;
    if (row.alert) |r| {
        spans[n] = .{ .r = r, .on = sgr.reset ++ alert_style, .off = sgr.reset, .restyle = true };
        n += 1;
    }
    if (row.strike) |r| {
        spans[n] = .{ .r = r, .on = strike_on, .off = strike_off, .restyle = false };
        n += 1;
    }
    if (n == 2 and spans[1].r.start < spans[0].r.start) std.mem.swap(Span, &spans[0], &spans[1]);
    var pos: usize = 0;
    for (spans[0..n]) |s| {
        std.debug.assert(pos <= s.r.start);
        try w.writeAll(line[pos..s.r.start]);
        try w.writeAll(s.on);
        try w.writeAll(line[s.r.start..s.r.end]);
        try w.writeAll(s.off);
        if (s.restyle) try w.writeAll(style);
        pos = s.r.end;
    }
    try w.writeAll(line[pos..]);
    try w.writeAll(sgr.reset);
}

/// White on red, from the basic 16 colours, so every terminal shows it.
pub const alert_style = "\x1b[97;41m";
/// Strikethrough on and off (SGR 9, 29), which keep the line's colours. A
/// terminal without them shows plain text.
pub const strike_on = "\x1b[9m";
pub const strike_off = "\x1b[29m";

/// ` L  ..  C  ..  R `: one space at each edge and at least two between
/// segments. `cols` cells exactly.
fn compose(w: *std.Io.Writer, left: Segment, center: Segment, right: Segment, cols: u32, row: *Row) !void {
    if (cols == 0) return;
    var at: usize = 0;
    try w.writeByte(' ');
    at += 1;
    at += try put(w, left, cols - at, row);
    if (at >= cols) return;

    const gap = 2;
    const rest = cols - at;
    // The right segment keeps all it can (gap before, edge space after).
    const r_w = text.width(right.text);
    const r_cells: usize = if (r_w > 0 and rest > gap + 1) @min(r_w, rest - gap - 1) else 0;
    const r_total: usize = if (r_cells > 0) gap + r_cells + 1 else 0;
    // The center gets what's left: a gap before it and, with no right
    // segment after it, the edge space.
    const after: usize = if (r_cells > 0) 0 else 1;
    const c_room = rest - r_total;
    const c_w = text.width(center.text);
    const c_cells: usize = if (c_w > 0 and c_room > gap + after) @min(c_w, c_room - gap - after) else 0;

    if (c_cells > 0) {
        // Centered on the whole row where possible.
        const ideal = (cols - c_cells) / 2;
        const lo = at + gap;
        const hi = cols - r_total - after - c_cells;
        try pad(w, &at, std.math.clamp(ideal, lo, hi));
        at += try put(w, center, c_cells, row);
    }
    if (r_cells > 0) {
        try pad(w, &at, cols - r_total + gap);
        at += try put(w, right, r_cells, row);
    }
    try pad(w, &at, cols);
}

/// Writes `seg` cut to `max_cells`, and moves its alert and strike ranges,
/// or what is left of them, into the row's byte offsets (`row`'s). Returns
/// the cells written.
fn put(w: *std.Io.Writer, seg: Segment, max_cells: usize, row: *Row) !usize {
    const base = w.end;
    const cells = try text.writeClean(w, seg.text, max_cells);
    if (shift(seg.alert, base, w.end)) |r| row.alert = r;
    if (shift(seg.strike, base, w.end)) |r| row.strike = r;
    return cells;
}

/// `r` moved by `base` and cut at `end`; null if nothing is left.
fn shift(r: ?Range, base: usize, end: usize) ?Range {
    const a = r orelse return null;
    const e = @min(base + a.end, end);
    return if (base + a.start < e) .{ .start = base + a.start, .end = e } else null;
}

fn pad(w: *std.Io.Writer, at: *usize, to: usize) !void {
    while (at.* < to) : (at.* += 1) try w.writeByte(' ');
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const steady: stats_line.State = .{
    .rates = .{
        .emulated_fps = 60,
        .presented_fps = 59.96,
        .bytes_per_s = 2_100_000,
        .encode_ns_per_s = 1_200_000,
        .write_ns_per_s = 3_000_000,
    },
    .speed = .normal,
    .paused = false,
    .rebases = 0,
};

const game = "Super Metroid · Snes9x 1.63";

fn expectRow(want: []const u8, st: State, cols: u32) !void {
    var buf: [max_len]u8 = undefined;
    const got = format(&buf, st, default_layout, cols);
    try testing.expectEqualStrings(want, got.text);
    try testing.expectEqual(@min(cols, max_cols), text.width(got.text));
    if (st.flag != .game_disabled) try testing.expectEqual(@as(?Range, null), got.alert);
    if (!muted(st.audio)) try testing.expectEqual(@as(?Range, null), got.strike);
}

fn muted(a: Audio) bool {
    return a == .on and a.on.muted;
}

fn audioOn(volume: u8, is_muted: bool) Audio {
    return .{ .on = .{ .volume = volume, .muted = is_muted } };
}

fn alertText(row: Row) ?[]const u8 {
    const a = row.alert orelse return null;
    return row.text[a.start..a.end];
}

fn strikeText(row: Row) ?[]const u8 {
    const r = row.strike orelse return null;
    return row.text[r.start..r.end];
}

test "game mode, wide" {
    try expectRow(
        " GAME                      Super Metroid · Snes9x 1.63              60.0 fps · 1× ",
        .{ .mode = .game, .game = game, .stats = steady },
        82,
    );
}

test "TUI mode with the legacy flag and the hint" {
    try expectRow(
        " TUI  LEGACY  Space: menu  Super Metroid · Snes9x 1.63              60.0 fps · 1× ",
        .{ .mode = .tui, .flag = .legacy, .game = game, .stats = steady },
        82,
    );
}

test "the audio item: its four states, just before the stats" {
    const Case = struct { audio: Audio, item: []const u8, struck: ?[]const u8 };
    const cases = [_]Case{
        .{ .audio = audioOn(60, false), .item = "vol 60%", .struck = null },
        .{ .audio = audioOn(0, false), .item = "vol 0%", .struck = null },
        .{ .audio = audioOn(60, true), .item = "mute 60%", .struck = "60%" },
        .{ .audio = .none, .item = "no audio", .struck = null },
    };
    var buf: [max_len]u8 = undefined;
    for (cases) |c| {
        const row = format(&buf, .{ .mode = .game, .audio = c.audio, .game = game, .stats = steady }, default_layout, 82);
        try testing.expectEqual(82, text.width(row.text));
        var tail_buf: [64]u8 = undefined;
        const tail = try std.fmt.bufPrint(&tail_buf, "  {s}  60.0 fps · 1× ", .{c.item});
        try testing.expect(std.mem.endsWith(u8, row.text, tail));
        // Not in the left segment any more.
        try testing.expect(std.mem.startsWith(u8, row.text, " GAME    "));
        try testing.expectEqual(@as(?Range, null), row.alert);
        if (c.struck) |want| {
            // Only the number and `%`, right after `mute `.
            const at = row.text.len - tail.len + 2 + "mute ".len;
            try testing.expectEqual(@as(?Range, .{ .start = at, .end = at + want.len }), row.strike);
            try testing.expectEqualStrings(want, strikeText(row).?);
        } else try testing.expectEqual(@as(?Range, null), row.strike);
    }
    try expectRow(
        " TUI  LEGACY  Space: menu  Super Metroid · Snes9x 1.63    mute 80%  60.0 fps · 1× ",
        .{ .mode = .tui, .flag = .legacy, .audio = audioOn(80, true), .game = game, .stats = steady },
        82,
    );
}

test "the audio item beside the GAME MODE DISABLED alert" {
    var buf: [max_len]u8 = undefined;
    const row = format(&buf, .{ .mode = .tui, .flag = .game_disabled, .audio = audioOn(60, true), .game = game, .stats = steady }, default_layout, 100);
    try testing.expectEqualStrings("GAME MODE DISABLED", alertText(row).?);
    try testing.expectEqual(@as(?Range, .{ .start = 6, .end = 24 }), row.alert);
    try testing.expectEqualStrings("60%", strikeText(row).?);
    try testing.expect(row.alert.?.end < row.strike.?.start);
}

test "the audio item on narrow windows: the stats go first, then the item, cutting its strike" {
    const st: State = .{ .mode = .game, .audio = audioOn(60, true), .stats = steady };
    var buf: [max_len]u8 = undefined;
    var row = format(&buf, st, default_layout, 20);
    try testing.expectEqualStrings(" GAME  mute 60%  60 ", row.text);
    try testing.expectEqualStrings("60%", strikeText(row).?);
    row = format(&buf, st, default_layout, 16);
    try testing.expectEqualStrings(" GAME  mute 60% ", row.text);
    try testing.expectEqualStrings("60%", strikeText(row).?);
    // A cut through the number shortens the range.
    row = format(&buf, st, default_layout, 14);
    try testing.expectEqualStrings(" GAME  mute 6 ", row.text);
    try testing.expectEqualStrings("6", strikeText(row).?);
    // A cut before it drops it.
    row = format(&buf, st, default_layout, 13);
    try testing.expectEqualStrings(" GAME  mute  ", row.text);
    try testing.expectEqual(@as(?Range, null), row.strike);
    row = format(&buf, st, default_layout, 8);
    try testing.expectEqualStrings(" GAME   ", row.text);
    try testing.expectEqual(@as(?Range, null), row.strike);
}

test "the browser's layout never shows the audio item" {
    var buf: [max_len]u8 = undefined;
    for ([_]Audio{ .hidden, .none, audioOn(60, false), audioOn(60, true) }) |a| {
        const row = format(&buf, .{ .mode = .browse, .audio = a, .counts = .{ .shown = 12, .total = 40 } }, browser_layout, 40);
        try testing.expectEqualStrings(" BROWSE  ?: help  Space: menu     12/40 ", row.text);
        try testing.expectEqual(@as(?Range, null), row.strike);
    }
}

test "draw: the strike keeps the line's style; with the alert, both in order" {
    const style = boxes.style(false);
    var out: [2 * max_len]u8 = undefined;
    var buf: [max_len]u8 = undefined;

    var row = format(&buf, .{ .mode = .game, .audio = audioOn(60, true), .stats = steady }, default_layout, 40);
    var w: std.Io.Writer = .fixed(&out);
    try draw(&w, 12, row, false);
    var bytes = w.buffered();
    try testing.expect(std.mem.indexOf(u8, bytes, "mute " ++ strike_on ++ "60%" ++ strike_off ++ "  60.0 fps") != null);
    try testing.expect(std.mem.endsWith(u8, bytes, " " ++ sgr.reset));

    row = format(&buf, .{ .mode = .tui, .flag = .game_disabled, .audio = audioOn(60, true), .stats = steady }, default_layout, 80);
    w = .fixed(&out);
    try draw(&w, 12, row, false);
    bytes = w.buffered();
    var want_buf: [128]u8 = undefined;
    const want_alert = try std.fmt.bufPrint(&want_buf, sgr.reset ++ alert_style ++ "GAME MODE DISABLED" ++ sgr.reset ++ "{s}  Space: menu", .{style});
    const alert_at = std.mem.indexOf(u8, bytes, want_alert).?;
    const strike_at = std.mem.indexOf(u8, bytes, "mute " ++ strike_on ++ "60%" ++ strike_off).?;
    try testing.expect(alert_at < strike_at);
    try testing.expect(std.mem.endsWith(u8, bytes, " " ++ sgr.reset));

    // Unmuted: no strike sequence at all.
    row = format(&buf, .{ .mode = .game, .audio = audioOn(60, false), .stats = steady }, default_layout, 40);
    w = .fixed(&out);
    try draw(&w, 12, row, false);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), strike_on) == null);
}

test "detailed stats replace the game" {
    var st: State = .{ .mode = .game, .game = game, .detailed = true, .stats = steady };
    st.stats.?.rebases = 3;
    try expectRow(
        " GAME        pres 60.0 · 2.1 MB/s · enc 1.2 ms/s · wr 3.0 ms/s · lag 3  60.0 fps · 1× ",
        st,
        86,
    );
}

test "paused and max on the right" {
    var st: State = .{ .mode = .game, .stats = steady };
    st.stats.?.paused = true;
    try expectRow(" GAME                       paused ", st, 35);
    st.held_pause = true;
    try expectRow(" GAME                   paused (p) ", st, 35);
    st.stats.?.paused = false;
    // Only a pause shows it.
    try expectRow(" GAME                  60.0 fps · 1× ", st, 37);
    st.held_pause = false;
    st.stats.?.speed = .max;
    try expectRow(" GAME              60.0 fps · max ", st, 34);
}

test "truncation: the center goes first, then the right, never the left" {
    const st: State = .{ .mode = .tui, .flag = .legacy, .game = game, .stats = steady };
    // Room for everything but part of the center.
    try expectRow(" TUI  LEGACY  Space: menu  Super Metr  60.0 fps · 1× ", st, 53);
    // No room for the center: the right starts losing cells.
    try expectRow(" TUI  LEGACY  Space: menu  60.0 fps · 1× ", st, 41);
    try expectRow(" TUI  LEGACY  Space: menu  60.0 f ", st, 34);
    // Only the left.
    try expectRow(" TUI  LEGACY  Space: menu   ", st, 28);
    try expectRow(" TUI  LEGACY  Space: menu ", st, 26);
    // The window's edge cuts the left.
    try expectRow(" TUI  LEGACY  Spa", st, 17);
    try expectRow(" ", st, 1);
    try expectRow("", st, 0);
}

test "a box's text replaces the hint" {
    const lines = [_][]const u8{ "Quit?", "", "Enter to confirm" };
    try expectRow(
        " TUI  Quit? Enter to confirm   60.0 fps · 1× ",
        .{ .mode = .tui, .message = &lines, .game = game, .stats = steady },
        45,
    );
}

test "the game name is escaped and wide characters count two cells" {
    try expectRow(
        " GAME  ドラ\\e[2J  60.0 fps · 1× ",
        .{ .mode = .game, .game = "ドラ\x1b[2J", .stats = steady },
        32,
    );
}

test "browser labels, hint, counts and the loaded game" {
    const lay = browser_layout;
    var buf: [max_len]u8 = undefined;
    var got = format(&buf, .{ .mode = .browse, .counts = .{ .shown = 12, .total = 40 } }, lay, 40);
    try testing.expectEqualStrings(" BROWSE  ?: help  Space: menu     12/40 ", got.text);
    got = format(&buf, .{ .mode = .search, .counts = .{ .shown = 3, .total = 40 }, .game = "Zelda · paused" }, lay, 40);
    try testing.expectEqualStrings(" SEARCH      Zelda · paused        3/40 ", got.text);
    got = format(&buf, .{ .mode = .path }, lay, 12);
    try testing.expectEqualStrings(" PATH       ", got.text);
    // A notice replaces the hint, escaped.
    got = format(&buf, .{ .mode = .browse, .message = &.{"no \x1b dir"} }, lay, 30);
    try testing.expectEqualStrings(" BROWSE  no \\e dir            ", got.text);
}

test "a custom layout" {
    var buf: [max_len]u8 = undefined;
    const layout: Layout = .{ .left = &.{.basic_stats}, .center = &.{}, .right = &.{ .flags, .mode } };
    const got = format(&buf, .{ .mode = .game, .flag = .legacy, .stats = steady }, layout, 40);
    try testing.expectEqualStrings(" 60.0 fps · 1×             LEGACY  GAME ", got.text);
}

test "very wide windows are capped" {
    var buf: [max_len]u8 = undefined;
    const got = format(&buf, .{ .mode = .game, .game = game, .stats = steady }, default_layout, 5000);
    try testing.expectEqual(max_cols, text.width(got.text));
}

test "game input disabled: the flag and its alert range" {
    const st: State = .{ .mode = .tui, .flag = .game_disabled, .game = game, .stats = steady };
    var buf: [max_len]u8 = undefined;
    var row = format(&buf, st, default_layout, 80);
    try testing.expect(std.mem.startsWith(u8, row.text, " TUI  GAME MODE DISABLED  Space: menu  Super Metroid"));
    try testing.expectEqualStrings("GAME MODE DISABLED", alertText(row).?);
    try testing.expectEqual(@as(?Range, .{ .start = 6, .end = 24 }), row.alert);
    // Narrow: the center and right go; the left, alert included, stays.
    row = format(&buf, st, default_layout, 40);
    try testing.expectEqualStrings(" TUI  GAME MODE DISABLED  Space: menu   ", row.text);
    try testing.expectEqualStrings("GAME MODE DISABLED", alertText(row).?);
    // The window's edge cuts the alert too.
    row = format(&buf, st, default_layout, 15);
    try testing.expectEqualStrings(" TUI  GAME MODE", row.text);
    try testing.expectEqualStrings("GAME MODE", alertText(row).?);
    row = format(&buf, st, default_layout, 5);
    try testing.expectEqual(@as(?Range, null), row.alert);
    // In another segment, after other text.
    const layout: Layout = .{ .left = &.{.basic_stats}, .center = &.{}, .right = &.{ .mode, .flags } };
    row = format(&buf, st, layout, 50);
    try testing.expectEqualStrings("GAME MODE DISABLED", alertText(row).?);
    try testing.expect(std.mem.endsWith(u8, row.text, "TUI  GAME MODE DISABLED "));
}

test "the hint names the configured leader" {
    var buf: [max_len]u8 = undefined;
    const lead: leader.Key = .{ .function = 1 };
    try testing.expectEqualStrings(" BROWSE  ?: help  F1: menu        12/40 ", format(&buf, .{ .mode = .browse, .leader = lead, .counts = .{ .shown = 12, .total = 40 } }, browser_layout, 40).text);
    try testing.expectEqualStrings(" TUI  ,: menu ", format(&buf, .{ .mode = .tui, .leader = .{ .char = ',' } }, default_layout, 14).text);
    // A notice replaces it.
    try testing.expectEqualStrings(" TUI  Leader k shadows ", format(&buf, .{ .mode = .tui, .message = &.{"Leader k shadows"} }, default_layout, 23).text);
}

test "Nerd Font icons: the audio item, its strike after the icon, one cell each" {
    var buf: [max_len]u8 = undefined;
    var row = format(&buf, .{ .mode = .game, .audio = audioOn(60, false), .icons = .nerdfont }, default_layout, 13);
    try testing.expectEqualStrings(" GAME  " ++ volume_icon ++ " 60% ", row.text);
    try testing.expectEqual(13, text.width(row.text));
    try testing.expectEqual(@as(?Range, null), row.strike);
    row = format(&buf, .{ .mode = .game, .audio = audioOn(60, true), .icons = .nerdfont }, default_layout, 13);
    try testing.expectEqualStrings(" GAME  " ++ mute_icon ++ " 60% ", row.text);
    try testing.expectEqualStrings("60%", strikeText(row).?);
    // A cut through the number shortens the range; the icon is never struck.
    row = format(&buf, .{ .mode = .game, .audio = audioOn(60, true), .icons = .nerdfont }, default_layout, 12);
    try testing.expectEqualStrings(" GAME  " ++ mute_icon ++ " 60 ", row.text);
    try testing.expectEqualStrings("60", strikeText(row).?);
    // No output keeps its words.
    row = format(&buf, .{ .mode = .game, .audio = .none, .icons = .nerdfont }, default_layout, 16);
    try testing.expectEqualStrings(" GAME  no audio ", row.text);
}

test "nerdFontTerminal: XTVERSION, then TERM_PROGRAM; kitty from 0.36" {
    const Case = struct { xt: ?[]const u8, tp: ?[]const u8, want: ?[]const u8 };
    const cases = [_]Case{
        .{ .xt = "ghostty 1.2.3", .tp = null, .want = "ghostty" },
        .{ .xt = "rex 0.1.0-preview.19", .tp = "Rex", .want = "rex" },
        .{ .xt = "WezTerm 20240203-110809-5046fc22", .tp = null, .want = "WezTerm" },
        .{ .xt = "kitty(0.39.1)", .tp = null, .want = "kitty" },
        .{ .xt = "kitty(0.36.0)", .tp = null, .want = "kitty" },
        .{ .xt = "kitty(1.0.0)", .tp = null, .want = "kitty" },
        .{ .xt = "kitty(0.35.2)", .tp = null, .want = null },
        .{ .xt = "kitty(odd)", .tp = null, .want = null },
        .{ .xt = "kitty", .tp = null, .want = null },
        // No XTVERSION reply, or a multiplexer's: the environment decides.
        .{ .xt = null, .tp = "ghostty", .want = "ghostty" },
        .{ .xt = null, .tp = "WezTerm", .want = "WezTerm" },
        .{ .xt = "tmux 3.5a", .tp = "Rex", .want = "Rex" },
        .{ .xt = "tmux 3.5a", .tp = "tmux", .want = null },
        .{ .xt = "XTerm(390)", .tp = null, .want = null },
        .{ .xt = null, .tp = "iTerm.app", .want = null },
        .{ .xt = null, .tp = null, .want = null },
    };
    for (cases) |c| {
        const got = nerdFontTerminal(c.xt, c.tp);
        if (c.want) |w| try testing.expectEqualStrings(w, got.?) else try testing.expectEqual(@as(?[]const u8, null), got);
    }
}
