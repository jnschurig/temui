const std = @import("std");
const host = @import("../libretro/host.zig");
const text = @import("../term/text.zig");
const Engine = @import("Engine.zig");
const layout = @import("../saves/layout.zig");
const Sram = @import("../saves/Sram.zig");
const Writer = @import("../saves/Writer.zig");
const States = @import("../saves/States.zig");

const GameSaves = @This();

const log = std.log.scoped(.play);
const ns_per_s = std.time.ns_per_s;

gpa: std.mem.Allocator,
io: std.Io,
notice: *Notice,
saving: ?Saving = null,
slot_times: [9]States.Slot = @splat(.empty),
results: std.ArrayList(Result) = .empty,

pub const Config = struct {
    dir: ?[]const u8,
    system: layout.System,
    autosave_interval: u32 = 10,
    load_resume: bool = true,
    write_resume: bool = true,
    read_only: bool = false,
};

pub const Token = u64;

pub const Result = struct {
    token: Token,
    err: ?anyerror,
};

pub const SaveError = States.SaveError || error{
    NoSaveDir,
    SavingOff,
};
pub const LoadError = States.LoadError || error{ NoSaveDir, SavingOff };

pub const StartState = struct {
    path: []const u8,
    arg: layout.StateArg,
};

pub const Notice = struct {
    msg: text.Message(160) = .{},
    pending: bool = false,

    pub fn set(n: *Notice, comptime fmt: []const u8, args: anytype) void {
        n.msg.set(fmt, args);
        n.pending = true;
    }

    pub fn take(n: *Notice) ?[]const u8 {
        if (!n.pending) return null;
        n.pending = false;
        return n.msg.message();
    }
};

const Saving = struct {
    dir: ?[]u8,
    sram_path: ?[]u8 = null,
    root: ?layout.Root,
    rom: layout.Rom,
    writer: Writer,
    sram: ?Sram = null,
    states: ?States = null,
    interval_ns: i96,
    next_check: ?i96 = null,
    load_resume: bool,
    write_resume: bool,
    can_state: bool = false,
};

pub fn init(gpa: std.mem.Allocator, io: std.Io, notice: *Notice) GameSaves {
    return .{ .gpa = gpa, .io = io, .notice = notice };
}

pub fn open(gs: *GameSaves, sc: Config, rom_path: []const u8) error{OutOfMemory}!?[]u8 {
    const rom = layout.Rom.init(rom_path, sc.system) catch |err| {
        gs.off("the ROM's file name can't be used ({t})", .{err});
        return null;
    };
    if (sc.read_only) {
        gs.saving = .{
            .dir = if (sc.dir) |d| try gs.gpa.dupe(u8, d) else null,
            .root = null,
            .rom = rom,
            .writer = .init(gs.gpa, gs.io, .cwd()),
            .interval_ns = 0,
            .load_resume = false,
            .write_resume = false,
        };
        log.info("saves: none (states are read from {s} as {t}/{s})", .{ sc.dir orelse "nowhere", sc.system, rom.stem() });
        return null;
    }
    const dir = sc.dir orelse {
        gs.off("there is no data directory (no home directory) and saves.dir isn't set", .{});
        return null;
    };
    var root = layout.Root.open(gs.io, dir) catch |err| {
        gs.off("cannot open the save directory {s}: {t}", .{ dir, err });
        return null;
    };
    var pb: layout.PathBuf = undefined;
    const sub = rom.sramDir(&pb);
    var d = root.openDir(sub) catch |err| {
        root.close();
        gs.off("cannot create {s} in {s}: {t}", .{ sub, dir, err });
        return null;
    };
    defer d.close(gs.io);
    errdefer root.close();
    const abs = try std.Io.Dir.path.join(gs.gpa, &.{ dir, sub });
    errdefer gs.gpa.free(abs);
    const sram_path = try gs.resolveSram(d, abs, &rom);
    errdefer gs.gpa.free(sram_path);
    gs.saving = .{
        .dir = try gs.gpa.dupe(u8, dir),
        .sram_path = sram_path,
        .root = root,
        .rom = rom,
        .writer = .init(gs.gpa, gs.io, root.dir),
        .interval_ns = @as(i96, sc.autosave_interval) * ns_per_s,
        .load_resume = sc.load_resume,
        .write_resume = sc.write_resume,
    };
    log.info("saves: in {s} as {t}/{s}", .{ dir, sc.system, rom.stem() });
    return abs;
}

