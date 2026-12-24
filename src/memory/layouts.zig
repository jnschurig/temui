const std = @import("std");
const memmap = @import("../libretro/memmap.zig");
const System = @import("../saves/layout.zig").System;

pub const Id = enum { save_ram, system_ram, video_ram };

pub const Given = std.EnumArray(Id, ?[]u8);

const Piece = struct {
    in: Id,
    offset: usize = 0,
    start: u32,
    len: u32,
    select: u32 = 0,
    only_if_size: ?usize = null,
};

const max_pieces = 5;

pub const Regions = [max_pieces]memmap.Region;

pub const Layout = struct {
    highest: u32,
    pieces: ?[]const Piece,

    pub fn regions(l: Layout, given: *const Given, out: *Regions) ?[]const memmap.Region {
        var n: usize = 0;
        for (l.pieces orelse return null) |p| {
            const bytes = given.get(p.in) orelse continue;
            if (p.only_if_size) |size| if (bytes.len != size) continue;
            if (bytes.len <= p.offset) continue;
            const len = @min(p.len, bytes.len - p.offset);
            out[n] = .{
                .ptr = bytes.ptr + p.offset,
                .start = p.start,
                .len = len,
                .select = if (len == p.len) p.select else 0,
            };
            n += 1;
        }
        return out[0..n];
    }
};

const game_boy: Layout = .{
    .highest = 0x15FFF,
    .pieces = &.{
        .{ .in = .system_ram, .start = 0xC000, .len = 0x2000 },
        .{ .in = .system_ram, .start = 0xE000, .len = 0x1E00 },
        .{ .in = .system_ram, .offset = 0x2000, .start = 0x10000, .len = 0x6000, .only_if_size = 0x8000 },
        .{ .in = .video_ram, .start = 0x8000, .len = 0x2000 },
        .{ .in = .save_ram, .start = 0xA000, .len = 0x2000 },
    },
};

pub fn of(system: System) Layout {
    return switch (system) {
        .snes => .{
            .highest = 0xFFFFFF,
            .pieces = &.{
                .{ .in = .system_ram, .start = 0x7E0000, .len = 0x20000 },
                .{ .in = .system_ram, .start = 0, .len = 0x2000, .select = 0x40E000 },
            },
        },
        .nes => .{
            .highest = 0xFFFF,
            .pieces = &.{
                .{ .in = .system_ram, .start = 0, .len = 0x800, .select = 0xE000 },
                .{ .in = .save_ram, .start = 0x6000, .len = 0x2000 },
            },
        },
        .gb, .gbc => game_boy,
        .other => .{ .highest = memmap.max_address, .pieces = null },
    };
}

const testing = std.testing;

const Fixture = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    given: Given = .initFill(null),
    regions: Regions = undefined,

    fn give(f: *Fixture, id: Id, size: usize) ![]u8 {
        const bytes = try f.arena.allocator().alloc(u8, size);
        for (bytes, 0..) |*b, i| b.* = @truncate(i ^ (i >> 8) ^ (i >> 16) ^ (@as(usize, @backingInt(id)) << 6));
        f.given.set(id, bytes);
        return bytes;
    }

    fn view(f: *Fixture, system: System) memmap.View {
        const l = of(system);
        return .{ .regions = l.regions(&f.given, &f.regions).?, .highest = l.highest };
    }
};

fn expectSame(v: memmap.View, start: u64, want: []u8) !void {
    errdefer std.debug.print("at 0x{x}\n", .{start});
    try testing.expectEqual(null, v.check(start, want.len, .write));
    try testing.expect(v.equal(start, want));
    const last = want.len - 1;
    const before = want[last];
    defer want[last] = before;
    try testing.expectEqual(null, v.write(start + last, &.{before +% 1}));
    try testing.expectEqual(before +% 1, want[last]);
}

fn expectUnmapped(v: memmap.View, addrs: []const u64) !void {
    for (addrs) |addr| {
        errdefer std.debug.print("at 0x{x}\n", .{addr});
        try testing.expectEqualDeep(@as(?memmap.Problem, .{ .unmapped = addr }), v.check(addr, 1, .read));
    }
}

fn expectRanges(v: memmap.View, want: []const [2]u64) !void {
    const got = try v.ranges(testing.allocator);
    defer testing.allocator.free(got);
    errdefer std.debug.print("got {any}\n", .{got});
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualDeep(memmap.Range{ .start = w[0], .len = w[1] - w[0], .read_only = false }, g);
}

