const std = @import("std");
const host = @import("../libretro/host.zig");
const lr = @import("libretro");
const layout = @import("layout.zig");
const Writer = @import("Writer.zig");
const Guard = @import("Guard.zig");

const log = std.log.scoped(.saves);

const Sram = @This();

pub const max_file = 16 << 20;

gpa: std.mem.Allocator,
rom: *const layout.Rom,
saved: []u8,
pending: ?[]u8 = null,
pending_seq: u24 = 0,
seq: u24 = 0,
original: ?[]u8 = null,
bak_queued: bool = false,
stale: bool = false,

pub fn memory() ?[]u8 {
    return host.memory(lr.RETRO_MEMORY_SAVE_RAM);
}

pub fn load(gpa: std.mem.Allocator, root: *const layout.Root, rom: *const layout.Rom) !Sram {
    const mem = memory().?;
    var s: Sram = .{ .gpa = gpa, .rom = rom, .saved = undefined };
    var db: layout.PathBuf = undefined;
    var nb: layout.PathBuf = undefined;
    var pb: layout.PathBuf = undefined;
    const p = layout.join(&pb, rom.sramDir(&db), rom.sramName(&nb));

    const file: ?[]u8 = root.dir.readFileAlloc(root.io, p, gpa, .limited(max_file)) catch |err| switch (err) {
        error.FileNotFound => null,
        error.StreamTooLong => {
            log.warn("{s} is over {d} bytes: not an SRAM file; SRAM won't be loaded or saved", .{ p, max_file });
            return error.FileTooBig;
        },
        else => {
            log.warn("could not read {s}: {t}; SRAM won't be saved this session", .{ p, err });
            return err;
        },
    };
    errdefer if (file) |f| gpa.free(f);
    if (file) |f| {
        const n = @min(f.len, mem.len);
        @memcpy(mem[0..n], f[0..n]);
        if (f.len != mem.len) {
            log.warn("loaded {s}: {d} bytes, but the core's SRAM is {d}; copied {d}", .{ p, f.len, mem.len, n });
        } else log.info("loaded {s} ({d} bytes)", .{ p, f.len });
    } else log.info("no {s} yet (SRAM is {d} bytes)", .{ p, mem.len });

    s.saved = try gpa.dupe(u8, mem);
    s.original = file;
    return s;
}

pub fn deinit(s: *Sram) void {
    s.gpa.free(s.saved);
    if (s.pending) |b| s.gpa.free(b);
    if (s.original) |b| s.gpa.free(b);
    s.* = undefined;
}

pub fn changed(s: *const Sram) bool {
    const mem = memory() orelse return false;
    if (s.pending) |p| return !std.mem.eql(u8, mem, p);
    return s.stale or !std.mem.eql(u8, mem, s.saved);
}

pub fn writeIfChanged(s: *Sram, w: *Writer) error{OutOfMemory}!bool {
    if (!s.changed()) return false;
    try s.queueWrite(w);
    return true;
}

fn queueWrite(s: *Sram, w: *Writer) error{OutOfMemory}!void {
    if (s.original) |orig| if (!s.bak_queued) {
        var db: layout.PathBuf = undefined;
        var nb: layout.PathBuf = undefined;
        try w.submit(.{ .kind = .sram_bak }, s.rom.sramDir(&db), s.rom.sramBakName(&nb), try s.gpa.dupe(u8, orig), false);
        s.bak_queued = true;
    };
    return s.queue(w, .sram, false);
}

pub fn writeByHand(s: *Sram, w: *Writer) error{OutOfMemory}!void {
    std.debug.assert(!s.bak_queued);
    try s.queue(w, .sram_by_hand, s.original != null);
    s.bak_queued = true;
}

fn queue(s: *Sram, w: *Writer, kind: Writer.Tag.Kind, keep_bak: bool) error{OutOfMemory}!void {
    const mem = memory() orelse return;
    var db: layout.PathBuf = undefined;
    var nb: layout.PathBuf = undefined;
    const copy = try s.gpa.dupe(u8, mem);
    errdefer s.gpa.free(copy);
    const out = try s.gpa.dupe(u8, mem);
    s.seq +%= 1;
    try w.submit(.{ .kind = kind, .seq = s.seq }, s.rom.sramDir(&db), s.rom.sramName(&nb), out, keep_bak);
    if (s.pending) |b| s.gpa.free(b);
    s.pending = copy;
    s.pending_seq = s.seq;
}

pub fn onResult(s: *Sram, r: *const Writer.Result) void {
    switch (r.tag.kind) {
        .sram => {},
        .sram_bak => {
            s.bak_queued = false;
            if (r.found == .clear) s.forgetOriginal();
            return;
        },
        .sram_by_hand => {
            s.bak_queued = false;
            if (r.written()) s.forgetOriginal();
        },
        else => return,
    }
    if (s.pending == null or r.tag.seq != s.pending_seq) return;
    const b = s.pending.?;
    s.pending = null;
    if (r.written()) {
        s.gpa.free(s.saved);
        s.saved = b;
        s.stale = false;
    } else s.gpa.free(b);
}

pub fn fileReplaced(s: *Sram) void {
    s.forgetOriginal();
    s.stale = true;
}

fn forgetOriginal(s: *Sram) void {
    if (s.original) |b| s.gpa.free(b);
    s.original = null;
}

const testing = std.testing;
const logs = @import("../testing/logs.zig");
const testcore = @import("testcore_spec");