fn resolveSram(gs: *const GameSaves, dir: std.Io.Dir, path: []const u8, rom: *const layout.Rom) error{OutOfMemory}![]u8 {
    var nb: layout.PathBuf = undefined;
    const name = rom.sramName(&nb);
    const real = dir.realPathFileAlloc(gs.io, ".", gs.gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.warn("saves: cannot resolve {s}: {t}", .{ path, err });
            return std.Io.Dir.path.join(gs.gpa, &.{ path, name });
        },
    };
    defer gs.gpa.free(real);
    return std.Io.Dir.path.join(gs.gpa, &.{ real, name });
}

fn off(gs: *GameSaves, comptime fmt: []const u8, args: anytype) void {
    log.warn("saves: off: " ++ fmt, args);
    gs.notice.set("Saving is off: the save directory can't be used (see the log)", .{});
}

pub fn coreSaveDir(explicit: ?[]const u8, opened: ?[]const u8, rom_path: []const u8) []const u8 {
    return explicit orelse opened orelse std.Io.Dir.path.dirname(rom_path) orelse ".";
}

pub fn start(gs: *GameSaves, now: i96) error{OutOfMemory}!void {
    const s = if (gs.saving) |*x| x else return;
    if (s.root) |*root| {
        if (Sram.memory() != null) {
            if (Sram.load(gs.gpa, root, &s.rom)) |sr| {
                s.sram = sr;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => gs.notice.set("The game's save couldn't be read ({t}); it won't be saved", .{err}),
            }
        } else log.info("saves: the core has no SRAM", .{});
    }
    s.writer.start() catch |err| log.warn("saves: no writer thread ({t}); writing on the loop", .{err});
    if (States.init(gs.gpa, gs.io, if (s.root) |*r| r else null, &s.rom, &s.writer)) |st| {
        s.states = st;
        s.can_state = States.supported();
        if (!s.can_state) log.info("saves: the core doesn't support save states", .{});
    } else |err| log.warn("saves: no save states: the ROM couldn't be hashed ({t})", .{err});
    if (s.sram != null and s.interval_ns > 0) s.next_check = now + s.interval_ns;
}

pub fn close(gs: *GameSaves) void {
    gs.results.clearAndFree(gs.gpa);
    const s = if (gs.saving) |*x| x else return;
    s.writer.deinit();
    if (s.sram) |*sr| sr.deinit();
    if (s.states) |*st| st.deinit();
    if (s.root) |*r| r.close();
    if (s.dir) |d| gs.gpa.free(d);
    if (s.sram_path) |p| gs.gpa.free(p);
    gs.saving = null;
}

pub fn writeSram(gs: *GameSaves) void {
    const s = if (gs.saving) |*x| x else return;
    const sr = if (s.sram) |*x| x else return;
    _ = sr.writeIfChanged(&s.writer) catch |err| {
        log.warn("saves: could not queue the SRAM write: {t}", .{err});
        gs.notice.set("Couldn't save SRAM ({t})", .{err});
    };
}

pub fn tick(gs: *GameSaves, now: i96) void {
    const s = if (gs.saving) |*x| x else return;
    gs.takeIn(s);
    const due = s.next_check orelse return;
    if (now < due) return;
    gs.writeSram();
    s.next_check = now + s.interval_ns;
}

pub fn settle(gs: *GameSaves) void {
    const s = if (gs.saving) |*x| x else return;
    s.writer.drain();
    gs.takeIn(s);
}

fn takeIn(gs: *GameSaves, s: *Saving) void {
    while (s.writer.poll()) |r| {
        if (s.sram) |*sr| sr.onResult(&r);
        switch (r.tag.kind) {
            .state => if (s.states) |*st| {
                var nb: States.Notice = undefined;
                if (st.onResult(&r, &nb)) |done| {
                    if (done.notice) |n| gs.notice.set("{s}", .{n});
                    if (done.token) |t| gs.results.appendAssumeCapacity(.{ .token = t, .err = r.err });
                }
            },
            .sram => if (r.err) |err| gs.notice.set("Couldn't save SRAM ({t}); retrying", .{err}),
            .sram_bak => if (r.err) |err| gs.notice.set("Couldn't keep the old SRAM as .srm.bak ({t})", .{err}),
        }
    }
}

