const std = @import("std");
const builtin = @import("builtin");
const layout = @import("layout.zig");
const sgr = @import("sgr.zig");
const caps = @import("../term/caps.zig");
const kitty_objects = @import("../term/kitty_objects.zig");

const Io = std.Io;
const c = std.c;
const flate = std.compress.flate;
const log = std.log.scoped(.render);

const Rect = layout.Rect;
const Frame = layout.Frame;
const CellPx = caps.CellPx;
const Transport = caps.Transport;

pub const posix = builtin.os.tag != .windows;

const chunk_len = 4096;
const raw_chunk_len = chunk_len / 4 * 3;
const b64 = std.base64.standard.Encoder;

const object_ttl_ns: i96 = 5 * std.time.ns_per_s;

var next_pair: std.atomic.Value(u32) = .init(0);

pub const Options = struct {
    tmp_dir: ?[]const u8 = null,
    prefix: []const u8 = "temui",
    pair: ?u32 = null,
    z: i32 = 0,
};

const Object = struct { transport: Transport, serial: u64, created_ns: i96 };

pub const Kitty = struct {
    gpa: std.mem.Allocator,
    io: Io,
    cell_px: CellPx,
    z: i32,
    pair: u32,
    ids: [2]u32,
    next: u1 = 0,
    placed: [2]bool = .{ false, false },
    used: [2]bool = .{ false, false },
    transports: caps.Order,
    current: u8 = 0,
    tmp_dir: []u8,
    prefix: []u8,
    pid: i32,
    serial: u64 = 0,
    objects: std.ArrayList(Object) = .empty,
    obj_head: usize = 0,
    rgba: []u8 = &.{},
    compressed: Io.Writer.Allocating,
    window: []u8 = &.{},
    last: ?struct { rect: Rect, box: Rect } = null,

    pub fn init(gpa: std.mem.Allocator, io: Io, cell_px: CellPx, transports: caps.Order, opts: Options) !Kitty {
        var order: caps.Order = .{};
        for (transports.slice()) |t| {
            if (t == .zlib or posix) order.buf[order.len] = t else continue;
            order.len += 1;
        }
        std.debug.assert(std.mem.findScalar(Transport, order.slice(), .zlib) != null);

        const tmp_dir = try gpa.dupe(u8, std.mem.trimEnd(u8, opts.tmp_dir orelse kitty_objects.defaultTmpDir(), "/"));
        errdefer gpa.free(tmp_dir);
        const prefix = try gpa.dupe(u8, opts.prefix);
        errdefer gpa.free(prefix);
        const pair = opts.pair orelse next_pair.fetchAdd(1, .monotonic);
        return .{
            .gpa = gpa,
            .io = io,
            .cell_px = cell_px,
            .z = opts.z,
            .pair = pair,
            .ids = .{ 2 * pair + 1, 2 * pair + 2 },
            .transports = order,
            .compressed = .init(gpa),
            .tmp_dir = tmp_dir,
            .prefix = prefix,
            .pid = if (posix) c.getpid() else 0,
        };
    }

    pub fn deinit(k: *Kitty) void {
        k.reap(std.math.maxInt(i96));
        k.objects.deinit(k.gpa);
        k.gpa.free(k.rgba);
        k.compressed.deinit();
        k.gpa.free(k.window);
        k.gpa.free(k.tmp_dir);
        k.gpa.free(k.prefix);
        k.* = undefined;
    }

    pub fn clear(k: *Kitty, w: *Io.Writer) !void {
        for (k.ids, k.used) |id, used| {
            if (used) try w.print("\x1b_Ga=d,d=I,i={d},q=2\x1b\\", .{id});
        }
        if (k.last) |l| try sgr.clearRect(w, l.rect);
        k.used = .{ false, false };
        k.placed = .{ false, false };
        k.last = null;
    }

    pub fn invalidate(k: *Kitty) void {
        k.last = null;
    }

    pub fn setCellPx(k: *Kitty, cell_px: CellPx) void {
        k.cell_px = cell_px;
        k.invalidate();
    }

    pub fn transport(k: *const Kitty) Transport {
        return k.transports.slice()[k.current];
    }

    pub fn present(k: *Kitty, w: *Io.Writer, frame: Frame, rect: Rect, aspect: ?f32) !void {
        if (frame.isEmpty() or rect.isEmpty()) return;
        const box = layout.fit(rect, k.cell_px, aspect orelse frame.aspect());
        if (box.isEmpty()) return;
        if (posix) k.reap(Io.Clock.awake.now(k.io).nanoseconds);

        var name_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const payload: Payload = while (true) {
            if (k.prepare(&name_buf, frame)) |p| break p else |err| {
                if (k.transport() == .zlib) return err;
                const failed = k.transport();
                k.current += 1;
                log.warn("kitty {t} transport failed ({t}); using {t} from now on", .{ failed, err, k.transport() });
            }
        };

        const full = if (k.last) |l| !std.meta.eql(l.rect, rect) or !std.meta.eql(l.box, box) else true;
        if (full) try sgr.clearMargin(w, rect, box);

        const i = k.next;
        try sgr.cup(w, box.row, box.col);
        try w.print("\x1b_Ga=T,i={d},p=1,q=2,C=1,c={d},r={d}", .{ k.ids[i], box.cols, box.rows });
        if (k.z != 0) try w.print(",z={d}", .{k.z});
        try w.print(",f={d},s={d},v={d}", .{ @as(u32, if (payload == .zlib) 24 else 32), frame.width, frame.height });
        switch (payload) {
            .zlib => |z| {
                try w.writeAll(",o=z");
                try writeChunked(w, z);
            },
            .file => |path| {
                try w.writeAll(",t=t");
                try writeChunked(w, path);
            },
            .shm => |name| {
                try w.print(",t=s,S={d}", .{k.rgba.len});
                try writeChunked(w, name);
            },
        }
        const o = i +% 1;
        if (k.placed[o]) try w.print("\x1b_Ga=d,d=i,i={d},q=2\x1b\\", .{k.ids[o]});
        k.placed = .{ false, false };
        k.placed[i] = true;
        k.used[i] = true;
        k.next = o;
        k.last = .{ .rect = rect, .box = box };
    }

    const Payload = union(enum) { zlib: []const u8, file: []const u8, shm: []const u8 };

    fn prepare(k: *Kitty, name_buf: []u8, frame: Frame) !Payload {
        const t = k.transport();
        if (t == .zlib) return .{ .zlib = try k.compress(frame.rgb) };
        if (comptime !posix) unreachable;

        const n = frame.width * frame.height * 4;
        if (k.rgba.len != n) {
            k.gpa.free(k.rgba);
            k.rgba = &.{};
            k.rgba = try k.gpa.alloc(u8, n);
        }
        for (0..frame.width * frame.height) |p| {
            k.rgba[p * 4 ..][0..4].* = frame.rgb[p * 3 ..][0..3].* ++ [1]u8{255};
        }
        const obj: Object = .{ .transport = t, .serial = k.serial, .created_ns = Io.Clock.awake.now(k.io).nanoseconds };
        try k.objects.ensureUnusedCapacity(k.gpa, 1);
        const name = try k.objectName(name_buf, obj);
        switch (t) {
            .file => try kitty_objects.writeFile(name, k.rgba),
            .shm => try kitty_objects.writeShm(name, k.rgba),
            .zlib => unreachable,
        }
        k.serial += 1;
        k.objects.appendAssumeCapacity(obj);
        return switch (t) {
            .file => .{ .file = name },
            .shm => .{ .shm = name },
            .zlib => unreachable,
        };
    }

    pub fn reap(k: *Kitty, now_ns: i96) void {
        if (comptime !posix) return;
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const items = k.objects.items;
        while (k.obj_head < items.len and now_ns -| items[k.obj_head].created_ns >= object_ttl_ns) : (k.obj_head += 1) {
            const obj = items[k.obj_head];
            const name = k.objectName(&buf, obj) catch unreachable;
            _ = if (obj.transport == .file) c.unlink(name) else c.shm_unlink(name);
        }
        if (k.obj_head == items.len) {
            k.objects.clearRetainingCapacity();
            k.obj_head = 0;
        } else if (k.obj_head > 256 and k.obj_head * 2 > items.len) {
            std.mem.copyForwards(Object, items, items[k.obj_head..]);
            k.objects.shrinkRetainingCapacity(items.len - k.obj_head);
            k.obj_head = 0;
        }
    }

    pub fn outstanding(k: *const Kitty) usize {
        return k.objects.items.len - k.obj_head;
    }

    fn objectName(k: *const Kitty, buf: []u8, obj: Object) ![:0]const u8 {
        return switch (obj.transport) {
            .file => std.mem.printSentinel(buf, "{s}/tty-graphics-protocol-{s}-{d}-{d}-{d}.rgba", .{ k.tmp_dir, k.prefix, k.pid, k.pair, obj.serial }, 0),
            .shm => std.mem.printSentinel(buf, "/{s}-{d}-{d}-{d}", .{ k.prefix, k.pid, k.pair, obj.serial }, 0),
            .zlib => unreachable,
        };
    }

    fn compress(k: *Kitty, raw: []const u8) ![]const u8 {
        if (k.window.len == 0) k.window = try k.gpa.alloc(u8, flate.max_window_len);
        k.compressed.clearRetainingCapacity();
        try k.compressed.ensureTotalCapacity(flate.max_window_len);
        var z = try flate.Compress.init(&k.compressed.writer, k.window, .zlib, .fastest);
        try z.writer.writeAll(raw);
        try z.finish();
        return k.compressed.written();
    }
};

