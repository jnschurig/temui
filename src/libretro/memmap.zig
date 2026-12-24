const std = @import("std");
const c = @import("libretro");
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.libretro);

pub const Descriptor = c.struct_retro_memory_descriptor;

pub const max_address = std.math.maxInt(u32);

const address_space: u64 = max_address + 1;

pub const Region = struct {
    ptr: ?[*]u8,
    start: u64,
    len: u64,
    select: u64 = 0,
    disconnect: u64 = 0,
    read_only: bool = false,

    fn prepare(d: *const Descriptor) ?Region {
        const ptr: ?[*]u8 = if (d.ptr) |p| @as([*]u8, @ptrCast(p)) + d.offset else null;
        var r: Region = .{
            .ptr = ptr,
            .start = d.start,
            .len = d.len,
            .read_only = d.flags & c.RETRO_MEMDESC_CONST != 0,
        };
        if (d.select == 0) return if (d.len == 0) null else r;
        if (d.len == 0) {
            if (ptr != null) return null;
            r.len = address_space;
        } else if (isPlainRange(d)) return r;
        r.select = d.select | d.start;
        r.disconnect = d.disconnect & max_address;
        return r;
    }

    fn isPlainRange(d: *const Descriptor) bool {
        if (d.disconnect != 0 or d.len > address_space) return false;
        const window = std.math.ceilPowerOfTwoAssert(u64, d.len);
        const above = max_address & ~(window - 1);
        return d.select & above == above and d.start & (window - 1) == 0;
    }

    const Piece = struct { offset: u64, len: u64 };

    fn at(r: *const Region, addr: u64) ?Piece {
        if (r.select == 0) {
            if (addr < r.start or addr - r.start >= r.len) return null;
            return .{ .offset = addr - r.start, .len = r.len - (addr - r.start) };
        }
        if (addr & r.select != r.start) return null;
        const wired = removeBits(addr - r.start, r.disconnect);
        var offset = wired;
        var left: u64 = address_space;
        while (offset >= r.len) {
            const top = highestBit(offset);
            offset &= ~top;
            left = top - (wired & (top - 1));
        }
        const block = lowestBit(r.select | r.disconnect);
        left = @min(left, r.len - offset, block - (addr & (block - 1)));
        return .{ .offset = offset, .len = left };
    }

    fn nextFrom(r: *const Region, addr: u64) ?u64 {
        if (r.select == 0) return if (addr < r.start) r.start else null;
        const wrong = (addr & r.select) ^ r.start;
        if (wrong == 0) return addr;
        const top = highestBit(wrong);
        const raised = if (r.start & top != 0) top else raised: {
            const zeros = ~(addr | r.select | (top - 1));
            if (zeros == 0) return null;
            break :raised lowestBit(zeros);
        };
        return (addr & ~(raised | (raised - 1))) | raised | (r.start & (raised - 1));
    }
};

fn highestBit(x: u64) u64 {
    return @as(u64, 1) << @intCast(63 - @clz(x));
}

fn lowestBit(x: u64) u64 {
    return x & (~x +% 1);
}

fn removeBits(x: u64, bits: u64) u64 {
    var out = x;
    var left = bits;
    while (left != 0) {
        const bit = highestBit(left);
        left &= ~bit;
        out = (out & (bit - 1)) | ((out >> 1) & ~(bit - 1));
    }
    return out;
}