pub fn nextCheck(gs: *const GameSaves) ?i96 {
    const s = gs.saving orelse return null;
    return s.next_check;
}

pub fn writerPending(gs: *const GameSaves) bool {
    const s = if (gs.saving) |*x| x else return false;
    return @constCast(&s.writer).pending();
}

pub fn quitResumes(gs: *const GameSaves) bool {
    const s = gs.saving orelse return false;
    return s.write_resume and s.states != null and States.supported();
}

pub const Automatic = struct {
    sram: ?bool,
    state: bool,
};

pub fn automatic(gs: *const GameSaves) ?Automatic {
    const s = if (gs.saving) |*x| x else return .{ .sram = if (Sram.memory() == null) null else false, .state = false };
    if (s.root == null) return null;
    return .{ .sram = if (Sram.memory() == null) null else s.sram != null, .state = s.write_resume and s.can_state };
}

fn startResumes(gs: *const GameSaves) bool {
    const s = gs.saving orelse return false;
    return s.load_resume and s.states != null and States.supported();
}

pub fn writeResume(gs: *GameSaves) void {
    if (!gs.quitResumes()) return;
    gs.saving.?.states.?.save(.@"resume", null) catch |err| {
        var nb: States.Notice = undefined;
        log.warn("saves: no resume state: {s}", .{States.saveFailedText(&nb, resume_target, err)});
    };
}

const resume_target: layout.StateArg = .{ .which = .@"resume" };

pub fn loadResume(gs: *GameSaves) void {
    if (!gs.startResumes()) return;
    var nb: States.Notice = undefined;
    var l = gs.saving.?.states.?.load(.@"resume") catch |err| switch (err) {
        error.Empty => return,
        else => return gs.notice.set("{s}; starting fresh", .{States.loadFailedText(&nb, resume_target, err)}),
    };
    defer l.deinit();
    gs.notice.set("{s}", .{States.loadedText(&nb, resume_target, &l)});
}

pub fn loadStartState(gs: *GameSaves, st: StartState, diag: *host.Diagnostic) error{StateLoadFailed}!void {
    const known: ?u64 = if (gs.saving) |s| if (s.states) |x| x.rom_hash else null else null;
    const hash = known orelse States.romHash(gs.io) catch |err| {
        log.warn("saves: --state: the ROM couldn't be hashed: {t}", .{err});
        diag.set("cannot load the state {s}: the ROM couldn't be read ({t})", .{ st.path, err });
        return error.StateLoadFailed;
    };
    var l = States.loadFile(gs.gpa, gs.io, std.Io.Dir.cwd(), st.path, hash, "--state") catch |err| {
        diag.set("cannot load the state {s}: {s}", .{ st.path, States.loadFailedReason(err) });
        return error.StateLoadFailed;
    };
    defer l.deinit();
    if (gs.startResumes()) log.info("saves: --state given, so the resume state isn't loaded (it stays until the next quit)", .{});
    var nb: States.Notice = undefined;
    gs.notice.set("{s}", .{States.loadedText(&nb, st.arg, &l)});
}

pub fn statesOrNotice(gs: *GameSaves, verb: []const u8) ?*States {
    if (gs.saving) |*s| if (s.states) |*st| return st;
    gs.notice.set("Can't {s}: saving is off (see the log)", .{verb});
    return null;
}

pub fn save(gs: *GameSaves, which: layout.Which) void {
    gs.saveTo(.{ .which = which }, null) catch {};
}

pub fn saveTo(gs: *GameSaves, target: layout.StateArg, token: ?Token) SaveError!void {
    const st = gs.statesOrNotice("save") orelse return error.SavingOff;
    if (target == .which and st.root == null) {
        gs.notice.set("Can't save: this run has no save directory", .{});
        return error.NoSaveDir;
    }
    try gs.results.ensureUnusedCapacity(gs.gpa, st.pending.items.len + 1);
    const res = switch (target) {
        .which => |w| st.save(w, token),
        .path => |p| st.saveFile(p, token),
    };
    res catch |err| {
        var nb: States.Notice = undefined;
        gs.notice.set("{s}", .{States.saveFailedText(&nb, target, err)});
        return err;
    };
}

pub fn takeResult(gs: *GameSaves) ?Result {
    if (gs.results.items.len == 0) return null;
    return gs.results.orderedRemove(0);
}

pub fn load(gs: *GameSaves, which: layout.Which, engine: *Engine) void {
    gs.loadFrom(.{ .which = which }, engine) catch {};
}

