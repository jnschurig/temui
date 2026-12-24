const std = @import("std");
const lr = @import("libretro");
const host = @import("../libretro/host.zig");
const memmap = @import("../libretro/memmap.zig");
const layouts = @import("layouts.zig");
const System = @import("../saves/layout.zig").System;
const Allocator = std.mem.Allocator;
const Memory = @This();

system: System,

pub const Space = enum { save_ram, rtc, system_ram, video_ram, rom, bus };

pub const Source = enum { core, fallback };

pub const Range = memmap.Range;

pub const Info = struct {
    space: Space,
    size: u64,
    read_only: bool = false,
    bus: ?struct { source: Source, ranges: []const Range } = null,
};

pub const Problem = union(enum) {
    no_such_space,
    out_of_range: struct { size: u64 },
    unmapped: u64,
    read_only: u64,

    fn of(p: ?memmap.Problem) ?Problem {
        return switch (p orelse return null) {
            .unmapped => |addr| .{ .unmapped = addr },
            .read_only => |addr| .{ .read_only = addr },
        };
    }
};

pub const Access = enum { read, write };

pub fn list(m: Memory, arena: Allocator) Allocator.Error![]const Info {
    var out: std.ArrayList(Info) = .empty;
    for (std.enums.values(Space)) |space| {
        if (space == .bus) {
            var regions: layouts.Regions = undefined;
            const b = m.bus(&regions) orelse continue;
            try out.append(arena, .{
                .space = .bus,
                .size = extent(b.view),
                .bus = .{ .source = b.source, .ranges = try b.view.ranges(arena) },
            });
        } else if (contents(space)) |bytes|
            try out.append(arena, .{ .space = space, .size = bytes.len, .read_only = space == .rom });
    }
    return out.items;
}

pub fn size(m: Memory, space: Space) ?u64 {
    if (space != .bus) return if (contents(space)) |bytes| bytes.len else null;
    var regions: layouts.Regions = undefined;
    return extent((m.bus(&regions) orelse return null).view);
}

pub fn check(m: Memory, space: Space, addr: u64, len: u64, access: Access) ?Problem {
    if (space == .bus) {
        var regions: layouts.Regions = undefined;
        const b = m.bus(&regions) orelse return .no_such_space;
        return .of(b.view.check(addr, len, switch (access) {
            .read => .read,
            .write => .write,
        }));
    }
    const bytes = contents(space) orelse return .no_such_space;
    if (addr > bytes.len or len > bytes.len - addr) return .{ .out_of_range = .{ .size = bytes.len } };
    return if (space == .rom and access == .write) .{ .read_only = addr } else null;
}

pub fn read(m: Memory, space: Space, addr: u64, out: []u8) ?Problem {
    if (space == .bus) {
        var regions: layouts.Regions = undefined;
        const b = m.bus(&regions) orelse return .no_such_space;
        return .of(b.view.read(addr, out));
    }
    if (m.check(space, addr, out.len, .read)) |p| return p;
    @memcpy(out, contents(space).?[@intCast(addr)..][0..out.len]);
    return null;
}

pub fn write(m: Memory, space: Space, addr: u64, bytes: []const u8) ?Problem {
    if (space == .bus) {
        var regions: layouts.Regions = undefined;
        const b = m.bus(&regions) orelse return .no_such_space;
        return .of(b.view.write(addr, bytes));
    }
    if (m.check(space, addr, bytes.len, .write)) |p| return p;
    @memcpy(writable(space).?[@intCast(addr)..][0..bytes.len], bytes);
    return null;
}

pub fn equal(m: Memory, space: Space, addr: u64, bytes: []const u8) bool {
    if (space == .bus) {
        var regions: layouts.Regions = undefined;
        const b = m.bus(&regions) orelse return false;
        return b.view.equal(addr, bytes);
    }
    if (m.check(space, addr, bytes.len, .read) != null) return false;
    return std.mem.eql(u8, contents(space).?[@intCast(addr)..][0..bytes.len], bytes);
}

const Bus = struct { view: memmap.View, source: Source };

