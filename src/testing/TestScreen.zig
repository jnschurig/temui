//! Test-only: a tiny terminal model that replays the bytes the viewer and
//! boxes write. It knows CUP, SGR (whether the background is non-default,
//! and dim), ECH and `CSI 2 J`. A wide character takes two cells (the
//! second holds `wide_tail`), and a combining mark joins the cell before.
//! Other sequences (private modes, kitty graphics) are skipped.

const std = @import("std");
const text = @import("../term/text.zig");
const Rect = @import("../render/layout.zig").Rect;
const TestScreen = @This();

/// The second cell of a wide character; `line` leaves it out.
pub const wide_tail: u21 = 0;

pub const Cell = struct {
    cp: u21 = ' ',
    /// A non-default background (a colour or reverse video).
    bg: bool = false,
    dim: bool = false,
};

pub const max_cells = 200 * 60;

cols: u32,
rows: u32,
cells: [max_cells]Cell = @splat(.{}),
row: u32 = 1,
col: u32 = 1,
bg_set: bool = false,
reverse: bool = false,
dim: bool = false,

pub fn init(cols: u32, rows: u32) TestScreen {
    std.debug.assert(cols * rows <= max_cells);
    return .{ .cols = cols, .rows = rows };
}

/// The cell at 1-based `row`, `col`.
pub fn at(s: *const TestScreen, row: u32, col: u32) Cell {
    return s.cells[(row - 1) * s.cols + (col - 1)];
}

fn put(s: *TestScreen, cp: u21, bg: bool) void {
    if (s.row >= 1 and s.row <= s.rows and s.col >= 1 and s.col <= s.cols)
        s.cells[(s.row - 1) * s.cols + (s.col - 1)] = .{ .cp = cp, .bg = bg, .dim = s.dim };
    s.col += 1;
}

/// A character as it lands on screen: wide ones take two cells, and
/// combining marks none.
fn putChar(s: *TestScreen, cp: u21, bg: bool) void {
    switch (text.displayWidth(cp)) {
        0 => {},
        2 => {
            s.put(cp, bg);
            s.put(wide_tail, bg);
        },
        else => s.put(cp, bg),
    }
}

pub fn feed(s: *TestScreen, bytes: []const u8) !void {
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] == 0x1b) {
            if (i + 1 >= bytes.len) return error.TruncatedEscape;
            if (bytes[i + 1] == '_') {
                // APC (kitty graphics), up to ST.
                const st = std.mem.findPos(u8, bytes, i + 2, "\x1b\\") orelse return error.TruncatedEscape;
                i = st + 2;
                continue;
            }
            if (bytes[i + 1] != '[') return error.UnknownEscape;
            var j = i + 2;
            while (j < bytes.len and (bytes[j] < 0x40 or bytes[j] > 0x7e)) j += 1;
            if (j >= bytes.len) return error.TruncatedEscape;
            try s.csi(bytes[i + 2 .. j], bytes[j]);
            i = j + 1;
            continue;
        }
        const n = try std.unicode.utf8ByteSequenceLength(bytes[i]);
        const cp = text.decodeCodePoint(bytes[i .. i + n]) orelse return error.InvalidUtf8;
        s.putChar(cp, s.bg_set or s.reverse);
        i += n;
    }
}

