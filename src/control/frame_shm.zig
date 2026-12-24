const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const host = @import("../libretro/host.zig");
const proto = @import("proto.zig");
const registry = @import("registry.zig");

const magic = "TEMUIFRM".*;
const layout_version: u32 = 1;
const slot_count = 2;

const max_initial_side = 4096;

const Header = extern struct {
    magic: [8]u8 = magic,
    version: u32 = layout_version,
    slot_count: u32 = slot_count,
    max_width: u32,
    max_height: u32,
    file_size: u64,
    reserved: [32]u8 = @splat(0),
};

const SlotHeader = extern struct {
    seq: u64 = 0,
    frame: u64 = 0,
    offset: u64,
    width: u32 = 0,
    height: u32 = 0,
};

const Head = extern struct {
    header: Header,
    slots: [slot_count]SlotHeader,
};

comptime {
    std.debug.assert(builtin.cpu.arch.endian() == .little);
    std.debug.assert(@sizeOf(Header) == 64 and @offsetOf(Header, "file_size") == 24);
    std.debug.assert(@sizeOf(SlotHeader) == 32 and @offsetOf(SlotHeader, "width") == 24);
    std.debug.assert(@sizeOf(Head) == 128);
}

pub const Writer = struct {
    io: Io,
    dir: Io.Dir,
    name: registry.FileName(.frame),
    file: Io.File,
    map: Io.File.MemoryMap,
    backed: [slot_count]usize = @splat(0),
    next: u32 = 0,

    pub fn create(io: Io, dir: Io.Dir, name: registry.FileName(.frame), max_width: u32, max_height: u32) !Writer {
        const file = try dir.createFile(io, &name, .{
            .read = true,
            .exclusive = true,
            .permissions = registry.private_file,
        });
        errdefer dir.deleteFile(io, &name) catch {};
        errdefer file.close(io);

        const width = std.math.clamp(max_width, 1, max_initial_side);
        const height = std.math.clamp(max_height, 1, max_initial_side);
        const slot_size = try slotSize(width, height);
        const size = fileSize(slot_size);
        try file.setLength(io, size);
        const first: Head = .{
            .header = .{ .max_width = width, .max_height = height, .file_size = size },
            .slots = .{ .{ .offset = pixelsAt(0, slot_size) }, .{ .offset = pixelsAt(1, slot_size) } },
        };
        try file.writePositionalAll(io, std.mem.asBytes(&first), 0);
        return .{
            .io = io,
            .dir = dir,
            .name = name,
            .file = file,
            .map = try mapFile(io, file, size, .{ .read = true, .write = true }),
        };
    }

    pub fn close(w: *Writer) void {
        w.map.destroy(w.io);
        w.file.close(w.io);
        w.dir.deleteFile(w.io, &w.name) catch {};
        w.* = undefined;
    }

    pub fn publish(w: *Writer, frame: host.Frame, number: u64) !proto.ShmFrame {
        const width = std.math.cast(u32, frame.width) orelse return error.FrameTooBig;
        const height = std.math.cast(u32, frame.height) orelse return error.FrameTooBig;
        std.debug.assert(frame.rgb.len == frame.width * frame.height * 3);
        const max = &w.head().header;
        if (width > max.max_width or height > max.max_height) try w.grow(width, height);
        const i = w.next;
        try w.back(i, frame.rgb);

        const s = &w.head().slots[i];
        const seq = beginWrite(s);
        s.frame = number;
        s.width = width;
        s.height = height;
        @memcpy(w.map.memory[@intCast(s.offset)..][0..frame.rgb.len], frame.rgb);
        endWrite(s, seq);
        w.next = (i + 1) % slot_count;
        return .{ .frame = number, .width = width, .height = height, .slot = i, .seq = seq };
    }

    fn head(w: *const Writer) *Head {
        return @ptrCast(w.map.memory.ptr);
    }

    fn grow(w: *Writer, width: u32, height: u32) !void {
        const max_width = @max(width, w.head().header.max_width);
        const max_height = @max(height, w.head().header.max_height);
        const slot_size = try slotSize(max_width, max_height);
        const size = fileSize(slot_size);
        try w.file.setLength(w.io, size);
        const map = try mapFile(w.io, w.file, size, .{ .read = true, .write = true });
        w.map.destroy(w.io);
        w.map = map;
        w.backed = @splat(0);

        const h = w.head();
        var seqs: [slot_count]u64 = undefined;
        for (&h.slots, &seqs) |*s, *seq| seq.* = beginWrite(s);
        h.header.max_width = max_width;
        h.header.max_height = max_height;
        @atomicStore(u64, &h.header.file_size, size, .monotonic);
        for (&h.slots, seqs, 0..) |*s, seq, i| {
            s.offset = pixelsAt(i, slot_size);
            s.width = 0;
            s.height = 0;
            endWrite(s, seq);
        }
    }

    fn back(w: *Writer, i: u32, rgb: []const u8) !void {
        const have = w.backed[i];
        if (rgb.len <= have) return;
        try w.file.writePositionalAll(w.io, rgb[have..], w.head().slots[i].offset + have);
        w.backed[i] = rgb.len;
    }
};