pub fn loadFrom(gs: *GameSaves, target: layout.StateArg, engine: *Engine) LoadError!void {
    const st = gs.statesOrNotice("load") orelse return error.SavingOff;
    var nb: States.Notice = undefined;
    var l = gs.readState(st, target) catch |err| {
        switch (err) {
            error.NoSaveDir => gs.notice.set("Can't load: there is no save directory", .{}),
            else => |e| gs.notice.set("{s}", .{States.loadFailedText(&nb, target, e)}),
        }
        return err;
    };
    defer l.deinit();
    if (engine.paused()) {
        engine.preview() catch |err| log.warn("saves: could not draw the loaded state: {t}", .{err});
        l.reapply() catch |err| {
            gs.notice.set("{s}", .{States.loadFailedText(&nb, target, err)});
            return err;
        };
    }
    gs.notice.set("{s}", .{States.loadedText(&nb, target, &l)});
}

fn readState(gs: *GameSaves, st: *States, target: layout.StateArg) (States.LoadError || error{NoSaveDir})!States.Loaded {
    if (target == .which and st.root != null) return st.load(target.which);
    const p = gs.statePath(gs.gpa, target) catch |err| switch (err) {
        error.SavingOff => unreachable,
        else => |e| return e,
    };
    defer gs.gpa.free(p);
    return st.loadPath(p);
}

pub fn statePath(gs: *const GameSaves, gpa: std.mem.Allocator, target: layout.StateArg) error{ OutOfMemory, NoSaveDir, SavingOff }![]u8 {
    switch (target) {
        .path => |p| return gpa.dupe(u8, p),
        .which => |w| {
            const s = if (gs.saving) |*x| x else return error.SavingOff;
            return layout.statePath(gpa, s.dir orelse return error.NoSaveDir, &s.rom, w);
        },
    }
}

pub fn saveDir(gs: *const GameSaves) ?[]const u8 {
    const s = if (gs.saving) |*x| x else return null;
    return if (s.root != null) s.dir else null;
}

pub fn sramPath(gs: *const GameSaves) ?[]const u8 {
    const s = if (gs.saving) |*x| x else return null;
    return s.sram_path;
}

pub fn readSlots(gs: *GameSaves) void {
    gs.slot_times = @splat(.empty);
    const s = if (gs.saving) |*x| x else return;
    const st = if (s.states) |*x| x else return;
    gs.slot_times = st.slotTimes();
}

const testing = std.testing;
const lr = @import("libretro");
const logs = @import("../testing/logs.zig");
const time = @import("../time.zig");
const testcore = @import("testcore_spec");

const test_rom = "/r/Game.sfc";
const test_sram = "saves/other/Game.srm";
const test_states = "states/other/Game/";

const Harness = struct {
    tmp: testing.TmpDir,
    dir: []u8,
    notice: Notice = .{},
    gs: GameSaves = undefined,
    engine: Engine = undefined,

    fn init(h: *Harness) !void {
        h.* = .{ .tmp = testing.tmpDir(.{}), .dir = undefined };
        errdefer h.tmp.cleanup();
        const root = try h.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(root);
        h.dir = try std.Io.Dir.path.join(testing.allocator, &.{ root, "d" });
        errdefer testing.allocator.free(h.dir);
        try host.loadTestCore(&.{});
        h.gs = .init(testing.allocator, testing.io, &h.notice);
        h.engine = .init(time.awake(testing.io), .{ .speed = .normal, .paused = false });
    }

    fn deinit(h: *Harness) void {
        h.gs.close();
        host.unload();
        testing.allocator.free(h.dir);
        h.tmp.cleanup();
    }

    fn start(h: *Harness, sc: Config) !void {
        host.unload();
        try host.loadTestCore(&.{});
        var in_dir = sc;
        in_dir.dir = h.dir;
        const core_dir = try h.gs.open(in_dir, test_rom);
        if (core_dir) |d| testing.allocator.free(d);
        try h.gs.start(0);
    }

    fn writeUserSaves(h: *Harness) !void {
        try h.start(.{ .dir = null, .system = .other });
        try run(3);
        h.gs.save(.{ .slot = 1 });
        h.gs.writeResume();
        h.gs.close();
        var bytes: [testcore.sram_size]u8 = @splat(0);
        testcore.setSramFrames(&bytes, 500);
        try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "d/" ++ test_sram, .data = &bytes });
        _ = h.notice.take();
    }

    fn path(h: *Harness, sub: []const u8) ![]u8 {
        return std.Io.Dir.path.join(testing.allocator, &.{ std.Io.Dir.path.dirname(h.dir).?, sub });
    }

    fn files(h: *Harness) !usize {
        var d = try h.tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
        defer d.close(testing.io);
        var w = try d.walk(testing.allocator);
        defer w.deinit();
        var n: usize = 0;
        while (try w.next(testing.io)) |e| {
            if (e.kind == .file) n += 1;
        }
        return n;
    }
};

