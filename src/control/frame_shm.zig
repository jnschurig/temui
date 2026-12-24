//! The shared-memory frame file (D6, `docs/protocol.md`): `<id>.frame` in
//! the runtime directory, written by the instance (`Writer`) and mapped by
//! local clients (`Reader`), so a frame costs one copy on each side and
//! never goes through the socket. Little-endian:
//!
//!     Header              `Header`, 64 bytes
//!     SlotHeader × 2      `SlotHeader`, 32 bytes each
//!     pixels              packed RGB24, each slot's at its `offset`
//!
//! Frames go into the two slots in turn. A slot's `seq` is odd while it is
//! being written and goes up by 2 with every frame, so a reader that finds
//! the same even number before and after its copy has a whole frame; one that
//! doesn't was too slow (error.Torn) and asks for a newer one.
//!
//! The file only ever grows, when a frame doesn't fit. That moves the
//! pixels, so both slots change their `seq` first; `file_size` then tells a
//! reader to map the file again.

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

/// The most pixels per side to make room for up front. A core may claim any
/// maximum; a frame that really is larger grows the file.
const max_initial_side = 4096;

const Header = extern struct {
    magic: [8]u8 = magic,
    version: u32 = layout_version,
    slot_count: u32 = slot_count,
    /// The widest and the highest frame the file has room for.
    max_width: u32,
    max_height: u32,
    /// How much of the file to map.
    file_size: u64,
    reserved: [32]u8 = @splat(0),
};

const SlotHeader = extern struct {
    /// 0: never written.
    seq: u64 = 0,
    /// The frame's number (`Engine.frame_number`).
    frame: u64 = 0,
    /// Where its pixels start in the file.
    offset: u64,
    width: u32 = 0,
    height: u32 = 0,
};

/// All of the file but the pixels.
const Head = extern struct {
    header: Header,
    slots: [slot_count]SlotHeader,
};

comptime {
    // The layout is what other programs read.
    std.debug.assert(builtin.cpu.arch.endian() == .little);
    std.debug.assert(@sizeOf(Header) == 64 and @offsetOf(Header, "file_size") == 24);
    std.debug.assert(@sizeOf(SlotHeader) == 32 and @offsetOf(SlotHeader, "width") == 24);
    std.debug.assert(@sizeOf(Head) == 128);
}

/// The instance's side.
pub const Writer = struct {
    io: Io,
    /// The runtime directory; borrowed.
    dir: Io.Dir,
    name: registry.FileName(.frame),
    file: Io.File,
    map: Io.File.MemoryMap,
    /// How much of each slot's room the filesystem has really set aside.
    backed: [slot_count]usize = @splat(0),
    /// The slot the next frame goes to.
    next: u32 = 0,

    /// Creates the file, with room for frames of `max_width` × `max_height`.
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
        // Written, not mapped, so that a full disk is an error (`back`).
        try file.writePositionalAll(io, std.mem.asBytes(&first), 0);
        return .{
            .io = io,
            .dir = dir,
            .name = name,
            .file = file,
            .map = try mapFile(io, file, size, .{ .read = true, .write = true }),
        };
    }

    /// Unmaps and deletes the file. Clients that have it mapped keep their
    /// mapping. Should the deletion fail, the entry's removal
    /// (`registry.zig`) tries again and logs it.
    pub fn close(w: *Writer) void {
        w.map.destroy(w.io);
        w.file.close(w.io);
        w.dir.deleteFile(w.io, &w.name) catch {};
        w.* = undefined;
    }

    /// Copies a frame into the next slot and says where it is. After an
    /// error no slot holds part of a frame, and the next one can succeed.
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

    /// Makes room for frames of `width` × `height` beside those there was
    /// room for. Neither slot holds a frame afterwards.
    fn grow(w: *Writer, width: u32, height: u32) !void {
        const max_width = @max(width, w.head().header.max_width);
        const max_height = @max(height, w.head().header.max_height);
        const slot_size = try slotSize(max_width, max_height);
        const size = fileSize(slot_size);
        try w.file.setLength(w.io, size);
        const map = try mapFile(w.io, w.file, size, .{ .read = true, .write = true });
        // Nothing fails from here on. The same file, mapped twice.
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

    /// Has the filesystem set aside the space slot `i` needs for `rgb`. The
    /// file starts as a hole, and storing to a hole through the mapping when
    /// the disk is full kills the process (SIGBUS); a write only fails.
    fn back(w: *Writer, i: u32, rgb: []const u8) !void {
        const have = w.backed[i];
        if (rgb.len <= have) return;
        // Past every frame the slot has held, so no reader looks there.
        try w.file.writePositionalAll(w.io, rgb[have..], w.head().slots[i].offset + have);
        w.backed[i] = rgb.len;
    }
};

