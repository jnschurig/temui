//! Draws the named-state explorer (D15, roadmap 25) as the controls screen
//! draws itself: a bordered panel over the paused game's dimmed still
//! frame, or the whole window when the panel doesn't fit, every row
//! written in full on each change.
//!
//!   `─ Save state ──────────────────────────────── /boss ─`
//!   ` boss 2                                   12-10 14:02 `
//!   ` Boss 1                                   12-09 21:40 `
//!   ` bonus                                     unreadable `
//!   `Name: bo█                                             `  (the prompt, while open)
//!   ` STATES  Enter: save  Tab: complete  …   Zelda · paused`
//!
//! The title rule names the mode and a kept filter. The prompt row is the
//! last of the body while a prompt (the name, or the `/` filter) is open;
//! its refusal shows beside it. Confirmations and help are boxes over the
//! list; a box with no room puts its text on the status line. Names go
//! through `text.writeEscaped` (they come from the filesystem). Pure
//! output: it writes bytes for the caller to send in one write; the only
//! state it touches is the explorer's page size and help scroll.

const std = @import("std");
const Writer = std.Io.Writer;
const sgr = @import("../render/sgr.zig");
const Rect = @import("../render/layout.zig").Rect;
const text = @import("../term/text.zig");
const boxes = @import("../ui/boxes.zig");
const statusline = @import("../ui/statusline.zig");
const common = @import("../ui/common.zig");
const BrowseView = @import("../browse/View.zig");
const Geom = BrowseView.Geom;
const Line = BrowseView.Line;
const localtime = @import("localtime.zig");
const Explorer = @import("Explorer.zig");

const View = @This();

pub const Config = struct {
    /// The window, in cells.
    cols: u32,
    rows: u32,
    /// Reverse video for boxes and the status line.
    basic_color: bool = false,
    /// The status line's flag (`LEGACY`, `GAME MODE DISABLED`), from `Modes`.
    flag: common.Flag = .none,
    /// `status_line.browser`, as the controls screen.
    layout: statusline.Layout = statusline.browser_layout,
    /// `status_line.icons`, resolved.
    icons: statusline.Icons = .ascii,
    /// The panel, border included (`browse/View.panelFor`). Null: the
    /// whole window.
    panel: ?Rect = null,
    /// The game's name, for the status line (`Zelda · paused`). Not owned.
    game: []const u8 = "",
    /// `Modes`' notice (a quick save's result), for the status line. Not
    /// owned.
    notice: ?[]const u8 = null,
};

pub const unreadable_text = "unreadable";
pub const name_prefix = "Name: ";
pub const name_hint = "Enter: save  Tab: complete  Esc: list";
pub const filter_hint = "Enter: keep  Esc: clear";

/// `12-10 14:02`.
const time_cols = @typeInfo(localtime.Buf).array.len;

cfg: Config,
help_buf: [BrowseView.help_buf_len]u8 = undefined,
help_lines: [BrowseView.max_help_lines][]const u8 = undefined,
/// The confirmation's question, kept for the status line if no box fits.
box_buf: [512]u8 = undefined,
box_lines: [2][]const u8 = undefined,

pub fn init(cfg: Config) View {
    return .{ .cfg = cfg };
}

/// The window changed size; the next `draw` uses the new one.
pub fn resize(v: *View, cols: u32, rows: u32) void {
    v.cfg.cols = cols;
    v.cfg.rows = rows;
}

pub fn title(mode: common.StateDir) []const u8 {
    return switch (mode) {
        .save => "Save state",
        .load => "Load state",
    };
}

pub fn tooSmall(v: *const View) bool {
    if (v.cfg.panel != null) return false;
    return v.cfg.rows < BrowseView.min_rows or v.cfg.cols == 0;
}

