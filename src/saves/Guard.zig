const std = @import("std");
const Io = std.Io;
const atomic = @import("../fs/atomic.zig");
const layout = @import("layout.zig");
const Sram = @import("Sram.zig");

const log = std.log.scoped(.saves);

const Guard = @This();

pub const File = enum { sram, @"resume" };

pub const Found = enum { clear, busy, other_session, files_changed };

pub const Around = enum(u8) { alone, others, busy };

pub const Others = struct {
    ctx: *anyopaque,
    lookFn: *const fn (ctx: *anyopaque, patience: Io.Duration) Around,
};

pub const Contents = union(enum) {
    absent,
    unreadable,
    bytes: struct { len: u64, hash: u64 },

    pub fn of(bytes: ?[]const u8) Contents {
        const b = bytes orelse return .absent;
        return .{ .bytes = .{ .len = b.len, .hash = std.hash.XxHash3.hash(0, b) } };
    }

    fn eql(a: Contents, b: Contents) bool {
        return std.meta.eql(a, b);
    }
};

io: Io,
root: Io.Dir,
rom: *const layout.Rom,
others: Others,
known: std.EnumArray(File, Contents) = .initFill(.absent),

pub fn learn(g: *Guard) void {
    for (std.enums.values(File)) |f| g.known.set(f, g.onDisk(f));
}

pub fn wrote(g: *Guard, f: File, bytes: []const u8) void {
    g.known.set(f, .of(bytes));
}

pub fn isKnown(g: *const Guard, f: File) bool {
    return g.onDisk(f).eql(g.known.get(f));
}

pub fn look(g: *const Guard, patience: ?Io.Duration) Found {
    const p = patience orelse return .clear;
    return switch (g.others.lookFn(g.others.ctx, p)) {
        .alone => .clear,
        .others => .other_session,
        .busy => .busy,
    };
}

pub fn check(g: *const Guard, patience: ?Io.Duration) Found {
    const around = g.look(patience);
    if (around != .clear) return around;
    for (std.enums.values(File)) |f| {
        if (g.isKnown(f)) continue;
        var pb: layout.PathBuf = undefined;
        log.warn("{s} isn't as this session last read or wrote it", .{g.path(&pb, f)});
        return .files_changed;
    }
    return .clear;
}

pub const Adopted = struct { found: Found, sram_replaced: bool = false };

pub fn adopt(g: *Guard, gpa: std.mem.Allocator, patience: ?Io.Duration) Adopted {
    const around = g.look(patience);
    if (around != .clear) return .{ .found = around };
    const replaced = !g.isKnown(.sram);
    if (replaced) g.keepSram(gpa) catch |err| {
        log.warn("could not keep the SRAM found on disk as .srm.bak, so automatic saving stays off: {t}", .{err});
        return .{ .found = .files_changed };
    };
    g.learn();
    return .{ .found = .clear, .sram_replaced = replaced };
}

fn keepSram(g: *const Guard, gpa: std.mem.Allocator) !void {
    var pb: layout.PathBuf = undefined;
    const bytes = g.root.readFileAlloc(g.io, g.path(&pb, .sram), gpa, .limited(Sram.max_file)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |e| return e,
    };
    defer gpa.free(bytes);
    var db: layout.PathBuf = undefined;
    var nb: layout.PathBuf = undefined;
    try atomic.writeAtomicIn(g.io, g.root, g.rom.sramDir(&db), g.rom.sramBakName(&nb), bytes, .{});
}

fn path(g: *const Guard, buf: *layout.PathBuf, f: File) []const u8 {
    var db: layout.PathBuf = undefined;
    var nb: layout.PathBuf = undefined;
    return switch (f) {
        .sram => layout.join(buf, g.rom.sramDir(&db), g.rom.sramName(&nb)),
        .@"resume" => layout.join(buf, g.rom.stateDir(&db, .@"resume"), layout.stateName(&nb, .@"resume")),
    };
}

fn onDisk(g: *const Guard, f: File) Contents {
    var pb: layout.PathBuf = undefined;
    const p = g.path(&pb, f);
    return g.hashed(p) catch |err| switch (err) {
        error.FileNotFound => .absent,
        else => {
            log.warn("could not read {s}: {t}", .{ p, err });
            return .unreadable;
        },
    };
}

