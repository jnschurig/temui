const std = @import("std");

const ListCursor = @This();

sel: usize = 0,
scroll: usize = 0,
rows: usize = 1,

pub fn reset(c: *ListCursor) void {
    c.sel = 0;
    c.scroll = 0;
}

pub fn setRows(c: *ListCursor, rows: usize, n: usize) void {
    c.rows = @max(rows, 1);
    c.clamp(n);
}

pub fn clamp(c: *ListCursor, n: usize) void {
    if (n == 0) return c.reset();
    c.sel = @min(c.sel, n - 1);
    if (c.sel < c.scroll) c.scroll = c.sel;
    if (c.sel >= c.scroll + c.rows) c.scroll = c.sel + 1 - c.rows;
    c.scroll = @min(c.scroll, n -| c.rows);
}

pub fn moveBy(c: *ListCursor, n: usize, delta: isize) bool {
    if (n == 0) return false;
    const target: isize = @as(isize, @intCast(c.sel)) + delta;
    return c.moveTo(n, @intCast(std.math.clamp(target, 0, @as(isize, @intCast(n - 1)))));
}

pub fn moveTo(c: *ListCursor, n: usize, i: usize) bool {
    if (n == 0 or i == c.sel) return false;
    c.sel = i;
    c.clamp(n);
    return true;
}

pub fn keep(c: *ListCursor, visible: []const usize, entry: ?usize) void {
    c.sel = if (entry) |e| std.mem.findScalar(usize, visible, e) orelse 0 else 0;
    c.clamp(visible.len);
}

const testing = std.testing;

test "moving stops at the ends and keeps the selection on screen" {
    var c: ListCursor = .{ .rows = 3 };
    try testing.expect(!c.moveBy(10, -1));
    try testing.expect(c.moveBy(10, 4));
    try testing.expectEqual(4, c.sel);
    try testing.expectEqual(2, c.scroll);
    try testing.expect(c.moveBy(10, 100));
    try testing.expectEqual(9, c.sel);
    try testing.expectEqual(7, c.scroll);
    try testing.expect(!c.moveTo(10, 9));
    try testing.expect(c.moveTo(10, 0));
    try testing.expectEqual(0, c.scroll);
    try testing.expect(!c.moveBy(0, 1));
}

test "clamp leaves no empty rows below the last; keep falls back to the first" {
    var c: ListCursor = .{ .sel = 8, .scroll = 6, .rows = 3 };
    c.setRows(5, 10);
    try testing.expectEqual(5, c.scroll);
    c.keep(&.{ 1, 4, 7 }, 7);
    try testing.expectEqual(2, c.sel);
    try testing.expectEqual(0, c.scroll);
    c.keep(&.{ 1, 4 }, 7);
    try testing.expectEqual(0, c.sel);
    c.keep(&.{}, null);
    try testing.expectEqual(0, c.sel);
}
