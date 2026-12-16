//! Draws the controls screen (item 11) as `browse/View` draws the browser:
//! the whole window, or a bordered panel over a loaded game, every row
//! written in full on each change.
//!
//!   `─ Controls ───────────────────────────────────────────────────────`
//!   ` config.lua doesn't require "controls": remaps here last only …   `  (a warning, when one applies)
//!   ` System   │ Controller 1 │ Controller 2 │                         `
//!   `──────────┼──────────────┴──────────────┴─────────────────────────`
//!   ` SNES     │ Up      e                                             `
//!   ` NES      │ Down    unbound                                       `
//!   ` Game Boy │ ...                                                   `
//!   ` CONTROLS  ?: help  Esc: back  Space: close     Zelda · paused    `
//!
//! The systems are a pane on the left under a `System` header that lines
//! up with the tabs, the selected one highlighted, and a divider. In the
//! system list the pane to its right is empty; opening a system fills it
//! with the system's controllers, and going back to the list empties it. "config.lua overrides controls.lua" shows under the warning
//! when it is true of the selected system. The binding prompt,
//! confirmations, errors and help are boxes over it; a box with no room
//! puts its text on the status line.
//!
//! Key labels go through `text.writeEscaped` (a config can name any
//! character). Pure output: it writes bytes for the caller to send in one
//! write; the only state it touches is the help's scroll and page size.

const std = @import("std");
const Writer = std.Io.Writer;
const sgr = @import("../render/sgr.zig");
const Rect = @import("../render/layout.zig").Rect;
const text = @import("../play/text.zig");
const boxes = @import("../play/boxes.zig");
const statusline = @import("../play/statusline.zig");
const Modes = @import("../play/Modes.zig");
const BrowseView = @import("../browse/View.zig");
const Geom = BrowseView.Geom;
const Line = BrowseView.Line;
const ConfigFile = @import("../config/Config.zig");
const map = @import("map.zig");
const Screen = @import("Screen.zig");

const View = @This();

pub const Config = struct {
    /// The window, in cells.
    cols: u32,
    rows: u32,
    /// Reverse video for boxes and the status line.
    basic_color: bool = false,
    /// The status line's flag (`LEGACY`, `GAME MODE DISABLED`), from `Modes`.
    flag: Modes.Flag = .none,
    /// `status_line.browser`.
    layout: statusline.Layout = statusline.browser_layout,
    /// `status_line.icons`, resolved.
    icons: statusline.Icons = .ascii,
    /// Over a loaded game: the panel, border included (`browse/View.panelFor`).
    /// Null: the whole window.
    panel: ?Rect = null,
    /// The loaded game's name, for the status line (`Zelda · paused`);
    /// empty when none is loaded. Not owned.
    game: []const u8 = "",
};

pub const title = "Controls";
/// The systems pane's header, beside the tabs.
pub const system_header = "System";
pub const unbound_text = "unbound";

/// Columns of the systems pane (` Game Boy `), and of a view row's button
/// label.
const systems_cols = 10;
const button_cols = 8;

cfg: Config,
help_buf: [BrowseView.help_buf_len]u8 = undefined,
help_lines: [BrowseView.max_help_lines][]const u8 = undefined,
/// A box's lines that didn't fit, copied for the status line.
overflow_buf: [1024]u8 = undefined,
overflow_lines: [4][]const u8 = undefined,
overflow_len: usize = 0,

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
    return v.cfg.rows < BrowseView.min_rows or v.cfg.cols == 0;
}

fn geom(v: *const View) Geom {
    if (v.cfg.panel) |p| return .{ .framed = true, .outer = p };
    return .{ .framed = false, .outer = .{ .col = 1, .row = 1, .cols = v.cfg.cols, .rows = v.cfg.rows -| 1 } };
}

