const std = @import("std");
const caps = @import("../term/caps.zig");
const layout = @import("layout.zig");
const sgr = @import("sgr.zig");
const kitty = @import("kitty.zig");
const HalfBlock = @import("halfblock.zig").HalfBlock;
const Ascii = @import("ascii.zig").Ascii;

const Renderer = @This();

pub const Frame = layout.Frame;
pub const Rect = layout.Rect;
pub const Backend = caps.Backend;
pub const CellPx = caps.CellPx;

pub const Options = struct {
    kitty: kitty.Options = .{},
};

pub const PresentOptions = struct {
    aspect: ?f32 = null,
    occlude: []const Rect = &.{},
};

impl: union(Backend) {
    kitty: kitty.Kitty,
    halfblock: HalfBlock,
    ascii: Ascii,
},

pub fn init(gpa: std.mem.Allocator, io: std.Io, choice: caps.Choice, opts: Options) !Renderer {
    var kitty_opts = opts.kitty;
    kitty_opts.z = choice.kitty_z;
    return .{ .impl = switch (choice.backend) {
        .kitty => .{ .kitty = try .init(gpa, io, choice.cell_px, choice.transports, kitty_opts) },
        .halfblock => .{ .halfblock = .init(gpa, choice.cell_px) },
        .ascii => .{ .ascii = .init(gpa, choice.cell_px, choice.ascii_color) },
    } };
}

pub fn deinit(r: *Renderer) void {
    switch (r.impl) {
        inline else => |*b| b.deinit(),
    }
    r.* = undefined;
}

pub fn backend(r: *const Renderer) Backend {
    return r.impl;
}

pub fn present(r: *Renderer, w: *std.Io.Writer, frame: Frame, rect: Rect, opts: PresentOptions) !void {
    switch (r.impl) {
        .kitty => |*k| try k.present(w, frame, rect, opts.aspect),
        inline .halfblock, .ascii => |*b| try b.present(w, frame, rect, opts.aspect, opts.occlude),
    }
}

pub fn fitted(r: *const Renderer, frame: Frame, rect: Rect, aspect: ?f32) Rect {
    if (frame.isEmpty() or rect.isEmpty()) return .{ .col = rect.col, .row = rect.row };
    const cell = switch (r.impl) {
        inline else => |*b| b.cell_px,
    };
    return layout.fit(rect, cell, aspect orelse frame.aspect());
}

pub fn resize(r: *Renderer, cell_px: CellPx) void {
    switch (r.impl) {
        inline else => |*b| b.setCellPx(cell_px),
    }
}

pub fn clear(r: *Renderer, w: *std.Io.Writer) !void {
    switch (r.impl) {
        .kitty => |*k| try k.clear(w),
        inline .halfblock, .ascii => |*b| {
            if (b.last) |l| try sgr.clearRect(w, l.rect);
            b.invalidate();
        },
    }
}

pub fn frameFrom(f: anytype) Frame {
    return .{ .width = f.width, .height = f.height, .rgb = f.rgb };
}

const testing = std.testing;
const golden = @import("golden.zig");

fn testChoice(b: Backend) caps.Choice {
    return .{
        .backend = b,
        .transports = .init(&.{.zlib}),
        .ascii_color = .truecolor,
        .cell_px = golden.cell_px,
    };
}

fn draw(r: *Renderer, frame: Frame, rect: Rect) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer aw.deinit();
    try r.present(&aw.writer, frame, rect, .{});
    return aw.toOwnedSlice();
}

fn hasEch(out: []const u8) bool {
    var rest = out;
    while (std.mem.find(u8, rest, "\x1b[")) |at| {
        var j = at + 2;
        while (j < rest.len and std.ascii.isDigit(rest[j])) j += 1;
        if (j < rest.len and j > at + 2 and rest[j] == 'X') return true;
        rest = rest[at + 2 ..];
    }
    return false;
}

fn clearOut(r: *Renderer) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer aw.deinit();
    try r.clear(&aw.writer);
    return aw.toOwnedSlice();
}

test "frameFrom converts host.Frame" {
    const host = @import("../libretro/host.zig");
    const px = [_]u8{ 1, 2, 3 };
    const f = frameFrom(host.Frame{ .width = 1, .height = 1, .rgb = &px });
    try testing.expectEqual(@as(usize, 1), f.width);
    try testing.expectEqualSlices(u8, &px, f.rgb);
}

