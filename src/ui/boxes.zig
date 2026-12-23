//! Solid boxes drawn over the image: the leader menu (anchored at the
//! bottom of the image box) and the centered prompts. Every cell, border
//! and padding included, gets a non-default background, so with kitty
//! graphics a box covers the image through item 05's z-index rule (D7).
//!
//!   ┌──────────────────────────────┐
//!   │ Press Ctrl-C again to quit   │
//!   └──────────────────────────────┘
//!
//! Lines are drawn escaped (`text.writeEscaped`), since they can hold file
//! names and paths, and cut with `…` when they don't fit.

const std = @import("std");
const Rect = @import("../render/layout.zig").Rect;
const sgr = @import("../render/sgr.zig");
const text = @import("../term/text.zig");

pub const Anchor = enum { center, bottom };

/// Below this, `layout` gives up and the text belongs on the status line.
const min_cols = 20;
const min_rows = 3;

/// A border cell and a space of padding on each side.
const frame_cols = 4;
const frame_rows = 2;

/// Where a box for `lines` goes within `within`, clipped to it. Null when
/// `within` is narrower than `min_cols` or shorter than `min_rows`, or
/// there are no lines.
pub fn layout(lines: []const []const u8, anchor: Anchor, within: Rect) ?Rect {
    if (lines.len == 0 or within.cols < min_cols or within.rows < min_rows) return null;
    var widest: usize = 0;
    for (lines) |l| widest = @max(widest, text.escapedWidth(l, .{}));
    const cols: u32 = @intCast(@min(widest + frame_cols, within.cols));
    const rows: u32 = @intCast(@min(lines.len + frame_rows, within.rows));
    return .{
        .col = within.col + (within.cols - cols) / 2,
        .row = switch (anchor) {
            .center => within.row + (within.rows - rows) / 2,
            .bottom => within.row + within.rows - rows,
        },
        .cols = cols,
        .rows = rows,
    };
}

/// The box's colours: reverse video on basic-colour terminals, else
/// light grey on dark grey.
pub fn style(basic_color: bool) []const u8 {
    return if (basic_color) "\x1b[0;7m" else "\x1b[0;38;5;252;48;5;236m";
}

pub const LineSet = std.bit_set.Static(64);

/// Draws the box at `rect` (from `layout`): lines past the box are left
/// out and long ones cut. Ends with SGR reset.
pub fn draw(w: *std.Io.Writer, rect: Rect, lines: []const []const u8, basic_color: bool) !void {
    return drawDimmed(w, rect, lines, basic_color, .empty);
}

