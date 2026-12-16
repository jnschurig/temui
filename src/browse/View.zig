//! Draws a `Browser` (D15): the whole window, every row written in full on
//! each change, so nothing needs clearing first and nothing flickers.
//!
//!   ` ~/roms/snes                                              /mario `
//!   ` Hacks/                                                          `
//!   ` Super Mario World                                          SNES `
//!   ` Super Mario Kart                                           SNES `
//!   ...
//!   `/mario█`                                  (only while a prompt is open)
//!   ` BROWSE  ?: help  Space: menu      Zelda · paused          12/40 `
//!
//! Names and paths go through `text.writeEscaped`, so nothing read from the
//! filesystem reaches the terminal raw (§4). Boxes (the leader menu, the
//! confirmations, help) are drawn over the rows with `boxes`; a box with no
//! room puts its text on the status line, as over a game.
//!
//! Pure output: it writes bytes for the caller to send in one write. The
//! only state it touches is the browser's page size (`setListRows`) and the
//! help's scroll, both of which depend on the window.

const std = @import("std");
const Writer = std.Io.Writer;
const sgr = @import("../render/sgr.zig");
const Rect = @import("../render/layout.zig").Rect;
const text = @import("../term/text.zig");
const boxes = @import("../play/boxes.zig");
const statusline = @import("../play/statusline.zig");
const Modes = @import("../play/Modes.zig");
const catalog = @import("../cores/catalog.zig");
const path = @import("../fs/path.zig");
const Browser = @import("Browser.zig");
const leader = @import("../play/leader.zig");
const Listing = @import("Listing.zig");

const View = @This();

pub const Config = struct {
    /// The window, in cells.
    cols: u32,
    rows: u32,
    /// Reverse video for boxes and the status line, as in `Viewer`.
    basic_color: bool = false,
    /// The status line's flag (`LEGACY`, `GAME MODE DISABLED`), from `Modes`.
    flag: Modes.Flag = .none,
    /// `status_line.browser`.
    layout: statusline.Layout = statusline.browser_layout,
    /// `status_line.icons`, resolved.
    icons: statusline.Icons = .ascii,
    /// Over a loaded game: the panel the browser draws in, border included
    /// (`panelFor`), leaving the dimmed game around it alone. Null: the
    /// whole window.
    panel: ?Rect = null,
};

/// The smallest panel inside: a usable list and prompt.
const min_panel_cols = 30;
const min_panel_rows = 6;

/// The panel for a `cols`×`rows` window over a game: the window above the
/// status line, inset by an eighth of each side (at least 2 columns and 1
/// row), or null when that leaves too little room (then the browser takes
/// the whole window).
pub fn panelFor(cols: u32, rows: u32) ?Rect {
    if (rows < 2) return null;
    const area_rows = rows - 1;
    const mx = @max(2, cols / 8);
    const my = @max(1, area_rows / 8);
    if (cols < 2 * mx + min_panel_cols or area_rows < 2 * my + min_panel_rows) return null;
    return .{ .col = 1 + mx, .row = 1 + my, .cols = cols - 2 * mx, .rows = area_rows - 2 * my };
}

/// Where the header, the list and the prompt go: the window above the
/// status line, or the panel with its border.
pub const Geom = struct {
    framed: bool,
    outer: Rect,

    pub fn col(g: Geom) u32 {
        return if (g.framed) g.outer.col + 1 else g.outer.col;
    }

    pub fn inner(g: Geom) u32 {
        return if (g.framed) g.outer.cols -| 2 else g.outer.cols;
    }

    pub fn firstRow(g: Geom) u32 {
        return g.outer.row + 1;
    }

    /// Rows below the header: the list and the prompt.
    pub fn bodyRows(g: Geom) u32 {
        return if (g.framed) g.outer.rows -| 2 else g.outer.rows -| 1;
    }
};

pub const too_small_text = "terminal too small";
pub const empty_text = "empty directory";
pub const empty_hint = "h  parent directory    :  go to path";
pub const more_above = "↑ more";
pub const more_below = "↓ more";
const help_too_small = [_][]const u8{"Help needs a wider window"};

/// Rows the view needs: the header, one list row and the status line.
pub const min_rows = 3;

const menu_line_len = 48;
const max_menu = Browser.menu_items_loaded.len;

cfg: Config,
help_buf: [help_buf_len]u8 = undefined,
help_lines: [max_help_lines][]const u8 = undefined,
menu_text: [max_menu][menu_line_len]u8 = undefined,
menu_lines: [max_menu][]const u8 = undefined,

pub fn init(cfg: Config) View {
    return .{ .cfg = cfg };
}

/// The window changed size; the next `draw` uses the new one.
pub fn resize(v: *View, cols: u32, rows: u32) void {
    v.cfg.cols = cols;
    v.cfg.rows = rows;
}

pub fn tooSmall(v: *const View) bool {
    if (v.cfg.panel != null) return false;
    return v.cfg.rows < min_rows or v.cfg.cols == 0;
}

fn geom(v: *const View) Geom {
    if (v.cfg.panel) |p| return .{ .framed = true, .outer = p };
    return .{ .framed = false, .outer = .{ .col = 1, .row = 1, .cols = v.cfg.cols, .rows = v.cfg.rows -| 1 } };
}

