//! Saving for one loaded game (D11, roadmap 25): the save directory, SRAM
//! and its autosave checks, save states and the resume state, over one
//! writer thread. `Game` owns one; what the player should see goes to
//! `notice`, which `Game` shows at its next tick.
//!
//! Any failure to set saving up turns it off (`saving` null), with a
//! warning and a notice; the game still runs.
//!
//! A headless run without a directory of its own is `read_only`: it can
//! start from the user's states but touches nothing of theirs, and writes
//! only the files it is told to by path.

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
/// Where notices go.
notice: *Notice,
/// Null when saving is off.
saving: ?Saving = null,
/// The slots' times for the state menus, read as one opens.
slot_times: [9]States.Slot = @splat(.empty),
/// Finished saves that had a token, oldest first (`takeResult`).
results: std.ArrayList(Result) = .empty,

pub const Config = struct {
    /// The save directory (`saves.dir`, else the data directory), absolute;
    /// null: there is none (no home directory), so saving is off.
    dir: ?[]const u8,
    system: layout.System,
    /// `saves.autosave_interval`; 0: SRAM is written only on reset, unload
    /// and exit.
    autosave_interval: u32 = 10,
    /// Start from the resume state, if there is one.
    load_resume: bool = true,
    /// Write one when the game ends.
    write_resume: bool = true,
    /// No SRAM, no resume state, and no saves but by path; `dir` is only
    /// read, for states, and needn't exist.
    read_only: bool = false,
};

/// Names a save for whoever asked for it.
pub const Token = u64;

/// How a save that had a token ended.
pub const Result = struct {
    token: Token,
    /// Null: the file is written.
    err: ?anyerror,
};

pub const SaveError = States.SaveError || error{
    /// A read-only run has nowhere to put it.
    NoSaveDir,
    SavingOff,
};
pub const LoadError = States.LoadError || error{ NoSaveDir, SavingOff };

/// `--state`'s file.
pub const StartState = struct {
    /// Absolute.
    path: []const u8,
    /// As given, for the notice.
    arg: layout.StateArg,
};

/// A status-line notice, waiting for the game's next tick to show it.
pub const Notice = struct {
    msg: text.Message(160) = .{},
    pending: bool = false,

    pub fn set(n: *Notice, comptime fmt: []const u8, args: anytype) void {
        n.msg.set(fmt, args);
        n.pending = true;
    }

    /// The notice set since the last call, if any.
    pub fn take(n: *Notice) ?[]const u8 {
        if (!n.pending) return null;
        n.pending = false;
        return n.msg.message();
    }
};

/// What saving needs while it is on.
const Saving = struct {
    /// The save directory's absolute path, owned; null: a read-only run
    /// without one.
    dir: ?[]u8,
    /// `dir`, open; null: read-only.
    root: ?layout.Root,
    rom: layout.Rom,
    writer: Writer,
    /// Null without SRAM, or when the file couldn't be read.
    sram: ?Sram = null,
    /// Null when the ROM couldn't be hashed.
    states: ?States = null,
    /// 0: no autosave checks.
    interval_ns: i96,
    /// The next autosave check.
    next_check: ?i96 = null,
    load_resume: bool,
    write_resume: bool,
};

/// Saving off until `open`.
pub fn init(gpa: std.mem.Allocator, io: std.Io, notice: *Notice) GameSaves {
    return .{ .gpa = gpa, .io = io, .notice = notice };
}

/// Opens the save directory and creates `saves/<system>/` for `rom_path`.
/// Returns that directory's absolute path (owned), for the core's own
/// files; null when saving is off, or read-only (nothing is created).
/// Any failure turns saving off, with a warning and a notice.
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
            // Given absolute paths only.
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
    d.close(gs.io);
    errdefer root.close();
    const abs = try std.Io.Dir.path.join(gs.gpa, &.{ dir, sub });
    errdefer gs.gpa.free(abs);
    gs.saving = .{
        .dir = try gs.gpa.dupe(u8, dir),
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

fn off(gs: *GameSaves, comptime fmt: []const u8, args: anytype) void {
    log.warn("saves: off: " ++ fmt, args);
    gs.notice.set("Saving is off: the save directory can't be used (see the log)", .{});
}

/// The directory for the core's own files: `explicit` (`--save-dir`), else
/// the one `open` returned, else the ROM's.
pub fn coreSaveDir(explicit: ?[]const u8, opened: ?[]const u8, rom_path: []const u8) []const u8 {
    return explicit orelse opened orelse std.Io.Dir.path.dirname(rom_path) orelse ".";
}

/// Loads SRAM, if the core has any (a read-only run leaves it empty), and
/// starts the writer. Call once the core is loaded.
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
        if (!States.supported()) log.info("saves: the core doesn't support save states", .{});
    } else |err| log.warn("saves: no save states: the ROM couldn't be hashed ({t})", .{err});
    if (s.sram != null and s.interval_ns > 0) s.next_check = now + s.interval_ns;
}