fn geom(v: *const View) Geom {
    if (v.cfg.panel) |p| return .{ .framed = true, .outer = p };
    return .{ .framed = false, .outer = .{ .col = 1, .row = 1, .cols = v.cfg.cols, .rows = v.cfg.rows -| 1 } };
}

/// The list's height: the body minus an open prompt's row.
pub fn listRows(v: *const View, x: *const Explorer) u32 {
    const prompt: u32 = if (x.promptText() != null) 1 else 0;
    return v.geom().bodyRows() -| prompt;
}

/// Writes the whole window (or panel and status line) for `x`. Sets `x`'s
/// page size to the list first, so the selection stays on screen.
pub fn draw(v: *View, w: *Writer, x: *Explorer) Writer.Error!void {
    if (v.tooSmall()) {
        try w.writeAll(sgr.reset ++ "\x1b[2J");
        if (v.cfg.rows > 0 and v.cfg.cols > 0) {
            try sgr.cup(w, 1, 1);
            _ = try text.writeEscaped(w, BrowseView.too_small_text, v.cfg.cols, .{});
        }
        return;
    }
    const g = v.geom();
    const list_rows = v.listRows(x);
    x.setListRows(list_rows);
    try drawHeader(w, g, x);
    for (0..list_rows) |r| {
        var l: Line = try .body(w, g, g.firstRow() + @as(u32, @intCast(r)));
        try listRow(&l, x, r);
        try l.end();
    }
    if (x.promptText() != null and g.bodyRows() > 0) try drawPrompt(w, g, x, g.firstRow() + g.bodyRows() - 1);
    if (g.framed) {
        try sgr.cup(w, g.outer.row + g.outer.rows - 1, g.outer.col);
        try w.writeAll(sgr.reset ++ "└");
        for (0..g.inner()) |_| try w.writeAll("─");
        try w.writeAll("┘");
    }
    const overflow = try v.drawOverlay(w, x);
    try v.drawStatus(w, x, overflow);
}

/// `─ Save state ──── /boss ─`: the title, and a kept filter near the
/// right end; the panel's top border, corners and all, over a game.
fn drawHeader(w: *Writer, g: Geom, x: *const Explorer) Writer.Error!void {
    var l: Line = if (g.framed) blk: {
        try sgr.cup(w, g.outer.row, g.outer.col);
        try w.writeAll(sgr.reset ++ "┌");
        break :blk .{ .w = w, .cols = g.inner() };
    } else try .begin(w, g.outer.row, g.outer.cols);
    l.pad = "─";
    try l.plain("─ ");
    try l.plain(title(x.mode));
    try l.plain(" ");
    if (x.keptFilter()) |f| {
        // ` /query ─`: the filter, a space each side and a closing `─`.
        const q = @min(1 + text.escapedWidth(f, .{}), l.cols / 3);
        if (q >= 2) {
            try l.padTo(l.cols -| (q + 3));
            try l.plain(" /");
            try l.escaped(f, q - 1, false);
            try l.plain(" ");
        }
    }
    try l.end();
    if (g.framed) try w.writeAll("┐");
}

/// List row `r`: an entry, or the empty list's text.
fn listRow(l: *Line, x: *const Explorer, r: usize) Writer.Error!void {
    if (x.visibleCount() == 0) {
        if (x.entries.len > 0) {
            if (r == 0) {
                try l.plain(" ");
                try l.plain(Explorer.no_matches_text);
            }
            return;
        }
        switch (r) {
            0 => {
                try l.plain(" ");
                try l.plain(Explorer.empty_text);
            },
            1 => if (x.mode == .load) {
                var buf: [96]u8 = undefined;
                var bw: Writer = .fixed(&buf);
                x.writeEmptyHint(&bw) catch {}; // cut short, still shown
                try l.plain(" ");
                try l.plain(bw.buffered());
            },
            else => {},
        }
        return;
    }
    const i = x.scroll + r;
    if (i >= x.visibleCount()) return;
    try entryRow(l, x.visibleEntry(i), i == x.sel);
}

