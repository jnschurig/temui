//! A game's SRAM on disk (D11): `saves/<system>/<rom>.srm`, raw bytes as
//! RetroArch keeps them.
//!
//! `load` reads the file into the core's SRAM before the first frame. From
//! then on `changed` compares SRAM with the last bytes written (or loaded),
//! and `queueWrite` copies it and hands the copy to the background
//! `Writer`; the loop never writes a file. The session's first write is
//! preceded by one of the file as it was at load, as `<rom>.srm.bak`.
//!
//! The comparison base moves to a write's bytes only when the writer reports
//! it done (`onResult`), so after a failure the next check writes again.

const std = @import("std");
const Io = std.Io;
const host = @import("../libretro/host.zig");
const lr = @import("libretro");
const layout = @import("layout.zig");
const Writer = @import("Writer.zig");

const log = std.log.scoped(.saves);

const Sram = @This();

/// The largest `.srm` read: far above any real SRAM (128 KiB), so a larger
/// file is not one.
pub const max_file = 16 << 20;

gpa: std.mem.Allocator,
dir_buf: layout.PathBuf = undefined,
dir_len: usize = 0,
name_buf: layout.PathBuf = undefined,
name_len: usize = 0,
bak_buf: layout.PathBuf = undefined,
bak_len: usize = 0,
/// What is on disk: the SRAM as loaded, or as last written.
saved: []u8,
/// The latest write queued, until the writer reports it.
pending: ?[]u8 = null,
pending_seq: u24 = 0,
seq: u24 = 0,
/// The file as it was at load, written as `.srm.bak` before the session's
/// first write. Null without a file, or once queued.
original: ?[]u8 = null,

/// The core's SRAM, or null if it has none.
pub fn memory() ?[]u8 {
    return host.memory(lr.RETRO_MEMORY_SAVE_RAM);
}