pub const Reader = struct {
    io: Io,
    file: Io.File,
    map: Io.File.MemoryMap,

    pub const Frame = struct {
        number: u64,
        image: host.Frame,
    };

    pub fn open(io: Io, dir: Io.Dir, name: []const u8) !Reader {
        const file = try dir.openFile(io, name, .{});
        errdefer file.close(io);
        if (try file.length(io) < @sizeOf(Head)) return error.BadFrameFile;
        var map = try mapFile(io, file, @sizeOf(Head), .{ .read = true, .write = false });
        errdefer map.destroy(io);
        const h = &headOf(&map).header;
        if (!std.mem.eql(u8, &h.magic, &magic)) return error.BadFrameFile;
        if (h.version != layout_version) return error.UnsupportedFrameFile;
        if (h.slot_count != slot_count) return error.BadFrameFile;
        return .{ .io = io, .file = file, .map = map };
    }

    pub fn close(r: *Reader) void {
        r.map.destroy(r.io);
        r.file.close(r.io);
        r.* = undefined;
    }

    pub fn read(r: *Reader, gpa: Allocator, buf: *std.ArrayList(u8), slot: u32, seq: u64) !Frame {
        const f = try r.copy(gpa, buf, slot, seq);
        try r.check(slot, seq);
        return f;
    }

    fn copy(r: *Reader, gpa: Allocator, buf: *std.ArrayList(u8), slot: u32, seq: u64) !Frame {
        if (slot >= slot_count) return error.BadFrameFile;
        if (seq == 0 or seq % 2 != 0) return error.Torn;
        if (@atomicLoad(u64, &headOf(&r.map).slots[slot].seq, .acquire) != seq) return error.Torn;
        const size = @atomicLoad(u64, &headOf(&r.map).header.file_size, .monotonic);
        if (size != r.map.memory.len) try r.remap(size);

        const s = loadOnce(SlotHeader, &headOf(&r.map).slots[slot]);
        const len = @as(u128, s.width) * s.height * 3;
        if (s.offset < @sizeOf(Head) or s.offset + len > r.map.memory.len) {
            try r.check(slot, seq);
            return error.BadFrameFile;
        }
        const n: usize = @intCast(len);
        try buf.resize(gpa, n);
        @memcpy(buf.items, r.map.memory[@intCast(s.offset)..][0..n]);
        return .{ .number = s.frame, .image = .{ .width = s.width, .height = s.height, .rgb = buf.items } };
    }

    fn check(r: *const Reader, slot: u32, seq: u64) error{Torn}!void {
        orderLoadsAndStores();
        if (@atomicLoad(u64, &headOf(&r.map).slots[slot].seq, .monotonic) != seq) return error.Torn;
    }

    fn remap(r: *Reader, size: u64) !void {
        if (size < @sizeOf(Head) or size > try r.file.length(r.io)) return error.BadFrameFile;
        const map = try mapFile(r.io, r.file, size, .{ .read = true, .write = false });
        r.map.destroy(r.io);
        r.map = map;
    }

    fn headOf(map: *const Io.File.MemoryMap) *const Head {
        return @ptrCast(map.memory.ptr);
    }
};

fn loadOnce(T: type, shared: *const T) T {
    return @as(*const volatile T, shared).*;
}

fn beginWrite(s: *SlotHeader) u64 {
    const seq = s.seq;
    @atomicStore(u64, &s.seq, seq + 1, .monotonic);
    orderLoadsAndStores();
    return seq + 2;
}

fn endWrite(s: *SlotHeader, seq: u64) void {
    @atomicStore(u64, &s.seq, seq, .release);
}