/// ` boss      12-10 14:02`, the time right-aligned when there is room,
/// in reverse video to the edge when selected.
fn entryRow(l: *Line, e: Explorer.Entry, selected: bool) Writer.Error!void {
    if (selected) try l.w.writeAll("\x1b[7m");
    try l.plain(" ");
    const inner = l.cols -| 2;
    const with_time = inner >= time_cols + 2 + 4;
    try l.escaped(e.name, if (with_time) inner - time_cols - 2 else inner, false);
    if (!with_time) return;
    try l.padTo(1 + inner - time_cols);
    if (e.time) |t| {
        var tb: localtime.Buf = undefined;
        try l.plain(localtime.format(&tb, t));
    } else {
        try l.padTo(1 + inner - unreadable_text.len);
        try l.w.writeAll("\x1b[2m");
        try l.plain(unreadable_text);
        try l.w.writeAll("\x1b[22m");
    }
}

/// `Name: boss█  <refusal>` or `/query█`, the text cut from the left to
/// keep the cursor's end in view, the message taking at most half the row.
fn drawPrompt(w: *Writer, g: Geom, x: *const Explorer, row: u32) Writer.Error!void {
    var l: Line = try .body(w, g, row);
    const prefix = if (x.context == .name) name_prefix else "/";
    try l.plain(prefix);
    const room = l.cols -| (l.at + 1); // the cursor
    const msg = if (x.context == .name) x.message() else null;
    const msg_cells: usize = if (msg) |m| @min(text.escapedWidth(m, .{}) + 2, room / 2) else 0;
    try l.escaped(x.promptText().?, room - msg_cells, true);
    if (l.at < l.cols) {
        try w.writeAll("\x1b[7m \x1b[27m");
        l.at += 1;
    }
    if (msg) |m| {
        try l.plain("  ");
        try l.escaped(m, l.cols, false);
    }
    try l.end();
}

// ---- Boxes and the status line -----------------------------------------

/// The area boxes go in: everything above the status line, or the panel's
/// inside.
fn boxArea(v: *const View) Rect {
    const g = v.geom();
    if (g.framed) return .{ .col = g.col(), .row = g.firstRow(), .cols = g.inner(), .rows = g.bodyRows() };
    return .{ .col = 1, .row = 1, .cols = v.cfg.cols, .rows = v.cfg.rows - 1 };
}

/// Draws the open overlay. Returns the text of a box with no room, for the
/// status line.
fn drawOverlay(v: *View, w: *Writer, x: *Explorer) Writer.Error![]const []const u8 {
    const o = x.overlay orelse return &.{};
    const area = v.boxArea();
    switch (o) {
        .help => {
            const all = BrowseView.helpText(x.helpSections(), x.config.leader, &v.help_buf, &v.help_lines);
            return BrowseView.drawScrolled(w, all, area, x, v.cfg.basic_color);
        },
        .confirm => {
            var bw: Writer = .fixed(&v.box_buf);
            x.writeConfirm(&bw) catch {}; // cut short, still shown
            v.box_lines = .{ bw.buffered(), common.confirm_hint };
            const r = boxes.layout(&v.box_lines, .center, area) orelse return &v.box_lines;
            try boxes.draw(w, r, &v.box_lines, v.cfg.basic_color);
            return &.{};
        },
    }
}