fn run(n: usize) !void {
    for (0..n) |_| try host.runFrame();
}

fn counter() u32 {
    return testcore.sramFrames(host.memory(lr.RETRO_MEMORY_SAVE_RAM).?);
}

test "read-only: starts without the user's SRAM, reads their states, writes nothing" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.writeUserSaves();
    const before = try h.files();

    try h.start(.{ .dir = null, .system = .other, .read_only = true });
    h.gs.loadResume();
    try run(1);
    try testing.expectEqual(@as(u32, 1), counter());
    try h.gs.loadFrom(.{ .which = .{ .slot = 1 } }, &h.engine);
    try testing.expectEqual(@as(u32, 3), counter());
    try testing.expectEqualStrings("Loaded slot 1", h.notice.take().?);
    try h.gs.loadFrom(.{ .which = .@"resume" }, &h.engine);
    try testing.expectError(error.Empty, h.gs.loadFrom(.{ .which = .quick }, &h.engine));

    try testing.expectError(error.NoSaveDir, h.gs.saveTo(.{ .which = .{ .slot = 1 } }, 1));
    try testing.expectError(error.NoSaveDir, h.gs.saveTo(.{ .which = .{ .named = "a" } }, 1));
    try testing.expect(!h.gs.quitResumes());
    h.gs.writeResume();
    h.gs.writeSram();
    h.gs.settle();
    try testing.expectEqual(@as(?Result, null), h.gs.takeResult());
    h.gs.close();
    try testing.expectEqual(before, try h.files());
}

test "read-only: the user's save directory needn't exist, and isn't made" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .dir = null, .system = .other, .read_only = true });
    try testing.expectError(error.Empty, h.gs.loadFrom(.{ .which = .quick }, &h.engine));
    h.gs.close();
    try testing.expectError(error.FileNotFound, h.tmp.dir.statFile(testing.io, "d", .{}));

    try testing.expectEqual(@as(?[]u8, null), try h.gs.open(.{ .dir = null, .system = .other, .read_only = true }, test_rom));
    try h.gs.start(0);
    try testing.expectError(error.NoSaveDir, h.gs.loadFrom(.{ .which = .quick }, &h.engine));
}

test "read-only: a state saved by path is that file alone, and loads" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .dir = null, .system = .other, .read_only = true });
    const file = try h.path("x.state");
    defer testing.allocator.free(file);
    for ([_]Token{ 7, 8 }) |t| {
        try run(2);
        try h.gs.saveTo(.{ .path = file }, t);
        h.gs.settle();
        try testing.expectEqual(Result{ .token = t, .err = null }, h.gs.takeResult().?);
        try testing.expectEqualStrings("Saved x.state", h.notice.take().?);
    }
    try testing.expectEqual(@as(usize, 1), try h.files());
    try run(3);
    try h.gs.loadFrom(.{ .path = file }, &h.engine);
    try testing.expectEqual(@as(u32, 4), counter());
    try testing.expectEqualStrings("Loaded x.state", h.notice.take().?);

    const lv = logs.quiet();
    defer logs.restore(lv);
    const nowhere = try h.path("no/such/x.state");
    defer testing.allocator.free(nowhere);
    try testing.expectError(error.NoDirectory, h.gs.saveTo(.{ .path = nowhere }, 9));
    try testing.expectError(error.Empty, h.gs.loadFrom(.{ .path = nowhere }, &h.engine));
    try testing.expectError(error.FileNotFound, h.tmp.dir.statFile(testing.io, "no", .{}));
}