inline fn orderLoadsAndStores() void {
    switch (builtin.cpu.arch) {
        .aarch64 => asm volatile ("dmb ish" ::: .{ .memory = true }),
        .x86_64 => asm volatile ("" ::: .{ .memory = true }),
        else => @compileError("no fence for this CPU"),
    }
}

fn slotSize(width: u32, height: u32) error{FrameTooBig}!u64 {
    const bytes = @as(u128, width) * height * 3;
    if (bytes > 1 << 40) return error.FrameTooBig;
    return std.mem.alignForward(u64, @intCast(bytes), 64);
}

fn pixelsAt(slot: usize, slot_size: u64) u64 {
    return @sizeOf(Head) + slot * slot_size;
}

fn fileSize(slot_size: u64) u64 {
    return pixelsAt(slot_count, slot_size);
}

fn mapFile(io: Io, file: Io.File, size: u64, protection: std.process.MemoryProtection) !Io.File.MemoryMap {
    var map = try file.createMemoryMap(io, .{ .len = @intCast(size), .protection = protection, .populate = false });
    if (map.section == null) {
        map.destroy(io);
        return error.MappingUnsupported;
    }
    return map;
}

const testing = std.testing;
const wait = @import("../testing/wait.zig");
const tmp_mod = @import("../testing/tmp.zig");

const test_name: registry.FileName(.frame) = "abcdef.frame".*;

fn solid(width: usize, height: usize, value: u8) !host.Frame {
    const rgb = try testing.allocator.alloc(u8, width * height * 3);
    @memset(rgb, value);
    return .{ .width = width, .height = height, .rgb = rgb };
}

fn publishSolid(w: *Writer, width: usize, height: usize, value: u8) !proto.ShmFrame {
    const f = try solid(width, height, value);
    defer testing.allocator.free(f.rgb);
    return w.publish(f, value);
}

fn expectSolid(r: *Reader, at: proto.ShmFrame, width: usize, height: usize, value: u8) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    const f = try r.read(testing.allocator, &buf, at.slot, at.seq);
    try testing.expectEqual(value, f.number);
    try testing.expectEqual(width, f.image.width);
    try testing.expectEqual(height, f.image.height);
    try testing.expectEqual(width * height * 3, f.image.rgb.len);
    try testing.expect(std.mem.allEqual(u8, f.image.rgb, value));
}

test "a published frame reads back, and the last two stay readable" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var w: Writer = try .create(testing.io, tmp.dir, test_name, 8, 6);
    defer w.close();
    var r: Reader = try .open(testing.io, tmp.dir, &test_name);
    defer r.close();

    var rgb: [4 * 3 * 3]u8 = undefined;
    for (&rgb, 0..) |*b, i| b.* = @intCast(i);
    const a = try w.publish(.{ .width = 4, .height = 3, .rgb = &rgb }, 7);
    try testing.expectEqual(proto.ShmFrame{ .frame = 7, .width = 4, .height = 3, .slot = 0, .seq = 2 }, a);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    const f = try r.read(testing.allocator, &buf, a.slot, a.seq);
    try testing.expectEqual(7, f.number);
    try testing.expectEqual(4, f.image.width);
    try testing.expectEqual(3, f.image.height);
    try testing.expectEqualSlices(u8, &rgb, f.image.rgb);

    const b = try publishSolid(&w, 8, 6, 8);
    try testing.expectEqual(1, b.slot);
    try expectSolid(&r, b, 8, 6, 8);
    _ = try r.read(testing.allocator, &buf, a.slot, a.seq);

    const c = try publishSolid(&w, 2, 2, 9);
    try testing.expectEqual(a.slot, c.slot);
    try testing.expectError(error.Torn, r.read(testing.allocator, &buf, a.slot, a.seq));
    try expectSolid(&r, b, 8, 6, 8);
    try expectSolid(&r, c, 2, 2, 9);

    if (builtin.os.tag != .windows) {
        const st = try tmp.dir.statFile(testing.io, &test_name, .{});
        try testing.expectEqual(0o600, st.permissions.toMode() & 0o777);
    }
}

