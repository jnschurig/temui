//! The panel kit the browser, the controls screen and the state explorer
//! draw with: where a panel goes over a game (`panelFor`), the window or
//! panel a view draws in with its border, too-small screen and status line
//! (`Frame`) and its geometry (`Geom`), one row at a time (`Line`), the
//! prompt row (`drawPrompt`), the help box with its scrolling (`helpText`,
//! `drawScrolled`), and the texts they share.

const std = @import("std");
const Writer = std.Io.Writer;
const sgr = @import("../render/sgr.zig");
const Rect = @import("../render/layout.zig").Rect;
const text = @import("../term/text.zig");
const boxes = @import("boxes.zig");
const leader = @import("leader.zig");
const common = @import("common.zig");
const statusline = @import("statusline.zig");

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

/// Where a view draws and how: the window, or a bordered panel over a
/// game, with the status line below. Each view draws its own rows inside;
/// the frame draws the rest.
pub const Frame = struct {
    /// The window, in cells.
    cols: u32,
    rows: u32,
    /// Reverse video for boxes and the status line, as in `Viewer`.
    basic_color: bool = false,
    /// The status line's flag (`LEGACY`, `GAME MODE DISABLED`), from `Modes`.
    flag: common.Flag = .none,
    /// `status_line.browser`.
    layout: statusline.Layout = statusline.browser_layout,
    /// `status_line.icons`, resolved.
    icons: statusline.Icons = .ascii,
    /// Over a loaded game: the panel, border included (`panelFor`), leaving
    /// the dimmed game around it alone. Null: the whole window.
    panel: ?Rect = null,

    /// The window changed size; the next draw uses the new one.
    pub fn resize(f: *Frame, cols: u32, rows: u32) void {
        f.cols = cols;
        f.rows = rows;
    }

    pub fn tooSmall(f: Frame) bool {
        if (f.panel != null) return false;
        return f.rows < min_rows or f.cols == 0;
    }

    pub fn geom(f: Frame) Geom {
        if (f.panel) |p| return .{ .framed = true, .outer = p };
        return .{ .framed = false, .outer = .{ .col = 1, .row = 1, .cols = f.cols, .rows = f.rows -| 1 } };
    }

    /// The area boxes go in: everything above the status line, or the
    /// panel's inside, so nothing is drawn over the game around it.
    pub fn boxArea(f: Frame) Rect {
        const g = f.geom();
        if (g.framed) return .{ .col = g.col(), .row = g.firstRow(), .cols = g.inner(), .rows = g.bodyRows() };
        return .{ .col = 1, .row = 1, .cols = f.cols, .rows = f.rows - 1 };
    }

    /// When the window is too small for the view, clears it and says so,
    /// and returns true: the view draws nothing else.
    pub fn drawTooSmall(f: Frame, w: *Writer) Writer.Error!bool {
        if (!f.tooSmall()) return false;
        try w.writeAll(sgr.reset ++ "\x1b[2J");
        if (f.rows > 0 and f.cols > 0) {
            try sgr.cup(w, 1, 1);
            _ = try text.writeEscaped(w, too_small_text, f.cols, .{});
        }
        return true;
    }

    /// The header row, padded with `─`: in a panel, inside its top border
    /// (`┌` written); else the window's top row. End it with `endHeader`.
    pub fn beginHeader(f: Frame, w: *Writer) Writer.Error!Line {
        const g = f.geom();
        var l: Line = if (g.framed) blk: {
            try sgr.cup(w, g.outer.row, g.outer.col);
            try w.writeAll(sgr.reset ++ "┌");
            break :blk .{ .w = w, .cols = g.inner() };
        } else try .begin(w, g.outer.row, g.outer.cols);
        l.pad = "─";
        return l;
    }

    /// Pads the header to the edge, and closes the panel's top border.
    pub fn endHeader(f: Frame, l: *Line) Writer.Error!void {
        try l.end();
        if (f.panel != null) try l.w.writeAll("┐");
    }

    /// The panel's bottom border (`└──┘`); nothing for the whole window.
    pub fn drawBottom(f: Frame, w: *Writer) Writer.Error!void {
        const g = f.geom();
        if (!g.framed) return;
        try sgr.cup(w, g.outer.row + g.outer.rows - 1, g.outer.col);
        try w.writeAll(sgr.reset ++ "└");
        for (0..g.inner()) |_| try w.writeAll("─");
        try w.writeAll("┘");
    }

    /// The status line for `st`, with the frame's flag and icons, and
    /// `game` (a loaded game's name; empty for none) as `Zelda · paused`.
    pub fn drawStatus(f: Frame, w: *Writer, st: statusline.State, game: []const u8) Writer.Error!void {
        var game_buf: [512]u8 = undefined;
        var s = st;
        s.flag = f.flag;
        s.icons = f.icons;
        s.game = if (game.len > 0) std.fmt.bufPrint(&game_buf, "{s} · paused", .{game}) catch game else "";
        var buf: [statusline.max_len]u8 = undefined;
        const row = statusline.format(&buf, s, f.layout, f.cols);
        try statusline.draw(w, f.rows, row, f.basic_color);
    }
};

pub const too_small_text = "terminal too small";
pub const more_above = "↑ more";
pub const more_below = "↓ more";
const help_too_small = [_][]const u8{"Help needs a wider window"};

/// Rows a view needs: the header, one list row and the status line.
pub const min_rows = 3;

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

/// A prompt on `row`: `prefix`, the typed `input` (cut from the left to
/// leave room for the cursor and for `msg`, which gets at most half), the
/// reverse-video cursor, then `msg`.
pub fn drawPrompt(w: *Writer, g: Geom, row: u32, prefix: []const u8, input: []const u8, msg: ?[]const u8) Writer.Error!void {
    var l: Line = try .body(w, g, row);
    try l.plain(prefix);
    const room = l.cols -| (l.at + 1); // the cursor
    const msg_cells: usize = if (msg) |m| @min(text.escapedWidth(m, .{}) + 2, room / 2) else 0;
    try l.escaped(input, room - msg_cells, true);
    if (l.at < l.cols) {
        try w.writeAll(sgr.reverse ++ " " ++ sgr.no_reverse);
        l.at += 1;
    }
    if (msg) |m| {
        try l.plain("  ");
        try l.escaped(m, l.cols, false);
    }
    try l.end();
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

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "panelFor insets the window above the status line, or gives up when small" {
    try testing.expectEqual(Rect{ .col = 11, .row = 3, .cols = 60, .rows = 19 }, panelFor(80, 24).?);
    try testing.expectEqual(Rect{ .col = 5, .row = 2, .cols = 30, .rows = 6 }, panelFor(38, 9).?);
    try testing.expectEqual(@as(?Rect, null), panelFor(33, 24));
    try testing.expectEqual(@as(?Rect, null), panelFor(80, 8));
    try testing.expectEqual(@as(?Rect, null), panelFor(80, 1));
}