fn writeChunked(w: *Io.Writer, raw: []const u8) !void {
    var rest = raw;
    var first = true;
    while (true) {
        const take = @min(rest.len, raw_chunk_len);
        const last = take == rest.len;
        if (!first) try w.writeAll("\x1b_G");
        try w.writeAll(if (first) (if (last) "" else ",m=1") else (if (last) "m=0" else "m=1"));
        try w.writeByte(';');
        var enc: [chunk_len]u8 = undefined;
        try w.writeAll(b64.encode(&enc, rest[0..take]));
        try w.writeAll("\x1b\\");
        rest = rest[take..];
        first = false;
        if (last) break;
    }
}

const testing = std.testing;
const logs = @import("../testing/logs.zig");
const golden = @import("golden.zig");
const tmp_path = @import("../testing/tmp.zig");

const zlib_only: caps.Order = .init(&.{.zlib});

fn render(k: *Kitty, frame: Frame, rect: Rect) ![]u8 {
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    errdefer aw.deinit();
    try k.present(&aw.writer, frame, rect, null);
    return aw.toOwnedSlice();
}

const Command = struct { keys: []const u8, payload: []const u8 };

fn commands(out: []const u8, buf: []Command) ![]Command {
    var n: usize = 0;
    var rest = out;
    while (std.mem.find(u8, rest, "\x1b_G")) |at| {
        rest = rest[at + 3 ..];
        const end = std.mem.find(u8, rest, "\x1b\\") orelse return error.Unterminated;
        const body = rest[0..end];
        const semi = std.mem.findScalar(u8, body, ';');
        buf[n] = .{ .keys = body[0 .. semi orelse body.len], .payload = if (semi) |s| body[s + 1 ..] else "" };
        n += 1;
        rest = rest[end + 2 ..];
    }
    return buf[0..n];
}