test "golden output through the interface matches the backends'" {
    const gpa = testing.allocator;
    const frame = try golden.loadFrame60(gpa);
    defer gpa.free(frame.rgb);
    const cases = [_]struct { Backend, []const u8 }{
        .{ .halfblock, "render-halfblock-80x24.bin" },
        .{ .ascii, "render-ascii-truecolor-80x24.bin" },
    };
    for (cases) |c| {
        var r: Renderer = try .init(gpa, testing.io, testChoice(c[0]), .{});
        defer r.deinit();
        try testing.expectEqual(c[0], r.backend());
        const out = try draw(&r, frame, golden.rect);
        defer gpa.free(out);
        try golden.check(c[1], out);
    }
}

test "present twice: cell backends write nothing; kitty sends the next id" {
    const gpa = testing.allocator;
    const frame = try golden.loadFrame60(gpa);
    defer gpa.free(frame.rgb);
    for ([_]Backend{ .kitty, .halfblock, .ascii }) |b| {
        var r: Renderer = try .init(gpa, testing.io, testChoice(b), .{ .kitty = .{ .pair = 20 } });
        defer r.deinit();
        gpa.free(try draw(&r, frame, golden.rect));
        const again = try draw(&r, frame, golden.rect);
        defer gpa.free(again);
        switch (b) {
            .kitty => {
                try testing.expect(std.mem.find(u8, again, "a=T,i=42,") != null);
                try testing.expect(std.mem.find(u8, again, "a=d,d=i,i=41,") != null);
                try testing.expect(!hasEch(again));
            },
            .halfblock, .ascii => try testing.expectEqualStrings("", again),
        }
    }
}

test "rect change, aspect change and resize force a full redraw with margin clear" {
    const gpa = testing.allocator;
    const frame = try golden.loadFrame60(gpa);
    defer gpa.free(frame.rgb);
    const moved: Rect = .{ .col = 2, .row = 1, .cols = 80, .rows = 24 };
    for ([_]Backend{ .kitty, .halfblock, .ascii }) |b| {
        var r: Renderer = try .init(gpa, testing.io, testChoice(b), .{});
        defer r.deinit();
        gpa.free(try draw(&r, frame, golden.rect));

        var outs: [3][]u8 = undefined;
        outs[0] = try draw(&r, frame, moved);
        defer gpa.free(outs[0]);
        {
            var aw: std.Io.Writer.Allocating = .init(gpa);
            errdefer aw.deinit();
            try r.present(&aw.writer, frame, moved, .{ .aspect = 4.0 / 3.0 });
            outs[1] = try aw.toOwnedSlice();
        }
        defer gpa.free(outs[1]);
        r.resize(golden.cell_px);
        {
            var aw: std.Io.Writer.Allocating = .init(gpa);
            errdefer aw.deinit();
            try r.present(&aw.writer, frame, moved, .{ .aspect = 4.0 / 3.0 });
            outs[2] = try aw.toOwnedSlice();
        }
        defer gpa.free(outs[2]);

        for (outs) |out| {
            try testing.expect(std.mem.startsWith(u8, out, sgr.reset) and hasEch(out));
            switch (b) {
                .kitty => try testing.expect(std.mem.find(u8, out, "a=T,") != null),
                .halfblock, .ascii => try testing.expect((try golden.scan(out)).glyphs >= 55 * 24),
            }
        }
        if (b != .kitty) try testing.expectEqual(@as(usize, 64 * 24), (try golden.scan(outs[2])).glyphs);
    }
}

test "clear erases the rect; kitty also deletes its own images" {
    const gpa = testing.allocator;
    const px = [_]u8{ 9, 9, 9 };
    const frame: Frame = .{ .width = 1, .height = 1, .rgb = &px };
    const rect: Rect = .{ .col = 4, .row = 2, .cols = 3, .rows = 1 };
    const cases = [_]struct { Backend, []const u8 }{
        .{ .kitty, "\x1b_Ga=d,d=I,i=61,q=2\x1b\\\x1b[0m\x1b[2;4H\x1b[3X" },
        .{ .halfblock, "\x1b[0m\x1b[2;4H\x1b[3X" },
        .{ .ascii, "\x1b[0m\x1b[2;4H\x1b[3X" },
    };
    for (cases) |c| {
        var r: Renderer = try .init(gpa, testing.io, testChoice(c[0]), .{ .kitty = .{ .pair = 30 } });
        defer r.deinit();
        const none = try clearOut(&r);
        defer gpa.free(none);
        try testing.expectEqualStrings("", none);

        gpa.free(try draw(&r, frame, rect));
        const out = try clearOut(&r);
        defer gpa.free(out);
        try testing.expectEqualStrings(c[1], out);

        const redraw = try draw(&r, frame, rect);
        defer gpa.free(redraw);
        try testing.expect(std.mem.startsWith(u8, redraw, "\x1b[0m"));
    }
}