/// The list area's height for `b`: the window (or panel) minus the header,
/// the status line (or bottom border) and an open prompt's row.
pub fn listRows(v: *const View, b: *const Browser) u32 {
    const prompt: u32 = if (b.context() != .browse) 1 else 0;
    return v.geom().bodyRows() -| prompt;
}

/// Writes the whole window for `b`. Sets `b`'s page size to the list
/// area first, so the selection stays on screen.
pub fn draw(v: *View, w: *Writer, b: *Browser) Writer.Error!void {
    if (v.tooSmall()) {
        try w.writeAll(sgr.reset ++ "\x1b[2J");
        if (v.cfg.rows > 0 and v.cfg.cols > 0) {
            try sgr.cup(w, 1, 1);
            _ = try text.writeEscaped(w, too_small_text, v.cfg.cols, .{});
        }
        return;
    }
    const g = v.geom();
    const list_rows = v.listRows(b);
    b.setListRows(list_rows);
    try v.drawHeader(w, b);
    try v.drawList(w, b, list_rows);
    if (b.context() != .browse) try v.drawPrompt(w, b, g.firstRow() + g.bodyRows() - 1);
    if (g.framed) {
        try sgr.cup(w, g.outer.row + g.outer.rows - 1, g.outer.col);
        try w.writeAll(sgr.reset ++ "└");
        for (0..g.inner()) |_| try w.writeAll("─");
        try w.writeAll("┘");
    }
    const overflow = try v.drawLayers(w, b);
    try v.drawStatus(w, b, overflow);
}

// ---- Rows --------------------------------------------------------------

/// One row being written, counting its cells.
pub const Line = struct {
    w: *Writer,
    cols: usize,
    at: usize = 0,
    /// What padding is made of: a space, or the border's `─`.
    pad: []const u8 = " ",
    /// Write `│` after the row: it is inside the panel's border.
    framed: bool = false,

    pub fn begin(w: *Writer, row: u32, cols: u32) Writer.Error!Line {
        try sgr.cup(w, row, 1);
        try w.writeAll(sgr.reset);
        return .{ .w = w, .cols = cols };
    }

    /// A row of the list or the prompt: inside the border when framed.
    pub fn body(w: *Writer, g: Geom, row: u32) Writer.Error!Line {
        try sgr.cup(w, row, g.outer.col);
        try w.writeAll(sgr.reset);
        if (g.framed) try w.writeAll("│");
        return .{ .w = w, .cols = g.inner(), .framed = g.framed };
    }

    /// Text from the filesystem (or holding it): escaped, at most `max`
    /// cells, cut from the left with `from_left`.
    pub fn escaped(l: *Line, s: []const u8, max: usize, from_left: bool) Writer.Error!void {
        l.at += try text.writeEscaped(l.w, s, @min(max, l.cols - l.at), .{ .from_left = from_left });
    }

    /// temui's own text.
    pub fn plain(l: *Line, s: []const u8) Writer.Error!void {
        l.at += try text.writeClean(l.w, s, l.cols - l.at);
    }

    pub fn padTo(l: *Line, to: usize) Writer.Error!void {
        while (l.at < @min(to, l.cols)) : (l.at += 1) try l.w.writeAll(l.pad);
    }

    /// Pads to the window's (or panel's) edge and resets SGR.
    pub fn end(l: *Line) Writer.Error!void {
        try l.padTo(l.cols);
        try l.w.writeAll(sgr.reset);
        if (l.framed) try l.w.writeAll("│");
    }
};

/// The path, cut from the left so its end shows, and a kept filter on the
/// right (at most half the row).
fn drawHeader(v: *View, w: *Writer, b: *const Browser) Writer.Error!void {
    const g = v.geom();
    if (g.framed) return drawTopBorder(w, g, b);
    var l: Line = try .begin(w, 1, v.cfg.cols);
    try l.plain(" ");
    const inner = v.cfg.cols -| 2;
    const filter = b.keptFilter();
    const q_cells: usize = if (filter) |f| @min(1 + text.escapedWidth(f, .{}), inner / 2) else 0;
    const gap: usize = if (q_cells > 0) 2 else 0;
    if (b.headerDir()) |d| try l.escaped(d, inner -| (q_cells + gap), true);
    if (q_cells > 0) {
        try l.padTo(1 + inner - q_cells);
        try l.plain("/");
        try l.escaped(filter.?, q_cells - 1, false);
    }
    try l.end();
}

/// The panel's top border, with the path as its title and a kept filter
/// near its right end: `┌─ ~/roms ──── /mario ─┐`.
fn drawTopBorder(w: *Writer, g: Geom, b: *const Browser) Writer.Error!void {
    try sgr.cup(w, g.outer.row, g.outer.col);
    try w.writeAll(sgr.reset ++ "┌");
    const inner: usize = g.inner();
    var l: Line = .{ .w = w, .cols = inner, .pad = "─" };
    try l.plain("─ ");
    const filter = b.keptFilter();
    // ` /query ─`: the filter, a space each side and a closing `─`.
    const q_cells: usize = if (filter) |f| @min(1 + text.escapedWidth(f, .{}), inner / 3) else 0;
    const q_room: usize = if (q_cells > 0) q_cells + 3 else 0;
    if (b.headerDir()) |d| {
        try l.escaped(d, inner -| (2 + 2 + q_room), true);
        try l.plain(" ");
    }
    if (q_cells > 0) {
        try l.padTo(inner -| q_room);
        try l.plain(" /");
        try l.escaped(filter.?, q_cells - 1, false);
        try l.plain(" ");
    }
    try l.end();
    try w.writeAll("┐");
}