/// Loads `rom`'s `.srm` from `root` into the core's SRAM (a loaded core
/// must have one: `memory` not null). A missing file is no error. A file
/// of another size is copied up to the smaller size, with a warning. On
/// failure (a read error, or a file over `max_file`) nothing is loaded and
/// the caller must not write SRAM this session: the file on disk may be a
/// save it couldn't read.
pub fn load(gpa: std.mem.Allocator, root: *const layout.Root, rom: *const layout.Rom) !Sram {
    const mem = memory().?;
    var s: Sram = .{ .gpa = gpa, .saved = undefined };
    s.dir_len = rom.sramDir(&s.dir_buf).len;
    s.name_len = rom.sramName(&s.name_buf).len;
    s.bak_len = rom.sramBakName(&s.bak_buf).len;
    var pb: layout.PathBuf = undefined;
    const p = layout.join(&pb, s.dir(), s.name());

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

pub fn dir(s: *const Sram) []const u8 {
    return s.dir_buf[0..s.dir_len];
}

pub fn name(s: *const Sram) []const u8 {
    return s.name_buf[0..s.name_len];
}

/// Whether SRAM differs from what was last written or queued.
pub fn changed(s: *const Sram) bool {
    const mem = memory() orelse return false;
    return !std.mem.eql(u8, mem, s.pending orelse s.saved);
}

/// What a writer job's tag says it wrote.
pub const Tag = packed struct(u32) {
    kind: Kind,
    seq: u24 = 0,

    pub const Kind = enum(u8) { sram, sram_bak, state, _ };

    pub fn of(t: u32) Tag {
        return @bitCast(t);
    }

    pub fn int(t: Tag) u32 {
        return @bitCast(t);
    }
};

/// Queues a write of SRAM if it changed (the `.srm.bak` first, on the
/// session's first write). Returns whether one was queued.
pub fn writeIfChanged(s: *Sram, w: *Writer) error{OutOfMemory}!bool {
    if (!s.changed()) return false;
    try s.queueWrite(w);
    return true;
}

/// Copies SRAM and queues the copy's write.
pub fn queueWrite(s: *Sram, w: *Writer) error{OutOfMemory}!void {
    const mem = memory() orelse return;
    if (s.original) |orig| {
        s.original = null;
        try w.submit(Tag.int(.{ .kind = .sram_bak }), s.dir(), s.bak_buf[0..s.bak_len], orig, false);
    }
    const copy = try s.gpa.dupe(u8, mem);
    errdefer s.gpa.free(copy);
    const out = try s.gpa.dupe(u8, mem);
    s.seq +%= 1;
    try w.submit(Tag.int(.{ .kind = .sram, .seq = s.seq }), s.dir(), s.name(), out, false);
    if (s.pending) |b| s.gpa.free(b);
    s.pending = copy;
    s.pending_seq = s.seq;
}

/// Takes in a writer result for an SRAM write: the latest write's success
/// makes its bytes the comparison base; its failure drops them, so the
/// next check writes again. Results of earlier writes change nothing (a
/// later one is pending).
pub fn onResult(s: *Sram, r: *const Writer.Result) void {
    const tag: Tag = .of(r.tag);
    if (tag.kind != .sram or s.pending == null or tag.seq != s.pending_seq) return;
    const b = s.pending.?;
    s.pending = null;
    if (r.err == null) {
        s.gpa.free(s.saved);
        s.saved = b;
    } else s.gpa.free(b);
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;
const loadTestCore = @import("../play/Engine.zig").loadTestCore;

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

    /// Waits for every write and feeds the results to `s`; returns how
    /// many there were.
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

fn frameCounter(mem: []const u8) u32 {
    return std.mem.readInt(u32, mem[0..4], .little);
}

test "no file: nothing loaded, nothing written until SRAM changes" {
    try loadTestCore();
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
    // Nothing was on disk: no .bak.
    try testing.expectEqual(1, try f.settle(&s));
    try testing.expect(!s.changed());
    const got = try f.read("saves/snes/Game.srm");
    defer testing.allocator.free(got);
    try testing.expectEqual(@as(u32, 1), frameCounter(got));
    try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(testing.io, "saves/snes/Game.srm.bak", .{}));
}

test "a file is loaded before the first frame, and kept as .srm.bak at the first write" {
    try loadTestCore();
    defer host.unload();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var bytes: [8192]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[0..4], 500, .little);
    try f.tmp.dir.createDirPath(testing.io, "saves/snes");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "saves/snes/Game.srm", .data = &bytes });

    var s = try load(testing.allocator, &f.root, &f.rom);
    defer s.deinit();
    try testing.expect(!s.changed());
    // The test core's frame counter picks up from SRAM.
    try host.runFrame();
    try testing.expectEqual(@as(u32, 501), frameCounter(memory().?));
    try testing.expect(try s.writeIfChanged(&f.w));
    try host.runFrame();
    try testing.expect(try s.writeIfChanged(&f.w));
    try testing.expectEqual(3, try f.settle(&s));

    const bak = try f.read("saves/snes/Game.srm.bak");
    defer testing.allocator.free(bak);
    try testing.expectEqualSlices(u8, &bytes, bak);
    const now = try f.read("saves/snes/Game.srm");
    defer testing.allocator.free(now);
    try testing.expectEqual(@as(u32, 502), frameCounter(now));
}

test "a file of another size is loaded up to the smaller size" {
    try loadTestCore();
    defer host.unload();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const prev = testing.log_level;
    testing.log_level = .err; // the warning is expected
    defer testing.log_level = prev;
    var short: [4]u8 = undefined;
    std.mem.writeInt(u32, &short, 77, .little);
    try f.tmp.dir.createDirPath(testing.io, "saves/snes");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "saves/snes/Game.srm", .data = &short });
    var s = try load(testing.allocator, &f.root, &f.rom);
    defer s.deinit();
    try testing.expectEqual(@as(u32, 77), frameCounter(memory().?));
    try testing.expectEqual(@as(usize, 4), s.original.?.len);
}

test "an unreadable file is an error, so it is never overwritten" {
    try loadTestCore();
    defer host.unload();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const prev = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = prev;
    // A directory where the file should be.
    try f.tmp.dir.createDirPath(testing.io, "saves/snes/Game.srm");
    try testing.expect(std.meta.isError(load(testing.allocator, &f.root, &f.rom)));
}

test "a failed write is retried at the next check; an earlier result changes nothing" {
    try loadTestCore();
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
    // As if it had failed.
    r.err = error.AccessDenied;
    s.onResult(&r);
    try testing.expect(s.changed());
    try testing.expect(try s.writeIfChanged(&f.w));
    // Two writes in flight: the first one's result leaves the second
    // pending.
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

test "tags round-trip" {
    const t: Tag = .{ .kind = .sram, .seq = 12345 };
    try testing.expectEqual(t, Tag.of(t.int()));
}