fn payloadOf(gpa: std.mem.Allocator, cs: []const Command) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (cs, 0..) |cmd, i| {
        try testing.expect(cmd.payload.len <= chunk_len);
        try text.appendSlice(gpa, cmd.payload);
        const more = if (i == 0) std.mem.endsWith(u8, cmd.keys, ",m=1") else std.mem.eql(u8, cmd.keys, "m=1");
        if (!more) break;
    }
    const d = std.base64.standard.Decoder;
    const out = try gpa.alloc(u8, try d.calcSizeForSlice(text.items));
    errdefer gpa.free(out);
    try d.decode(out, text.items);
    return out;
}

fn inflate(gpa: std.mem.Allocator, z: []const u8) ![]u8 {
    var r: Io.Reader = .fixed(z);
    var window: [flate.max_window_len]u8 = undefined;
    var d: flate.Decompress = .init(&r, .zlib, &window);
    return d.reader.allocRemaining(gpa, .unlimited);
}

fn describe(gpa: std.mem.Allocator, out: []const u8) ![]u8 {
    var aw: Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    var i: usize = 0;
    while (i < out.len) {
        if (std.mem.startsWith(u8, out[i..], "\x1b_G")) {
            const end = i + std.mem.find(u8, out[i..], "\x1b\\").?;
            const body = out[i + 3 .. end];
            const semi = std.mem.findScalar(u8, body, ';');
            const keys = body[0 .. semi orelse body.len];
            if (!std.mem.eql(u8, keys, "m=1")) {
                try w.print("APC G {s}{s}\n", .{ keys, if (semi != null) ";…" else "" });
            }
            i = end + 2;
        } else if (std.mem.startsWith(u8, out[i..], "\x1b[")) {
            var j = i + 2;
            while (out[j] < 0x40 or out[j] > 0x7e) j += 1;
            try w.print("CSI {s}\n", .{out[i + 2 .. j + 1]});
            i = j + 1;
        } else return error.UnexpectedByte;
    }
    return aw.toOwnedSlice();
}