pub const Map = struct {
    arena: std.heap.ArenaAllocator,
    descriptors: []const Descriptor,
    regions: []const Region,

    pub fn init(gpa: Allocator, sent: *const c.struct_retro_memory_map) Allocator.Error!Map {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        const given: []const Descriptor = if (sent.num_descriptors == 0) &.{} else sent.descriptors[0..sent.num_descriptors];
        const descriptors = try arena.dupe(Descriptor, given);
        var regions: std.ArrayList(Region) = try .initCapacity(arena, descriptors.len);
        for (descriptors) |*d| {
            const name: []const u8 = if (d.@"addrspace" == null) "" else std.mem.span(d.@"addrspace");
            if (d.@"addrspace" != null) d.@"addrspace" = (try arena.dupeSentinel(u8, name, 0)).ptr;
            if (name.len > 0) {
                log.info("memory map: 0x{x} is in the address space '{s}', not on the main bus", .{ d.start, name });
                continue;
            }
            if (Region.prepare(d)) |r| {
                regions.appendAssumeCapacity(r);
            } else log.info("memory map: 0x{x} has no length; ignored", .{d.start});
        }
        return .{ .arena = arena_state, .descriptors = descriptors, .regions = regions.items };
    }

    pub fn deinit(m: *Map) void {
        m.arena.deinit();
        m.* = undefined;
    }
};

pub const Problem = union(enum) {
    unmapped: u64,
    read_only: u64,
};

pub const Range = struct {
    start: u64,
    len: u64,
    read_only: bool,

    fn before(_: void, a: Range, b: Range) bool {
        return a.start < b.start;
    }
};

pub const max_ranges = 1024;
const max_range_steps = 16 * max_ranges;

pub const View = struct {
    regions: []const Region,
    highest: u32 = max_address,

    const Run = struct {
        ptr: ?[*]u8,
        len: u64,
        read_only: bool = false,
        region: ?usize = null,
    };

    fn find(v: View, addr: u64) Run {
        if (addr > v.highest) return .{ .ptr = null, .len = std.math.maxInt(u64) - addr +| 1 };
        var len = @as(u64, v.highest) + 1 - addr;
        for (v.regions, 0..) |*r, i| {
            if (r.at(addr)) |piece| return .{
                .ptr = if (r.ptr) |p| p + @as(usize, @intCast(piece.offset)) else null,
                .len = @min(len, piece.len),
                .read_only = r.read_only,
                .region = i,
            };
            if (r.nextFrom(addr)) |next| len = @min(len, next - addr);
        }
        return .{ .ptr = null, .len = len };
    }

    pub fn check(v: View, addr: u64, len: u64, access: enum { read, write }) ?Problem {
        var read_only: ?u64 = null;
        var done: u64 = 0;
        while (done < len) {
            const at = std.math.add(u64, addr, done) catch unreachable;
            const run = v.find(at);
            if (run.ptr == null) return .{ .unmapped = at };
            if (run.read_only and read_only == null) read_only = at;
            done += run.len;
        }
        if (access == .write) if (read_only) |at| return .{ .read_only = at };
        return null;
    }

    pub fn read(v: View, addr: u64, out: []u8) ?Problem {
        var done: usize = 0;
        while (done < out.len) {
            const run = v.find(addr + done);
            const src = run.ptr orelse return .{ .unmapped = addr + done };
            const n: usize = @intCast(@min(run.len, out.len - done));
            @memcpy(out[done..][0..n], src[0..n]);
            done += n;
        }
        return null;
    }

    pub fn write(v: View, addr: u64, bytes: []const u8) ?Problem {
        if (v.check(addr, bytes.len, .write)) |p| return p;
        var done: usize = 0;
        while (done < bytes.len) {
            const run = v.find(addr + done);
            const n: usize = @intCast(@min(run.len, bytes.len - done));
            @memcpy(run.ptr.?[0..n], bytes[done..][0..n]);
            done += n;
        }
        return null;
    }

    pub fn equal(v: View, addr: u64, bytes: []const u8) bool {
        var done: usize = 0;
        while (done < bytes.len) {
            const run = v.find(addr + done);
            const n: usize = @intCast(@min(run.len, bytes.len - done));
            if (!std.mem.eql(u8, (run.ptr orelse return false)[0..n], bytes[done..][0..n])) return false;
            done += n;
        }
        return true;
    }

    pub fn ranges(v: View, gpa: Allocator) Allocator.Error![]Range {
        var list: std.ArrayList(Range) = .empty;
        errdefer list.deinit(gpa);
        var steps: usize = 0;
        search: for (v.regions, 0..) |*r, i| {
            if (r.ptr == null or r.start > v.highest) continue;
            var addr = r.start;
            const end = @min(r.start + r.at(r.start).?.len, @as(u64, v.highest) + 1);
            while (addr < end) : (steps += 1) {
                if (list.items.len == max_ranges or steps == max_range_steps) {
                    log.info("memory map: only the first {d} ranges are listed", .{list.items.len});
                    break :search;
                }
                const run = v.find(addr);
                const len = @min(run.len, end - addr);
                if (run.region == i) try list.append(gpa, .{ .start = addr, .len = len, .read_only = r.read_only });
                addr += len;
            }
        }
        std.mem.sort(Range, list.items, {}, Range.before);
        var kept: usize = 0;
        for (list.items) |r| {
            if (kept > 0) {
                const last = &list.items[kept - 1];
                if (last.start + last.len == r.start and last.read_only == r.read_only) {
                    last.len += r.len;
                    continue;
                }
            }
            list.items[kept] = r;
            kept += 1;
        }
        list.shrinkRetainingCapacity(kept);
        return list.toOwnedSlice(gpa);
    }
};