test "a slot rewritten between the copy and the check is torn" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var w: Writer = try .create(testing.io, tmp.dir, test_name, 8, 6);
    defer w.close();
    var r: Reader = try .open(testing.io, tmp.dir, &test_name);
    defer r.close();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);

    const a = try publishSolid(&w, 8, 6, 1);
    _ = try r.copy(testing.allocator, &buf, a.slot, a.seq);
    try r.check(a.slot, a.seq);
    _ = try publishSolid(&w, 8, 6, 2);
    try r.check(a.slot, a.seq);
    _ = try publishSolid(&w, 8, 6, 3);
    try testing.expectError(error.Torn, r.check(a.slot, a.seq));

    const b = try publishSolid(&w, 8, 6, 4);
    _ = try r.copy(testing.allocator, &buf, b.slot, b.seq);
    const seq = beginWrite(&w.head().slots[b.slot]);
    try testing.expectError(error.Torn, r.check(b.slot, b.seq));
    try testing.expectError(error.Torn, r.read(testing.allocator, &buf, b.slot, b.seq + 1));
    endWrite(&w.head().slots[b.slot], seq);

    try testing.expectError(error.Torn, r.read(testing.allocator, &buf, 0, 0));
    try testing.expectError(error.Torn, r.read(testing.allocator, &buf, 0, 1000));
    try testing.expectError(error.BadFrameFile, r.read(testing.allocator, &buf, slot_count, 2));
}

test "a frame the disk has no room for is an error before the mapping is touched, and the next one can succeed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var w: Writer = try .create(testing.io, tmp.dir, test_name, 8, 6);
    defer w.close();
    var r: Reader = try .open(testing.io, tmp.dir, &test_name);
    defer r.close();
    const a = try publishSolid(&w, 8, 6, 1);

    const unwritable = try tmp.dir.openFile(testing.io, &test_name, .{});
    defer unwritable.close(testing.io);
    const file = w.file;
    w.file = unwritable;
    const refused = publishSolid(&w, 8, 6, 2);
    w.file = file;
    if (refused) |_| return error.StoredWithoutRoom else |_| {}
    try testing.expectEqual(0, w.head().slots[1].seq);
    try expectSolid(&r, a, 8, 6, 1);

    const b = try publishSolid(&w, 8, 6, 3);
    try testing.expectEqual(1, b.slot);
    try expectSolid(&r, b, 8, 6, 3);
}

test "a larger frame grows the file, and the reader follows" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var w: Writer = try .create(testing.io, tmp.dir, test_name, 0, 0);
    defer w.close();
    var r: Reader = try .open(testing.io, tmp.dir, &test_name);
    defer r.close();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);

    const small = try publishSolid(&w, 2, 2, 1);
    try expectSolid(&r, small, 2, 2, 1);
    _ = try r.copy(testing.allocator, &buf, small.slot, small.seq);
    const wide = try publishSolid(&w, 300, 10, 2);
    try testing.expectError(error.Torn, r.check(small.slot, small.seq));
    try expectSolid(&r, wide, 300, 10, 2);

    const high = try publishSolid(&w, 10, 200, 3);
    try expectSolid(&r, high, 10, 200, 3);
    const size = w.map.memory.len;
    const both = try publishSolid(&w, 300, 200, 4);
    try testing.expectEqual(size, w.map.memory.len);
    try expectSolid(&r, high, 10, 200, 3);
    try expectSolid(&r, both, 300, 200, 4);
    try testing.expectEqual(300, w.head().header.max_width);
    try testing.expectEqual(200, w.head().header.max_height);

    var late: Reader = try .open(testing.io, tmp.dir, &test_name);
    defer late.close();
    try expectSolid(&late, both, 300, 200, 4);
}

test "an absurd maximum size doesn't make an absurd file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const max = std.math.maxInt(u32);
    var w: Writer = try .create(testing.io, tmp.dir, test_name, max, max);
    defer w.close();
    try testing.expectEqual(2 * 3 * max_initial_side * max_initial_side + @sizeOf(Head), w.map.memory.len);
    var r: Reader = try .open(testing.io, tmp.dir, &test_name);
    defer r.close();
    try expectSolid(&r, try publishSolid(&w, 4, 4, 5), 4, 4, 5);
}

test "closing removes the file" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .create(testing.io, tmp.dir, test_name, 8, 6);
    try testing.expectError(error.PathAlreadyExists, Writer.create(testing.io, tmp.dir, test_name, 8, 6));
    const at = try publishSolid(&w, 8, 6, 1);
    {
        var r: Reader = try .open(testing.io, tmp.dir, &test_name);
        defer r.close();
        try expectSolid(&r, at, 8, 6, 1);
    }
    w.close();
    try testing.expectEqual(0, try tmp_mod.countEntries(tmp.dir));
    try testing.expectError(error.FileNotFound, Reader.open(testing.io, tmp.dir, &test_name));
}