fn csi(s: *TestScreen, params: []const u8, final: u8) !void {
    if (params.len > 0 and (params[0] < '0' or params[0] > ';')) return; // private
    var nums: [16]u32 = undefined;
    var n: usize = 0;
    var it = std.mem.splitAny(u8, params, ";:");
    while (it.next()) |p| : (n += 1) {
        if (n == nums.len) return error.TooManyParams;
        nums[n] = if (p.len == 0) 0 else try std.fmt.parseInt(u32, p, 10);
    }
    switch (final) {
        'H' => {
            s.row = if (n > 0 and nums[0] > 0) nums[0] else 1;
            s.col = if (n > 1 and nums[1] > 0) nums[1] else 1;
        },
        'X' => {
            const count = if (n > 0 and nums[0] > 0) nums[0] else 1;
            const c0 = s.col;
            for (0..count) |_| s.put(' ', s.bg_set);
            s.col = c0;
        },
        'J' => if (n > 0 and nums[0] == 2) {
            s.cells = @splat(.{});
        },
        'm' => {
            if (n == 0) n = 1;
            var k: usize = 0;
            while (k < n) : (k += 1) switch (nums[k]) {
                0 => {
                    s.bg_set = false;
                    s.reverse = false;
                    s.dim = false;
                },
                2 => s.dim = true,
                22 => s.dim = false,
                7 => s.reverse = true,
                27 => s.reverse = false,
                49 => s.bg_set = false,
                38, 48 => {
                    if (nums[k] == 48) s.bg_set = true;
                    if (k + 1 < n and nums[k + 1] == 5) k += 2 else if (k + 1 < n and nums[k + 1] == 2) k += 4;
                },
                else => {},
            };
        },
        else => {},
    }
}

/// Row `row` as text, trailing spaces kept.
pub fn line(s: *const TestScreen, buf: []u8, row: u32) []const u8 {
    return s.span(buf, row, 1, s.cols);
}

/// Columns `col` to `col + cols - 1` of row `row` as text.
pub fn span(s: *const TestScreen, buf: []u8, row: u32, col: u32, cols: u32) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    for (col..col + cols) |c| {
        const cp = s.at(row, @intCast(c)).cp;
        if (cp == wide_tail) continue;
        var tmp: [4]u8 = undefined;
        const k = std.unicode.utf8Encode(cp, &tmp) catch unreachable;
        w.writeAll(tmp[0..k]) catch break;
    }
    return w.buffered();
}

/// Fails unless every cell of `rect` has a non-default background.
pub fn expectSolid(s: *const TestScreen, rect: Rect) !void {
    for (rect.row..rect.row + rect.rows) |r| for (rect.col..rect.col + rect.cols) |c| {
        if (!s.at(@intCast(r), @intCast(c)).bg) {
            std.debug.print("cell {d},{d} has the default background\n", .{ r, c });
            return error.TestUnexpectedResult;
        }
    };
}

/// Fails unless `got` agrees with `want` on every cell of the top
/// `cols`×`rows`.
pub fn expectSame(want: *const TestScreen, got: *const TestScreen, cols: u32, rows: u32) !void {
    for (1..rows + 1) |r| for (1..cols + 1) |c| {
        const a = want.at(@intCast(r), @intCast(c));
        const b = got.at(@intCast(r), @intCast(c));
        if (a.cp != b.cp or a.bg != b.bg) {
            std.debug.print("cell {d},{d}: want '{u}' bg {any}, got '{u}' bg {any}\n", .{ r, c, a.cp, a.bg, b.cp, b.bg });
            return error.TestUnexpectedResult;
        }
    };
}

test "CUP, SGR and ECH" {
    var s: TestScreen = .init(10, 3);
    try s.feed("\x1b[2;3Hab\x1b[48;5;236mc\x1b[0md\x1b[3;1H\x1b[7mx\x1b[0m\x1b[3;1H\x1b[2X");
    try std.testing.expect(!s.at(2, 3).bg);
    try std.testing.expect(s.at(2, 5).bg);
    try std.testing.expectEqual('c', s.at(2, 5).cp);
    try std.testing.expect(!s.at(2, 6).bg);
    try std.testing.expectEqual(' ', s.at(3, 1).cp);
    try std.testing.expect(!s.at(3, 1).bg);
}

test "wide characters, combining marks and dim" {
    var s: TestScreen = .init(10, 1);
    try s.feed("aド\x1b[2mb\x1b[22me\u{301}c");
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("aドbec    ", s.line(&buf, 1));
    try std.testing.expect(s.at(1, 4).dim);
    try std.testing.expect(!s.at(1, 5).dim);
}