const testing = std.testing;
const fixtures = @import("memmap_fixtures.zig");

const snes_highest = 0xFFFFFF;
const nes_highest = 0xFFFF;
const gb_highest = 0x15FFF;

fn initMap(descriptors: []const Descriptor) !Map {
    return .init(testing.allocator, &.{ .descriptors = descriptors.ptr, .num_descriptors = @intCast(descriptors.len) });
}

fn numbered(comptime len: usize) [len]u8 {
    @setEvalBranchQuota(4 * len);
    var out: [len]u8 = undefined;
    for (&out, 0..) |*b, i| b.* = @truncate(i ^ (i >> 8));
    return out;
}

fn expectAt(v: View, addr: u64, want: *const u8) !void {
    errdefer std.debug.print("at 0x{x}\n", .{addr});
    const run = v.find(addr);
    try testing.expect(run.ptr != null);
    try testing.expectEqual(@intFromPtr(want), @intFromPtr(run.ptr.?));
}

fn expectUnmapped(v: View, addr: u64) !void {
    errdefer std.debug.print("at 0x{x}\n", .{addr});
    try testing.expectEqualDeep(@as(?Problem, .{ .unmapped = addr }), v.check(addr, 1, .read));
}

fn expectRanges(v: View, want: []const Range) !void {
    const got = try v.ranges(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(Range, want, got);
}

test "a mirror repeats its region in every bank its select leaves open" {
    var ram: [0x2000]u8 = numbered(0x2000);
    var m = try initMap(&.{.{ .ptr = &ram, .select = 0x40E000, .len = 0x2000 }});
    defer m.deinit();
    const v: View = .{ .regions = m.regions, .highest = snes_highest };
    for ([_]u64{ 0, 0x3F0000, 0x800000, 0xBF0000 }) |bank| {
        try expectAt(v, bank + 0x0010, &ram[0x10]);
        try expectAt(v, bank + 0x1FFF, &ram[0x1FFF]);
        try expectUnmapped(v, bank + 0x2000);
    }
    try expectUnmapped(v, 0x400000);
    try expectUnmapped(v, 0xC00000);
    try expectRanges(v, &.{.{ .start = 0, .len = 0x2000, .read_only = false }});
}

test "disconnected bits close up, as in the header's SNES example" {
    const rom = try testing.allocator.alloc(u8, 4 * 1024 * 1024);
    defer testing.allocator.free(rom);
    {
        var m = try initMap(&.{.{ .ptr = rom.ptr, .start = 0x008000, .select = 0x408000, .disconnect = 0x8000, .len = 512 * 1024, .flags = c.RETRO_MEMDESC_CONST }});
        defer m.deinit();
        const v: View = .{ .regions = m.regions, .highest = snes_highest };
        try expectAt(v, 0x008000, &rom[0]);
        try expectAt(v, 0x00FFFF, &rom[0x7FFF]);
        try expectAt(v, 0x018000, &rom[0x8000]);
        try expectAt(v, 0x0FFFFF, &rom[0x7FFFF]);
        try expectAt(v, 0x108000, &rom[0]);
        try expectUnmapped(v, 0x010000);
        try expectRanges(v, &.{.{ .start = 0x8000, .len = 0x8000, .read_only = true }});
    }
    var m = try initMap(&.{
        .{ .ptr = rom.ptr, .start = 0x400000, .select = 0x400000, .len = 4 * 1024 * 1024 },
        .{ .ptr = rom.ptr, .start = 0x008000, .select = 0x408000, .len = 4 * 1024 * 1024, .offset = 0x8000 },
    });
    defer m.deinit();
    const v: View = .{ .regions = m.regions, .highest = snes_highest };
    try expectAt(v, 0x400000, &rom[0]);
    try expectAt(v, 0xC12345, &rom[0x12345]);
    try expectAt(v, 0x018000, &rom[0x18000]);
    try expectAt(v, 0x3FFFFF, &rom[0x3FFFFF]);
}

test "a disconnect keeps the header's rules though select sets every higher bit" {
    var ram: [0x100]u8 = numbered(0x100);
    var m = try initMap(&.{.{ .ptr = &ram, .start = 0x1000, .select = 0xFFFFF000, .disconnect = 0x100, .len = 0x100 }});
    defer m.deinit();
    const v: View = .{ .regions = m.regions };
    try expectAt(v, 0x1000, &ram[0]);
    try expectAt(v, 0x1100, &ram[0]);
    try expectAt(v, 0x1FFF, &ram[0xFF]);
    try expectUnmapped(v, 0x2000);
}

test "a select that can't mean a mirror is a plain range, if its start is aligned" {
    var ram: [0x8000]u8 = numbered(0x8000);
    var m = try initMap(&.{
        .{ .ptr = &ram, .start = 0xFE00, .select = 0xFFFFFFE0, .len = 0xA0 },
        .{ .ptr = &ram, .start = 0xA000, .select = 0xFFFFFFFFFFFFE000, .len = 0x8000 },
    });
    defer m.deinit();
    const v: View = .{ .regions = m.regions };
    try expectAt(v, 0xFE9F, &ram[0x9F]);
    try expectUnmapped(v, 0xFEA0);
    try expectAt(v, 0xBFFF, &ram[0x1FFF]);
    try expectUnmapped(v, 0xC000);
    try expectRanges(v, &.{ .{ .start = 0xA000, .len = 0x2000, .read_only = false }, .{ .start = 0xFE00, .len = 0xA0, .read_only = false } });
}

test "a length that isn't a power of two clears the highest bits until it fits" {
    var ram: [0x1800]u8 = numbered(0x1800);
    var m = try initMap(&.{.{ .ptr = &ram, .select = 0xC000, .len = 0x1800 }});
    defer m.deinit();
    const v: View = .{ .regions = m.regions, .highest = 0xFFFF };
    try expectAt(v, 0x17FF, &ram[0x17FF]);
    try expectAt(v, 0x1800, &ram[0x800]);
    try expectAt(v, 0x1FFF, &ram[0xFFF]);
    try expectAt(v, 0x2000, &ram[0]);
    try expectAt(v, 0x3C00, &ram[0xC00]);
}

test "the first descriptor wins, and a NULL one makes a hole" {
    var a: [0x10]u8 = @splat(1);
    var b: [0x100]u8 = @splat(2);
    var m = try initMap(&.{
        .{ .ptr = &a, .start = 0x20, .len = 0x10 },
        .{ .ptr = null, .start = 0x40, .len = 0x10 },
        .{ .ptr = &b, .start = 0, .len = 0x100, .flags = c.RETRO_MEMDESC_CONST },
        .{ .ptr = null, .select = 0xFFFFFF },
    });
    defer m.deinit();
    const v: View = .{ .regions = m.regions, .highest = snes_highest };
    var got: [0x40]u8 = undefined;
    try testing.expectEqual(null, v.read(0, &got));
    try testing.expectEqualSlices(u8, &(@as([0x20]u8, @splat(2)) ++ @as([0x10]u8, @splat(1)) ++ @as([0x10]u8, @splat(2))), &got);
    try testing.expectEqualDeep(@as(?Problem, .{ .unmapped = 0x40 }), v.read(0x3F, got[0..2]));
    try expectRanges(v, &.{
        .{ .start = 0, .len = 0x20, .read_only = true },
        .{ .start = 0x20, .len = 0x10, .read_only = false },
        .{ .start = 0x30, .len = 0x10, .read_only = true },
        .{ .start = 0x50, .len = 0xB0, .read_only = true },
    });
}

test "a write is checked whole, unmapped before read-only, and spans regions" {
    var a: [4]u8 = @splat(0);
    var b: [4]u8 = @splat(0);
    var rom: [4]u8 = @splat(7);
    var m = try initMap(&.{
        .{ .ptr = &a, .start = 0x10, .len = 4 },
        .{ .ptr = &b, .start = 0x14, .len = 4 },
        .{ .ptr = &rom, .start = 0x18, .len = 4, .flags = c.RETRO_MEMDESC_CONST },
    });
    defer m.deinit();
    const v: View = .{ .regions = m.regions };
    try testing.expectEqual(null, v.write(0x12, "abcd"));
    try testing.expectEqualStrings("\x00\x00ab", &a);
    try testing.expectEqualStrings("cd\x00\x00", &b);
    try testing.expect(v.equal(0x12, "abcd"));
    try testing.expect(!v.equal(0x12, "abcx"));
    try testing.expect(!v.equal(0x1B, "\x07\x07"));
    try testing.expectEqualDeep(@as(?Problem, .{ .read_only = 0x18 }), v.write(0x16, "wxyz"));
    try testing.expectEqualDeep(@as(?Problem, .{ .unmapped = 0x1C }), v.write(0x16, "wxyzwxyz"));
    try testing.expectEqualDeep(@as(?Problem, .{ .unmapped = 0x0F }), v.write(0x0F, "wx"));
    try testing.expectEqualStrings("\x00\x00ab", &a);
    try testing.expectEqualStrings("cd\x00\x00", &b);
}

test "zero lengths and addresses at the ends" {
    var ram: [0x100]u8 = numbered(0x100);
    var m = try initMap(&.{.{ .ptr = &ram, .start = max_address - 0xFF, .len = 0x100 }});
    defer m.deinit();
    const v: View = .{ .regions = m.regions };
    try expectAt(v, max_address, &ram[0xFF]);
    try testing.expectEqualDeep(@as(?Problem, .{ .unmapped = max_address + 1 }), v.check(max_address, 2, .read));
    for ([_]u64{ 0, max_address + 1, std.math.maxInt(u64) }) |addr| {
        try testing.expectEqual(null, v.check(addr, 0, .write));
        try testing.expectEqualDeep(@as(?Problem, .{ .unmapped = addr }), v.check(addr, std.math.maxInt(u64), .write));
    }
    try expectUnmapped(.{ .regions = m.regions, .highest = snes_highest }, max_address);
    try expectRanges(.{ .regions = m.regions, .highest = snes_highest }, &.{});
}

test "the map is a copy, names included, and only the main bus is translated" {
    var name = "SPC".*;
    var empty = "".*;
    var ram: [0x10]u8 = numbered(0x10);
    var sent = [_]Descriptor{
        .{ .ptr = &ram, .len = 0x10, .@"addrspace" = &name },
        .{ .ptr = &ram, .start = 0x100, .len = 0x10, .@"addrspace" = &empty },
        .{ .ptr = &ram, .start = 0x200, .select = 0xFFFFFF00, .len = 0 },
        .{ .ptr = &ram, .start = 0x300, .len = 0 },
    };
    var m = try initMap(&sent);
    defer m.deinit();
    @memset(&name, 'x');
    sent = @splat(.{});
    try testing.expectEqual(4, m.descriptors.len);
    try testing.expectEqualStrings("SPC", std.mem.span(m.descriptors[0].@"addrspace"));
    const v: View = .{ .regions = m.regions };
    try expectUnmapped(v, 0);
    try expectAt(v, 0x105, &ram[5]);
    try expectUnmapped(v, 0x200);
    try expectUnmapped(v, 0x300);

    var none: Map = try .init(testing.allocator, &.{ .descriptors = null, .num_descriptors = 0 });
    defer none.deinit();
    try testing.expectEqual(0, none.regions.len);
}

test "the list of ranges ends somewhere" {
    var ram: [0x4000]u8 = @splat(0);
    var m = try initMap(&.{
        .{ .ptr = &ram, .select = 1, .len = 1 },
        .{ .ptr = &ram, .start = 0, .len = 0x4000 },
    });
    defer m.deinit();
    const got = try (View{ .regions = m.regions }).ranges(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expect(got.len <= max_ranges);
}

const Core = struct {
    arena: std.heap.ArenaAllocator,
    memory: std.EnumArray(fixtures.Id, []u8),
    map: Map,

    fn init(core: fixtures.Core) !Core {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        var memory: std.EnumArray(fixtures.Id, []u8) = .initUndefined();
        for (std.enums.values(fixtures.Id), [_]usize{ core.save_ram, core.system_ram, core.video_ram }) |id, size| {
            memory.set(id, try arena.alloc(u8, size));
            for (memory.get(id), 0..) |*b, i| b.* = @truncate(i ^ (i >> 8) ^ @backingInt(id));
        }
        const sent = try arena.alloc(Descriptor, core.descriptors.len);
        for (sent, core.descriptors) |*d, f| {
            const buffer: []u8 = if (f.in) |in| memory.get(in.id)[in.at..] else try arena.alloc(u8, f.offset + f.len);
            d.* = .{
                .flags = f.flags,
                .ptr = if (f.null_ptr) null else buffer.ptr,
                .offset = f.offset,
                .start = f.start,
                .select = f.select,
                .disconnect = f.disconnect,
                .len = f.len,
                .@"addrspace" = if (f.name) |n| n.ptr else null,
            };
        }
        return .{ .arena = arena_state, .memory = memory, .map = try initMap(sent) };
    }

    fn deinit(core: *Core) void {
        core.map.deinit();
        core.arena.deinit();
    }

    fn view(core: *const Core, highest: u32) View {
        return .{ .regions = core.map.regions, .highest = highest };
    }
};

fn range(start: u64, end: u64, read_only: bool) Range {
    return .{ .start = start, .len = end - start, .read_only = read_only };
}

test "gambatte's map" {
    for ([_]fixtures.Core{ fixtures.gambatte_gb, fixtures.gambatte_gbc }, [_]bool{ false, true }) |f, color| {
        var core: Core = try .init(f);
        defer core.deinit();
        const v = core.view(gb_highest);
        const ram = core.memory.get(.system_ram);
        try expectAt(v, 0xC000, &ram[0]);
        try expectAt(v, 0xDFFF, &ram[0x1FFF]);
        try expectUnmapped(v, 0xE000);
        try testing.expectEqual(null, v.check(0xFE00, 0xA0, .write));
        try expectUnmapped(v, 0xFEA0);
        try expectAt(v, 0xBFFF, &core.memory.get(.save_ram)[0x1FFF]);
        if (color) {
            try expectAt(v, 0x10000, &ram[0x2000]);
            try expectAt(v, 0x12000, &ram[0x4000]);
            try expectAt(v, 0x15FFF, &ram[0x7FFF]);
        } else try expectUnmapped(v, 0x10000);
        const common = [_]Range{ range(0, 0x8000, true), range(0x8000, 0xE000, false), range(0xFE00, 0xFEA0, false) };
        try expectRanges(v, &(common ++ [_]Range{range(0xFF00, if (color) 0x16000 else 0x10000, false)}));
    }
}

test "sameboy's map" {
    for ([_]fixtures.Core{ fixtures.sameboy_gb, fixtures.sameboy_gb_no_sram, fixtures.sameboy_gbc }) |f| {
        var core: Core = try .init(f);
        defer core.deinit();
        const v = core.view(gb_highest);
        const ram = core.memory.get(.system_ram);
        try expectAt(v, 0xC123, &ram[0x123]);
        try expectAt(v, 0xD123, &ram[0x1123]);
        try expectAt(v, 0x8000, &core.memory.get(.video_ram)[0]);
        try testing.expectEqual(null, v.check(0xFFFF, 1, .write));
        try expectUnmapped(v, 0xFEA0);
        const sram = core.memory.get(.save_ram);
        if (sram.len > 0) try expectAt(v, 0xBFFF, &sram[0x1FFF]) else try expectUnmapped(v, 0xA000);
        if (ram.len == 0x8000) {
            try expectAt(v, 0x10000, &ram[0x2000]);
            try expectAt(v, 0x15FFF, &ram[0x7FFF]);
        } else for ([_]u64{ 0x10000, 0x12000, 0x15FFF }) |addr| try expectUnmapped(v, addr);
    }
}

test "the NES cores' maps" {
    {
        var core: Core = try .init(fixtures.fceumm);
        defer core.deinit();
        const v = core.view(nes_highest);
        try testing.expect(v.equal(0, core.memory.get(.system_ram)));
        try testing.expect(v.equal(0x6000, core.memory.get(.save_ram)));
        try expectUnmapped(v, 0x800);
        try expectUnmapped(v, 0x2000);
        try expectRanges(v, &.{ range(0, 0x800, false), range(0x6000, 0x8000, false) });
    }
    for ([_]fixtures.Core{ fixtures.nestopia, fixtures.nestopia_no_sram }) |f| {
        var core: Core = try .init(f);
        defer core.deinit();
        const v = core.view(nes_highest);
        for ([_]u64{ 0, 0x800, 0x1000, 0x1800 }) |mirror| try testing.expect(v.equal(mirror, core.memory.get(.system_ram)));
        try testing.expectEqualDeep(@as(?Problem, .{ .read_only = 0x8000 }), v.check(0x8000, 0x8000, .write));
        try expectUnmapped(v, 0x2000);
        const sram = core.memory.get(.save_ram);
        if (sram.len > 0) {
            try testing.expect(v.equal(0x6000, sram));
            try expectRanges(v, &.{ range(0, 0x2000, false), range(0x6000, 0x8000, false), range(0x8000, 0x10000, true) });
        } else try expectRanges(v, &.{ range(0, 0x2000, false), range(0x8000, 0x10000, true) });
    }
}

const Slow = struct {
    fn offset(d: *const Descriptor, addr: u64) ?u64 {
        if (d.len == 0) return null;
        const start: u64 = d.start;
        if (d.select == 0 or plain(d)) return if (addr >= start and addr < start + d.len) addr - start else null;
        for (0..32) |i| {
            const bit = @as(u64, 1) << @intCast(i);
            if ((d.select | start) & bit != 0 and addr & bit != start & bit) return null;
        }
        var x: u64 = 0;
        var pin: u6 = 0;
        for (0..32) |i| {
            const bit = @as(u64, 1) << @intCast(i);
            if (d.disconnect & bit != 0) continue;
            if ((addr - start) & bit != 0) x |= @as(u64, 1) << pin;
            pin += 1;
        }
        var i: u6 = 32;
        while (x >= d.len) : (i -= 1) x &= ~(@as(u64, 1) << i);
        return x;
    }

    fn plain(d: *const Descriptor) bool {
        if (d.disconnect != 0) return false;
        var size: u64 = 1;
        while (size < d.len) size *= 2;
        if (d.start % size != 0) return false;
        var bit = size;
        while (bit < address_space) : (bit *= 2) if (d.select & bit == 0) return false;
        return true;
    }
};

test "translation agrees with a byte-by-byte one on random maps" {
    var prng: std.Random.DefaultPrng = .init(29);
    const random = prng.random();
    const space = 0x800;
    var memory: [6][0x500]u8 = undefined;
    for (&memory) |*m| random.bytes(m);

    for (0..400) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        var sent: [6]Descriptor = undefined;
        const n = random.intRangeAtMost(usize, 1, sent.len);
        for (sent[0..n], memory[0..n]) |*d, *m| {
            const len = random.intRangeAtMost(usize, 1, 0x400);
            const mask = random.uintLessThan(usize, space);
            d.* = .{
                .ptr = if (random.uintLessThan(u8, 8) == 0) null else m,
                .offset = random.uintAtMost(usize, m.len - len),
                .start = random.uintLessThan(usize, space),
                .select = switch (random.uintLessThan(u8, 4)) {
                    0 => 0,
                    1 => mask,
                    2 => mask & ~@as(usize, 0x3F),
                    else => max_address & ~@as(usize, (@as(usize, 1) << random.uintLessThan(u5, 11)) - 1),
                },
                .disconnect = if (random.boolean()) 0 else mask & random.uintLessThan(usize, space),
                .len = if (random.boolean()) len else std.math.floorPowerOfTwo(usize, len),
                .flags = if (random.boolean()) c.RETRO_MEMDESC_CONST else 0,
            };
            if (random.boolean()) d.start &= d.select;
        }
        var map = try initMap(sent[0..n]);
        defer map.deinit();
        const v: View = .{ .regions = map.regions, .highest = space - 1 };

        const Byte = struct { value: u8, read_only: bool };
        var want: [space]?Byte = @splat(null);
        for (&want, 0..) |*w, addr| for (sent[0..n], memory[0..n]) |*d, *m| {
            const x = Slow.offset(d, addr) orelse continue;
            if (d.ptr != null) w.* = .{ .value = m[@intCast(d.offset + x)], .read_only = d.flags != 0 };
            break;
        };

        for (0..200) |_| {
            const addr = random.uintLessThan(usize, space);
            var got: [space]u8 = undefined;
            const len = random.uintAtMost(usize, if (random.boolean()) 8 else space - addr);
            var unmapped: ?Problem = null;
            var read_only: ?Problem = null;
            for (addr..addr + len) |at| {
                const w: ?Byte = if (at < space) want[at] else null;
                if (w == null and unmapped == null) unmapped = .{ .unmapped = at };
                if (w != null and w.?.read_only and read_only == null) read_only = .{ .read_only = at };
            }
            try testing.expectEqualDeep(unmapped, v.check(addr, len, .read));
            try testing.expectEqualDeep(unmapped orelse read_only, v.check(addr, len, .write));
            try testing.expectEqualDeep(unmapped, v.read(addr, got[0..len]));
            if (unmapped == null) {
                for (got[0..len], want[addr..][0..len]) |g, w| try testing.expectEqual(w.?.value, g);
                try testing.expect(v.equal(addr, got[0..len]));
            }
        }

        const listed = try v.ranges(testing.allocator);
        defer testing.allocator.free(listed);
        var end: u64 = 0;
        for (listed) |r| {
            try testing.expect(r.start >= end and r.len > 0);
            end = r.start + r.len;
            for (want[@intCast(r.start)..@intCast(end)]) |w| try testing.expectEqual(r.read_only, w.?.read_only);
        }
    }
}