/// Writes the whole window (or panel and status line) for `s`.
pub fn draw(v: *View, w: *Writer, s: *Screen) Writer.Error!void {
    if (v.tooSmall()) {
        try w.writeAll(sgr.reset ++ "\x1b[2J");
        if (v.cfg.rows > 0 and v.cfg.cols > 0) {
            try sgr.cup(w, 1, 1);
            _ = try text.writeEscaped(w, BrowseView.too_small_text, v.cfg.cols, .{});
        }
        return;
    }
    const g = v.geom();
    try drawHeader(w, g);
    try drawBody(w, g, s);
    if (g.framed) {
        try sgr.cup(w, g.outer.row + g.outer.rows - 1, g.outer.col);
        try w.writeAll(sgr.reset ++ "└");
        for (0..g.inner()) |_| try w.writeAll("─");
        try w.writeAll("┘");
    }
    const overflow = try v.drawOverlay(w, s);
    try v.drawStatus(w, s, overflow);
}

// ---- Header and body ---------------------------------------------------

/// `─ Controls ───…`: a rule with the title, setting it apart from the
/// `System` header below; the panel's top border, corners and all, over a
/// game.
fn drawHeader(w: *Writer, g: Geom) Writer.Error!void {
    var l: Line = if (g.framed) blk: {
        try sgr.cup(w, g.outer.row, g.outer.col);
        try w.writeAll(sgr.reset ++ "┌");
        break :blk .{ .w = w, .cols = g.inner() };
    } else try .begin(w, g.outer.row, g.outer.cols);
    l.pad = "─";
    try l.plain("─ " ++ title ++ " ");
    try l.end();
    if (g.framed) try w.writeAll("┐");
}

/// The rows below the header: the warning and the override note, then the
/// systems pane and, in a system, its controller pane.
fn drawBody(w: *Writer, g: Geom, s: *Screen) Writer.Error!void {
    const total = g.bodyRows();
    var row = g.firstRow();
    const last = row + total; // exclusive
    var notes: [2][]const u8 = undefined;
    var n_notes: usize = 0;
    if (s.warning()) |t| {
        notes[n_notes] = t;
        n_notes += 1;
    }
    if (s.store.overridden(s.system)) {
        notes[n_notes] = Screen.overridden_text;
        n_notes += 1;
    }
    for (notes[0..n_notes]) |t| {
        if (row >= last) return;
        var l: Line = try .body(w, g, row);
        try l.plain(" ");
        try l.plain(t);
        try l.end();
        row += 1;
    }
    // Below the headers (`System` and the tabs) and their rule.
    const list_rows = (last -| row) -| 2;
    const systems = std.enums.values(map.System);
    const sys_scroll = scrollFor(@backingInt(s.system), list_rows);
    const btn_scroll = scrollFor(s.row, list_rows);
    var i: usize = 0;
    while (row < last) : ({
        row += 1;
        i += 1;
    }) {
        var l: Line = try .body(w, g, row);
        switch (i) {
            0 => try l.plain(" " ++ system_header),
            1 => {
                l.pad = "─";
                try l.padTo(systems_cols);
                l.pad = " ";
            },
            else => {
                const at = sys_scroll + i - 2;
                if (at < systems.len) try systemCell(&l, s, systems[at]);
            },
        }
        try l.padTo(systems_cols);
        // The divider stays in the list, with the controller pane empty.
        if (s.layer == .view) switch (i) {
            0 => try tabsRow(&l, s),
            1 => try ruleRow(&l, s),
            else => {
                try l.plain("│");
                const b = btn_scroll + i - 2;
                const buttons = s.system.buttons();
                if (b < buttons.len) try buttonRow(&l, s, buttons[b], b == s.row);
            },
        } else try l.plain(if (i == 1) "┤" else "│");
        try l.end();
    }
}

/// The first item shown so that item `sel` is within `rows` rows.
fn scrollFor(sel: usize, rows: u32) usize {
    if (rows == 0) return sel;
    return if (sel >= rows) sel + 1 - rows else 0;
}