test "a reader outlives the instance" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var w: Writer = try .create(testing.io, tmp.dir, test_name, 8, 6);
    const at = try publishSolid(&w, 8, 6, 1);
    var r: Reader = try .open(testing.io, tmp.dir, &test_name);
    defer r.close();
    try expectSolid(&r, at, 8, 6, 1);
    w.close();
    try testing.expectEqual(0, try tmp_mod.countEntries(tmp.dir));
    try expectSolid(&r, at, 8, 6, 1);
}

test "files that aren't frame files are refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const good: Head = .{
        .header = .{ .max_width = 1, .max_height = 1, .file_size = @sizeOf(Head) + 128 },
        .slots = .{ .{ .seq = 2, .offset = @sizeOf(Head), .width = 1, .height = 1 }, .{ .offset = @sizeOf(Head) + 64 } },
    };
    const Case = struct { head: Head, open: ?anyerror = null };
    var cases: [7]Case = @splat(.{ .head = good });
    cases[0].head.header.magic[0] = 'x';
    cases[0].open = error.BadFrameFile;
    cases[1].head.header.version = 2;
    cases[1].open = error.UnsupportedFrameFile;
    cases[2].head.header.slot_count = 3;
    cases[2].open = error.BadFrameFile;
    cases[3].head.header.file_size = 1 << 40;
    cases[4].head.header.file_size = 1;
    cases[5].head.slots[0].offset = 8;
    cases[6].head.slots[0].width = std.math.maxInt(u32);
    cases[6].head.slots[0].height = std.math.maxInt(u32);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    for (cases) |c| {
        const pixels: [128]u8 = @splat(0);
        const bytes = std.mem.toBytes(c.head) ++ pixels;
        try tmp.dir.writeFile(testing.io, .{ .sub_path = &test_name, .data = &bytes });
        if (c.open) |err| {
            try testing.expectError(err, Reader.open(testing.io, tmp.dir, &test_name));
            continue;
        }
        var r: Reader = try .open(testing.io, tmp.dir, &test_name);
        defer r.close();
        try testing.expectError(error.BadFrameFile, r.read(testing.allocator, &buf, 0, 2));
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = &test_name, .data = "TEMUIFRM" });
    try testing.expectError(error.BadFrameFile, Reader.open(testing.io, tmp.dir, &test_name));
}

test "a reader racing the instance gets whole frames or none" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var w: Writer = try .create(testing.io, tmp.dir, test_name, 64, 64);
    defer w.close();
    var r: Reader = try .open(testing.io, tmp.dir, &test_name);
    defer r.close();

    const Shared = struct {
        latest: std.atomic.Value(u64) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),
        failed: std.atomic.Value(bool) = .init(false),

        fn run(s: *@This(), writer: *Writer) void {
            s.publishAll(writer) catch |err| {
                std.debug.print("publishing failed: {t}\n", .{err});
                s.failed.store(true, .release);
            };
        }

        fn publishAll(s: *@This(), writer: *Writer) !void {
            var n: usize = 0;
            while (!s.stop.load(.acquire)) : (n += 1) {
                const side = 64 + @min(n / 64, 64);
                const at = try publishSolid(writer, side, side, @truncate(n));
                s.latest.store(at.seq * 2 + at.slot, .release);
            }
        }
    };
    var shared: Shared = .{};
    const t: std.Thread = try .spawn(.{}, Shared.run, .{ &shared, &w });
    defer t.join();
    defer shared.stop.store(true, .release);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    const d: wait.Deadline = .start(testing.io, "whole frames");
    var whole: usize = 0;
    while (whole < 500) {
        if (d.expired()) return error.TestTimeout;
        if (shared.failed.load(.acquire)) return error.PublishFailed;
        const latest = shared.latest.load(.acquire);
        if (latest == 0) continue;
        const f = r.read(testing.allocator, &buf, @intCast(latest % 2), latest / 2) catch |err| switch (err) {
            error.Torn => continue,
            else => |e| return e,
        };
        try testing.expectEqual(f.image.width, f.image.height);
        try testing.expect(std.mem.allEqual(u8, f.image.rgb, @intCast(f.number)));
        whole += 1;
    }
}