fn bus(m: Memory, regions: *layouts.Regions) ?Bus {
    const layout = layouts.of(m.system);
    if (host.memoryMap()) |map| for (map.regions) |*r| {
        if (r.ptr != null and r.start <= layout.highest)
            return .{ .view = .{ .regions = map.regions, .highest = layout.highest }, .source = .core };
    };
    if (layout.pieces == null) return null;
    const given: layouts.Given = .init(.{
        .save_ram = writable(.save_ram),
        .system_ram = writable(.system_ram),
        .video_ram = writable(.video_ram),
    });
    return .{
        .view = .{ .regions = layout.regions(&given, regions).?, .highest = layout.highest },
        .source = .fallback,
    };
}

fn extent(v: memmap.View) u64 {
    return @as(u64, v.highest) + 1;
}

fn contents(space: Space) ?[]const u8 {
    return if (space == .rom) host.rom() else writable(space);
}

fn writable(space: Space) ?[]u8 {
    return host.memory(switch (space) {
        .save_ram => lr.RETRO_MEMORY_SAVE_RAM,
        .rtc => lr.RETRO_MEMORY_RTC,
        .system_ram => lr.RETRO_MEMORY_SYSTEM_RAM,
        .video_ram => lr.RETRO_MEMORY_VIDEO_RAM,
        .rom, .bus => return null,
    });
}

const testing = std.testing;
const testcore = @import("testcore_spec");

fn expectProblem(want: ?Problem, got: ?Problem) !void {
    try testing.expectEqualDeep(want, got);
}

test "offset spaces: what is there, its bounds, and what a write changes" {
    try host.loadTestCore(&.{});
    defer host.unload();
    const m: Memory = .{ .system = .other };
    const ram = host.memory(lr.RETRO_MEMORY_SYSTEM_RAM).?;
    const end = testcore.ram_size;

    try testing.expectEqual(end, m.size(.system_ram));
    try testing.expectEqual(null, m.size(.video_ram));
    try expectProblem(.no_such_space, m.check(.video_ram, 0, 0, .read));

    try expectProblem(null, m.write(.system_ram, end - 2, "ab"));
    try testing.expectEqualStrings("ab", ram[end - 2 ..]);
    var got: [2]u8 = undefined;
    try expectProblem(null, m.read(.system_ram, end - 2, &got));
    try testing.expectEqualStrings("ab", &got);
    try testing.expect(m.equal(.system_ram, end - 2, "ab"));
    try testing.expect(!m.equal(.system_ram, end - 2, "ac"));
    try testing.expect(!m.equal(.system_ram, end - 1, "b\x00"));

    const past: Problem = .{ .out_of_range = .{ .size = end } };
    try expectProblem(null, m.check(.system_ram, end, 0, .write));
    try expectProblem(past, m.check(.system_ram, end + 1, 0, .read));
    try expectProblem(past, m.write(.system_ram, end - 1, "xy"));
    try expectProblem(past, m.check(.system_ram, std.math.maxInt(u64), 2, .read));
    try expectProblem(past, m.check(.system_ram, 1, std.math.maxInt(u64), .read));
    try testing.expectEqualStrings("ab", ram[end - 2 ..]);
}

test "rom is the file, and read-only within its bounds" {
    try host.loadTestCore(&.{});
    defer host.unload();
    const m: Memory = .{ .system = .other };
    const want = host.rom().?;
    const got = try testing.allocator.alloc(u8, want.len);
    defer testing.allocator.free(got);
    try testing.expectEqual(want.len, m.size(.rom));
    try expectProblem(null, m.read(.rom, 0, got));
    try testing.expectEqualSlices(u8, want, got);
    try expectProblem(.{ .read_only = 1 }, m.write(.rom, 1, "x"));
    try expectProblem(.{ .out_of_range = .{ .size = want.len } }, m.write(.rom, want.len, "x"));
    try testing.expect(m.equal(.rom, 0, got));
}