fn drawStatus(v: *View, w: *Writer, x: *const Explorer, overflow: []const []const u8) Writer.Error!void {
    var game_buf: [512]u8 = undefined;
    const game: []const u8 = if (v.cfg.game.len > 0)
        std.fmt.bufPrint(&game_buf, "{s} · paused", .{v.cfg.game}) catch v.cfg.game
    else
        "";
    // A box with no room, then the list's message, a notice, and the
    // open prompt's keys (the name prompt's refusal is on its own row).
    var one: [1][]const u8 = undefined;
    const message: []const []const u8 = if (overflow.len > 0) overflow else blk: {
        one[0] = if (x.context == .list and x.message() != null)
            x.message().?
        else if (v.cfg.notice) |n|
            n
        else switch (x.context) {
            .list => break :blk &.{},
            .name => name_hint,
            .filter => filter_hint,
        };
        break :blk &one;
    };
    var buf: [statusline.max_len]u8 = undefined;
    const row = statusline.format(&buf, .{
        .mode = .states,
        .flag = v.cfg.flag,
        .leader = x.config.leader,
        .message = message,
        .game = game,
        .counts = if (x.entries.len > 0) .{ .shown = x.visibleCount(), .total = x.entries.len } else null,
        .icons = v.cfg.icons,
    }, v.cfg.layout, v.cfg.cols);
    try statusline.draw(w, v.cfg.rows, row, v.cfg.basic_color);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const keys = @import("../term/keys.zig");
const TestScreen = @import("../testing/TestScreen.zig");

const Harness = struct {
    x: Explorer,
    view: View,
    out: Explorer.Effects = .{},
    term: TestScreen,
    bytes: std.Io.Writer.Allocating,
    line_buf: [1024]u8 = undefined,

    /// Heap-allocated: `Exists` points at it.
    fn create(cols: u32, rows: u32) !*Harness {
        const h = try testing.allocator.create(Harness);
        h.* = .{
            .x = .init(testing.allocator, .{}),
            .view = .init(.{ .cols = cols, .rows = rows }),
            .term = .init(cols, rows),
            .bytes = .init(testing.allocator),
        };
        return h;
    }

    fn destroy(h: *Harness) void {
        h.x.deinit();
        h.bytes.deinit();
        testing.allocator.destroy(h);
    }

    fn exists(_: *anyopaque, _: []const u8) bool {
        return false;
    }

    /// Entries with times 60 s apart, newest first; a null time is
    /// unreadable.
    fn open(h: *Harness, mode: common.StateDir, ns: []const []const u8, unreadable_last: bool) !void {
        const list = try testing.allocator.alloc(Explorer.Entry, ns.len);
        for (list, ns, 0..) |*e, n, i| e.* = .{
            .name = try testing.allocator.dupe(u8, n),
            .time = if (unreadable_last and i == ns.len - 1) null else 1_800_000_000 - @as(i64, @intCast(i)) * 60,
        };
        h.out.clear();
        try h.x.open(mode, list, .{ .ctx = h, .func = exists }, &h.out);
    }

    fn press(h: *Harness, e: keys.Event) !void {
        h.out.clear();
        try h.x.handle(.{ .key = e }, &h.out);
    }

    fn char(h: *Harness, c: u21) !void {
        try h.press(keys.Event.char(c));
    }

    fn named(h: *Harness, n: keys.Named) !void {
        try h.press(keys.Event.named(n));
    }

    fn render(h: *Harness) !void {
        h.bytes.clearRetainingCapacity();
        try h.view.draw(&h.bytes.writer, &h.x);
        try h.term.feed(h.bytes.written());
    }

    fn line(h: *Harness, row: u32) []const u8 {
        return h.term.line(&h.line_buf, row);
    }

    fn trimmed(h: *Harness, row: u32) []const u8 {
        return std.mem.trimEnd(u8, h.line(row), " ");
    }

    fn lineHas(h: *Harness, row: u32, needle: []const u8) bool {
        return std.mem.indexOf(u8, h.line(row), needle) != null;
    }

    fn rowOf(h: *Harness, needle: []const u8) ?u32 {
        for (1..h.term.rows + 1) |r| if (h.lineHas(@intCast(r), needle)) return @intCast(r);
        return null;
    }

    fn rowSelected(h: *const Harness, row: u32, from: u32, to: u32) bool {
        for (from..to + 1) |c| if (!h.term.at(row, @intCast(c)).bg) return false;
        return true;
    }
};

fn rep(comptime s: []const u8, comptime n: usize) []const u8 {
    comptime var out: []const u8 = "";
    inline for (0..n) |_| out = out ++ s;
    return out;
}

fn timeOf(i: i64) []const u8 {
    const S = struct {
        var buf: localtime.Buf = undefined;
    };
    return localtime.format(&S.buf, 1_800_000_000 - i * 60);
}

test "load mode: the title rule, rows of name and time, the selection, the status line" {
    var h = try Harness.create(40, 8);
    defer h.destroy();
    try h.open(.load, &.{ "boss", "alpha\x1b", "bonus" }, true);
    try h.render();
    try testing.expectEqualStrings("─ Load state " ++ comptime rep("─", 27), h.line(1));
    var want: [64]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want, " boss{s}{s}", .{ comptime rep(" ", 23), timeOf(0) }), h.trimmed(2));
    // Names are escaped; an unreadable time says so, dimmed.
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want, " alpha\\e{s}{s}", .{ comptime rep(" ", 20), timeOf(1) }), h.trimmed(3));
    try testing.expectEqualStrings(" bonus" ++ comptime rep(" ", 23) ++ unreadable_text, h.trimmed(4));
    try testing.expect(h.term.at(4, 30).dim and !h.term.at(4, 2).dim);
    try testing.expect(h.rowSelected(2, 1, 40));
    try testing.expect(!h.rowSelected(3, 1, 40));
    try testing.expect(std.mem.startsWith(u8, h.line(8), " STATES  ?: help  Esc: back"));

    try h.char('j');
    try h.render();
    try testing.expect(h.rowSelected(3, 1, 40) and !h.rowSelected(2, 1, 40));
}