/// What the list area shows.
const Fill = union(enum) {
    blank,
    reading: u32,
    failed: anyerror,
    no_matches,
    empty,
    candidates,
    entries,
};

fn listFill(b: *const Browser) Fill {
    if (b.readingNotice()) |n| return .{ .reading = n };
    if (b.candidates() != null) return .candidates;
    return switch (b.content) {
        .none => .blank,
        .failed => |err| .{ .failed = err },
        .listing => if (b.visibleCount() > 0)
            .entries
        else if (b.filter.items.len > 0)
            .no_matches
        else
            .empty,
    };
}

fn drawList(v: *View, w: *Writer, b: *const Browser, rows: u32) Writer.Error!void {
    const g = v.geom();
    const fill = listFill(b);
    for (0..rows) |r| {
        var l: Line = try .body(w, g, g.firstRow() + @as(u32, @intCast(r)));
        try listRow(&l, b, fill, r, rows);
        try l.end();
    }
}

fn listRow(l: *Line, b: *const Browser, fill: Fill, r: usize, rows: usize) Writer.Error!void {
    const inner = l.cols -| 2;
    switch (fill) {
        .blank => {},
        .reading => |n| if (r == 0) {
            var buf: [64]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "Reading… {d} entries (Esc cancels)", .{n}) catch unreachable;
            try l.plain(" ");
            try l.plain(msg);
        },
        .failed => |err| if (r == 0) {
            try l.plain(" cannot read ");
            try l.escaped(b.headerDir() orelse "", inner -| 13, false);
            try l.plain(": ");
            try l.plain(Listing.reason(err));
        },
        .no_matches => if (r == 0) {
            try l.plain(" ");
            try l.plain(Browser.no_matches_text);
        },
        .empty => if (r < 2) {
            try l.plain(" ");
            try l.plain(if (r == 0) empty_text else empty_hint);
        },
        .candidates => {
            const c = b.candidates().?;
            const start: usize = if (c.current) |cur| (if (cur >= rows) cur + 1 - rows else 0) else 0;
            const i = start + r;
            if (i >= c.items.len) return;
            const cand = c.items[i];
            if (if (c.current) |cur| cur == i else false) try l.w.writeAll("\x1b[7m");
            try l.plain(" ");
            try entryName(l, cand.name, cand.is_dir, inner, b.config.os);
        },
        .entries => {
            const s = b.selection();
            const i = s.scroll + r;
            if (i >= b.visibleCount()) return;
            const e = b.visibleEntry(i);
            if (i == s.sel) try l.w.writeAll("\x1b[7m");
            try l.plain(" ");
            if (e.isDir()) return entryName(l, e.name, true, inner, b.config.os);
            // A ROM: its stem (or name), and its system right-aligned when
            // there's room for both.
            const sys = systemLabel(e.system.?);
            const name = if (e.show_ext) e.name else e.stem();
            const with_sys = inner >= sys.len + 2 + 4;
            try l.escaped(name, if (with_sys) inner - sys.len - 2 else inner, false);
            if (with_sys) {
                try l.padTo(1 + inner - sys.len);
                try l.plain(sys);
            }
        },
    }
}

/// A name, with a trailing separator for a directory (kept when the name
/// is cut).
fn entryName(l: *Line, name: []const u8, is_dir: bool, inner: usize, os: std.Target.Os.Tag) Writer.Error!void {
    if (!is_dir) return l.escaped(name, inner, false);
    if (inner == 0) return;
    try l.escaped(name, inner - 1, false);
    try l.plain(&.{path.separator(os)});
}

fn systemLabel(s: catalog.System) []const u8 {
    return switch (s) {
        .snes => "SNES",
        .nes => "NES",
        .gb => "GB",
        .gbc => "GBC",
    };
}