/// A client's side.
pub const Reader = struct {
    io: Io,
    file: Io.File,
    map: Io.File.MemoryMap,

    pub const Frame = struct {
        number: u64,
        /// Its pixels are in the caller's buffer.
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

    /// Copies the frame a reply or event put in `slot` as `seq` into `buf`.
    /// error.Torn when the instance has reused the slot since, or did so
    /// during the copy.
    pub fn read(r: *Reader, gpa: Allocator, buf: *std.ArrayList(u8), slot: u32, seq: u64) !Frame {
        const f = try r.copy(gpa, buf, slot, seq);
        try r.check(slot, seq);
        return f;
    }

    /// `read` before its last check: what it returns may be torn.
    fn copy(r: *Reader, gpa: Allocator, buf: *std.ArrayList(u8), slot: u32, seq: u64) !Frame {
        if (slot >= slot_count) return error.BadFrameFile;
        // Never written, or being written.
        if (seq == 0 or seq % 2 != 0) return error.Torn;
        // The slot's number first: when it is the one asked for, the header
        // is at least as new as the frame.
        if (@atomicLoad(u64, &headOf(&r.map).slots[slot].seq, .acquire) != seq) return error.Torn;
        const size = @atomicLoad(u64, &headOf(&r.map).header.file_size, .monotonic);
        if (size != r.map.memory.len) try r.remap(size);

        const s = loadOnce(SlotHeader, &headOf(&r.map).slots[slot]);
        const len = @as(u128, s.width) * s.height * 3;
        if (s.offset < @sizeOf(Head) or s.offset + len > r.map.memory.len) {
            // Either half of an update, or not a frame file at all.
            try r.check(slot, seq);
            return error.BadFrameFile;
        }
        const n: usize = @intCast(len);
        try buf.resize(gpa, n);
        @memcpy(buf.items, r.map.memory[@intCast(s.offset)..][0..n]);
        return .{ .number = s.frame, .image = .{ .width = s.width, .height = s.height, .rgb = buf.items } };
    }

    /// Whether what was copied from `slot` so far is all of `seq`'s frame.
    fn check(r: *const Reader, slot: u32, seq: u64) error{Torn}!void {
        orderLoadsAndStores();
        if (@atomicLoad(u64, &headOf(&r.map).slots[slot].seq, .monotonic) != seq) return error.Torn;
    }

    fn remap(r: *Reader, size: u64) !void {
        // Touching a mapping past the file's end kills the process.
        if (size < @sizeOf(Head) or size > try r.file.length(r.io)) return error.BadFrameFile;
        const map = try mapFile(r.io, r.file, size, .{ .read = true, .write = false });
        r.map.destroy(r.io);
        r.map = map;
    }

    fn headOf(map: *const Io.File.MemoryMap) *const Head {
        return @ptrCast(map.memory.ptr);
    }
};

/// What is checked is then what is used, though the instance may be writing.
fn loadOnce(T: type, shared: *const T) T {
    return @as(*const volatile T, shared).*;
}

/// Marks a slot as being written, before anything in it changes, and returns
/// the number for `endWrite`.
fn beginWrite(s: *SlotHeader) u64 {
    const seq = s.seq;
    @atomicStore(u64, &s.seq, seq + 1, .monotonic);
    orderLoadsAndStores();
    return seq + 2;
}

/// Marks a slot as holding `seq`'s frame, once all of it is there.
fn endWrite(s: *SlotHeader, seq: u64) void {
    @atomicStore(u64, &s.seq, seq, .release);
}

/// Keeps the loads and the stores before it before those after it, for the
/// compiler and the CPU: what `@atomicStore` and `@atomicLoad` alone can't
/// say about a store followed by a copy, or a copy followed by a load.
inline fn orderLoadsAndStores() void {
    switch (builtin.cpu.arch) {
        .aarch64 => asm volatile ("dmb ish" ::: .{ .memory = true }),
        // The CPU keeps stores in order, and loads.
        .x86_64 => asm volatile ("" ::: .{ .memory = true }),
        else => @compileError("no fence for this CPU"),
    }
}

fn slotSize(width: u32, height: u32) error{FrameTooBig}!u64 {
    const bytes = @as(u128, width) * height * 3;
    // No real frame; and below this, file sizes can't overflow.
    if (bytes > 1 << 40) return error.FrameTooBig;
    return std.mem.alignForward(u64, @intCast(bytes), 64);
}

fn pixelsAt(slot: usize, slot_size: u64) u64 {
    return @sizeOf(Head) + slot * slot_size;
}

fn fileSize(slot_size: u64) u64 {
    return pixelsAt(slot_count, slot_size);
}

/// Maps the start of the file, shared with everyone who has it mapped.
fn mapFile(io: Io, file: Io.File, size: u64, protection: std.process.MemoryProtection) !Io.File.MemoryMap {
    var map = try file.createMemoryMap(io, .{ .len = @intCast(size), .protection = protection, .populate = false });
    // Where the file can't be mapped, std hands out a private copy instead.
    if (map.section == null) {
        map.destroy(io);
        return error.MappingUnsupported;
    }
    return map;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const wait = @import("../testing/wait.zig");
const tmp_mod = @import("../testing/tmp.zig");

const test_name: registry.FileName(.frame) = "abcdef.frame".*;

/// A frame whose every byte is `value`; free its `rgb`.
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

/// Reads `at` and checks that it is `publishSolid`'s frame.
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

    // Every pixel in its place.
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

    // The third takes the first one's slot.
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
    // The other slot's frame doesn't touch it, the one after does.
    _ = try publishSolid(&w, 8, 6, 2);
    try r.check(a.slot, a.seq);
    _ = try publishSolid(&w, 8, 6, 3);
    try testing.expectError(error.Torn, r.check(a.slot, a.seq));

    // So does one that is only half written.
    const b = try publishSolid(&w, 8, 6, 4);
    _ = try r.copy(testing.allocator, &buf, b.slot, b.seq);
    const seq = beginWrite(&w.head().slots[b.slot]);
    try testing.expectError(error.Torn, r.check(b.slot, b.seq));
    try testing.expectError(error.Torn, r.read(testing.allocator, &buf, b.slot, b.seq + 1));
    endWrite(&w.head().slots[b.slot], seq);

    // Nor are there frames nobody published.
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
    // A core may claim no size at all.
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
    // Growing moves the other slot too.
    try testing.expectError(error.Torn, r.check(small.slot, small.seq));
    try expectSolid(&r, wide, 300, 10, 2);

    // Room for the widest and the highest at once.
    const high = try publishSolid(&w, 10, 200, 3);
    try expectSolid(&r, high, 10, 200, 3);
    const size = w.map.memory.len;
    const both = try publishSolid(&w, 300, 200, 4);
    try testing.expectEqual(size, w.map.memory.len);
    try expectSolid(&r, high, 10, 200, 3);
    try expectSolid(&r, both, 300, 200, 4);
    try testing.expectEqual(300, w.head().header.max_width);
    try testing.expectEqual(200, w.head().header.max_height);

    // One that opens it now sees the same.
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
    // One per instance.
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
    // Past the file's end, or in the wrong place.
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
        /// The newest frame's `seq * 2 + slot`; 0 before the first.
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
                // Now and then a larger one, up to a limit: the file grows
                // while the reader has it mapped.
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