/// `draw`, with the lines in `faint` drawn faint (SGR 2), unless
/// `basic_color`, where they are plain.
pub fn drawDimmed(w: *std.Io.Writer, rect: Rect, lines: []const []const u8, basic_color: bool, faint: LineSet) !void {
    std.debug.assert(rect.cols >= frame_cols and rect.rows >= frame_rows);
    const inner = rect.cols - frame_cols;
    try w.writeAll(style(basic_color));
    for (0..rect.rows) |r| {
        try sgr.cup(w, rect.row + @as(u32, @intCast(r)), rect.col);
        if (r == 0 or r == rect.rows - 1) {
            try w.writeAll(if (r == 0) "┌" else "└");
            for (0..rect.cols - 2) |_| try w.writeAll("─");
            try w.writeAll(if (r == 0) "┐" else "┘");
            continue;
        }
        try w.writeAll("│ ");
        const i = r - 1;
        const l = if (i < lines.len) lines[i] else "";
        const dim = !basic_color and i < LineSet.bit_length and faint.isSet(i);
        if (dim) try w.writeAll(sgr.dim);
        var n = try text.writeEscaped(w, l, inner, .{});
        while (n < inner) : (n += 1) try w.writeByte(' ');
        if (dim) try w.writeAll(sgr.no_dim);
        try w.writeAll(" │");
    }
    try w.writeAll(sgr.reset);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const TestScreen = @import("../testing/TestScreen.zig");

const ctrl_c = [_][]const u8{"Press Ctrl-C again to quit"};
const image: Rect = .{ .col = 5, .row = 2, .cols = 60, .rows = 20 };

test "layout: centered and bottom-anchored" {
    try testing.expectEqual(Rect{ .col = 20, .row = 10, .cols = 30, .rows = 3 }, layout(&ctrl_c, .center, image).?);
    try testing.expectEqual(Rect{ .col = 20, .row = 19, .cols = 30, .rows = 3 }, layout(&ctrl_c, .bottom, image).?);
}

test "layout: clipped to the image box" {
    const small: Rect = .{ .col = 3, .row = 4, .cols = 22, .rows = 3 };
    const many = [_][]const u8{ "a", "b", "c", "d" };
    try testing.expectEqual(Rect{ .col = 3, .row = 4, .cols = 22, .rows = 3 }, layout(&ctrl_c, .center, small).?);
    try testing.expectEqual(Rect{ .col = 11, .row = 4, .cols = 5, .rows = 3 }, layout(&many, .center, small).?);
}

test "layout: skipped when the space is too small" {
    try testing.expectEqual(null, layout(&ctrl_c, .center, .{ .cols = 19, .rows = 10 }));
    try testing.expectEqual(null, layout(&ctrl_c, .center, .{ .cols = 80, .rows = 2 }));
    try testing.expectEqual(null, layout(&.{}, .center, image));
    // A box smaller than the minimum is fine when the space isn't.
    try testing.expect(layout(&.{"q  quit"}, .bottom, .{ .cols = 20, .rows = 3 }) != null);
}

fn drawOn(screen: *TestScreen, rect: Rect, lines: []const []const u8, basic: bool) !void {
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try draw(&w, rect, lines, basic);
    try screen.feed(w.buffered());
}

test "drawn solid, border and padding included" {
    for ([_]bool{ false, true }) |basic| {
        var screen: TestScreen = .init(70, 24);
        const lines = [_][]const u8{ "Quit?", "", "Enter to confirm, any other key cancels" };
        const rect = layout(&lines, .center, image).?;
        try drawOn(&screen, rect, &lines, basic);
        try screen.expectSolid(rect);
        // Nothing outside it.
        try testing.expect(!screen.at(rect.row - 1, rect.col).bg);
        try testing.expect(!screen.at(rect.row, rect.col + rect.cols).bg);
        try testing.expect(!screen.at(rect.row + rect.rows, rect.col).bg);

        var buf: [512]u8 = undefined;
        try testing.expectEqualStrings("┌─────────────────────────────────────────┐", screen.span(&buf, rect.row, rect.col, rect.cols));
        try testing.expectEqualStrings("│ Quit?                                   │", screen.span(&buf, rect.row + 1, rect.col, rect.cols));
        try testing.expectEqualStrings("│                                         │", screen.span(&buf, rect.row + 2, rect.col, rect.cols));
        try testing.expectEqualStrings("│ Enter to confirm, any other key cancels │", screen.span(&buf, rect.row + 3, rect.col, rect.cols));
        try testing.expectEqualStrings("└─────────────────────────────────────────┘", screen.span(&buf, rect.row + 4, rect.col, rect.cols));
    }
}

test "clipped: long lines cut, extra lines dropped, still solid" {
    var screen: TestScreen = .init(30, 10);
    const within: Rect = .{ .col = 2, .row = 2, .cols = 20, .rows = 4 };
    const lines = [_][]const u8{ "a line much longer than the box", "two", "three", "four" };
    const rect = layout(&lines, .center, within).?;
    try testing.expectEqual(Rect{ .col = 2, .row = 2, .cols = 20, .rows = 4 }, rect);
    try drawOn(&screen, rect, &lines, false);
    try screen.expectSolid(rect);
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings("│ a line much lon… │", screen.span(&buf, 3, rect.col, rect.cols));
    try testing.expectEqualStrings("│ two              │", screen.span(&buf, 4, rect.col, rect.cols));
    try testing.expectEqualStrings("└──────────────────┘", screen.span(&buf, 5, rect.col, rect.cols));
}

test "lines are escaped, and sized by their escaped width" {
    var screen: TestScreen = .init(40, 10);
    const lines = [_][]const u8{"Stop a\x1bb?"};
    const rect = layout(&lines, .center, .{ .cols = 40, .rows = 10 }).?;
    try testing.expectEqual(@as(u32, 10 + 4), rect.cols);
    try drawOn(&screen, rect, &lines, false);
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings("│ Stop a\\eb? │", screen.span(&buf, rect.row + 1, rect.col, rect.cols));
}

test "drawDimmed: the marked lines are faint, unless basic colour" {
    const lines = [_][]const u8{ "1  12-10 14:02", "2  empty" };
    const rect = layout(&lines, .bottom, image).?;
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var second: LineSet = .empty;
    second.set(1);
    try drawDimmed(&w, rect, &lines, false, second);
    const out = w.buffered();
    try testing.expect(std.mem.find(u8, out, "\x1b[2m2  empty") != null);
    try testing.expect(std.mem.find(u8, out, "\x1b[2m1") == null);
    w = .fixed(&buf);
    try drawDimmed(&w, rect, &lines, true, second);
    try testing.expect(std.mem.find(u8, w.buffered(), "\x1b[2m") == null);
}