/// ` SNES     `, in reverse video across the pane when selected.
fn systemCell(l: *Line, s: *const Screen, sys: map.System) Writer.Error!void {
    const sel = sys == s.system;
    if (sel) try l.w.writeAll("\x1b[7m");
    try l.plain(" ");
    try l.plain(Screen.systemLabel(sys));
    try l.padTo(systems_cols);
    if (sel) try l.w.writeAll("\x1b[27m");
}

/// How wide each tab's label is: ` Controller 1 ` when every tab fits so
/// beside the systems pane, else ` 1 `.
fn tabCells(l: *const Line, s: *const Screen) usize {
    const n = s.mapping().len;
    const room = l.cols -| (systems_cols + 1);
    const long = " Controller 1 ".len + 1;
    return if (n * long <= room) long - 1 else 3;
}

fn tabLabel(buf: []u8, cells: usize, i: usize) []const u8 {
    return if (cells == 3)
        std.fmt.bufPrint(buf, " {d} ", .{i + 1}) catch unreachable
    else
        std.fmt.bufPrint(buf, " Controller {d} ", .{i + 1}) catch unreachable;
}

/// `│ Controller 1 │ Controller 2 │`, the current controller in reverse
/// video.
fn tabsRow(l: *Line, s: *const Screen) Writer.Error!void {
    const cells = tabCells(l, s);
    try l.plain("│");
    for (0..s.mapping().len) |i| {
        var buf: [16]u8 = undefined;
        if (i == s.tab) try l.w.writeAll("\x1b[7m");
        try l.plain(tabLabel(&buf, cells, i));
        if (i == s.tab) try l.w.writeAll("\x1b[27m");
        try l.plain("│");
    }
}

/// `┼──────────────┴──────────────┴────…`: the line under the tabs, to the
/// pane's edge, continuing the one under `System`.
fn ruleRow(l: *Line, s: *const Screen) Writer.Error!void {
    const cells = tabCells(l, s);
    try l.plain("┼");
    for (0..s.mapping().len) |_| {
        for (0..cells) |_| try l.plain("─");
        try l.plain("┴");
    }
    l.pad = "─";
}

