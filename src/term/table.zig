//! A table as plain text, for `core list` and `ls`: columns as wide as their
//! widest cell, two spaces apart.

const std = @import("std");
const Writer = std.Io.Writer;
const text = @import("text.zig");

pub const Cell = struct {
    s: []const u8,
    /// How wide `s` shows.
    cells: usize,

    pub fn ascii(s: []const u8) Cell {
        return .{ .s = s, .cells = s.len };
    }

    /// `s`, which may hold anything, made fit to print and cut to
    /// `max_cells`. Null when nothing is left.
    pub fn clean(arena: std.mem.Allocator, s: []const u8, max_cells: usize) error{OutOfMemory}!?Cell {
        var w: Writer.Allocating = .init(arena);
        const cells = text.writeClean(&w.writer, s, max_cells) catch return error.OutOfMemory;
        return if (cells > 0) .{ .s = w.written(), .cells = cells } else null;
    }
};

pub fn write(w: *Writer, comptime columns: usize, rows: []const [columns]Cell) Writer.Error!void {
    var widths: [columns]usize = @splat(0);
    for (rows) |r| for (r, &widths) |c, *width| {
        width.* = @max(width.*, c.cells);
    };
    for (rows) |r| {
        for (r, 0..) |c, i| {
            try w.writeAll(c.s);
            if (i + 1 < r.len) try w.splatByteAll(' ', widths[i] - c.cells + 2);
        }
        try w.writeByte('\n');
    }
}

test "columns line up by what shows, not by bytes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try write(&w, 2, &.{
        .{ .ascii("name"), .ascii("n") },
        .{ (try Cell.clean(arena.allocator(), "é\x1b", 32)).?, .ascii("1") },
        .{ .ascii("longer"), .ascii("22") },
    });
    var lines = std.mem.splitScalar(u8, w.buffered(), '\n');
    try std.testing.expectEqualStrings("name    n", lines.next().?);
    const second = lines.next().?;
    try std.testing.expectEqual(9, text.width(second));
    try std.testing.expectEqual(null, std.mem.findScalar(u8, second, 0x1b));
    try std.testing.expectEqualStrings("longer  22", lines.next().?);
    try std.testing.expectEqual(null, try Cell.clean(arena.allocator(), "", 32));
}