test "the resume state is written but loaded only when asked for" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.writeUserSaves();
    try h.start(.{ .dir = null, .system = .other, .load_resume = false });
    h.gs.loadResume();
    try testing.expectEqual(@as(u32, 500), counter());
    try testing.expectEqual(@as(?[]const u8, null), h.notice.take());
    try h.gs.loadFrom(.{ .which = .@"resume" }, &h.engine);
    try testing.expectEqual(@as(u32, 3), counter());
    try run(4);
    try testing.expect(h.gs.quitResumes());
    h.gs.writeResume();
    h.gs.close();
    _ = try h.tmp.dir.statFile(testing.io, "d/" ++ test_states ++ "resume.state.bak", .{});

    try h.start(.{ .dir = null, .system = .other });
    h.gs.loadResume();
    try testing.expectEqual(@as(u32, 7), counter());
}

test "a save's token comes back once it is written, or has failed" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .dir = null, .system = .other });
    try h.gs.saveTo(.{ .which = .{ .slot = 2 } }, 41);
    h.gs.save(.quick);
    try h.gs.saveTo(.{ .which = .{ .named = "boss" } }, 42);
    try testing.expectEqual(@as(?Result, null), h.gs.takeResult());
    h.gs.settle();
    try testing.expectEqual(Result{ .token = 41, .err = null }, h.gs.takeResult().?);
    try testing.expectEqual(Result{ .token = 42, .err = null }, h.gs.takeResult().?);
    try testing.expectEqual(@as(?Result, null), h.gs.takeResult());
    const p = try h.gs.statePath(testing.allocator, .{ .which = .{ .slot = 2 } });
    defer testing.allocator.free(p);
    _ = try std.Io.Dir.cwd().statFile(testing.io, p, .{});

    const lv = logs.quiet();
    defer logs.restore(lv);
    try h.tmp.dir.deleteTree(testing.io, "d/states");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "d/states", .data = "" });
    try h.gs.saveTo(.{ .which = .quick }, 43);
    h.gs.settle();
    const r = h.gs.takeResult().?;
    try testing.expectEqual(@as(Token, 43), r.token);
    try testing.expect(r.err != null);
}

test "two ways to the same save directory give one SRAM path; read-only gives none" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .dir = null, .system = .other });
    const direct = try testing.allocator.dupe(u8, h.gs.sramPath().?);
    defer testing.allocator.free(direct);
    try testing.expect(std.Io.Dir.path.isAbsolute(direct));
    try testing.expectStringEndsWith(direct, "/d/" ++ test_sram);
    h.gs.close();
    try testing.expectEqual(@as(?[]const u8, null), h.gs.sramPath());

    try h.tmp.dir.symLink(testing.io, "d", "link", .{ .is_directory = true });
    const link = try h.path("link");
    defer testing.allocator.free(link);
    const core_dir = (try h.gs.open(.{ .dir = link, .system = .other }, test_rom)).?;
    defer testing.allocator.free(core_dir);
    try testing.expectEqualStrings(direct, h.gs.sramPath().?);
    h.gs.close();

    try h.start(.{ .dir = null, .system = .other, .read_only = true });
    try testing.expectEqual(@as(?[]const u8, null), h.gs.sramPath());
}

test "every save under way has room for its result" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .dir = null, .system = .other });
    var name: [8]u8 = undefined;
    for (0..40) |i| {
        try h.gs.saveTo(.{ .which = .{ .named = try std.mem.print(&name, "n{d}", .{i}) } }, i);
    }
    h.gs.settle();
    for (0..40) |i| try testing.expectEqual(Result{ .token = i, .err = null }, h.gs.takeResult().?);
}

test "the core's own files: --save-dir, else under the save directory, else beside the ROM" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const opened = (try h.gs.open(.{ .dir = h.dir, .system = .snes }, test_rom)).?;
    defer testing.allocator.free(opened);
    const want = try h.path("d/saves/snes");
    defer testing.allocator.free(want);
    var pb: [2][std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = std.Io.Dir.cwd();
    try testing.expectEqualStrings(
        pb[0][0..try cwd.realPathFile(testing.io, want, &pb[0])],
        pb[1][0..try cwd.realPathFile(testing.io, opened, &pb[1])],
    );
    try testing.expectEqualStrings(opened, coreSaveDir(null, opened, test_rom));
    try testing.expectEqualStrings("/mine", coreSaveDir("/mine", opened, test_rom));
    h.gs.close();
    const none = try h.gs.open(.{ .dir = h.dir, .system = .snes, .read_only = true }, test_rom);
    try testing.expectEqualStrings("/r", coreSaveDir(null, none, test_rom));
}
