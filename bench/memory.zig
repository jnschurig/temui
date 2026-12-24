const std = @import("std");
const temui = @import("temui");
const bench_options = @import("bench_options");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const memmap = temui.memory.memmap;
const layouts = temui.memory.layouts;
const fixtures = temui.memory.fixtures;

const mib = 1024 * 1024;

pub const Result = struct {
    type: []const u8 = "memory",
    optimize: []const u8 = bench_options.optimize,
    map: []const u8,
    regions: usize,
    bytes: usize,
    reads: u64,
    ns_min: f64,
    ns_median: f64,
    ns_max: f64,
};

const Source = union(enum) {
    map: memmap.View,
    layout: struct { layout: layouts.Layout, given: layouts.Given },

    fn read(s: *const Source, addr: u64, out: []u8) ?memmap.Problem {
        switch (s.*) {
            .map => |v| return v.read(addr, out),
            .layout => |*l| {
                var regions: layouts.Regions = undefined;
                const v: memmap.View = .{ .regions = l.layout.regions(&l.given, &regions).?, .highest = l.layout.highest };
                return v.read(addr, out);
            },
        }
    }
};

const Case = struct {
    name: []const u8,
    source: Source,
    regions: usize,
    start: u64 = 0,
    len: usize,
};

fn single(arena: Allocator, d: memmap.Descriptor) !memmap.View {
    const sent = [_]memmap.Descriptor{d};
    const map: memmap.Map = try .init(arena, &.{ .descriptors = &sent, .num_descriptors = sent.len });
    return .{ .regions = map.regions };
}

fn recorded(arena: Allocator, core: fixtures.Core, highest: u32) !memmap.View {
    const sent = try arena.alloc(memmap.Descriptor, core.descriptors.len);
    for (sent, core.descriptors) |*d, f| {
        d.* = .{
            .flags = f.flags,
            .ptr = if (f.null_ptr) null else (try zeroed(arena, f.offset + f.len)).ptr,
            .offset = f.offset,
            .start = f.start,
            .select = f.select,
            .disconnect = f.disconnect,
            .len = f.len,
            .@"addrspace" = if (f.name) |n| n.ptr else null,
        };
    }
    const map: memmap.Map = try .init(arena, &.{ .descriptors = sent.ptr, .num_descriptors = @intCast(sent.len) });
    return .{ .regions = map.regions, .highest = highest };
}

fn zeroed(arena: Allocator, len: usize) ![]u8 {
    const bytes = try arena.alloc(u8, len);
    @memset(bytes, 0);
    return bytes;
}

fn cases(arena: Allocator) ![4]Case {
    const buffer = try zeroed(arena, 2 * mib);
    const plain = try single(arena, .{ .ptr = buffer.ptr, .len = buffer.len });
    const split = try single(arena, .{ .ptr = buffer.ptr, .select = 0xE00000, .disconnect = 1, .len = mib });
    const sameboy = try recorded(arena, fixtures.sameboy_gbc, layouts.of(.gbc).highest);
    const snes = layouts.of(.snes);
    return .{
        .{ .name = "one plain region", .source = .{ .map = plain }, .regions = plain.regions.len, .len = mib },
        .{ .name = "sameboy, GBC", .source = .{ .map = sameboy }, .regions = sameboy.regions.len, .len = 0xE000 },
        .{
            .name = "SNES fallback",
            .source = .{ .layout = .{ .layout = snes, .given = .init(.{ .save_ram = null, .system_ram = try zeroed(arena, 0x20000), .video_ram = null }) } },
            .regions = snes.pieces.?.len,
            .start = 0x7E0000,
            .len = 0x20000,
        },
        .{ .name = "every byte apart", .source = .{ .map = split }, .regions = split.regions.len, .len = mib },
    };
}

pub fn run(gpa: Allocator, io: Io, rounds: u32, round_ns: i96, out: *Io.Writer, jw: ?*Io.Writer) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const buffer = try arena.alloc(u8, mib);
    const samples = try arena.alloc(f64, rounds);
    try out.print("temui-bench memory ({s}): bus reads, {d} rounds\n\n", .{ bench_options.optimize, rounds });
    try out.print("{s:<18} {s:>7} {s:>9} {s:>12} {s:>12} {s:>12} {s:>10}\n", .{ "map", "regions", "bytes", "median ns", "min ns", "max ns", "GiB/s" });
    for (try cases(arena)) |c| {
        for ([_]usize{ c.len, 1 }) |len| {
            const r = try measure(io, c, buffer[0..len], samples, round_ns);
            std.log.info("memory: {f}", .{std.json.fmt(r, .{})});
            if (jw) |w| {
                try std.json.Stringify.value(r, .{}, w);
                try w.writeByte('\n');
                try w.flush();
            }
            try out.print("{s:<18} {d:>7} {d:>9} {d:>12.1} {d:>12.1} {d:>12.1} {d:>10.2}\n", .{
                r.map,                                                                 r.regions, r.bytes, r.ns_median, r.ns_min, r.ns_max,
                @as(f64, @floatFromInt(r.bytes)) / r.ns_median * 1e9 / (1024.0 * mib),
            });
            try out.flush();
        }
    }
}

fn measure(io: Io, c: Case, buffer: []u8, samples: []f64, round_ns: i96) !Result {
    var addrs: [1024]u64 = undefined;
    var prng: std.Random.DefaultPrng = .init(29);
    for (&addrs) |*a| a.* = c.start + prng.random().uintLessThan(u64, c.len - buffer.len + 1);

    var reads: u64 = 1;
    while (try time(io, c, buffer, &addrs, reads) < round_ns) reads *= 2;
    for (samples) |*s| s.* = @as(f64, @floatFromInt(try time(io, c, buffer, &addrs, reads))) / @as(f64, @floatFromInt(reads));
    std.mem.sortUnstable(f64, samples, {}, std.sort.asc(f64));
    return .{
        .map = c.name,
        .regions = c.regions,
        .bytes = buffer.len,
        .reads = reads,
        .ns_min = samples[0],
        .ns_median = samples[samples.len / 2],
        .ns_max = samples[samples.len - 1],
    };
}

fn time(io: Io, c: Case, buffer: []u8, addrs: []const u64, reads: u64) !i96 {
    const t0 = Io.Clock.awake.now(io).nanoseconds;
    for (0..reads) |i| {
        if (c.source.read(addrs[i % addrs.len], buffer) != null) return error.Unmapped;
        std.mem.doNotOptimizeAway(buffer.ptr);
    }
    return Io.Clock.awake.now(io).nanoseconds - t0;
}

test "every map is readable where the bench reads it, and gives two results" {
    const gpa = std.testing.allocator;
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jaw: Io.Writer.Allocating = .init(gpa);
    defer jaw.deinit();
    try run(gpa, std.testing.io, 1, 1, &aw.writer, &jaw.writer);
    try std.testing.expectEqual(2 * 4, std.mem.countScalar(u8, jaw.written(), '\n'));
}