test "golden: zlib, test-core frame 60, 80×24 at 10×20 px cells" {
    const gpa = testing.allocator;
    const frame = try golden.loadFrame60(gpa);
    defer gpa.free(frame.rgb);
    var k: Kitty = try .init(gpa, testing.io, golden.cell_px, zlib_only, .{ .pair = 0, .z = caps.default_overlay_z });
    defer k.deinit();
    const out = try render(&k, frame, golden.rect);
    defer gpa.free(out);

    const text = try describe(gpa, out);
    defer gpa.free(text);
    try golden.check("render-kitty-zlib-80x24.txt", text);

    var buf: [256]Command = undefined;
    const cs = try commands(out, &buf);
    try testing.expect(std.mem.startsWith(u8, cs[0].keys, "a=T,i=1,p=1,q=2,C=1,c=55,r=24,z=-1073741825,f=24,s=256,v=224,o=z,m=1"));
    const z = try payloadOf(gpa, cs);
    defer gpa.free(z);
    try testing.expect(z.len < frame.rgb.len / 4);
    const back = try inflate(gpa, z);
    defer gpa.free(back);
    try testing.expectEqualSlices(u8, frame.rgb, back);
}

test "double buffering: ids alternate and the other placement is deleted" {
    const gpa = testing.allocator;
    var k: Kitty = try .init(gpa, testing.io, golden.cell_px, zlib_only, .{ .pair = 7 });
    defer k.deinit();
    const px = [_]u8{ 1, 2, 3 };
    const frame: Frame = .{ .width = 1, .height = 1, .rgb = &px };
    const rect: Rect = .{ .col = 4, .row = 2, .cols = 3, .rows = 1 };
    const want = [_][]const u8{
        "CSI 0m\nCSI 2;6H\nCSI 1X\nCSI 2;4H\nAPC G a=T,i=15,p=1,q=2,C=1,c=2,r=1,f=24,s=1,v=1,o=z;…\n",
        "CSI 2;4H\nAPC G a=T,i=16,p=1,q=2,C=1,c=2,r=1,f=24,s=1,v=1,o=z;…\nAPC G a=d,d=i,i=15,q=2\n",
        "CSI 2;4H\nAPC G a=T,i=15,p=1,q=2,C=1,c=2,r=1,f=24,s=1,v=1,o=z;…\nAPC G a=d,d=i,i=16,q=2\n",
    };
    for (want) |wnt| {
        const out = try render(&k, frame, rect);
        defer gpa.free(out);
        const text = try describe(gpa, out);
        defer gpa.free(text);
        try testing.expectEqualStrings(wnt, text);
    }

    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try k.clear(&aw.writer);
    const text = try describe(gpa, aw.written());
    defer gpa.free(text);
    try testing.expectEqualStrings("APC G a=d,d=I,i=15,q=2\nAPC G a=d,d=I,i=16,q=2\nCSI 0m\nCSI 2;4H\nCSI 3X\n", text);
}

