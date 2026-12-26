const std = @import("std");
const Io = std.Io;
const Guard = @import("../saves/Guard.zig");
const registry = @import("registry.zig");
const reason = @import("../fs/reason.zig");

const log = std.log.scoped(.control);

const SameSaves = @This();

gpa: std.mem.Allocator,
io: Io,
dir: Io.Dir,
id: registry.Id,
saves: []const u8,
rom: []const u8,
warned: bool = false,

const poll: Io.Duration = .fromMilliseconds(10);

pub fn others(s: *SameSaves) Guard.Others {
    return .{ .ctx = s, .lookFn = look };
}

fn look(ctx: *anyopaque, patience: Io.Duration) Guard.Around {
    const s: *SameSaves = @ptrCast(@alignCast(ctx));
    return switch (s.count(patience) orelse return .busy) {
        .none => .alone,
        .ending, .live => .others,
    };
}

pub fn waitForEnding(s: *SameSaves, patience: Io.Duration, interrupted: *const fn () bool) Guard.Around {
    const give_up = Io.Clock.awake.now(s.io).addDuration(patience);
    var told = false;
    while (true) {
        const left = Io.Clock.awake.now(s.io).durationTo(give_up);
        const over = left.nanoseconds <= 0 or interrupted();
        if (s.count(.zero)) |found| switch (found) {
            .none => return .alone,
            .live => return .others,
            .ending => if (over) {
                log.warn("another session of this game is still ending; going on without its last saves", .{});
                return .others;
            },
        } else if (over) return .busy;
        if (!told) log.info("waiting for another session of this game to end, or for the registry", .{});
        told = true;
        s.io.sleep(poll, .awake) catch return .busy;
    }
}

const Count = enum { none, ending, live };

fn count(s: *SameSaves, patience: Io.Duration) ?Count {
    var l = registry.listWithin(s.gpa, s.io, s.dir, patience) catch |err| switch (err) {
        error.RegistryBusy, error.OutOfMemory, error.Canceled => return null,
        else => {
            if (!s.warned) log.warn("cannot look for other sessions of this game: {s}; going by the save files alone", .{reason.of(err)});
            s.warned = true;
            return .none;
        },
    };
    defer l.deinit();
    var found: Count = .none;
    for (l.entries) |*e| {
        if (!s.shares(e)) continue;
        if (!e.meta.ending) return .live;
        found = .ending;
    }
    return found;
}

fn shares(s: *const SameSaves, e: *const registry.Entry) bool {
    if (std.mem.eql(u8, &e.id, &s.id)) return false;
    if (e.meta.saves) |p| return std.mem.eql(u8, p, s.saves);
    return switch (e.meta.kind) {
        .play, .browser => std.mem.eql(u8, e.meta.rom, s.rom),
        .run => false,
    };
}

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    own: registry.Claim,
    s: SameSaves,

    fn init(f: *Fixture) !void {
        f.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer f.tmp.cleanup();
        f.own = try registry.claim(testing.allocator, testing.io, f.tmp.dir, null);
        f.s = .{ .gpa = testing.allocator, .io = testing.io, .dir = f.tmp.dir, .id = f.own.id, .saves = "/s/a.srm", .rom = "/r/a.sfc" };
        try f.own.publish(testing.allocator, meta(&f.own, .run, "/s/a.srm", "/r/a.sfc"));
    }

    fn deinit(f: *Fixture) void {
        f.own.release();
        f.tmp.cleanup();
    }

    fn meta(c: *const registry.Claim, kind: registry.Kind, saves: ?[]const u8, rom: []const u8) registry.Metadata {
        return .{ .id = &c.id, .pid = 1, .kind = kind, .saves = saves, .protocol = 1, .temui = "", .rom = rom, .core = "", .started = 0, .socket = "" };
    }

    fn around(f: *Fixture) Guard.Around {
        const o = f.s.others();
        return o.lookFn(o.ctx, .zero);
    }
};

fn never() bool {
    return false;
}

fn always() bool {
    return true;
}

test "another session counts if it saves to the same file, or is an older play of the same ROM" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(.alone, f.around());
    for ([_]struct { registry.Kind, ?[]const u8, []const u8, Guard.Around }{
        .{ .run, "/s/a.srm", "/elsewhere/a.sfc", .others },
        .{ .play, "/s/b.srm", "/r/a.sfc", .alone },
        .{ .run, null, "/r/a.sfc", .alone },
        .{ .play, null, "/r/a.sfc", .others },
        .{ .browser, null, "/r/a.sfc", .others },
        .{ .play, null, "/r/b.sfc", .alone },
    }) |c| {
        var other = try registry.claim(testing.allocator, testing.io, f.tmp.dir, null);
        defer other.release();
        try other.publish(testing.allocator, Fixture.meta(&other, c[0], c[1], c[2]));
        try testing.expectEqual(c[3], f.around());
    }
    try testing.expectEqual(.alone, f.around());
}

test "a registry that someone keeps locked is busy, at once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    {
        const lock = try f.tmp.dir.openFile(testing.io, registry.guard_name, .{ .lock = .exclusive });
        defer lock.close(testing.io);
        try testing.expectEqual(.busy, f.around());
        try testing.expectEqual(.busy, f.s.waitForEnding(.fromMilliseconds(5), never));
    }
    try testing.expectEqual(.alone, f.around());
}

test "waiting: for one that is ending until it is gone, not for one that goes on" {
    const lv = @import("../testing/logs.zig").quiet();
    defer @import("../testing/logs.zig").restore(lv);
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(.alone, f.s.waitForEnding(.zero, never));
    var other = try registry.claim(testing.allocator, testing.io, f.tmp.dir, null);
    var m = Fixture.meta(&other, .play, "/s/a.srm", "/r/a.sfc");
    try other.publish(testing.allocator, m);
    try testing.expectEqual(.others, f.s.waitForEnding(.fromSeconds(3600), never));
    m.ending = true;
    try other.republish(testing.allocator, m);
    try testing.expectEqual(.others, f.s.waitForEnding(.fromMilliseconds(5), never));
    try testing.expectEqual(.others, f.s.waitForEnding(.fromSeconds(3600), always));

    const Leaving = struct {
        var c: *registry.Claim = undefined;
        var asked: u32 = 0;
        fn soon() bool {
            asked += 1;
            if (asked == 3) c.release();
            return false;
        }
    };
    Leaving.c = &other;
    Leaving.asked = 0;
    try testing.expectEqual(.alone, f.s.waitForEnding(.fromSeconds(3600), Leaving.soon));
    try testing.expectEqual(3, Leaving.asked);
}
