//! Test-only helpers for renderer goldens: the fixed input (test-core frame
//! 60, an 80×24 rect of 10×20 px cells), byte comparison against
//! `testdata/golden/render-*`, and `-Dupdate-goldens` to rewrite them.
//! See `testdata/golden/README.md`.

const std = @import("std");
const testing = std.testing;
const testcore = @import("testcore_spec");
const test_options = @import("test_options");
const layout = @import("layout.zig");
const CellPx = @import("../term/caps.zig").CellPx;
const ppm = @import("../ppm.zig");

pub const cell_px: CellPx = .{ .w = 10, .h = 20 };
pub const rect: layout.Rect = .{ .col = 1, .row = 1, .cols = 80, .rows = 24 };

/// Frame 60 of the test core in XRGB8888, from the committed PPM golden.
/// Caller frees `rgb`.
pub fn loadFrame60(gpa: std.mem.Allocator) !layout.Frame {
    const data = try std.Io.Dir.cwd().readFileAlloc(testing.io, test_options.golden_xrgb8888, gpa, .limited(1 << 20));
    errdefer gpa.free(data);
    const w = testcore.width;
    const h = testcore.height;
    const header = ppm.header(w, h);
    if (!std.mem.startsWith(u8, data, header) or data.len != header.len + w * h * 3) return error.BadPpm;
    std.mem.copyForwards(u8, data, data[header.len..]);
    const rgb = try gpa.realloc(data, w * h * 3);
    return .{ .width = w, .height = h, .rgb = rgb };
}

/// Compares `got` with `testdata/golden/<name>`. With `-Dupdate-goldens`, a
/// missing or different golden is rewritten and the test still fails, so an
/// update can never pass silently.
pub fn check(name: []const u8, got: []const u8) !void {
    const gpa = testing.allocator;
    const path = try std.fs.path.join(gpa, &.{ test_options.golden_dir, name });
    defer gpa.free(path);
    const cwd = std.Io.Dir.cwd();
    const want: ?[]u8 = cwd.readFileAlloc(testing.io, path, gpa, .limited(16 << 20)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (want) |w| gpa.free(w);
    if (want != null and std.mem.eql(u8, want.?, got)) return;

    if (test_options.update_goldens) {
        try cwd.writeFile(testing.io, .{ .sub_path = path, .data = got });
        std.debug.print("golden {s}: rewritten ({d} bytes); inspect it before committing\n", .{ name, got.len });
        return error.GoldenUpdated;
    }
    if (want) |w| {
        const at = std.mem.indexOfDiff(u8, w, got) orelse @min(w.len, got.len);
        std.debug.print("golden {s}: differs at byte {d} (want {d} bytes, got {d}); regenerate with `zig build test -Dupdate-goldens` if intended\n", .{ name, at, w.len, got.len });
        return error.GoldenMismatch;
    }
    std.debug.print("golden {s}: missing; create it with `zig build test -Dupdate-goldens`\n", .{name});
    return error.GoldenMissing;
}

pub const Scan = struct {
    /// Printed characters (escape sequences excluded).
    glyphs: usize = 0,
    /// CUP sequences.
    cups: usize = 0,
    /// The column every CUP moved to, or null if they differ (or none).
    only_col: ?u32 = null,
};

/// One step through a cell backend's output: a printed glyph, a CUP move,
/// or another escape sequence (which prints nothing).
const Item = union(enum) { glyph, cup: struct { row: u32, col: u32 }, other };

/// Walks `out` one glyph or escape sequence at a time.
const Walker = struct {
    out: []const u8,
    i: usize = 0,

    fn next(w: *Walker) !?Item {
        if (w.i >= w.out.len) return null;
        if (w.out[w.i] != 0x1b) {
            w.i += try std.unicode.utf8ByteSequenceLength(w.out[w.i]);
            return .glyph;
        }
        const start = w.i + 2;
        var end = start;
        while (w.out[end] < 0x40 or w.out[end] > 0x7e) end += 1;
        w.i = end + 1;
        if (w.out[end] != 'H') return .other;
        const params = w.out[start..end];
        const semi = std.mem.indexOfScalar(u8, params, ';') orelse return error.BadCup;
        return .{ .cup = .{
            .row = try std.fmt.parseInt(u32, params[0..semi], 10),
            .col = try std.fmt.parseInt(u32, params[semi + 1 ..], 10),
        } };
    }
};

/// Counts glyphs and cursor moves in a cell backend's output.
pub fn scan(out: []const u8) !Scan {
    var s: Scan = .{};
    var mixed = false;
    var w: Walker = .{ .out = out };
    while (try w.next()) |item| switch (item) {
        .glyph => s.glyphs += 1,
        .cup => |at| {
            s.cups += 1;
            if (s.cups == 1) s.only_col = at.col else if (s.only_col != at.col) mixed = true;
        },
        .other => {},
    };
    if (mixed) s.only_col = null;
    return s;
}

/// The cells of an 80×24 screen that `out` printed a glyph into (CUP moves,
/// each glyph advances one column; other escapes, including ECH, print
/// nothing).
pub fn cells(out: []const u8) ![24][80]bool {
    var set: [24][80]bool = @splat(@splat(false));
    var row: u32 = 1;
    var col: u32 = 1;
    var w: Walker = .{ .out = out };
    while (try w.next()) |item| switch (item) {
        .glyph => {
            set[row - 1][col - 1] = true;
            col += 1;
        },
        .cup => |at| {
            row = at.row;
            col = at.col;
        },
        .other => {},
    };
    return set;
}