test "instances get disjoint id pairs" {
    const gpa = testing.allocator;
    var a: Kitty = try .init(gpa, testing.io, golden.cell_px, zlib_only, .{});
    defer a.deinit();
    var b: Kitty = try .init(gpa, testing.io, golden.cell_px, zlib_only, .{});
    defer b.deinit();
    for (a.ids) |x| for (b.ids) |y| try testing.expect(x != y);
    try testing.expect(a.ids[0] != a.ids[1] and b.ids[0] != b.ids[1]);
}

const two_px = [_]u8{ 9, 8, 7, 1, 2, 3 };
const two_px_rgba = [_]u8{ 9, 8, 7, 255, 1, 2, 3, 255 };

test "file transport: escape, file contents, reap and deinit unlink" {
    if (comptime !posix) return error.SkipZigTest;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: tmp_path.PathBuf = undefined;
    const dir = tmp_path.tmpPath(&pb, &tmp, "");
    var k: Kitty = try .init(gpa, testing.io, golden.cell_px, .init(&.{ .file, .zlib }), .{ .tmp_dir = dir, .prefix = "t", .pair = 3 });
    defer k.deinit();
    const frame: Frame = .{ .width = 2, .height = 1, .rgb = &two_px };

    const out = try render(&k, frame, .{ .cols = 2, .rows = 1 });
    defer gpa.free(out);
    var buf: [4]Command = undefined;
    const cs = try commands(out, &buf);
    try testing.expectEqual(@as(usize, 1), cs.len);
    try testing.expectEqualStrings("a=T,i=7,p=1,q=2,C=1,c=2,r=1,f=32,s=2,v=1,t=t", cs[0].keys);
    const path = try payloadOf(gpa, cs);
    defer gpa.free(path);
    const want_path = try gpa.print("{s}/tty-graphics-protocol-t-{d}-3-0.rgba", .{ dir, k.pid });
    defer gpa.free(want_path);
    try testing.expectEqualStrings(want_path, path);
    const got = try Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(64));
    defer gpa.free(got);
    try testing.expectEqualSlices(u8, &two_px_rgba, got);

    gpa.free(try render(&k, frame, .{ .cols = 2, .rows = 1 }));
    try testing.expectEqual(@as(usize, 2), k.outstanding());
    k.reap(k.objects.items[0].created_ns + object_ttl_ns - 1);
    try testing.expectEqual(@as(usize, 2), k.outstanding());
    k.reap(k.objects.items[0].created_ns + object_ttl_ns);
    try testing.expect(k.outstanding() < 2);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, path, .{}));

    gpa.free(try render(&k, frame, .{ .cols = 2, .rows = 1 }));
    const last_path = try gpa.print("{s}/tty-graphics-protocol-t-{d}-3-2.rgba", .{ dir, k.pid });
    defer gpa.free(last_path);
    try Io.Dir.cwd().access(testing.io, last_path, .{});
    k.deinit();
    k = try .init(gpa, testing.io, golden.cell_px, zlib_only, .{});
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, last_path, .{}));
}