test "SNES: work RAM, and its first 8 KiB in the lower banks" {
    var f: Fixture = .{};
    defer f.arena.deinit();
    const ram = try f.give(.system_ram, 0x20000);
    _ = try f.give(.save_ram, 0x2000);
    const v = f.view(.snes);
    try expectSame(v, 0x7E0000, ram);
    for ([_]u64{ 0x000000, 0x010000, 0x3F0000, 0x800000, 0xBF0000 }) |bank| try expectSame(v, bank, ram[0..0x2000]);
    try expectUnmapped(v, &.{ 0x2000, 0x8000, 0x3F2000, 0x400000, 0x700000, 0x7DFFFF, 0x800000 + 0x2000, 0xC00000, 0xFE0000, 0xFFFFFF, 0x1000000 });
    try expectRanges(v, &.{ .{ 0, 0x2000 }, .{ 0x7E0000, 0x800000 } });
}

test "NES: work RAM with its mirrors, and cartridge RAM" {
    var f: Fixture = .{};
    defer f.arena.deinit();
    const ram = try f.give(.system_ram, 0x800);
    const sram = try f.give(.save_ram, 0x8000);
    const v = f.view(.nes);
    for ([_]u64{ 0, 0x800, 0x1000, 0x1800 }) |start| try expectSame(v, start, ram);
    try expectSame(v, 0x6000, sram[0..0x2000]);
    try expectUnmapped(v, &.{ 0x2000, 0x5FFF, 0x8000, 0xFFFF, 0x10000 });
}

test "GB and GBC: video, cartridge and work RAM, the echo, and the banks of a GBC" {
    for ([_]System{ .gb, .gbc }) |system| for ([_]usize{ 0x2000, 0x8000 }) |size| {
        var f: Fixture = .{};
        defer f.arena.deinit();
        const ram = try f.give(.system_ram, size);
        const video = try f.give(.video_ram, 0x4000);
        const sram = try f.give(.save_ram, 0x8000);
        const v = f.view(system);
        try expectSame(v, 0x8000, video[0..0x2000]);
        try expectSame(v, 0xA000, sram[0..0x2000]);
        try expectSame(v, 0xC000, ram[0..0x2000]);
        try expectSame(v, 0xE000, ram[0..0x1E00]);
        try expectUnmapped(v, &.{ 0, 0x7FFF, 0xFE00, 0xFFFF, 0x16000 });
        if (size == 0x8000) {
            try expectSame(v, 0x10000, ram[0x2000..]);
            try expectRanges(v, &.{ .{ 0x8000, 0xFE00 }, .{ 0x10000, 0x16000 } });
        } else {
            try expectUnmapped(v, &.{ 0x10000, 0x15FFF });
            try expectRanges(v, &.{.{ 0x8000, 0xFE00 }});
        }
    };
}

test "a missing region is a hole, and a smaller one is mapped up to its size, without mirrors" {
    {
        var f: Fixture = .{};
        defer f.arena.deinit();
        const ram = try f.give(.system_ram, 0x1000);
        const sram = try f.give(.save_ram, 0x200);
        const v = f.view(.gb);
        try expectSame(v, 0xA000, sram);
        try expectSame(v, 0xC000, ram);
        try expectSame(v, 0xE000, ram);
        try expectUnmapped(v, &.{ 0x8000, 0xA200, 0xBFFF, 0xD000, 0xF000 });
    }
    {
        var f: Fixture = .{};
        defer f.arena.deinit();
        const ram = try f.give(.system_ram, 0x400);
        try expectSame(f.view(.nes), 0, ram);
        try expectUnmapped(f.view(.nes), &.{ 0x400, 0x800, 0x6000 });
        try expectSame(f.view(.snes), 0, ram);
        try expectSame(f.view(.snes), 0x7E0000, ram);
        try expectUnmapped(f.view(.snes), &.{ 0x400, 0x10000, 0x7E0400 });
    }
    var none: Fixture = .{};
    try expectRanges(none.view(.snes), &.{});
}

test "an unknown system has no layout, and every address" {
    var regions: Regions = undefined;
    try testing.expectEqual(null, of(.other).regions(&.initFill(null), &regions));
    try testing.expectEqual(0xFFFF_FFFF, of(.other).highest);
}