fn hashed(g: *const Guard, p: []const u8) !Contents {
    const f = try g.root.openFile(g.io, p, .{});
    defer f.close(g.io);
    var buf: [64 * 1024]u8 = undefined;
    var r = f.readerStreaming(g.io, &buf);
    var h: std.hash.XxHash3 = .init(0);
    var len: u64 = 0;
    while (true) {
        const chunk = r.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return r.err.?,
        };
        h.update(chunk);
        len += chunk.len;
        r.interface.toss(chunk.len);
    }
    return .{ .bytes = .{ .len = len, .hash = h.final() } };
}

const testing = std.testing;
const logs = @import("../testing/logs.zig");

pub const FakeOthers = struct {
    around: std.atomic.Value(Around) = .init(.alone),
    looks: std.atomic.Value(u32) = .init(0),

    pub fn others(f: *FakeOthers) Others {
        return .{ .ctx = f, .lookFn = lookFake };
    }

    fn lookFake(ctx: *anyopaque, _: Io.Duration) Around {
        const f: *FakeOthers = @ptrCast(@alignCast(ctx));
        _ = f.looks.fetchAdd(1, .acq_rel);
        return f.around.load(.acquire);
    }
};

const Fixture = struct {
    tmp: testing.TmpDir,
    rom: layout.Rom,
    fake: FakeOthers = .{},
    g: Guard = undefined,

    const sram = "saves/snes/Game.srm";
    const progress = "states/snes/Game/resume.state";

    fn init(f: *Fixture) !void {
        f.* = .{ .tmp = testing.tmpDir(.{}), .rom = try .init("/r/Game.sfc", .snes) };
        errdefer f.tmp.cleanup();
        try f.tmp.dir.createDirPath(testing.io, "saves/snes");
        try f.tmp.dir.createDirPath(testing.io, "states/snes/Game");
        f.g = .{ .io = testing.io, .root = f.tmp.dir, .rom = &f.rom, .others = f.fake.others() };
    }

    fn put(f: *Fixture, sub: []const u8, data: []const u8) !void {
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = sub, .data = data });
    }
};

test "check: a file that came, changed or went isn't known; what was written is" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var f: Fixture = undefined;
    try f.init();
    defer f.tmp.cleanup();
    f.g.learn();
    try testing.expectEqual(.clear, f.g.check(.zero));
    for ([_]struct { File, []const u8 }{ .{ .sram, Fixture.sram }, .{ .@"resume", Fixture.progress } }) |c| {
        try f.put(c[1], "one");
        try testing.expectEqual(.files_changed, f.g.check(.zero));
        f.g.wrote(c[0], "one");
        try testing.expectEqual(.clear, f.g.check(.zero));
        try f.put(c[1], "two");
        try testing.expectEqual(.files_changed, f.g.check(.zero));
        try f.put(c[1], "one");
        try testing.expectEqual(.clear, f.g.check(.zero));
        try f.tmp.dir.deleteFile(testing.io, c[1]);
        try testing.expectEqual(.files_changed, f.g.check(.zero));
        f.g.learn();
        try testing.expectEqual(.clear, f.g.check(.zero));
    }
}

test "check: other sessions come first, and aren't looked for without patience" {
    var f: Fixture = undefined;
    try f.init();
    defer f.tmp.cleanup();
    f.g.learn();
    f.fake.around.store(.others, .release);
    try testing.expectEqual(.other_session, f.g.check(.zero));
    f.fake.around.store(.busy, .release);
    try testing.expectEqual(.busy, f.g.check(.zero));
    try testing.expectEqual(.clear, f.g.check(null));
    try testing.expectEqual(2, f.fake.looks.load(.acquire));
}

test "adopt: takes over what is on disk, and keeps another's SRAM as .srm.bak" {
    var f: Fixture = undefined;
    try f.init();
    defer f.tmp.cleanup();
    try f.put(Fixture.sram, "mine");
    f.g.learn();
    try testing.expectEqual(Adopted{ .found = .clear }, f.g.adopt(testing.allocator, .zero));
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, Fixture.sram ++ ".bak", .{}));

    try f.put(Fixture.sram, "theirs");
    f.fake.around.store(.others, .release);
    try testing.expectEqual(Adopted{ .found = .other_session }, f.g.adopt(testing.allocator, .zero));
    f.fake.around.store(.alone, .release);
    try testing.expectEqual(Adopted{ .found = .clear, .sram_replaced = true }, f.g.adopt(testing.allocator, .zero));
    const bak = try f.tmp.dir.readFileAlloc(testing.io, Fixture.sram ++ ".bak", testing.allocator, .limited(64));
    defer testing.allocator.free(bak);
    try testing.expectEqualStrings("theirs", bak);
    try testing.expectEqual(.clear, f.g.check(.zero));
}