test "empty frame or rect writes nothing through the interface" {
    const gpa = testing.allocator;
    const px = [_]u8{ 1, 2, 3 };
    for ([_]Backend{ .kitty, .halfblock, .ascii }) |b| {
        var r: Renderer = try .init(gpa, testing.io, testChoice(b), .{});
        defer r.deinit();
        const empty = try draw(&r, .{ .width = 0, .height = 0, .rgb = &.{} }, golden.rect);
        defer gpa.free(empty);
        try testing.expectEqualStrings("", empty);
        const no_rect = try draw(&r, .{ .width = 1, .height = 1, .rgb = &px }, .{ .cols = 0, .rows = 5 });
        defer gpa.free(no_rect);
        try testing.expectEqualStrings("", no_rect);
    }
}

test "a cell backend's present that runs out of memory leaves a state the next one recovers from" {
    const frame = try golden.loadFrame60(testing.allocator);
    defer testing.allocator.free(frame.rgb);
    const small: Rect = .{ .col = 1, .row = 1, .cols = 20, .rows = 6 };
    for ([_]Backend{ .halfblock, .ascii }) |b| for (0..12) |k| {
        var fa: std.testing.FailingAllocator = .init(testing.allocator, .{});
        var r: Renderer = try .init(fa.allocator(), testing.io, testChoice(b), .{});
        defer r.deinit();
        testing.allocator.free(try draw(&r, frame, small));
        fa.fail_index = fa.alloc_index + k;
        if (draw(&r, frame, golden.rect)) |out| testing.allocator.free(out) else |err| try testing.expectEqual(error.OutOfMemory, err);
        fa.fail_index = std.math.maxInt(usize);
        testing.allocator.free(try draw(&r, frame, small));
        const again = try draw(&r, frame, small);
        defer testing.allocator.free(again);
        try testing.expectEqualStrings("", again);
    };
}

fn countCells(cells: [24][80]bool, in: ?Rect) usize {
    var n: usize = 0;
    for (cells, 1..) |line, r| for (line, 1..) |set, c| {
        if (!set) continue;
        if (in) |o| if (r < o.row or r >= o.row + o.rows or c < o.col or c >= o.col + o.cols) continue;
        n += 1;
    };
    return n;
}

fn drawWith(r: *Renderer, frame: Frame, rect: Rect, occlude: []const Rect) ![24][80]bool {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try r.present(&aw.writer, frame, rect, .{ .occlude = occlude });
    return golden.cells(aw.written());
}

test "fitted is the box present draws into" {
    const gpa = testing.allocator;
    const frame = try golden.loadFrame60(gpa);
    defer gpa.free(frame.rgb);
    for ([_]Backend{ .kitty, .halfblock, .ascii }) |b| {
        var r: Renderer = try .init(gpa, testing.io, testChoice(b), .{});
        defer r.deinit();
        try testing.expectEqual(Rect{ .col = 13, .row = 1, .cols = 55, .rows = 24 }, r.fitted(frame, golden.rect, null));
        try testing.expectEqual(Rect{ .col = 9, .row = 1, .cols = 64, .rows = 24 }, r.fitted(frame, golden.rect, 4.0 / 3.0));
        try testing.expect(r.fitted(.{ .width = 0, .height = 0, .rgb = &.{} }, golden.rect, null).isEmpty());
        try testing.expect(r.fitted(frame, .{ .cols = 0, .rows = 3 }, null).isEmpty());
    }
}

