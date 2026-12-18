//! Saving for one loaded game (D11, roadmap 25): the save directory, SRAM
//! and its autosave checks, save states and the resume state, over one
//! writer thread. `Game` owns one; what the player should see goes to
//! `notice`, which `Game` shows at its next tick.
//!
//! Any failure to set saving up turns it off (`saving` null), with a
//! warning and a notice; the game still runs.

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

pub const Config = struct {
    /// The save directory (`saves.dir`, else the data directory), absolute;
    /// null: there is none (no home directory), so saving is off.
    dir: ?[]const u8,
    system: layout.System,
    /// `saves.autosave_interval`; 0: SRAM is written only on reset, unload
    /// and exit.
    autosave_interval: u32 = 10,
    @"resume": bool = true,
};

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
    root: layout.Root,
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
    /// `saves.resume`.
    @"resume": bool,
};

/// Saving off until `open`.
pub fn init(gpa: std.mem.Allocator, io: std.Io, notice: *Notice) GameSaves {
    return .{ .gpa = gpa, .io = io, .notice = notice };
}

/// Opens the save directory and creates `saves/<system>/` for `rom_path`.
/// Returns that directory's absolute path (owned), for the core's own
/// files. Any failure turns saving off, with a warning and a notice.
pub fn open(gs: *GameSaves, sc: Config, rom_path: []const u8) error{OutOfMemory}!?[]u8 {
    const dir = sc.dir orelse {
        gs.off("there is no data directory (no home directory) and saves.dir isn't set", .{});
        return null;
    };
    const rom = layout.Rom.init(rom_path, sc.system) catch |err| {
        gs.off("the ROM's file name can't be used ({t})", .{err});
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
    const abs = std.fs.path.join(gs.gpa, &.{ dir, sub }) catch |e| {
        root.close();
        return e;
    };
    gs.saving = .{
        .root = root,
        .rom = rom,
        .writer = .init(gs.gpa, gs.io, root.dir),
        .interval_ns = @as(i96, sc.autosave_interval) * ns_per_s,
        .@"resume" = sc.@"resume",
    };
    log.info("saves: in {s} as {t}/{s}", .{ dir, sc.system, rom.stem() });
    return abs;
}

fn off(gs: *GameSaves, comptime fmt: []const u8, args: anytype) void {
    log.warn("saves: off: " ++ fmt, args);
    gs.notice.set("Saving is off: the save directory can't be used (see the log)", .{});
}

/// Loads SRAM, if the core has any, and starts the writer. Call once the
/// core is loaded.
pub fn start(gs: *GameSaves, now: i96) error{OutOfMemory}!void {
    const s = if (gs.saving) |*x| x else return;
    if (Sram.memory() != null) {
        if (Sram.load(gs.gpa, &s.root, &s.rom)) |sr| {
            s.sram = sr;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => gs.notice.set("The game's save couldn't be read ({t}); it won't be saved", .{err}),
        }
    } else log.info("saves: the core has no SRAM", .{});
    s.writer.start() catch |err| log.warn("saves: no writer thread ({t}); writing on the loop", .{err});
    if (States.init(gs.gpa, &s.root, &s.rom, &s.writer)) |st| {
        s.states = st;
        if (!States.supported()) log.info("saves: the core doesn't support save states", .{});
    } else |err| log.warn("saves: no save states: the ROM couldn't be hashed ({t})", .{err});
    if (s.sram != null and s.interval_ns > 0) s.next_check = now + s.interval_ns;
}

/// Waits for pending writes, then closes everything saving holds.
pub fn close(gs: *GameSaves) void {
    const s = if (gs.saving) |*x| x else return;
    s.writer.deinit();
    if (s.sram) |*sr| sr.deinit();
    if (s.states) |*st| st.deinit();
    s.root.close();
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
    while (s.writer.poll()) |r| {
        if (s.sram) |*sr| sr.onResult(&r);
        // The writer logged failures.
        switch (Sram.Tag.of(r.tag).kind) {
            .state => if (s.states) |*st| {
                var nb: States.Notice = undefined;
                if (st.onResult(&r, &nb)) |n| gs.notice.set("{s}", .{n});
            },
            .sram => if (r.err) |err| gs.notice.set("Couldn't save SRAM ({t}); retrying", .{err}),
            .sram_bak => if (r.err) |err| gs.notice.set("Couldn't keep the old SRAM as .srm.bak ({t})", .{err}),
            _ => if (r.err) |err| gs.notice.set("Couldn't write {s} ({t})", .{ r.path(), err }),
        }
    }
    const due = s.next_check orelse return;
    if (now < due) return;
    gs.writeSram();
    s.next_check = now + s.interval_ns;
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

/// Whether quitting writes a resume state: `saves.resume` is on, saving is
/// on, and the core can save states. Then quitting needs no confirmation.
pub fn quitResumes(gs: *const GameSaves) bool {
    const s = gs.saving orelse return false;
    return s.@"resume" and s.states != null and States.supported();
}

/// Queues the resume state's write, when quitting resumes (`quitResumes`).
pub fn writeResume(gs: *GameSaves) void {
    if (!gs.quitResumes()) return;
    gs.saving.?.states.?.save(.@"resume") catch |err| {
        var nb: States.Notice = undefined;
        log.warn("saves: no resume state: {s}", .{States.saveFailedText(&nb, .@"resume", err)});
    };
}

/// Loads the resume state, if there is one and `quitResumes`. One that
/// fails its checks is left as it is (the next quit replaces it), with a
/// notice, and the game starts fresh.
pub fn loadResume(gs: *GameSaves) void {
    if (!gs.quitResumes()) return;
    var nb: States.Notice = undefined;
    var l = gs.saving.?.states.?.load(.@"resume") catch |err| switch (err) {
        // Logged.
        error.Empty => return,
        else => return gs.notice.set("{s}; starting fresh", .{States.loadFailedText(&nb, .@"resume", err)}),
    };
    defer l.deinit();
    gs.notice.set("{s}", .{States.loadedText(&nb, .@"resume", &l)});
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
    if (gs.quitResumes()) log.info("saves: --state given, so the resume state isn't loaded (it stays until the next quit)", .{});
    var nb: States.Notice = undefined;
    switch (st.arg) {
        .which => |w| gs.notice.set("{s}", .{States.loadedText(&nb, w, &l)}),
        .path => gs.notice.set("Loaded {s}{s}", .{
            std.fs.path.basename(st.path),
            if (l.version_differs) " (saved by another version of the core)" else "",
        }),
    }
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
    const st = gs.statesOrNotice("save") orelse return;
    st.save(which) catch |err| {
        var nb: States.Notice = undefined;
        gs.notice.set("{s}", .{States.saveFailedText(&nb, which, err)});
    };
}

/// Loads a state, with a notice either way. A paused `engine` shows it:
/// one frame runs to draw it (its audio dropped), then the state is loaded
/// again, so the next step or resume starts from the saved frame.
pub fn load(gs: *GameSaves, which: layout.Which, engine: *Engine) void {
    const st = gs.statesOrNotice("load") orelse return;
    var nb: States.Notice = undefined;
    var l = st.load(which) catch |err| {
        gs.notice.set("{s}", .{States.loadFailedText(&nb, which, err)});
        return;
    };
    defer l.deinit();
    if (engine.paused()) {
        engine.preview() catch |err| log.warn("saves: could not draw the loaded state: {t}", .{err});
        l.reapply() catch |err| {
            gs.notice.set("{s}", .{States.loadFailedText(&nb, which, err)});
            return;
        };
    }
    gs.notice.set("{s}", .{States.loadedText(&nb, which, &l)});
}

/// Reads the slots' times for a state menu (all empty when saving is off).
pub fn readSlots(gs: *GameSaves) void {
    gs.slot_times = @splat(.empty);
    const s = if (gs.saving) |*x| x else return;
    const st = if (s.states) |*x| x else return;
    gs.slot_times = st.slotTimes();
}