test "the list scrolls to keep the selection in view; a kept filter is in the title" {
    var h = try Harness.create(64, 5); // 3 list rows
    defer h.destroy();
    try h.open(.load, &.{ "a1", "a2", "b3", "a4", "a5" }, false);
    try h.render();
    try h.char('G');
    try h.render();
    try testing.expect(std.mem.startsWith(u8, h.line(4), " a5"));
    try testing.expect(std.mem.startsWith(u8, h.line(2), " b3"));
    try testing.expect(h.rowSelected(4, 1, 64));

    // `/a` Enter: kept, shown in the title; 4 of 5.
    try h.char('/');
    try h.char('a');
    try h.render();
    // While typed, the filter is the prompt row, under the list.
    try testing.expectEqualStrings("/a", h.trimmed(4));
    try testing.expect(h.lineHas(5, filter_hint));
    try h.named(.enter);
    try h.render();
    try testing.expect(std.mem.endsWith(u8, h.line(1), " /a ─"));
    try testing.expect(std.mem.startsWith(u8, h.line(1), "─ Load state ─"));
    try testing.expect(h.lineHas(5, "4/5"));

    try h.named(.escape);
    try h.char('/');
    try h.char('z');
    try h.render();
    try testing.expectEqualStrings(" " ++ Explorer.no_matches_text, h.trimmed(2));
}

test "save mode: the name prompt with its cursor, a refusal beside it, and its keys on the status line" {
    var h = try Harness.create(60, 8);
    defer h.destroy();
    try h.open(.save, &.{"boss"}, false);
    try h.render();
    try testing.expectEqualStrings("─ Save state " ++ comptime rep("─", 47), h.line(1));
    try testing.expectEqualStrings(name_prefix, h.line(7)[0..name_prefix.len]);
    try testing.expect(h.term.at(7, name_prefix.len + 1).bg);
    try testing.expect(h.lineHas(8, name_hint));

    try h.char('b');
    try h.char('/');
    try h.render();
    try testing.expect(std.mem.startsWith(u8, h.line(7), name_prefix ++ "b "));
    try testing.expect(h.lineHas(7, h.x.message().?));
    try testing.expect(!h.lineHas(8, h.x.message().?));

    // Esc to the list: the prompt row goes back to the list.
    try h.named(.escape);
    try h.render();
    try testing.expectEqualStrings("", h.trimmed(7));
    try testing.expect(h.lineHas(8, "?: help"));
}