/// Waits for pending writes, then closes everything saving holds. Results
/// not taken are lost.
pub fn close(gs: *GameSaves) void {
    gs.results.clearAndFree(gs.gpa);
    const s = if (gs.saving) |*x| x else return;
    s.writer.deinit();
    if (s.sram) |*sr| sr.deinit();
    if (s.states) |*st| st.deinit();
    if (s.root) |*r| r.close();
    if (s.dir) |d| gs.gpa.free(d);
    gs.saving = null;
}

/// Queues a write of SRAM if it changed since the last one.
pub fn writeSram(gs: *GameSaves) void {
    const s = if (gs.saving) |*x| x else return;
    const sr = if (s.sram) |*x| x else return;
    _ = sr.writeIfChanged(&s.writer) catch |err| {
        log.warn("saves: could not queue the SRAM write: {t}", .{err});
        gs.notice.set("Couldn't save SRAM ({t})", .{err});
    };
}

/// Takes in the writer's results, and checks SRAM when it is due.
pub fn tick(gs: *GameSaves, now: i96) void {
    const s = if (gs.saving) |*x| x else return;
    gs.takeIn(s);
    const due = s.next_check orelse return;
    if (now < due) return;
    gs.writeSram();
    s.next_check = now + s.interval_ns;
}

/// Waits for the writes under way and takes their results in.
pub fn settle(gs: *GameSaves) void {
    const s = if (gs.saving) |*x| x else return;
    s.writer.drain();
    gs.takeIn(s);
}

fn takeIn(gs: *GameSaves, s: *Saving) void {
    while (s.writer.poll()) |r| {
        if (s.sram) |*sr| sr.onResult(&r);
        // The writer logged failures.
        switch (r.tag.kind) {
            .state => if (s.states) |*st| {
                var nb: States.Notice = undefined;
                if (st.onResult(&r, &nb)) |done| {
                    if (done.notice) |n| gs.notice.set("{s}", .{n});
                    // `saveTo` made room.
                    if (done.token) |t| gs.results.appendAssumeCapacity(.{ .token = t, .err = r.err });
                }
            },
            .sram => if (r.err) |err| gs.notice.set("Couldn't save SRAM ({t}); retrying", .{err}),
            .sram_bak => if (r.err) |err| gs.notice.set("Couldn't keep the old SRAM as .srm.bak ({t})", .{err}),
        }
    }
}

/// The next autosave check, if any.
pub fn nextCheck(gs: *const GameSaves) ?i96 {
    const s = gs.saving orelse return null;
    return s.next_check;
}

/// The writer has writes whose results aren't taken in yet.
pub fn writerPending(gs: *const GameSaves) bool {
    const s = if (gs.saving) |*x| x else return false;
    // The writer's mutex is the only thing changed.
    return @constCast(&s.writer).pending();
}

/// Whether quitting writes a resume state: `write_resume` is on, saving is
/// on, and the core can save states. Then quitting needs no confirmation.
pub fn quitResumes(gs: *const GameSaves) bool {
    const s = gs.saving orelse return false;
    return s.write_resume and s.states != null and States.supported();
}

/// Whether the game starts from its resume state, as `quitResumes`.
fn startResumes(gs: *const GameSaves) bool {
    const s = gs.saving orelse return false;
    return s.load_resume and s.states != null and States.supported();
}

/// Queues the resume state's write, when quitting resumes (`quitResumes`).
pub fn writeResume(gs: *GameSaves) void {
    if (!gs.quitResumes()) return;
    gs.saving.?.states.?.save(.@"resume", null) catch |err| {
        var nb: States.Notice = undefined;
        log.warn("saves: no resume state: {s}", .{States.saveFailedText(&nb, resume_target, err)});
    };
}

const resume_target: layout.StateArg = .{ .which = .@"resume" };

/// Loads the resume state, if there is one and `load_resume`. One that
/// fails its checks is left as it is (the next quit replaces it), with a
/// notice, and the game starts fresh.
pub fn loadResume(gs: *GameSaves) void {
    if (!gs.startResumes()) return;
    var nb: States.Notice = undefined;
    var l = gs.saving.?.states.?.load(.@"resume") catch |err| switch (err) {
        // Logged.
        error.Empty => return,
        else => return gs.notice.set("{s}; starting fresh", .{States.loadFailedText(&nb, resume_target, err)}),
    };
    defer l.deinit();
    gs.notice.set("{s}", .{States.loadedText(&nb, resume_target, &l)});
}

/// Loads `--state`'s file in place of the resume state, which is left as
/// it is. Any failure is the start's: `diag` says why.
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

/// The game's save states, or null (with a notice) when saving is off.
pub fn statesOrNotice(gs: *GameSaves, verb: []const u8) ?*States {
    if (gs.saving) |*s| if (s.states) |*st| return st;
    gs.notice.set("Can't {s}: saving is off (see the log)", .{verb});
    return null;
}