/// `/query█` or `:path█`, the text cut from the left to keep the cursor's
/// end in view, then the path prompt's message (at most half the row).
fn drawPrompt(v: *View, w: *Writer, b: *const Browser, row: u32) Writer.Error!void {
    var l: Line = try .body(w, v.geom(), row);
    try l.plain(if (b.context() == .search) "/" else ":");
    const room = l.cols -| 2; // the prefix and the cursor
    const msg = b.promptMessage();
    const msg_cells: usize = if (msg) |m| @min(text.escapedWidth(m, .{}) + 2, room / 2) else 0;
    try l.escaped(b.promptText().?, room - msg_cells, true);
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

/// The area boxes go in: everything above the status line, or the
/// panel's inside, so nothing is drawn over the game around it.
fn boxArea(v: *const View) Rect {
    const g = v.geom();
    if (g.framed) return .{ .col = g.col(), .row = g.firstRow(), .cols = g.inner(), .rows = g.bodyRows() };
    return .{ .col = 1, .row = 1, .cols = v.cfg.cols, .rows = v.cfg.rows - 1 };
}

/// Draws the menu and the box. Returns the text of a box with no room,
/// for the status line.
fn drawLayers(v: *View, w: *Writer, b: *Browser) Writer.Error![]const []const u8 {
    const area = v.boxArea();
    if (b.menu_open) {
        const lines = v.menuLines(b.menu());
        if (boxes.layout(lines, .bottom, area)) |r| try boxes.draw(w, r, lines, v.cfg.basic_color);
    }
    const box = b.boxView() orelse return &.{};
    if (box.kind == .help) return v.drawHelp(w, b, area);
    const r = boxes.layout(box.lines, .center, area) orelse return box.lines;
    try boxes.draw(w, r, box.lines, v.cfg.basic_color);
    return &.{};
}

/// `p  pause` lines for the menu's items, in `v`.
fn menuLines(v: *View, items: []const Browser.MenuItem) []const []const u8 {
    std.debug.assert(items.len <= max_menu);
    for (items, 0..) |item, i| {
        v.menu_lines[i] = std.fmt.bufPrint(&v.menu_text[i], "{u}  {s}", .{ item.key, item.label }) catch unreachable; // labels are short
    }
    return v.menu_lines[0..items.len];
}

fn drawHelp(v: *View, w: *Writer, b: *Browser, area: Rect) Writer.Error![]const []const u8 {
    const all = helpText(&Browser.help_sections, b.config.leader, &v.help_buf, &v.help_lines);
    return drawScrolled(w, all, area, b, v.cfg.basic_color);
}

/// The help box: as many lines of `all` as fit in `area`, from `owner`'s
/// `help_scroll` (clamped through its `clampHelpScroll`), with `↑ more` /
/// `↓ more` in place of the first or last line when there are more that
/// way. Returns the text for the status line when no box fits.
pub fn drawScrolled(w: *Writer, all: []const []const u8, area: Rect, owner: anytype, basic_color: bool) Writer.Error![]const []const u8 {
    // Sized for every line, so the box doesn't change width as it scrolls.
    const rect = boxes.layout(all, .center, area) orelse return &help_too_small;
    const shown = rect.rows - 2;
    const max_scroll = all.len - shown;
    owner.clampHelpScroll(max_scroll);
    const s = owner.help_scroll;
    var lines: [max_help_lines][]const u8 = undefined;
    @memcpy(lines[0..shown], all[s..][0..shown]);
    if (shown >= 3) {
        if (s > 0) lines[0] = more_above;
        if (s < max_scroll) lines[shown - 1] = more_below;
    }
    try boxes.draw(w, rect, lines[0..shown], basic_color);
    return &.{};
}

pub const max_help_lines = 96;
pub const help_buf_len = 8192;

/// The help text from `sections` (each a `title` and `bindings` with
/// `writeKeys` and `label`), in `buf` and `lines`: a title per section,
/// then `  keys   label` per binding, the labels in one column.
pub fn helpText(sections: anytype, lead: leader.Key, buf: *[help_buf_len]u8, lines: *[max_help_lines][]const u8) []const []const u8 {
    var keys_w: usize = 0;
    for (sections) |sec| for (sec.bindings) |bd| {
        var tmp: [64]u8 = undefined;
        var tw: Writer = .fixed(&tmp);
        bd.writeKeys(lead, &tw) catch unreachable; // a few keys
        keys_w = @max(keys_w, text.width(tw.buffered()));
    };
    var w: Writer = .fixed(buf);
    var n: usize = 0;
    for (sections, 0..) |sec, si| {
        if (si > 0) {
            lines[n] = "";
            n += 1;
        }
        lines[n] = sec.title;
        n += 1;
        for (sec.bindings) |bd| {
            const start = w.end;
            w.writeAll("  ") catch unreachable; // help_buf_len fits the tables
            bd.writeKeys(lead, &w) catch unreachable;
            const cells = text.width(w.buffered()[start..]);
            w.splatByteAll(' ', 2 + keys_w + 2 - cells) catch unreachable;
            w.writeAll(bd.label) catch unreachable;
            lines[n] = w.buffered()[start..];
            n += 1;
        }
    }
    return lines[0..n];
}

fn drawStatus(v: *View, w: *Writer, b: *const Browser, overflow: []const []const u8) Writer.Error!void {
    var game_buf: [512]u8 = undefined;
    const game: []const u8 = if (b.loadedName()) |n|
        std.fmt.bufPrint(&game_buf, "{s} · paused", .{n}) catch n
    else
        "";
    var notice: [1][]const u8 = undefined;
    const message: []const []const u8 = if (overflow.len > 0) overflow else if (b.noticeText()) |t| blk: {
        notice[0] = t;
        break :blk &notice;
    } else &.{};
    const counts: ?statusline.Counts = if (b.content == .listing)
        .{ .shown = b.visibleCount(), .total = b.entryCount() }
    else
        null;
    var buf: [statusline.max_len]u8 = undefined;
    const row = statusline.format(&buf, .{
        .mode = switch (b.context()) {
            .browse => .browse,
            .search => .search,
            .path => .path,
        },
        .flag = v.cfg.flag,
        .leader = b.config.leader,
        .message = message,
        .game = game,
        .counts = counts,
        .icons = v.cfg.icons,
    }, v.cfg.layout, v.cfg.cols);
    try statusline.draw(w, v.cfg.rows, row, v.cfg.basic_color);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const keys = @import("../term/keys.zig");
const TestScreen = @import("../testing/TestScreen.zig");

/// A listing of `names` in the order given: a trailing `/` makes a
/// directory, a trailing `!` a ROM that shows its extension.
fn fakeListing(names: []const []const u8) !Listing {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const entries = try a.alloc(Listing.Entry, names.len);
    var dirs: usize = 0;
    for (names, entries) |n, *e| {
        if (std.mem.endsWith(u8, n, "/")) {
            e.* = .{ .name = try a.dupe(u8, n[0 .. n.len - 1]), .system = null };
            dirs += 1;
        } else if (std.mem.endsWith(u8, n, "!")) {
            const name = n[0 .. n.len - 1];
            e.* = .{ .name = try a.dupe(u8, name), .system = catalog.systemForRom(name).?, .show_ext = true };
        } else e.* = .{ .name = try a.dupe(u8, n), .system = catalog.systemForRom(n).? };
    }
    return .{ .arena = arena, .entries = entries, .dir_count = dirs, .truncated = false };
}

const Harness = struct {
    b: Browser,
    view: View,
    out: Browser.Effects = .{},
    screen: TestScreen,
    bytes: std.Io.Writer.Allocating,
    line_buf: [1024]u8 = undefined,

    fn init(cols: u32, rows: u32) Harness {
        return .{
            .b = .init(testing.allocator, .{ .os = .linux, .home = "/home/u" }),
            .view = .init(.{ .cols = cols, .rows = rows }),
            .screen = .init(cols, rows),
            .bytes = .init(testing.allocator),
        };
    }

    fn deinit(h: *Harness) void {
        h.b.deinit();
        h.bytes.deinit();
    }

    fn start(h: *Harness, dir: []const u8, names: []const []const u8) !void {
        try h.b.open(dir, .first, 0, &h.out);
        try h.b.listingReady(try fakeListing(names), &h.out);
        h.out.clear();
    }

    fn key(h: *Harness, e: keys.Event) !void {
        h.out.clear();
        try h.b.handle(.{ .key = e }, 0, &h.out);
    }

    fn typeStr(h: *Harness, s: []const u8) !void {
        var it: std.unicode.Utf8Iterator = .{ .bytes = s, .i = 0 };
        while (it.nextCodepoint()) |c| try h.key(.char(c));
    }

    fn render(h: *Harness) !void {
        h.bytes.clearRetainingCapacity();
        try h.view.draw(&h.bytes.writer, &h.b);
        try h.screen.feed(h.bytes.written());
    }

    fn line(h: *Harness, row: u32) []const u8 {
        return h.screen.line(&h.line_buf, row);
    }

    fn expectLine(h: *Harness, row: u32, want: []const u8) !void {
        try testing.expectEqualStrings(want, h.line(row));
    }

    /// Row `row` without trailing spaces.
    fn trimmed(h: *Harness, row: u32) []const u8 {
        return std.mem.trimEnd(u8, h.line(row), " ");
    }

    fn lineHas(h: *Harness, row: u32, needle: []const u8) bool {
        return std.mem.indexOf(u8, h.line(row), needle) != null;
    }

    fn rowSelected(h: *const Harness, row: u32) bool {
        for (1..h.screen.cols + 1) |c| if (!h.screen.at(row, @intCast(c)).bg) return false;
        return true;
    }
};

fn shifted(base: u21, c: u21) keys.Event {
    return .{ .key = .{ .char = base }, .shifted = c, .mods = .{ .shift = true } };
}

/// `n` spaces.
fn sp(comptime n: usize) *const [n]u8 {
    const a: [n]u8 = @splat(' ');
    return &a;
}

const tree = [_][]const u8{ "Hacks/", "Japan/", "Super Mario Kart.sfc", "Super Mario World.sfc", "Tetris.gb", "Zelda.gbc" };

test "layout at 80x24: header, entries, status line" {
    var h: Harness = .init(80, 24);
    defer h.deinit();
    try h.start("/home/u/roms", &tree);
    try h.render();
    try testing.expectEqualStrings(" /home/u/roms", h.trimmed(1));
    try testing.expectEqualStrings(" Hacks/", h.trimmed(2));
    try testing.expectEqualStrings(" Japan/", h.trimmed(3));
    try h.expectLine(4, " Super Mario Kart" ++ sp(58) ++ "SNES ");
    try h.expectLine(6, " Tetris" ++ sp(70) ++ "GB ");
    try h.expectLine(7, " Zelda" ++ sp(70) ++ "GBC ");
    try testing.expectEqualStrings("", h.trimmed(8));
    try testing.expectEqualStrings("", h.trimmed(23));
    try testing.expect(std.mem.startsWith(u8, h.line(24), " BROWSE  ?: help  Space: menu"));
    try testing.expect(std.mem.endsWith(u8, h.line(24), "  6/6 "));
    // Every row is written in full: the list is the window minus the
    // header and the status line.
    try testing.expectEqual(@as(usize, 22), h.b.list_rows);
}

test "narrow: names cut with …, the system column goes last" {
    var h: Harness = .init(20, 6);
    defer h.deinit();
    try h.start("/r", &.{ "A Very Long Directory Name/", "Super Mario World.sfc" });
    try h.render();
    try h.expectLine(2, " A Very Long Dire…/ ");
    try h.expectLine(3, " Super Mario…  SNES ");
    // Too narrow for the system column: the name gets the row.
    var n: Harness = .init(11, 6);
    defer n.deinit();
    try n.start("/r", &.{"Super Mario World.sfc"});
    try n.render();
    try n.expectLine(2, " Super Ma… ");
}

test "a long path is cut from the left; a kept filter shows on the right" {
    var h: Harness = .init(30, 6);
    defer h.deinit();
    try h.start("/home/u/some/deeply/nested/roms/snes", &tree);
    try h.render();
    try h.expectLine(1, " …ome/deeply/nested/roms/snes ");
    try h.key(.char('/'));
    try h.typeStr("mario");
    try h.key(.named(.enter));
    try h.render();
    try h.expectLine(1, " …ly/nested/roms/snes  /mario ");
}

test "names are escaped (dimmed) and wide characters truncated whole" {
    var h: Harness = .init(16, 6);
    defer h.deinit();
    try h.start("/r", &.{ "bad\x1bname/", "ドラゴンクエスト.sfc", "a\u{202E}b.gb" });
    try h.render();
    try h.expectLine(2, " bad\\ename/     ");
    try testing.expect(h.screen.at(2, 5).dim and h.screen.at(2, 6).dim);
    try testing.expect(!h.screen.at(2, 4).dim and !h.screen.at(2, 7).dim);
    // 16 cols: 14 inside, SNES and a gap leave 8 cells; 4 wide characters
    // don't fit with the ellipsis, so 3 do.
    try h.expectLine(3, " ドラゴ…   SNES ");
    try h.expectLine(4, " a\\u{202E}b  GB ");
}

test "the selection is reverse video across the row, and scrolls into view" {
    var h: Harness = .init(30, 5); // three list rows
    defer h.deinit();
    try h.start("/r", &tree);
    try h.render();
    try testing.expect(h.rowSelected(2));
    try testing.expect(!h.rowSelected(3));
    for (0..4) |_| try h.key(.char('j'));
    try h.render();
    // Entries 2..4 shown, the selection (Tetris) on the last row.
    try testing.expectEqualStrings(" Super Mario Kart        SNES", h.trimmed(2));
    try testing.expect(h.lineHas(4, "Tetris"));
    try testing.expect(h.rowSelected(4));
    try testing.expect(!h.rowSelected(2));
}

test "list states: reading, cannot read, empty, no matches" {
    var h: Harness = .init(50, 8);
    defer h.deinit();
    try h.start("/r", &tree);
    // A read past 250 ms shows the notice instead of the list.
    try h.key(.char('R'));
    h.b.readProgress(1234, Browser.reading_notice_ns, &h.out);
    try h.render();
    try testing.expectEqualStrings(" Reading… 1234 entries (Esc cancels)", h.trimmed(2));
    try testing.expectEqualStrings("", h.trimmed(3));
    // Esc abandons it and the listing is back.
    try h.key(.named(.escape));
    try h.render();
    try testing.expectEqualStrings(" Hacks/", h.trimmed(2));

    // Cannot read.
    try h.key(.char('l'));
    const prev = testing.log_level;
    testing.log_level = .err; // the warning is expected
    try h.b.readFailed(error.AccessDenied, &h.out);
    testing.log_level = prev;
    try h.render();
    try testing.expectEqualStrings(" /r/Hacks", h.trimmed(1));
    try testing.expect(std.mem.startsWith(u8, h.trimmed(2), " cannot read /r/Hacks: "));
    try testing.expect(!std.mem.endsWith(u8, h.line(8), "/0 ")); // no counts

    // Empty, with the hints.
    try h.key(.char('h'));
    try h.b.listingReady(try fakeListing(&.{}), &h.out);
    try h.render();
    try testing.expectEqualStrings(" " ++ empty_text, h.trimmed(2));
    try testing.expectEqualStrings(" " ++ empty_hint, h.trimmed(3));
    try testing.expect(std.mem.endsWith(u8, h.line(8), " 0/0 "));

    // No matches.
    try h.key(.char('R'));
    try h.b.listingReady(try fakeListing(&tree), &h.out);
    try h.key(.char('/'));
    try h.typeStr("zzz");
    try h.render();
    try testing.expectEqualStrings(" no matches", h.trimmed(2));
    try testing.expectEqualStrings("/zzz", h.trimmed(7));
    try testing.expect(std.mem.endsWith(u8, h.line(8), " 0/6 "));
}

test "prompts: search and path rows, the cursor, completion candidates and messages" {
    var h: Harness = .init(40, 8);
    defer h.deinit();
    try h.start("/r", &tree);
    try h.key(.char('/'));
    try h.typeStr("mar");
    try h.render();
    // The prompt row takes a list row.
    try testing.expectEqual(@as(usize, 5), h.b.list_rows);
    try testing.expectEqualStrings("/mar", h.trimmed(7));
    try testing.expect(h.screen.at(7, 5).bg); // the cursor
    try testing.expect(std.mem.startsWith(u8, h.line(8), " SEARCH "));
    try testing.expect(std.mem.endsWith(u8, h.line(8), " 2/6 "));
    try h.key(.named(.escape));

    try h.key(.char(':'));
    try h.typeStr("snes/Ma");
    try h.key(.named(.tab));
    try h.b.listingReady(try fakeListing(&.{ "Mario Kart.sfc", "Mario World.sfc", "Metroid.sfc" }), &h.out);
    try h.render();
    try testing.expectEqualStrings(":snes/Mario", h.trimmed(7));
    try testing.expect(std.mem.startsWith(u8, h.line(8), " PATH "));
    try testing.expectEqualStrings(" Mario Kart.sfc", h.trimmed(2));
    try testing.expectEqualStrings(" Mario World.sfc", h.trimmed(3));
    try testing.expect(!h.rowSelected(2));
    try h.key(.named(.tab));
    try h.key(.named(.tab));
    try h.render();
    try testing.expect(h.rowSelected(3));
    try testing.expectEqualStrings(":snes/Mario World.sfc", h.trimmed(7));

    // A message follows the text.
    try h.key(.char('x'));
    try h.key(.named(.tab));
    try h.b.listingReady(try fakeListing(&.{"a.gb"}), &h.out);
    try h.render();
    try testing.expectEqualStrings(":snes/Mario World.sfcx   no matches", h.trimmed(7));

    // A long path is cut from the left, keeping the cursor in view.
    try h.key(.{ .key = .{ .char = 'u' }, .mods = .{ .ctrl = true } });
    try h.typeStr("/a/very/long/path/that/does/not/fit/in/forty");
    try h.render();
    try h.expectLine(7, ":…/long/path/that/does/not/fit/in/forty ");
    try testing.expect(h.screen.at(7, 40).bg);
}

test "boxes: menu, quit, an error with an escaped name, and help that scrolls" {
    var h: Harness = .init(60, 12);
    defer h.deinit();
    try h.start("/r", &tree);
    try h.key(.char(' '));
    try h.render();
    // Seven items, anchored at the bottom of the rows above the status line.
    try testing.expect(h.lineHas(3, "┌"));
    try testing.expect(h.lineHas(4, "/  search"));
    try testing.expect(h.lineHas(7, "~  ROM directory"));
    try testing.expect(h.lineHas(9, "c  controls"));
    try testing.expect(h.lineHas(10, "q  quit"));
    try testing.expect(h.lineHas(11, "└"));

    try h.key(.char('q'));
    try h.render();
    try testing.expect(h.lineHas(6, "Quit? Enter or q to confirm"));
    try h.key(.char('x'));

    try h.b.showError(&.{ "Launch failed", "cannot load a\x1bb.gb" }, &h.out);
    try h.render();
    try testing.expect(h.lineHas(6, "cannot load a\\eb.gb"));
    try h.key(.char('x'));

    // Help: 11 rows above the status line, 9 inside the box.
    try h.key(shifted('/', '?'));
    try h.render();
    try testing.expect(h.lineHas(2, "Browse"));
    try testing.expect(h.lineHas(3, "j ↓"));
    try testing.expect(h.lineHas(3, "down"));
    try testing.expect(h.lineHas(10, more_below));
    try h.key(shifted('g', 'G'));
    try h.render();
    try testing.expect(h.lineHas(2, more_above));
    try testing.expect(h.lineHas(10, "close help"));
    try testing.expect(!h.lineHas(10, more_below));
    // Clamped: one step up shows the line before.
    try h.key(.char('k'));
    try h.render();
    try testing.expect(h.lineHas(10, more_below));
    try h.key(.named(.escape));
    try h.render();
    try testing.expect(!h.lineHas(2, "Browse"));
}

test "boxes: install, its progress, the switch confirmation and Ctrl-C" {
    var h: Harness = .init(70, 12);
    defer h.deinit();
    try h.start("/r", &tree);
    const Case = struct { row: u32, want: []const u8 };
    try h.b.askInstall("snes9x", true, &h.out);
    try h.render();
    for ([_]Case{
        .{ .row = 5, .want = "Install snes9x from the libretro buildbot?" },
        .{ .row = 6, .want = Browser.unsigned_note },
        .{ .row = 7, .want = Browser.install_hint },
    }) |c| try testing.expect(h.lineHas(c.row, c.want));
    try h.key(.named(.enter));

    try h.b.installStarted("snes9x", &h.out);
    try h.b.installProgress(2048, 4096, &h.out);
    try h.render();
    try testing.expect(h.lineHas(5, "Installing snes9x"));
    try testing.expect(h.lineHas(6, "2 KiB of 4 KiB"));
    try h.b.installProgress(4096, 4096, &h.out);
    try h.render();
    try testing.expect(h.lineHas(6, "4 KiB of 4 KiB"));
    h.b.installEnded(&h.out);

    try h.b.setLoaded("/r/Zelda.gbc", "Zelda");
    for (0..4) |_| try h.key(.char('j')); // Tetris
    try h.key(.named(.enter));
    try h.render();
    try testing.expect(h.lineHas(5, "Stop Zelda and launch Tetris? Unsaved progress is lost."));
    try testing.expect(h.lineHas(6, Modes.confirm_hint));
    try h.key(.char('x'));

    try h.key(.{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } });
    try h.render();
    try testing.expect(h.lineHas(6, Modes.ctrl_c_text[0]));
}

test "a box with no room goes on the status line; too small" {
    var h: Harness = .init(18, 6);
    defer h.deinit();
    try h.start("/r", &tree);
    try h.key(.char(' '));
    try h.key(.char('q'));
    try h.render();
    try testing.expectEqualStrings(" BROWSE  Quit? Ent", h.line(6));

    var s: Harness = .init(30, 2);
    defer s.deinit();
    try s.start("/r", &tree);
    try s.render();
    try testing.expectEqualStrings(too_small_text, s.trimmed(1));
    try testing.expectEqualStrings("", s.trimmed(2));
}

test "status line: the loaded game, a notice, and the flag" {
    var h: Harness = .init(80, 6);
    defer h.deinit();
    h.view.cfg.flag = .legacy;
    try h.start("/r", &tree);
    try h.b.setLoaded("/r/Zelda.gbc", "Zel\x1bda");
    try h.render();
    try testing.expect(std.mem.startsWith(u8, h.line(6), " BROWSE  LEGACY  ?: help"));
    try testing.expect(h.lineHas(6, "Zel\\eda · paused"));
    h.b.setNotice("saved dir /gone is missing", 0);
    try h.render();
    try testing.expect(std.mem.startsWith(u8, h.line(6), " BROWSE  LEGACY  saved dir /gone is missing"));
}

test "panelFor insets the window above the status line, or gives up when small" {
    try testing.expectEqual(Rect{ .col = 11, .row = 3, .cols = 60, .rows = 19 }, panelFor(80, 24).?);
    try testing.expectEqual(Rect{ .col = 5, .row = 2, .cols = 30, .rows = 6 }, panelFor(38, 9).?);
    try testing.expectEqual(@as(?Rect, null), panelFor(33, 24));
    try testing.expectEqual(@as(?Rect, null), panelFor(80, 8));
    try testing.expectEqual(@as(?Rect, null), panelFor(80, 1));
}

test "over a game: a bordered panel, the path in its top border, nothing drawn outside it" {
    const hashes: [80]u8 = @splat('#');
    var h: Harness = .init(80, 24);
    defer h.deinit();
    h.view.cfg.panel = panelFor(80, 24).?;
    try h.start("/home/u/roms", &tree);
    try h.b.setLoaded("/home/u/roms/Tetris.gb", "Tetris");
    // Something on screen already, standing for the dimmed game.
    for (1..24) |r| {
        var buf: [16]u8 = undefined;
        try h.screen.feed(try std.fmt.bufPrint(&buf, "\x1b[{d};1H", .{r}));
        try h.screen.feed(&hashes);
    }
    try h.render();
    const p = h.view.cfg.panel.?;
    try testing.expectEqual(@as(u32, p.rows - 2), h.b.list_rows);
    try testing.expectEqualStrings(&hashes, h.line(1));
    try testing.expectEqualStrings(&hashes, h.line(p.row + p.rows));
    // Top border: `┌─ /home/u/roms ───…┐`, framed by the game.
    try testing.expect(std.mem.startsWith(u8, h.line(p.row), hashes[0..10] ++ "┌─ /home/u/roms ──"));
    try testing.expect(std.mem.endsWith(u8, h.line(p.row), "──┐" ++ hashes[0..10]));
    try h.expectLine(p.row + 1, hashes[0..10] ++ "│ Hacks/" ++ sp(51) ++ "│" ++ hashes[0..10]);
    try h.expectLine(p.row + 3, hashes[0..10] ++ "│ Super Mario Kart" ++ sp(36) ++ "SNES │" ++ hashes[0..10]);
    try testing.expect(std.mem.startsWith(u8, h.line(p.row + p.rows - 1), hashes[0..10] ++ "└──"));
    try testing.expect(std.mem.indexOf(u8, h.line(24), "Tetris · paused") != null);
    // A kept filter shows near the border's right end; the prompt is the
    // panel's last inside row.
    try h.key(.char('/'));
    try h.typeStr("mar");
    try h.render();
    try testing.expect(std.mem.startsWith(u8, h.line(p.row + p.rows - 2), hashes[0..10] ++ "│/mar"));
    try h.key(.named(.enter));
    try h.render();
    try testing.expect(std.mem.endsWith(u8, h.line(p.row), " /mar ─┐" ++ hashes[0..10]));
    // Boxes stay inside the panel.
    try h.key(.char(' '));
    try h.render();
    try testing.expectEqualStrings(&hashes, h.line(p.row + p.rows));
}