test "bus: the core's map alone, else the system's layout, else nothing" {
    const b = testcore.bus;
    {
        try host.loadTestCore(&.{.{ .key = testcore.memory_map_key, .value = "on" }});
        defer host.unload();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const ram = host.memory(lr.RETRO_MEMORY_SYSTEM_RAM).?;
        const sram = host.memory(lr.RETRO_MEMORY_SAVE_RAM).?;
        for ([_]System{ .other, .nes, .snes }) |system| {
            const m: Memory = .{ .system = system };
            try expectProblem(null, m.write(.bus, b.mirror.start + b.mirror.len + 5, "\x11"));
            try testing.expectEqual(0x11, ram[5]);
            try expectProblem(null, m.write(.bus, b.ram_page.start - 1, "yz"));
            try testing.expectEqual('y', sram[b.sram_page.offset + b.sram_page.len - 1]);
            try testing.expectEqual('z', ram[b.ram_page.offset]);
            try expectProblem(.{ .read_only = b.fixed.start }, m.write(.bus, b.fixed.start - 1, "!!"));
            try expectProblem(.{ .unmapped = b.fixed.start + b.fixed.len }, m.write(.bus, b.fixed.start - 1, &@as([b.fixed.len + 2]u8, @splat(0))));
            try expectProblem(.{ .unmapped = b.hole.start }, m.check(.bus, b.hole.start, 1, .read));
            try testing.expect(m.equal(.bus, b.fixed.start, &testcore.fixed_bytes));
            try expectProblem(.{ .unmapped = 0x7E0000 }, m.check(.bus, 0x7E0000, 1, .read));

            const all = try m.list(arena.allocator());
            const last = all[all.len - 1];
            try testing.expectEqual(.bus, last.space);
            try testing.expectEqual(.core, last.bus.?.source);
            try testing.expectEqual(m.size(.bus), last.size);
            try testing.expectEqualSlices(Range, &.{
                .{ .start = 0, .len = b.mirror.len, .read_only = false },
                .{ .start = b.split.start, .len = b.split.disconnect, .read_only = false },
                .{ .start = b.sram_page.start, .len = b.sram_page.len + b.ram_page.len, .read_only = false },
                .{ .start = b.fixed.start, .len = b.fixed.len, .read_only = true },
            }, last.bus.?.ranges);
        }
    }
    try host.loadTestCore(&.{});
    defer host.unload();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const nes: Memory = .{ .system = .nes };
    try testing.expectEqual(0x10000, nes.size(.bus));
    try expectProblem(null, nes.write(.bus, 0x1801, "n"));
    try testing.expectEqual('n', host.memory(lr.RETRO_MEMORY_SYSTEM_RAM).?[1]);
    const all = try nes.list(arena.allocator());
    try testing.expectEqual(4, all.len);
    for (all, [_]Space{ .save_ram, .system_ram, .rom, .bus }) |got, want| {
        try testing.expectEqual(want, got.space);
        try testing.expectEqual(want == .rom, got.read_only);
        try testing.expectEqual(want == .bus, got.bus != null);
    }
    try testing.expectEqual(.fallback, all[3].bus.?.source);
    try testing.expectEqualSlices(Range, &.{
        .{ .start = 0, .len = 0x800, .read_only = false },
        .{ .start = 0x6000, .len = 0x2000, .read_only = false },
    }, all[3].bus.?.ranges);

    const other: Memory = .{ .system = .other };
    try testing.expectEqual(null, other.size(.bus));
    try testing.expectEqual(3, (try other.list(arena.allocator())).len);
    for ([_]Access{ .read, .write }) |access| try expectProblem(.no_such_space, other.check(.bus, 0, 0, access));
}

test "bus: a map with nothing on the main bus counts as none" {
    try host.loadTestCore(&.{});
    defer host.unload();
    const ram = host.memory(lr.RETRO_MEMORY_SYSTEM_RAM).?;
    for ([_]memmap.Descriptor{
        .{ .ptr = ram.ptr, .len = 0x100, .@"addrspace" = "ppu" },
        .{ .ptr = null, .len = 0x100 },
        .{ .ptr = ram.ptr, .start = 0x8000_0000, .len = 0x100 },
    }) |d| {
        try host.sendTestMap(&.{d});
        var regions: layouts.Regions = undefined;
        try testing.expectEqual(.fallback, (Memory{ .system = .nes }).bus(&regions).?.source);
    }
    try testing.expectEqual(0x1_0000_0000, (Memory{ .system = .other }).size(.bus));
}