const Fixture = struct {
    tmp: testing.TmpDir,
    root: layout.Root,
    rom: layout.Rom,
    w: Writer,

    fn init(f: *Fixture) !void {
        f.tmp = testing.tmpDir(.{});
        f.root = .{ .io = testing.io, .dir = f.tmp.dir };
        f.rom = try .init("/r/Game.sfc", .snes);
        f.w = .init(testing.allocator, testing.io, f.tmp.dir);
        try f.w.start();
    }

    fn deinit(f: *Fixture) void {
        f.w.deinit();
        f.tmp.cleanup();
    }

    fn settle(f: *Fixture, s: *Sram) !usize {
        f.w.drain();
        var n: usize = 0;
        while (f.w.poll()) |r| : (n += 1) s.onResult(&r);
        return n;
    }

    fn read(f: *Fixture, p: []const u8) ![]u8 {
        return f.tmp.dir.readFileAlloc(testing.io, p, testing.allocator, .limited(1 << 20));
    }
};

test "no file: nothing loaded, nothing written until SRAM changes" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var s = try load(testing.allocator, &f.root, &f.rom);
    defer s.deinit();
    try testing.expect(!try s.writeIfChanged(&f.w));
    try testing.expectEqual(0, try f.settle(&s));
    try host.runFrame();
    try testing.expect(try s.writeIfChanged(&f.w));
    try testing.expectEqual(1, try f.settle(&s));
    try testing.expect(!s.changed());
    const got = try f.read("saves/snes/Game.srm");
    defer testing.allocator.free(got);
    try testing.expectEqual(@as(u32, 1), testcore.sramFrames(got));
    try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(testing.io, "saves/snes/Game.srm.bak", .{}));
}

test "a file is loaded before the first frame, and kept as .srm.bak at the first write" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var bytes: [testcore.sram_size]u8 = @splat(0);
    testcore.setSramFrames(&bytes, 500);
    try f.tmp.dir.createDirPath(testing.io, "saves/snes");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "saves/snes/Game.srm", .data = &bytes });

    var s = try load(testing.allocator, &f.root, &f.rom);
    defer s.deinit();
    try testing.expect(!s.changed());
    try host.runFrame();
    try testing.expectEqual(@as(u32, 501), testcore.sramFrames(memory().?));
    try testing.expect(try s.writeIfChanged(&f.w));
    try host.runFrame();
    try testing.expect(try s.writeIfChanged(&f.w));
    try testing.expectEqual(3, try f.settle(&s));

    const bak = try f.read("saves/snes/Game.srm.bak");
    defer testing.allocator.free(bak);
    try testing.expectEqualSlices(u8, &bytes, bak);
    const now = try f.read("saves/snes/Game.srm");
    defer testing.allocator.free(now);
    try testing.expectEqual(@as(u32, 502), testcore.sramFrames(now));
}

test "a file of another size is loaded up to the smaller size" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const lv = logs.quiet();
    defer logs.restore(lv);
    var short: [4]u8 = undefined;
    testcore.setSramFrames(&short, 77);
    try f.tmp.dir.createDirPath(testing.io, "saves/snes");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "saves/snes/Game.srm", .data = &short });
    var s = try load(testing.allocator, &f.root, &f.rom);
    defer s.deinit();
    try testing.expectEqual(@as(u32, 77), testcore.sramFrames(memory().?));
    try testing.expectEqual(@as(usize, 4), s.original.?.len);
}

test "an unreadable file is an error, so it is never overwritten" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const lv = logs.quiet();
    defer logs.restore(lv);
    try f.tmp.dir.createDirPath(testing.io, "saves/snes/Game.srm");
    try testing.expect(std.meta.isError(load(testing.allocator, &f.root, &f.rom)));
}

test "a write held back is tried again with its .srm.bak; a replaced file is written over though SRAM is the same" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const lv = logs.quiet();
    defer logs.restore(lv);
    try f.tmp.dir.createDirPath(testing.io, "saves/snes");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "saves/snes/Game.srm", .data = "first" });
    var s = try load(testing.allocator, &f.root, &f.rom);
    defer s.deinit();
    var fake: Guard.FakeOthers = .{};
    fake.around.store(.busy, .release);
    var g: Guard = .{ .io = testing.io, .root = f.tmp.dir, .rom = &f.rom, .others = fake.others() };
    g.learn();
    f.w.guard = &g;
    try host.runFrame();
    try testing.expect(try s.writeIfChanged(&f.w));
    try testing.expectEqual(2, try f.settle(&s));
    try testing.expect(s.changed());
    fake.around.store(.alone, .release);
    try testing.expect(try s.writeIfChanged(&f.w));
    try testing.expectEqual(2, try f.settle(&s));
    const bak = try f.read("saves/snes/Game.srm.bak");
    defer testing.allocator.free(bak);
    try testing.expectEqualStrings("first", bak);
    try testing.expect(!s.changed());

    s.fileReplaced();
    try testing.expect(try s.writeIfChanged(&f.w));
    try testing.expect(!s.changed());
    try testing.expectEqual(1, try f.settle(&s));
    try testing.expect(!s.changed());
}

test "a failed write is retried at the next check; an earlier result changes nothing" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var s = try load(testing.allocator, &f.root, &f.rom);
    defer s.deinit();
    try host.runFrame();
    try s.queueWrite(&f.w);
    f.w.drain();
    var r = f.w.poll().?;
    r.err = error.AccessDenied;
    s.onResult(&r);
    try testing.expect(s.changed());
    try testing.expect(try s.writeIfChanged(&f.w));
    try host.runFrame();
    try s.queueWrite(&f.w);
    f.w.drain();
    const first = f.w.poll().?;
    s.onResult(&first);
    try testing.expect(s.pending != null);
    const second = f.w.poll().?;
    s.onResult(&second);
    try testing.expect(s.pending == null);
    try testing.expect(!s.changed());
}