test "occlusion: covered cells are never drawn; uncovered ones are redrawn" {
    const gpa = testing.allocator;
    const frame = try golden.loadFrame60(gpa);
    defer gpa.free(frame.rgb);
    const inverted = try gpa.dupe(u8, frame.rgb);
    defer gpa.free(inverted);
    for (inverted) |*v| v.* ^= 0xff;
    const inv: Frame = .{ .width = frame.width, .height = frame.height, .rgb = inverted };
    const wide: Rect = .{ .col = 13, .row = 1, .cols = 20, .rows = 1 };
    const narrow: Rect = .{ .col = 13, .row = 1, .cols = 8, .rows = 1 };
    const box_cells = 55 * 24;
    for ([_]Backend{ .halfblock, .ascii }) |b| {
        var r: Renderer = try .init(gpa, testing.io, testChoice(b), .{});
        defer r.deinit();

        var cells = try drawWith(&r, frame, golden.rect, &.{wide});
        try testing.expectEqual(box_cells - 20, countCells(cells, null));
        try testing.expectEqual(0, countCells(cells, wide));

        cells = try drawWith(&r, frame, golden.rect, &.{wide});
        try testing.expectEqual(0, countCells(cells, null));

        cells = try drawWith(&r, inv, golden.rect, &.{wide});
        try testing.expectEqual(box_cells - 20, countCells(cells, null));
        try testing.expectEqual(0, countCells(cells, wide));

        cells = try drawWith(&r, inv, golden.rect, &.{narrow});
        try testing.expectEqual(12, countCells(cells, null));
        try testing.expectEqual(12, countCells(cells, .{ .col = 21, .row = 1, .cols = 12, .rows = 1 }));

        cells = try drawWith(&r, inv, golden.rect, &.{});
        try testing.expectEqual(8, countCells(cells, null));
        try testing.expectEqual(8, countCells(cells, narrow));
        cells = try drawWith(&r, inv, golden.rect, &.{});
        try testing.expectEqual(0, countCells(cells, null));
    }
}

test "occlusion outside the box, or overlapping its edge, is clipped" {
    const gpa = testing.allocator;
    const frame = try golden.loadFrame60(gpa);
    defer gpa.free(frame.rgb);
    for ([_]Backend{ .halfblock, .ascii }) |b| {
        var r: Renderer = try .init(gpa, testing.io, testChoice(b), .{});
        defer r.deinit();
        const cells = try drawWith(&r, frame, golden.rect, &.{.{ .col = 1, .row = 3, .cols = 20, .rows = 1 }});
        try testing.expectEqual(55 * 24 - 8, countCells(cells, null));
    }
}

test "occlusion: several rects, on one row and on different rows, overlapping" {
    const gpa = testing.allocator;
    const frame = try golden.loadFrame60(gpa);
    defer gpa.free(frame.rgb);
    const box_cells = 55 * 24;
    const a: Rect = .{ .col = 13, .row = 2, .cols = 5, .rows = 1 };
    const b: Rect = .{ .col = 30, .row = 2, .cols = 4, .rows = 1 };
    const c: Rect = .{ .col = 20, .row = 10, .cols = 10, .rows = 2 };
    const d: Rect = .{ .col = 28, .row = 11, .cols = 6, .rows = 3 };
    const covered = 5 + 4 + 20 + 18 - 2;
    for ([_]Backend{ .halfblock, .ascii }) |be| {
        var r: Renderer = try .init(gpa, testing.io, testChoice(be), .{});
        defer r.deinit();
        var cells = try drawWith(&r, frame, golden.rect, &.{ a, b, c, d });
        try testing.expectEqual(box_cells - covered, countCells(cells, null));
        for ([_]Rect{ a, b, c, d }) |o| try testing.expectEqual(0, countCells(cells, o));

        cells = try drawWith(&r, frame, golden.rect, &.{ a, d });
        try testing.expectEqual(4 + 20 - 2, countCells(cells, null));
        try testing.expectEqual(4, countCells(cells, b));
        try testing.expectEqual(18, countCells(cells, c));
        try testing.expectEqual(0, countCells(cells, a));
        try testing.expectEqual(0, countCells(cells, d));

        cells = try drawWith(&r, frame, golden.rect, &.{});
        try testing.expectEqual(5 + 18, countCells(cells, null));
        cells = try drawWith(&r, frame, golden.rect, &.{});
        try testing.expectEqual(0, countCells(cells, null));
    }
}

test "kitty: placements carry the choice's z-index" {
    const gpa = testing.allocator;
    const px = [_]u8{ 1, 2, 3 };
    const frame: Frame = .{ .width = 1, .height = 1, .rgb = &px };
    for ([_]i32{ caps.default_overlay_z, -1, 0 }) |z| {
        var choice = testChoice(.kitty);
        choice.kitty_z = z;
        var r: Renderer = try .init(gpa, testing.io, choice, .{});
        defer r.deinit();
        const out = try draw(&r, frame, .{ .cols = 2, .rows = 1 });
        defer gpa.free(out);
        var buf: [32]u8 = undefined;
        const key = try std.mem.print(&buf, ",z={d},", .{z});
        try testing.expectEqual(z != 0, std.mem.find(u8, out, key) != null);
        try testing.expectEqual(z != 0, std.mem.find(u8, out, ",z=") != null);
    }
}