/// ` A       l`, or a dimmed `unbound`; the selected row in reverse video to
/// the pane's edge.
fn buttonRow(l: *Line, s: *const Screen, b: map.Button, selected: bool) Writer.Error!void {
    const base = l.at;
    if (selected) try l.w.writeAll("\x1b[7m");
    try l.plain(" ");
    try l.plain(Screen.buttonLabel(b));
    try l.padTo(base + 1 + button_cols);
    if (s.mapping().get(.{ .port = s.tab, .button = b })) |k| {
        var buf: [32]u8 = undefined;
        var kw: Writer = .fixed(&buf);
        Screen.writeKey(k, &kw) catch unreachable; // labels are short
        try l.escaped(kw.buffered(), l.cols, false);
    } else {
        try l.w.writeAll("\x1b[2m");
        try l.plain(unbound_text);
        try l.w.writeAll("\x1b[22m");
    }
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
fn drawOverlay(v: *View, w: *Writer, s: *Screen) Writer.Error![]const []const u8 {
    const area = v.boxArea();
    const o = s.overlay orelse return &.{};
    var buf: [512]u8 = undefined;
    var lines_buf: [2][]const u8 = undefined;
    const lines: []const []const u8 = switch (o) {
        .help => {
            s.setPageRows(area.rows -| 3);
            const all = BrowseView.helpText(&Screen.help_sections, s.config.leader, &v.help_buf, &v.help_lines);
            return BrowseView.drawScrolled(w, all, area, s, v.cfg.basic_color);
        },
        .err => s.errLines(),
        .prompt => blk: {
            var bw: Writer = .fixed(&buf);
            s.writePrompt(&bw) catch {}; // cut short, still shown
            lines_buf[0] = bw.buffered();
            if (s.message()) |m| {
                lines_buf[1] = m;
                break :blk lines_buf[0..2];
            }
            break :blk lines_buf[0..1];
        },
        .confirm => blk: {
            var bw: Writer = .fixed(&buf);
            s.writeConfirm(&bw) catch {};
            lines_buf = .{ bw.buffered(), Modes.confirm_hint };
            break :blk &lines_buf;
        },
    };
    const r = boxes.layout(lines, .center, area) orelse {
        // The lines point into this frame: copy them for the status line.
        v.overflow_len = 0;
        var ow: Writer = .fixed(&v.overflow_buf);
        for (lines, 0..) |line, i| {
            if (i == v.overflow_lines.len) break;
            const start = ow.end;
            ow.writeAll(line) catch {};
            v.overflow_lines[i] = ow.buffered()[start..];
            v.overflow_len = i + 1;
        }
        return v.overflow_lines[0..v.overflow_len];
    };
    try boxes.draw(w, r, lines, v.cfg.basic_color);
    return &.{};
}

fn drawStatus(v: *View, w: *Writer, s: *const Screen, overflow: []const []const u8) Writer.Error!void {
    var game_buf: [512]u8 = undefined;
    const game: []const u8 = if (v.cfg.game.len > 0)
        std.fmt.bufPrint(&game_buf, "{s} · paused", .{v.cfg.game}) catch v.cfg.game
    else
        "";
    var notice: [1][]const u8 = undefined;
    const in_prompt = if (s.overlay) |o| o == .prompt else false;
    const message: []const []const u8 = if (overflow.len > 0) overflow else if (!in_prompt and s.message() != null) blk: {
        notice[0] = s.message().?;
        break :blk &notice;
    } else &.{};
    var buf: [statusline.max_len]u8 = undefined;
    const row = statusline.format(&buf, .{
        .mode = .controls,
        .flag = v.cfg.flag,
        .leader = s.config.leader,
        .message = message,
        .game = game,
        .icons = v.cfg.icons,
    }, v.cfg.layout, v.cfg.cols);
    try statusline.draw(w, v.cfg.rows, row, v.cfg.basic_color);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const keys = @import("../term/keys.zig");
const Store = @import("Store.zig");
const TestScreen = @import("../testing/TestScreen.zig");

const Harness = struct {
    cfg: ConfigFile = .{},
    store: Store = undefined,
    screen: Screen = undefined,
    view: View = undefined,
    out: Screen.Effects = .{},
    term: TestScreen = undefined,
    bytes: std.Io.Writer.Allocating = undefined,
    line_buf: [1024]u8 = undefined,

    /// Heap-allocated: the screen points into it.
    fn create(cols: u32, rows: u32) !*Harness {
        const h = try testing.allocator.create(Harness);
        h.* = .{};
        h.store = .init(&h.cfg, "/nonexistent/controls.lua");
        h.store.required = true;
        h.screen = .init(.{}, &h.store);
        h.view = .init(.{ .cols = cols, .rows = rows });
        h.term = .init(cols, rows);
        h.bytes = .init(testing.allocator);
        return h;
    }

    fn destroy(h: *Harness) void {
        h.bytes.deinit();
        testing.allocator.destroy(h);
    }

    fn press(h: *Harness, e: keys.Event) void {
        h.out.clear();
        h.screen.handle(.{ .key = e }, &h.out);
    }

    fn char(h: *Harness, c: u21) void {
        const e: keys.Event = if (c >= 'A' and c <= 'Z')
            .{ .key = .{ .char = keys.lower(c) }, .shifted = c, .mods = .{ .shift = true } }
        else
            keys.Event.char(c);
        h.press(e);
    }

    fn named(h: *Harness, n: keys.Named) void {
        h.press(keys.Event.named(n));
    }

    fn openAt(h: *Harness, at: ?map.System) void {
        h.out.clear();
        h.screen.open(at, &h.out);
    }

    fn render(h: *Harness) !void {
        h.bytes.clearRetainingCapacity();
        try h.view.draw(&h.bytes.writer, &h.screen);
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

    /// The first row holding `needle`.
    fn rowOf(h: *Harness, needle: []const u8) ?u32 {
        for (1..h.term.rows + 1) |r| if (h.lineHas(@intCast(r), needle)) return @intCast(r);
        return null;
    }

    /// The whole row, inside a panel's border when there is one, is
    /// reverse video.
    fn rowSelected(h: *const Harness, row: u32, from: u32, to: u32) bool {
        for (from..to + 1) |c| if (!h.term.at(row, @intCast(c)).bg) return false;
        return true;
    }
};

/// `─ Controls ───…` to the window's edge.
fn isTitleRule(line: []const u8) bool {
    const head = "─ " ++ title ++ " ";
    if (!std.mem.startsWith(u8, line, head)) return false;
    const rest = line[head.len..];
    if (rest.len == 0 or rest.len % "─".len != 0) return false;
    var i: usize = 0;
    while (i < rest.len) : (i += "─".len) if (!std.mem.eql(u8, rest[i..][0.."─".len], "─")) return false;
    return true;
}

test "system list: a pane of system names, the selection; the status line" {
    var h = try Harness.create(80, 10);
    defer h.destroy();
    h.openAt(null);
    try h.render();
    try testing.expect(isTitleRule(h.line(1)));
    try testing.expectEqualStrings(" System   │", h.trimmed(2));
    try testing.expectEqualStrings("──────────┤", h.trimmed(3));
    try testing.expectEqualStrings(" SNES     │", h.trimmed(4));
    try testing.expectEqualStrings(" NES      │", h.trimmed(5));
    try testing.expectEqualStrings(" Game Boy │", h.trimmed(6));
    try testing.expectEqualStrings(" RetroPad │", h.trimmed(7));
    try testing.expectEqualStrings("          │", h.trimmed(8));
    // The highlight spans the pane only; the divider stays, the pane beside
    // it empty.
    try testing.expect(h.rowSelected(4, 1, 10));
    try testing.expect(!h.term.at(4, 11).bg);
    try testing.expect(!h.rowSelected(5, 1, 10));
    try testing.expect(std.mem.startsWith(u8, h.line(10), " CONTROLS  ?: help  Esc: back  Space: close"));

    h.char('j');
    h.char('j');
    try h.render();
    try testing.expect(h.rowSelected(6, 1, 10));
    try testing.expect(!h.rowSelected(4, 1, 10));

    // config.lua overriding controls.lua is noted for the selected system.
    const gb = h.store.systems.getPtr(.gb);
    gb.source = .config;
    gb.config_sets = true;
    gb.saved = map.System.gb.defaults();
    try h.render();
    try testing.expectEqualStrings(" " ++ Screen.overridden_text, h.trimmed(2));
    try testing.expectEqualStrings(" System   │", h.trimmed(3));
    h.char('k');
    try h.render();
    try testing.expectEqualStrings(" System   │", h.trimmed(2));
}

test "system view: the systems pane stays, a divider, tabs, button rows, the selection" {
    var h = try Harness.create(50, 16);
    defer h.destroy();
    h.openAt(.nes);
    try h.render();
    try testing.expect(isTitleRule(h.line(1)));
    try testing.expectEqualStrings(" System   │ Controller 1 │ Controller 2 │", h.trimmed(2));
    try testing.expectEqualStrings("──────────┼──────────────┴──────────────┴─────────", h.trimmed(3));
    try testing.expectEqualStrings(" SNES     │ Up      e", h.trimmed(4));
    try testing.expectEqualStrings(" NES      │ Down    d", h.trimmed(5));
    try testing.expectEqualStrings(" Game Boy │ Left    s", h.trimmed(6));
    try testing.expectEqualStrings(" RetroPad │ Right   f", h.trimmed(7));
    try testing.expectEqualStrings("          │ Select  g", h.trimmed(11));
    try testing.expectEqualStrings("          │", h.trimmed(12));
    // The system stays highlighted; the current tab and button row too.
    try testing.expect(h.rowSelected(5, 1, 10));
    try testing.expect(!h.term.at(5, 11).bg);
    try testing.expect(h.term.at(2, 13).bg and !h.term.at(2, 28).bg);
    try testing.expect(h.rowSelected(4, 12, 50));
    try testing.expect(!h.term.at(4, 11).bg);

    // Controller 2: every row unbound, dimmed.
    h.char('L');
    h.char('j');
    try h.render();
    try testing.expect(h.term.at(2, 28).bg and !h.term.at(2, 13).bg);
    try testing.expectEqualStrings(" NES      │ Down    unbound", h.trimmed(5));
    try testing.expect(h.term.at(5, 21).dim and !h.term.at(5, 13).dim);
    try testing.expect(h.rowSelected(5, 12, 50));
    try testing.expect(!h.rowSelected(4, 12, 50));

    // A named key and an unbound row on controller 1.
    h.char('H');
    h.named(.enter);
    h.named(.up);
    h.char('j');
    h.named(.backspace);
    try h.render();
    try testing.expectEqualStrings(" NES      │ Down    ↑", h.trimmed(5));
    try testing.expectEqualStrings(" Game Boy │ Left    unbound", h.trimmed(6));

    // Back to the list: the controller pane closes.
    h.char('h');
    try h.render();
    try testing.expectEqualStrings(" System   │", h.trimmed(2));
    try testing.expectEqualStrings("──────────┤", h.trimmed(3));
    try testing.expectEqualStrings(" NES      │", h.trimmed(5));
    try testing.expectEqualStrings(" RetroPad │", h.trimmed(7));
    try testing.expectEqualStrings("          │", h.trimmed(8));
    try testing.expect(h.rowSelected(5, 1, 10));
}

test "system view: short tab labels when the long ones don't fit" {
    var h = try Harness.create(40, 16);
    defer h.destroy();
    h.openAt(.snes);
    h.char('a');
    try h.render();
    try testing.expectEqualStrings(" System   │ 1 │ 2 │ 3 │", h.trimmed(2));
    try testing.expectEqualStrings("──────────┼───┴───┴───┴─────────────────", h.trimmed(3));
}

test "system view scrolls to keep the selected row in view" {
    var h = try Harness.create(40, 9); // 7 body rows: tabs, rule and 5 buttons
    defer h.destroy();
    h.openAt(.snes);
    for (0..11) |_| h.char('j');
    try h.render();
    try testing.expectEqualStrings(" System   │ 1 │ 2 │", h.trimmed(2));
    try testing.expectEqualStrings("          │ Select  g", h.trimmed(8));
    try testing.expect(h.rowSelected(8, 12, 40));
    try testing.expectEqualStrings(" SNES     │ Y       j", h.trimmed(4));
}

test "the prompt box: the question, a refusal under it, and the move question" {
    var h = try Harness.create(80, 16);
    defer h.destroy();
    h.openAt(.snes);
    h.named(.enter);
    try h.render();
    try testing.expect(h.rowOf("Press a key for controller 1 Up · Esc cancels") != null);

    h.char(' ');
    try h.render();
    const refusal = h.rowOf("Space can't be bound: it is the leader").?;
    try testing.expect(h.lineHas(refusal - 1, "Press a key for controller 1 Up"));
    // The refusal is in the box, not the status line.
    try testing.expect(!h.lineHas(16, "can't be bound"));

    h.char('k');
    try h.render();
    try testing.expect(h.rowOf("\"k\" is controller 1 B. Enter: move it here · Esc: cancel") != null);
}

test "confirmation, error and help boxes; a message on the status line" {
    var h = try Harness.create(80, 14);
    defer h.destroy();
    h.openAt(.snes);
    h.char('R');
    try h.render();
    const q = h.rowOf("Reset SNES to the built-in controls, taking it out of controls.lua?").?;
    try testing.expect(h.lineHas(q + 1, Modes.confirm_hint));
    h.named(.enter);
    try h.render();
    try testing.expect(h.lineHas(14, "SNES: back to the built-in controls"));

    h.out.clear();
    h.screen.showError(&.{ "could not save controls.lua: AccessDenied", "kept until temui quits" }, &h.out);
    try h.render();
    const e = h.rowOf("could not save controls.lua: AccessDenied").?;
    try testing.expect(h.lineHas(e + 1, "kept until temui quits"));
    h.char('x');

    // Help scrolls in the box.
    h.char('?');
    try h.render();
    try testing.expect(h.lineHas(2, "Systems"));
    try testing.expect(h.lineHas(12, BrowseView.more_below));
    h.char('G');
    try h.render();
    try testing.expect(h.lineHas(2, BrowseView.more_above));
    try testing.expect(h.lineHas(12, "close help"));
    h.named(.escape);
    try h.render();
    try testing.expect(!h.lineHas(2, "Systems"));
}

test "warnings: not saved, not required, and the override note in the view" {
    var h = try Harness.create(100, 18);
    defer h.destroy();
    h.store.path = null;
    h.openAt(null);
    try h.render();
    try testing.expectEqualStrings(" " ++ Screen.not_saved_text, h.trimmed(2));
    try testing.expectEqualStrings(" System   │", h.trimmed(3));

    h.store.path = "/x/controls.lua";
    h.store.required = false;
    try h.render();
    try testing.expectEqualStrings(" " ++ Screen.not_required_text, h.trimmed(2));

    h.store.required = true;
    const s = h.store.systems.getPtr(.snes);
    s.config_sets = true;
    s.saved = map.System.snes.defaults();
    h.named(.enter);
    try h.render();
    try testing.expectEqualStrings(" " ++ Screen.overridden_text, h.trimmed(2));
    try testing.expect(std.mem.endsWith(u8, h.trimmed(3), "│ Controller 1 │ Controller 2 │"));
}

test "too small, a box with no room on the status line, and a panel over a game" {
    var s = try Harness.create(30, 2);
    defer s.destroy();
    s.openAt(null);
    try s.render();
    try testing.expectEqualStrings(BrowseView.too_small_text, s.trimmed(1));

    var n = try Harness.create(18, 8);
    defer n.destroy();
    n.openAt(.snes);
    n.char('R');
    try n.render();
    try testing.expectEqualStrings(" CONTROLS  Reset S", n.line(8));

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
    h.openAt(.nes);
    try h.render();
    try testing.expectEqualStrings(&hashes, h.line(1));
    try testing.expectEqualStrings(&hashes, h.line(p.row + p.rows));
    try testing.expect(std.mem.startsWith(u8, h.line(p.row), hashes[0..10] ++ "┌─ Controls ──"));
    try testing.expect(std.mem.endsWith(u8, h.line(p.row), "──┐" ++ hashes[0..10]));
    try testing.expect(std.mem.startsWith(u8, h.line(p.row + 1), hashes[0..10] ++ "│ System   │ Controller 1 │ Controller 2 │ "));
    try testing.expect(std.mem.endsWith(u8, h.line(p.row + 1), "│" ++ hashes[0..10]));
    try testing.expect(std.mem.startsWith(u8, h.line(p.row + 2), hashes[0..10] ++ "│──────────┼──────────────┴"));
    try testing.expect(std.mem.endsWith(u8, h.line(p.row + 2), "─│" ++ hashes[0..10]));
    try testing.expect(std.mem.startsWith(u8, h.line(p.row + 3), hashes[0..10] ++ "│ SNES     │ Up      e"));
    try testing.expect(h.rowSelected(p.row + 3, p.col + 12, p.col + p.cols - 2));
    try testing.expect(h.rowSelected(p.row + 4, p.col + 1, p.col + 10));
    try testing.expect(std.mem.startsWith(u8, h.line(p.row + p.rows - 1), hashes[0..10] ++ "└──"));
    try testing.expect(h.lineHas(24, "Zel\\eda · paused"));
    // Boxes stay inside the panel.
    h.char('?');
    try h.render();
    try testing.expectEqualStrings(&hashes, h.line(p.row + p.rows));
    try testing.expectEqualStrings(&hashes, h.line(p.row - 1));
}