test "shm transport: escape, object contents, deinit unlinks" {
    if (comptime !posix) return error.SkipZigTest;
    const gpa = testing.allocator;
    var k: Kitty = try .init(gpa, testing.io, golden.cell_px, .init(&.{ .shm, .zlib }), .{ .prefix = "tt", .pair = 5 });
    defer k.deinit();
    const out = try render(&k, .{ .width = 2, .height = 1, .rgb = &two_px }, .{ .cols = 2, .rows = 1 });
    defer gpa.free(out);
    var buf: [4]Command = undefined;
    const cs = try commands(out, &buf);
    try testing.expectEqualStrings("a=T,i=11,p=1,q=2,C=1,c=2,r=1,f=32,s=2,v=1,t=s,S=8", cs[0].keys);
    const name = try payloadOf(gpa, cs);
    defer gpa.free(name);
    const want = try gpa.print("/tt-{d}-5-0", .{k.pid});
    defer gpa.free(want);
    try testing.expectEqualStrings(want, name);

    const namez = try gpa.dupeSentinel(u8, name, 0);
    defer gpa.free(namez);
    const fd = c.shm_open(namez, @bitCast(c.O{ .ACCMODE = .RDONLY }), @as(c.mode_t, 0));
    try testing.expect(fd >= 0);
    const p = c.mmap(null, two_px_rgba.len, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
    _ = c.close(fd);
    try testing.expect(p != c.MAP_FAILED);
    const mem: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(p));
    try testing.expectEqualSlices(u8, &two_px_rgba, mem[0..two_px_rgba.len]);
    _ = c.munmap(mem, two_px_rgba.len);

    k.deinit();
    k = try .init(gpa, testing.io, golden.cell_px, zlib_only, .{});
    try testing.expect(c.shm_open(namez, @bitCast(c.O{ .ACCMODE = .RDONLY }), @as(c.mode_t, 0)) < 0);
}

test "runtime fallback: failed shm and file move on to zlib for good" {
    if (comptime !posix) return error.SkipZigTest;
    const gpa = testing.allocator;
    const lv = logs.quiet();
    defer logs.restore(lv);
    var k: Kitty = try .init(gpa, testing.io, golden.cell_px, .init(&.{ .shm, .file, .zlib }), .{
        .tmp_dir = "/nonexistent-temui-test-dir",
        .prefix = "a-prefix-far-too-long-for-shm-names",
    });
    defer k.deinit();
    const frame: Frame = .{ .width = 2, .height = 1, .rgb = &two_px };
    for (0..2) |_| {
        const out = try render(&k, frame, .{ .cols = 2, .rows = 1 });
        defer gpa.free(out);
        var buf: [4]Command = undefined;
        const cs = try commands(out, &buf);
        try testing.expect(std.mem.endsWith(u8, cs[0].keys, ",f=24,s=2,v=1,o=z"));
        const z = try payloadOf(gpa, cs);
        defer gpa.free(z);
        const back = try inflate(gpa, z);
        defer gpa.free(back);
        try testing.expectEqualSlices(u8, &two_px, back);
    }
    try testing.expectEqual(Transport.zlib, k.transport());
    try testing.expectEqual(@as(usize, 0), k.outstanding());
}

test "zlib: frames that don't compress still fit" {
    const gpa = testing.allocator;
    var k: Kitty = try .init(gpa, testing.io, golden.cell_px, zlib_only, .{});
    defer k.deinit();
    var random: std.Random.DefaultPrng = .init(1);
    for ([_][2]usize{ .{ 1, 1 }, .{ 256, 224 }, .{ 1024, 1024 } }) |size| {
        const rgb = try gpa.alloc(u8, size[0] * size[1] * 3);
        defer gpa.free(rgb);
        random.random().bytes(rgb);
        const back = try inflate(gpa, try k.compress(rgb));
        defer gpa.free(back);
        try testing.expectEqualSlices(u8, rgb, back);
    }
}

test "init drops shm and file off POSIX and keeps the order" {
    var k: Kitty = try .init(testing.allocator, testing.io, golden.cell_px, .init(&.{ .zlib, .shm, .file }), .{});
    defer k.deinit();
    const want: []const Transport = if (posix) &.{ .zlib, .shm, .file } else &.{.zlib};
    try testing.expectEqualSlices(Transport, want, k.transports.slice());
}