test "an empty list says so; load mode says how to make one" {
    var h = try Harness.create(60, 8);
    defer h.destroy();
    try h.open(.load, &.{}, false);
    try h.render();
    try testing.expectEqualStrings(" " ++ Explorer.empty_text, h.trimmed(2));
    try testing.expectEqualStrings(" Save one with Space s e, then type a name", h.trimmed(3));
    try testing.expect(!h.lineHas(8, "/"));

    try h.open(.save, &.{}, false);
    try h.render();
    try testing.expectEqualStrings(" " ++ Explorer.empty_text, h.trimmed(2));
    try testing.expectEqualStrings("", h.trimmed(3));
}

test "confirmation and help boxes; a notice on the status line" {
    var h = try Harness.create(70, 14);
    defer h.destroy();
    try h.open(.load, &.{ "boss", "alpha" }, false);
    try h.char('d');
    try h.render();
    const q = h.rowOf("Delete 'boss'?").?;
    try testing.expect(h.lineHas(q + 1, common.confirm_hint));
    try h.char('x');

    try h.char('?');
    try h.render();
    try testing.expect(h.rowOf("Named states") != null);
    try testing.expect(h.rowOf(BrowseView.more_below) != null);
    try h.named(.escape);

    h.view.cfg.notice = "Quick saved";
    try h.render();
    try testing.expect(h.lineHas(14, "Quick saved"));
}

test "too small, a box with no room on the status line, and a panel over a game" {
    var s = try Harness.create(30, 2);
    defer s.destroy();
    try s.open(.load, &.{"boss"}, false);
    try s.render();
    try testing.expectEqualStrings(BrowseView.too_small_text, s.trimmed(1));

    var n = try Harness.create(18, 5);
    defer n.destroy();
    try n.open(.load, &.{"boss"}, false);
    try n.char('d');
    try n.render();
    try testing.expectEqualStrings(" STATES  Delete 'b", n.line(5));

    const hashes: [80]u8 = @splat('#');
    var h = try Harness.create(80, 24);
    defer h.destroy();
    const p = BrowseView.panelFor(80, 24).?;
    h.view.cfg.panel = p;
    h.view.cfg.game = "Zel\x1bda";
    for (1..24) |r| {
        var buf: [16]u8 = undefined;
        try h.term.feed(try std.fmt.bufPrint(&buf, "\x1b[{d};1H", .{r}));
        try h.term.feed(&hashes);
    }
    try h.open(.save, &.{"boss"}, false);
    try h.render();
    try testing.expectEqualStrings(&hashes, h.line(1));
    try testing.expectEqualStrings(&hashes, h.line(p.row + p.rows));
    try testing.expect(std.mem.startsWith(u8, h.line(p.row), hashes[0..10] ++ "┌─ Save state ──"));
    try testing.expect(std.mem.endsWith(u8, h.line(p.row), "──┐" ++ hashes[0..10]));
    try testing.expect(std.mem.startsWith(u8, h.line(p.row + 1), hashes[0..10] ++ "│ boss "));
    try testing.expect(h.rowSelected(p.row + 1, p.col + 1, p.col + p.cols - 2));
    // The prompt is the panel's last row inside the border.
    try testing.expect(std.mem.startsWith(u8, h.line(p.row + p.rows - 2), hashes[0..10] ++ "│" ++ name_prefix));
    try testing.expect(std.mem.startsWith(u8, h.line(p.row + p.rows - 1), hashes[0..10] ++ "└──"));
    try testing.expect(h.lineHas(24, "Zel\\eda · paused"));
}