/// Saves a state; its notice comes when the writer reports it, or at once
/// on failure.
pub fn save(gs: *GameSaves, which: layout.Which) void {
    // The notice says it.
    gs.saveTo(.{ .which = which }, null) catch {};
}

/// `save`, for one who waits for the outcome: a failure now is returned,
/// and the write's comes from `takeResult` under `token`. A path is
/// absolute.
pub fn saveTo(gs: *GameSaves, target: layout.StateArg, token: ?Token) SaveError!void {
    const st = gs.statesOrNotice("save") orelse return error.SavingOff;
    if (target == .which and st.root == null) {
        gs.notice.set("Can't save: this run has no save directory", .{});
        return error.NoSaveDir;
    }
    // Room for the result of every save under way.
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

/// The oldest finished save that had a token, if any (`tick` and `settle`
/// take them in).
pub fn takeResult(gs: *GameSaves) ?Result {
    if (gs.results.items.len == 0) return null;
    return gs.results.orderedRemove(0);
}

/// Loads a state, with a notice either way (`loadFrom`).
pub fn load(gs: *GameSaves, which: layout.Which, engine: *Engine) void {
    // The notice says it.
    gs.loadFrom(.{ .which = which }, engine) catch {};
}

/// Loads a state, with a notice either way. A paused `engine` shows it:
/// one frame runs to draw it (its audio dropped), then the state is loaded
/// again, so the next step or resume starts from the saved frame.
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
    // Read-only: the user's directory isn't held open, or made.
    const p = gs.statePath(gs.gpa, target) catch |err| switch (err) {
        error.SavingOff => unreachable, // there is `st`
        else => |e| return e,
    };
    defer gs.gpa.free(p);
    return st.loadPath(p);
}

/// `target`'s file, absolute, allocated with `gpa`.
pub fn statePath(gs: *const GameSaves, gpa: std.mem.Allocator, target: layout.StateArg) error{ OutOfMemory, NoSaveDir, SavingOff }![]u8 {
    switch (target) {
        .path => |p| return gpa.dupe(u8, p),
        .which => |w| {
            const s = if (gs.saving) |*x| x else return error.SavingOff;
            return layout.statePath(gpa, s.dir orelse return error.NoSaveDir, &s.rom, w);
        },
    }
}

/// The directory it saves to; null when saving is off, or read-only.
pub fn saveDir(gs: *const GameSaves) ?[]const u8 {
    const s = if (gs.saving) |*x| x else return null;
    return if (s.root != null) s.dir else null;
}

/// Reads the slots' times for a state menu (all empty when saving is off).
pub fn readSlots(gs: *GameSaves) void {
    gs.slot_times = @splat(.empty);
    const s = if (gs.saving) |*x| x else return;
    const st = if (s.states) |*x| x else return;
    gs.slot_times = st.slotTimes();
}

// ---- Tests ---------------------------------------------------------------

const testing = std.testing;
const lr = @import("libretro");
const logs = @import("../testing/logs.zig");
const time = @import("../time.zig");
const testcore = @import("testcore_spec");

const test_rom = "/r/Game.sfc";
const test_sram = "saves/other/Game.srm";
const test_states = "states/other/Game/";

/// The test core with saving under `d` in a temporary directory. `init`
/// loads the core, `deinit` unloads it.
const Harness = struct {
    tmp: testing.TmpDir,
    /// The temporary directory's `d`, not created.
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

    /// Opens saving as `sc`, in `h.dir`, for a core loaded anew.
    fn start(h: *Harness, sc: Config) !void {
        host.unload();
        try host.loadTestCore(&.{});
        var in_dir = sc;
        in_dir.dir = h.dir;
        const core_dir = try h.gs.open(in_dir, test_rom);
        if (core_dir) |d| testing.allocator.free(d);
        try h.gs.start(0);
    }

    /// A user's saves: SRAM at 500 frames, and a state in slot 1 and the
    /// resume state after 3 frames.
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

    /// `sub` in the temporary directory, absolute.
    fn path(h: *Harness, sub: []const u8) ![]u8 {
        return std.Io.Dir.path.join(testing.allocator, &.{ std.Io.Dir.path.dirname(h.dir).?, sub });
    }

    /// How many files there are under the temporary directory.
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

    // Nor is there always one.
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
    // Twice: the file replaced isn't kept.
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

    const lv = logs.quiet(); // the refusal is logged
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
    // From SRAM, not from the resume state.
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
    h.gs.save(.quick); // the player's: no token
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
    // A file where the directory was.
    try h.tmp.dir.deleteTree(testing.io, "d/states");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "d/states", .data = "" });
    try h.gs.saveTo(.{ .which = .quick }, 43);
    h.gs.settle();
    const r = h.gs.takeResult().?;
    try testing.expectEqual(@as(Token, 43), r.token);
    try testing.expect(r.err != null);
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
    // `open` made it, by the same name however it is spelled.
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
