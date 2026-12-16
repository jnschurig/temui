//! One loaded game (items 05, 08): the core and ROM, the `Engine` and the
//! `Viewer`, and what one loop iteration does with them. `play` runs one
//! for its whole session; the app (bare `temui`) starts, suspends, resumes
//! and stops them over one session, at most one at a time (D5).
//!
//! The caller owns the session, `Events`, the key decoder, the `Watchdog`,
//! the shared `Modes` and the stdio drain, and handles the kitty keyboard
//! recheck and answers: `applyEffects` reports a recheck rather than
//! writing to the terminal itself.
//!
//! A `Game` must not move once started: the engine's and viewer's clock
//! points at its `io`.

const std = @import("std");
const builtin = @import("builtin");
const host = @import("../libretro/host.zig");
const env = @import("../libretro/env.zig");
const caps = @import("../term/caps.zig");
const session = @import("../term/session.zig");
const keys = @import("../term/keys.zig");
const Renderer = @import("../render/Renderer.zig");
const Engine = @import("Engine.zig");
const Viewer = @import("Viewer.zig");
const statusline = @import("../ui/statusline.zig");
const Modes = @import("Modes.zig");
const common = @import("../ui/common.zig");
const stats_line = @import("stats_line.zig");
const stdio = @import("stdio.zig");
const Output = @import("../audio/Output.zig");
const state = @import("../state.zig");
const layout = @import("../saves/layout.zig");
const Sram = @import("../saves/Sram.zig");
const Writer = @import("../saves/Writer.zig");
const States = @import("../saves/States.zig");
const Explorer = @import("../saves/Explorer.zig");
const ExplorerView = @import("../saves/ExplorerView.zig");
const panel = @import("../ui/panel.zig");

const Game = @This();

const log = std.log.scoped(.play);
const ns_per_s = std.time.ns_per_s;

pub const Config = struct {
    core_path: []const u8,
    rom_path: []const u8,
    /// Default: the ROM's directory.
    system_dir: ?[]const u8 = null,
    /// Default: the ROM's directory.
    save_dir: ?[]const u8 = null,
    options: []const env.Override = &.{},
    speed: Engine.Speed = .{ .x = 1 },
    paused: bool = false,
    /// Default: the core's frame rate.
    present_fps: ?f64 = null,
    detailed_stats: bool = false,
    /// False: `--no-audio`, no device is opened.
    audio: bool = true,
    /// Percent per volume key press (`audio.step`).
    volume_step: u8 = 20,
    /// The start level in percent (`state.Store.startAudio`).
    volume: u8 = 100,
    muted: bool = false,
    choice: caps.Choice,
    window: caps.WinSize,
    /// `status_line.game`.
    layout: statusline.Layout = statusline.default_layout,
    /// `status_line.icons`, resolved.
    icons: statusline.Icons = .ascii,
    /// The session's stdio drain, if any: drained each tick and on stop.
    drain: ?*stdio.Drain = null,
    /// Saving (D11); null: none (`run`).
    saves: ?SavesConfig = null,
    /// `--state`: loaded after SRAM instead of the resume state. A failure
    /// to load it fails the start.
    state: ?StartState = null,
    /// Where the viewer draws; null: the terminal.
    output: ?Viewer.Output = null,
    /// The named-state explorer's keys (`input.leader`, `input.quick_save`
    /// and `input.quick_load`).
    explorer_keys: Explorer.Config = .{},
    /// The explorer's status line (`status_line.browser`, as the controls
    /// screen's).
    panel_layout: statusline.Layout = statusline.browser_layout,
};

pub const SavesConfig = struct {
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

/// What the caller does after effects are applied.
pub const Outcome = struct {
    quit: bool = false,
    /// `e`: suspend this game and show the browser.
    open_browser: bool = false,
    /// Leader `q` `r`: unload this game and show the browser.
    close_game: bool = false,
    /// Leader `c`: show the controls screen over this game.
    open_controls: bool = false,
    /// Ask the terminal for the kitty keyboard protocol again (POSIX).
    recheck_keyboard: bool = false,
    /// The volume or mute changed: `audioLevel` has the new one, to save.
    audio_changed: bool = false,

    fn merge(a: *Outcome, b: Outcome) void {
        a.quit = a.quit or b.quit;
        a.open_browser = a.open_browser or b.open_browser;
        a.close_game = a.close_game or b.close_game;
        a.open_controls = a.open_controls or b.open_controls;
        a.recheck_keyboard = a.recheck_keyboard or b.recheck_keyboard;
        a.audio_changed = a.audio_changed or b.audio_changed;
    }
};

io: std.Io,
engine: Engine,
viewer: Viewer,
drain: ?*stdio.Drain,
/// The status line's game information, e.g. `Super Metroid · Snes9x 1.63`.
label: []u8,
gpa: std.mem.Allocator,
/// The next per-second stats log line.
next_log: i96,
/// The game's sound, attached to the engine; null when there is none, and
/// `no_audio` says why.
audio: ?*Output,
no_audio: NoAudio,
/// `no_audio`, formatted for the audio menu.
no_audio_buf: [160]u8,
no_audio_text: []const u8,
/// Saving; null when it is off.
saves: ?Saves,
/// A status-line notice for `Modes`, shown at the next tick
/// (`notice_pending`).
notice_buf: [160]u8,
notice_len: usize,
notice_pending: bool,
/// What `Modes` shows of ours: the notice, after another one already
/// showing (`showNotice`). `Modes` keeps a slice of it.
shown_buf: [512]u8,
/// The slots' times for the state menus, read as one opens.
slot_times: [9]States.Slot,
/// Where the viewer and the explorer draw.
output: Viewer.Output,
/// The window, as last known.
window: caps.WinSize,
/// The named-state explorer, hosted here so `play` and the app route to it
/// through `handle`, `tick` and `resize` as they do to the game.
ex: ExplorerHost,

/// The explorer over this game (D15, roadmap 25). Opening it pauses a
/// running game and lets go of every button; its backdrop is the dimmed
/// still frame (`backdrop`). Closing it resumes the game only if it was
/// running, and `Modes` is still in the mode it was opened from.
const ExplorerHost = struct {
    x: Explorer,
    view: ExplorerView,
    /// The frame being drawn, sent in one write.
    out: std.Io.Writer.Allocating,
    fx: Explorer.Effects = .{},
    was_running: bool = false,
    /// Draw it again at the next tick.
    dirty: bool = false,
    /// The game behind the panel must be drawn again (just opened, the
    /// window changed size, a quick load).
    backdrop_stale: bool = false,
    /// Closed: repaint the game at the next tick.
    repaint: bool = false,
};

/// What saving needs while a game is loaded.
const Saves = struct {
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

/// Why a game has no audio output.
pub const NoAudio = union(enum) {
    /// It has one.
    none,
    /// `--no-audio`.
    off,
    failed: Output.Reason,

    pub fn format(n: NoAudio, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (n) {
            .none => {},
            .off => try w.writeAll("turned off with --no-audio"),
            .failed => |r| try r.format(w),
        }
    }
};

/// Loads the core and ROM, then sets up the engine and viewer, in place.
/// On failure `diag` says why and nothing stays loaded.
pub fn start(g: *Game, gpa: std.mem.Allocator, io: std.Io, cfg: Config, diag: *host.Diagnostic) !void {
    g.io = io;
    g.gpa = gpa;
    g.drain = cfg.drain;
    g.saves = null;
    g.notice_len = 0;
    g.notice_pending = false;
    g.slot_times = @splat(.empty);
    g.output = cfg.output orelse .{ .writeFn = writeTerminal };
    g.window = cfg.window;
    const rom_dir = std.fs.path.dirname(cfg.rom_path) orelse ".";
    // The core's own files go under `saves/<system>/` too.
    const core_save_dir = if (cfg.saves) |sc| try g.openSaves(sc, cfg.rom_path) else null;
    defer if (core_save_dir) |d| gpa.free(d);
    errdefer g.closeSaves();
    try host.load(gpa, io, .{
        .core_path = cfg.core_path,
        .rom_path = cfg.rom_path,
        .system_dir = cfg.system_dir orelse rom_dir,
        .save_dir = cfg.save_dir orelse core_save_dir orelse rom_dir,
        .options = cfg.options,
    }, diag);
    errdefer host.unload();
    // stderr is contained, so warnings go to the log only.
    for (host.optionWarnings()) |w| log.warn("{s}", .{w});

    const clk = g.clock();
    g.engine = .init(clk, .{ .speed = cfg.speed, .paused = cfg.paused });
    try g.openAudio(cfg, clk.now());
    errdefer g.closeAudio();
    const core_fps = g.engine.pacer.fps;
    const present_fps = cfg.present_fps orelse core_fps;
    log.info("play: core {d:.3} fps, speed {f}, present at most {d:.3} fps{s}", .{
        core_fps, SpeedFmt{ .s = cfg.speed }, present_fps, if (cfg.paused) ", paused" else "",
    });

    const si = host.systemInfo();
    g.label = try std.fmt.allocPrint(gpa, "{s} · {s} {s}", .{ std.fs.path.stem(cfg.rom_path), si.name, si.version });
    errdefer gpa.free(g.label);

    g.viewer = Viewer.init(gpa, io, cfg.choice, clk, g.output, .{
        .present_fps = present_fps,
        .detailed_stats = cfg.detailed_stats,
        .window = cfg.window,
        .layout = cfg.layout,
        .icons = cfg.icons,
    }) catch |err| {
        diag.set("cannot start the {t} renderer: {t}", .{ cfg.choice.backend, err });
        return err;
    };
    errdefer g.viewer.deinit(g.engine.stats());

    // SRAM before the first frame, `--paused`'s included.
    try g.startSaving(clk.now());
    g.ex = .{
        .x = .init(gpa, cfg.explorer_keys),
        .view = .{
            .frame = .{
                .cols = cfg.window.cols,
                .rows = cfg.window.rows,
                .basic_color = cfg.choice.backend == .ascii and cfg.choice.ascii_color == .none,
                .layout = cfg.panel_layout,
                .icons = cfg.icons,
            },
            .game = g.label[0..std.fs.path.stem(cfg.rom_path).len],
        },
        .out = .init(gpa),
    };
    errdefer {
        g.ex.x.deinit();
        g.ex.out.deinit();
    }

    // After SRAM, before `--paused`'s first frame, so that shows it.
    if (cfg.state) |st| try g.loadStartState(st, diag) else g.loadResume();
    // `--paused` shows the first frame: one step, presented at once.
    if (cfg.paused) g.engine.apply(.step, clk.now());
    g.next_log = clk.now() + ns_per_s;
}

/// Queues SRAM's last write, removes the image, fades the audio out and
/// closes its device, unloads the core (cores print in `retro_deinit` too),
/// flushes C stdio and drains the pipe into the log, then waits for the
/// writes still pending. The caller stops the watchdog first.
pub fn stop(g: *Game) void {
    g.ex.x.deinit();
    g.ex.out.deinit();
    g.writeSram();
    g.viewer.deinit(g.engine.stats());
    g.closeAudio();
    host.unload();
    session.flushContained();
    if (g.drain) |d| d.drain(stdio.LogSink{});
    g.closeSaves();
    g.gpa.free(g.label);
    g.* = undefined;
}

// ---- Saves ---------------------------------------------------------------

/// Opens the save directory and creates `saves/<system>/` for `rom_path`.
/// Returns that directory's absolute path (owned), for the core's own
/// files. Any failure turns saving off, with a warning and a notice.
fn openSaves(g: *Game, sc: SavesConfig, rom_path: []const u8) error{OutOfMemory}!?[]u8 {
    const dir = sc.dir orelse {
        g.savingOff("there is no data directory (no home directory) and saves.dir isn't set", .{});
        return null;
    };
    const rom = layout.Rom.init(rom_path, sc.system) catch |err| {
        g.savingOff("the ROM's file name can't be used ({t})", .{err});
        return null;
    };
    var root = layout.Root.open(g.io, dir) catch |err| {
        g.savingOff("cannot open the save directory {s}: {t}", .{ dir, err });
        return null;
    };
    var pb: layout.PathBuf = undefined;
    const sub = rom.sramDir(&pb);
    var d = root.openDir(sub) catch |err| {
        root.close();
        g.savingOff("cannot create {s} in {s}: {t}", .{ sub, dir, err });
        return null;
    };
    d.close(g.io);
    const abs = std.fs.path.join(g.gpa, &.{ dir, sub }) catch |e| {
        root.close();
        return e;
    };
    g.saves = .{
        .root = root,
        .rom = rom,
        .writer = .init(g.gpa, g.io, root.dir),
        .interval_ns = @as(i96, sc.autosave_interval) * ns_per_s,
        .@"resume" = sc.@"resume",
    };
    log.info("saves: in {s} as {t}/{s}", .{ dir, sc.system, rom.stem() });
    return abs;
}

fn savingOff(g: *Game, comptime fmt: []const u8, args: anytype) void {
    log.warn("saves: off: " ++ fmt, args);
    g.setNotice("Saving is off: the save directory can't be used (see the log)", .{});
}

/// Loads SRAM, if the core has any, and starts the writer.
fn startSaving(g: *Game, now: i96) error{OutOfMemory}!void {
    const s = if (g.saves) |*x| x else return;
    if (Sram.memory() != null) {
        if (Sram.load(g.gpa, &s.root, &s.rom)) |sr| {
            s.sram = sr;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => g.setNotice("The game's save couldn't be read ({t}); it won't be saved", .{err}),
        }
    } else log.info("saves: the core has no SRAM", .{});
    s.writer.start() catch |err| log.warn("saves: no writer thread ({t}); writing on the loop", .{err});
    if (States.init(g.gpa, &s.root, &s.rom, &s.writer)) |st| {
        s.states = st;
        if (!States.supported()) log.info("saves: the core doesn't support save states", .{});
    } else |err| log.warn("saves: no save states: the ROM couldn't be hashed ({t})", .{err});
    if (s.sram != null and s.interval_ns > 0) s.next_check = now + s.interval_ns;
}

/// Waits for pending writes, then closes everything saving holds.
fn closeSaves(g: *Game) void {
    const s = if (g.saves) |*x| x else return;
    s.writer.deinit();
    if (s.sram) |*sr| sr.deinit();
    if (s.states) |*st| st.deinit();
    s.root.close();
    g.saves = null;
}

/// Queues a write of SRAM if it changed since the last one.
fn writeSram(g: *Game) void {
    const s = if (g.saves) |*x| x else return;
    const sr = if (s.sram) |*x| x else return;
    _ = sr.writeIfChanged(&s.writer) catch |err| {
        log.warn("saves: could not queue the SRAM write: {t}", .{err});
        g.setNotice("Couldn't save SRAM ({t})", .{err});
    };
}

/// Takes in the writer's results, and checks SRAM when it is due.
fn tickSaves(g: *Game, now: i96) void {
    const s = if (g.saves) |*x| x else return;
    while (s.writer.poll()) |r| {
        if (s.sram) |*sr| sr.onResult(&r);
        // The writer logged failures.
        switch (Sram.Tag.of(r.tag).kind) {
            .state => if (s.states) |*st| {
                var nb: States.Notice = undefined;
                if (st.onResult(&r, &nb)) |n| g.setNotice("{s}", .{n});
            },
            .sram => if (r.err) |err| g.setNotice("Couldn't save SRAM ({t}); retrying", .{err}),
            .sram_bak => if (r.err) |err| g.setNotice("Couldn't keep the old SRAM as .srm.bak ({t})", .{err}),
            _ => if (r.err) |err| g.setNotice("Couldn't write {s} ({t})", .{ r.path(), err }),
        }
    }
    const due = s.next_check orelse return;
    if (now < due) return;
    g.writeSram();
    s.next_check = now + s.interval_ns;
}

/// Whether quitting writes a resume state: `saves.resume` is on, saving is
/// on, and the core can save states. Then quitting needs no confirmation.
pub fn quitResumes(g: *const Game) bool {
    const s = g.saves orelse return false;
    return s.@"resume" and s.states != null and States.supported();
}

/// Queues the resume state's write, when quitting resumes (`quitResumes`).
/// Every graceful exit or unload calls it before `stop`, which then writes
/// SRAM and waits for both; an exit on an error doesn't.
pub fn writeResume(g: *Game) void {
    if (!g.quitResumes()) return;
    g.saves.?.states.?.save(.@"resume") catch |err| {
        var nb: States.Notice = undefined;
        log.warn("saves: no resume state: {s}", .{States.saveFailedText(&nb, .@"resume", err)});
    };
}

/// Loads the resume state, if there is one and `quitResumes`. One that
/// fails its checks is left as it is (the next quit replaces it), with a
/// notice, and the game starts fresh.
fn loadResume(g: *Game) void {
    if (!g.quitResumes()) return;
    var nb: States.Notice = undefined;
    var l = g.saves.?.states.?.load(.@"resume") catch |err| switch (err) {
        // Logged.
        error.Empty => return,
        else => return g.setNotice("{s}; starting fresh", .{States.loadFailedText(&nb, .@"resume", err)}),
    };
    defer l.deinit();
    g.setNotice("{s}", .{States.loadedText(&nb, .@"resume", &l)});
}

/// Loads `--state`'s file in place of the resume state, which is left as
/// it is. Any failure is the start's: `diag` says why.
fn loadStartState(g: *Game, st: StartState, diag: *host.Diagnostic) error{StateLoadFailed}!void {
    const known: ?u64 = if (g.saves) |s| if (s.states) |x| x.rom_hash else null else null;
    const hash = known orelse States.romHash(g.io) catch |err| {
        log.warn("saves: --state: the ROM couldn't be hashed: {t}", .{err});
        diag.set("cannot load the state {s}: the ROM couldn't be read ({t})", .{ st.path, err });
        return error.StateLoadFailed;
    };
    var l = States.loadFile(g.gpa, g.io, std.Io.Dir.cwd(), st.path, hash, "--state") catch |err| {
        diag.set("cannot load the state {s}: {s}", .{ st.path, States.loadFailedReason(err) });
        return error.StateLoadFailed;
    };
    defer l.deinit();
    if (g.quitResumes()) log.info("saves: --state given, so the resume state isn't loaded (it stays until the next quit)", .{});
    var nb: States.Notice = undefined;
    switch (st.arg) {
        .which => |w| g.setNotice("{s}", .{States.loadedText(&nb, w, &l)}),
        .path => g.setNotice("Loaded {s}{s}", .{
            std.fs.path.basename(st.path),
            if (l.version_differs) " (saved by another version of the core)" else "",
        }),
    }
}

/// The game's save states, or null (with a notice) when saving is off.
fn statesOrNotice(g: *Game, verb: []const u8) ?*States {
    if (g.saves) |*s| if (s.states) |*st| return st;
    g.setNotice("Can't {s}: saving is off (see the log)", .{verb});
    return null;
}

/// Saves a state; its notice comes when the writer reports it, or at once
/// on failure.
pub fn saveState(g: *Game, which: layout.Which) void {
    const st = g.statesOrNotice("save") orelse return;
    st.save(which) catch |err| {
        var nb: States.Notice = undefined;
        g.setNotice("{s}", .{States.saveFailedText(&nb, which, err)});
    };
}

/// Loads a state, with a notice either way. A paused game shows it: one
/// frame runs to draw it (its audio dropped), then the state is loaded
/// again, so the next step or resume starts from the saved frame.
pub fn loadState(g: *Game, which: layout.Which) void {
    const st = g.statesOrNotice("load") orelse return;
    var nb: States.Notice = undefined;
    var l = st.load(which) catch |err| {
        g.setNotice("{s}", .{States.loadFailedText(&nb, which, err)});
        return;
    };
    defer l.deinit();
    if (g.engine.paused()) {
        g.engine.preview() catch |err| log.warn("saves: could not draw the loaded state: {t}", .{err});
        l.reapply() catch |err| {
            g.setNotice("{s}", .{States.loadFailedText(&nb, which, err)});
            return;
        };
    }
    g.viewer.statusChanged();
    g.setNotice("{s}", .{States.loadedText(&nb, which, &l)});
}

fn setNotice(g: *Game, comptime fmt: []const u8, args: anytype) void {
    var w: std.Io.Writer = .fixed(&g.notice_buf);
    // Cut to the buffer if long.
    w.print(fmt, args) catch {};
    g.notice_len = w.buffered().len;
    g.notice_pending = true;
}

/// The notice set since the last call, if any.
fn takeNotice(g: *Game) ?[]const u8 {
    if (!g.notice_pending) return null;
    g.notice_pending = false;
    return g.notice_buf[0..g.notice_len];
}

/// Shows `text` in `modes`, after the notice already showing unless that
/// one is ours (it replaces it), so a startup notice isn't lost.
fn showNotice(g: *Game, modes: *Modes, text: []const u8, now: i96) void {
    var w: std.Io.Writer = .fixed(&g.shown_buf);
    if (modes.notice) |old| {
        const ours = @intFromPtr(old.text.ptr) >= @intFromPtr(&g.shown_buf) and
            @intFromPtr(old.text.ptr) < @intFromPtr(&g.shown_buf) + g.shown_buf.len;
        if (!ours) w.print("{s}; ", .{old.text}) catch {};
    }
    // Cut to the buffer if long.
    w.writeAll(text) catch {};
    modes.showNotice(w.buffered(), now);
}

/// Opens the default output device at the loaded core's sample rate and
/// attaches it to the engine at `cfg`'s volume, unless `cfg.audio` is false.
/// Without a device the game runs silently on the wall clock; `no_audio`
/// says why.
fn openAudio(g: *Game, cfg: Config, now: i96) error{OutOfMemory}!void {
    g.audio = null;
    // Set on every path out, OutOfMemory included, before the defer reads it.
    g.no_audio = .none;
    g.no_audio_text = "";
    defer if (g.audio == null) {
        // Cut to the buffer if long; it is only for the menu.
        var w: std.Io.Writer = .fixed(&g.no_audio_buf);
        g.no_audio.format(&w) catch {};
        g.no_audio_text = w.buffered();
    };
    if (!cfg.audio) {
        g.no_audio = .off;
        log.info("audio: off (--no-audio)", .{});
        return;
    }
    var why: Output.Reason = undefined;
    const o = Output.open(g.gpa, host.avInfo().timing.sample_rate, &why) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoAudio => {
            g.no_audio = .{ .failed = why };
            log.warn("audio: none: {f}; playing silently with wall-clock pacing", .{why});
            return;
        },
    };
    o.volume_step = cfg.volume_step;
    o.setVolume(cfg.volume);
    o.muted.store(cfg.muted, .monotonic);
    log.info("audio: volume {d} %{s}, step {d}", .{ o.volumePercent(), if (cfg.muted) " (muted)" else "", o.volume_step });
    g.audio = o;
    g.no_audio = .none;
    g.engine.setAudio(o, now);
}

/// Fades out and closes the device, if there is one.
fn closeAudio(g: *Game) void {
    const o = g.audio orelse return;
    g.engine.setAudio(null, g.clock().now());
    o.close(g.gpa, g.io);
    g.audio = null;
}

pub fn clock(g: *Game) Engine.Clock {
    return .{ .ctx = &g.io, .nowFn = awakeNow };
}

/// One iteration's work: takes in finished save writes and checks SRAM
/// when due, runs the frames due, drains the core's stdio, and presents and
/// redraws the boxes and status line as due. A notice goes to `modes`. On
/// failure `diag` says why.
pub fn tick(g: *Game, now_in: i96, modes: *Modes, diag: *host.Diagnostic) !void {
    if (g.explorerOpen()) return g.tickExplorer(now_in, modes, diag);
    if (g.ex.repaint) {
        g.ex.repaint = false;
        // A full repaint over the panel, at the window's size now.
        g.resumeView(g.window) catch |err| {
            diag.set("drawing failed: {t}", .{err});
            return err;
        };
    }
    var now = now_in;
    g.tickSaves(now);
    if (g.takeNotice()) |n| g.showNotice(modes, n, now);
    const view = modes.view();
    _ = try g.engine.tick(now, engineBudget(now, g.viewer.next_present_ns, g.viewer.present_cost_ns));
    if (g.drain) |d| d.drain(stdio.LogSink{});

    now = g.clock().now();
    g.viewer.update(.{
        .frame = Renderer.frameFrom(g.engine.frame()),
        .seq = g.engine.frameSeq(),
        .aspect = if (g.engine.aspect()) |a| @floatCast(a) else null,
        .on_schedule = g.engine.onSchedule(),
        .status = g.status(now),
        .view = view,
        .game = g.label,
        .audio = g.audioStatus(),
        .slots = &g.slot_times,
    }, g.engine.stats(), now) catch |err| {
        diag.set("drawing failed: {t}", .{err});
        return err;
    };

    if (now >= g.next_log) {
        var buf: [stats_line.max_len]u8 = undefined;
        log.info("stats: {s}", .{stats_line.format(&buf, g.status(now), stats_line.max_len)});
        g.next_log = Viewer.nextPresent(g.next_log, now, ns_per_s);
    }
}

/// When the game next needs a tick: a frame, a present, the status line or
/// the stats log. Unthrottled and running, frames are always due.
pub fn deadline(g: *const Game, now: i96) ?i96 {
    if (g.explorerOpen()) return g.explorerDeadline(now);
    if (g.ex.repaint) return now;
    var d: ?i96 = if (g.engine.speed() == .max and !g.engine.paused()) now else g.engine.nextDeadline(now);
    d = earliest(d, g.viewer.nextDeadline(g.engine.frameSeq(), now));
    if (g.saves) |s| d = earliest(d, s.next_check);
    if (g.notice_pending) d = now;
    return earliest(d, g.next_log);
}

/// The window changed size. On failure `diag` says why.
pub fn resize(g: *Game, ws: ?caps.WinSize, diag: *host.Diagnostic) !void {
    if (ws) |s| g.window = s;
    if (g.explorerOpen()) {
        g.ex.view.frame.resize(g.window.cols, g.window.rows);
        g.ex.backdrop_stale = true;
        g.ex.dirty = true;
        return;
    }
    g.viewer.resize(ws, g.engine.stats()) catch |err| {
        diag.set("redrawing after a resize failed: {t}", .{err});
        return err;
    };
}

/// Removes the image and clears the screen, for the browser to draw over.
pub fn @"suspend"(g: *Game) !void {
    try g.viewer.resize(null, g.engine.stats());
}

/// Clears the screen and draws the paused game, dimmed, around `area`,
/// the browser's panel (see `Viewer.backdrop`), in `ws`.
pub fn backdrop(g: *Game, area: Renderer.Rect, ws: ?caps.WinSize) !void {
    try g.viewer.backdrop(
        Renderer.frameFrom(g.engine.frame()),
        if (g.engine.aspect()) |a| @floatCast(a) else null,
        area,
        ws,
        g.engine.stats(),
    );
}

/// Shows the game again in `ws`: a full repaint on the next tick.
pub fn resumeView(g: *Game, ws: ?caps.WinSize) !void {
    if (ws) |s| g.window = s;
    try g.viewer.resize(ws, g.engine.stats());
}

/// Routes one key to the explorer while it is open, else to the shared
/// `Modes`, then applies the effects.
pub fn handle(g: *Game, modes: *Modes, in: keys.Input, t: i96, fx: *Modes.Effects) Outcome {
    if (g.explorerOpen()) return g.explorerKey(modes, in, t, fx);
    modes.handle(in, t, g.engine.paused(), fx);
    return g.applyEffects(fx, t);
}

/// Carries out `Modes`' effects, then clears them.
pub fn applyEffects(g: *Game, fx: *Modes.Effects, t: i96) Outcome {
    defer fx.clear();
    var out: Outcome = .{};
    for (fx.slice()) |e| switch (e) {
        .engine => |cmd| {
            // The game's save as it was, before the console resets.
            if (cmd == .reset) g.writeSram();
            g.engine.apply(cmd, t);
            if (cmd != .set_input) g.viewer.statusChanged();
        },
        // The viewer compares the layers itself; this refreshes the status
        // line at once too.
        .layers_changed => g.viewer.statusChanged(),
        .toggle_stats => g.viewer.toggleStats(),
        .force_present => g.viewer.forcePresent(),
        .audio => |cmd| if (g.audio) |o| {
            switch (cmd) {
                .toggle_mute => log.info("audio: {s}", .{if (o.toggleMute()) "muted" else "unmuted"}),
                .volume_up, .volume_down => {
                    const unmuted = if (cmd == .volume_up) o.volumeUp() else o.volumeDown();
                    log.info("audio: {s}volume {d} %", .{ if (unmuted) "unmuted, " else "", o.volumePercent() });
                },
            }
            g.viewer.statusChanged();
            out.audio_changed = true;
        },
        // Never on Windows: the console path always has releases.
        .recheck_keyboard => if (builtin.os.tag != .windows) out.merge(.{ .recheck_keyboard = true }),
        .state => |cmd| g.applyState(cmd),
        .quit => out.quit = true,
        .open_browser => out.open_browser = true,
        .close_game => out.close_game = true,
        .open_controls => out.open_controls = true,
    };
    return out;
}

fn applyState(g: *Game, cmd: Modes.StateCmd) void {
    switch (cmd) {
        .save_slot => |n| g.saveState(.{ .slot = n }),
        .load_slot => |n| g.loadState(.{ .slot = n }),
        .quick_save => g.saveState(.quick),
        .quick_load => g.loadState(.quick),
        .read_slots => g.readSlots(),
        .open_explorer => |mode| g.openExplorer(mode, g.clock().now()),
    }
    g.viewer.statusChanged();
}

// ---- The named-state explorer ---------------------------------------------

pub fn explorerOpen(g: *const Game) bool {
    return g.ex.x.is_open;
}

/// Opens the explorer over this game (a notice instead when there are no
/// save states to name). A running game is paused and every port let go of.
fn openExplorer(g: *Game, mode: common.StateDir, t: i96) void {
    const verb = switch (mode) {
        .save => "save",
        .load => "load",
    };
    const st = g.statesOrNotice(verb) orelse return;
    if (!States.supported()) return g.setNotice("Can't {s}: this core doesn't support save states", .{verb});
    const listing = st.listNamed(g.gpa) catch return g.setNotice("Can't open the named states: out of memory", .{});
    const e = &g.ex;
    e.was_running = !g.engine.paused();
    if (e.was_running) g.engine.apply(.pause, t);
    for (0..host.max_ports) |port| g.engine.apply(.{ .set_input = .{ .port = @intCast(port), .buttons = @splat(false) } }, t);
    e.view.frame.resize(g.window.cols, g.window.rows);
    e.backdrop_stale = true;
    e.dirty = true;
    e.repaint = false;
    e.fx.clear();
    e.x.open(mode, listing, .{ .ctx = g, .func = namedExists }, &e.fx) catch {
        // It holds the listing; it frees it on the next open or `stop`.
        e.x.is_open = false;
        g.closeExplorer(t);
        return g.setNotice("Can't open the named states: out of memory", .{});
    };
    log.info("saves: {t} explorer opened{s}", .{ mode, if (e.was_running) ": game paused" else "" });
}

fn namedExists(ctx: *anyopaque, name: []const u8) bool {
    const g: *Game = @ptrCast(@alignCast(ctx));
    return g.saves.?.states.?.namedExists(name);
}

/// One input to the open explorer, then its effects.
fn explorerKey(g: *Game, modes: *Modes, in: keys.Input, t: i96, fx: *Modes.Effects) Outcome {
    const e = &g.ex;
    e.fx.clear();
    e.x.handle(in, &e.fx) catch {
        log.warn("saves: explorer: out of memory", .{});
        e.dirty = true;
    };
    var out: Outcome = .{};
    // By index: a delete's new listing adds a redraw. The names slice the
    // explorer's memory, valid until it is next called.
    var i: usize = 0;
    while (i < e.fx.len) : (i += 1) switch (e.fx.buf[i]) {
        .redraw => e.dirty = true,
        .save => |name| g.saveState(.{ .named = name }),
        .load => |name| g.loadState(.{ .named = name }),
        .delete => |name| g.deleteNamed(name),
        .closed => g.closeExplorer(t),
        // Ctrl-C (closed already) for the quit prompt, or a quick key from
        // the list (still open: the game behind it may have changed).
        .handoff => |k| {
            modes.handle(.{ .key = k }, t, g.engine.paused(), fx);
            out.merge(g.applyEffects(fx, t));
            if (g.explorerOpen()) {
                e.backdrop_stale = true;
                e.dirty = true;
            }
        },
    };
    return out;
}

/// Deletes a named state, then gives the explorer the new listing, with
/// the result on its prompt line.
fn deleteNamed(g: *Game, name: []const u8) void {
    const st = &g.saves.?.states.?;
    var mb: States.Notice = undefined;
    var w: std.Io.Writer = .fixed(&mb);
    // `name` is the listing's, freed by `setListing`: the message first.
    if (st.deleteNamed(name)) {
        w.print("Deleted '{s}'", .{name}) catch {};
    } else |err| switch (err) {
        error.Empty => w.print("'{s}' was already gone", .{name}) catch {},
        else => w.print("Couldn't delete '{s}' ({t})", .{ name, err }) catch {},
    }
    const listing = st.listNamed(g.gpa) catch {
        log.warn("saves: explorer: out of memory", .{});
        return g.ex.x.setMessage(w.buffered(), &g.ex.fx);
    };
    g.ex.x.setListing(listing, &g.ex.fx) catch log.warn("saves: explorer: out of memory", .{});
    g.ex.x.setMessage(w.buffered(), &g.ex.fx);
}

/// The explorer closed: the game runs again if it was running, and is
/// repainted at the next tick.
fn closeExplorer(g: *Game, t: i96) void {
    const e = &g.ex;
    if (e.was_running) g.engine.apply(.@"resume", t);
    log.info("saves: explorer closed{s}", .{if (e.was_running) ", game running" else ""});
    e.was_running = false;
    e.dirty = false;
    e.repaint = true;
    g.viewer.statusChanged();
}

/// A tick while the explorer is open: the writer's results (their notices
/// show on its status line), then a redraw if anything changed, over the
/// dimmed still frame.
fn tickExplorer(g: *Game, now: i96, modes: *Modes, diag: *host.Diagnostic) !void {
    const e = &g.ex;
    g.tickSaves(now);
    if (g.takeNotice()) |n| {
        g.showNotice(modes, n, now);
        e.dirty = true;
    }
    const v = modes.view();
    if (v.flag != e.view.frame.flag or !std.meta.eql(v.notice, e.view.notice)) e.dirty = true;
    e.view.frame.flag = v.flag;
    e.view.notice = v.notice;
    if (!e.dirty) return;
    e.dirty = false;
    g.drawExplorer() catch |err| {
        diag.set("drawing failed: {t}", .{err});
        return err;
    };
}

fn drawExplorer(g: *Game) !void {
    const e = &g.ex;
    const rect = panel.panelFor(g.window.cols, g.window.rows);
    if (e.backdrop_stale or !std.meta.eql(rect, e.view.frame.panel)) {
        if (rect) |p| try g.backdrop(p, g.window) else try g.@"suspend"();
    }
    e.backdrop_stale = false;
    e.view.frame.panel = rect;
    e.out.clearRetainingCapacity();
    try e.view.draw(&e.out.writer, &e.x);
    try g.output.writeFn(g.output.ctx, e.out.written());
}

/// While the explorer is open: a redraw or a notice due, the autosave
/// check, and the writer's results (polled while it has work).
fn explorerDeadline(g: *const Game, now: i96) ?i96 {
    if (g.ex.dirty or g.notice_pending) return now;
    const s = if (g.saves) |*x| x else return null;
    // The writer's mutex is the only thing changed.
    if (@constCast(&s.writer).pending()) return earliest(s.next_check, now + writer_poll_ns);
    return s.next_check;
}

const writer_poll_ns: i96 = 20 * std.time.ns_per_ms;

/// Reads the slots' times for a state menu (all empty when saving is off).
fn readSlots(g: *Game) void {
    g.slot_times = @splat(.empty);
    const s = if (g.saves) |*x| x else return;
    const st = if (s.states) |*x| x else return;
    g.slot_times = st.slotTimes();
}

/// The level to remember, or null without an audio output (nothing to
/// change).
pub fn audioLevel(g: *const Game) ?state.Audio {
    const o = g.audio orelse return null;
    return .{ .volume_pct = o.volumePercent(), .muted = o.isMuted() };
}

/// For the audio menu and the status line.
pub fn audioStatus(g: *const Game) Viewer.AudioStatus {
    const o = g.audio orelse return .{ .none = g.no_audio_text };
    if (o.lost.load(.acquire)) return .{ .none = "the audio device stopped" };
    return .{ .on = .{ .volume = o.volumePercent(), .muted = o.isMuted() } };
}

/// The exit summary's audio line: `audio: 48000 Hz, 0 underruns, 0
/// overruns`, or why there was none.
pub fn audioSummary(g: *const Game, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (g.audio) |o| return writeAudioSummary(w, .{ .on = .{
        .rate = o.rate,
        .underruns = o.underruns.load(.monotonic),
        .overruns = o.overruns.load(.monotonic),
    } });
    try writeAudioSummary(w, .{ .off = g.no_audio });
}

const AudioSummary = union(enum) {
    on: struct { rate: u32, underruns: u64, overruns: u64 },
    off: NoAudio,
};

fn writeAudioSummary(w: *std.Io.Writer, a: AudioSummary) std.Io.Writer.Error!void {
    switch (a) {
        .on => |s| try w.print("audio: {d} Hz, {d} underruns, {d} overruns\n", .{ s.rate, s.underruns, s.overruns }),
        .off => |n| try w.print("audio: none ({f})\n", .{n}),
    }
}

pub fn status(g: *Game, now: i96) stats_line.State {
    return .{
        .rates = g.engine.stats().rates(now),
        .speed = g.engine.speed(),
        .paused = g.engine.paused(),
        .rebases = g.engine.stats().rebases,
        .audio = if (g.audio) |o| .{
            .fill_ms = @intCast(@min(o.fillNs() / std.time.ns_per_ms, std.math.maxInt(u32))),
            .underruns = o.underruns.load(.monotonic),
            .overruns = o.overruns.load(.monotonic),
        } else null,
    };
}

/// Bounds for `engineBudget`: at least `min_budget_ns`, so an overdue
/// present doesn't shrink ticks to nothing, and at most `max_budget_ns`, so
/// keys stay responsive when the present period is long (e.g.
/// `--present-fps 0.2`) or presents are very slow.
const min_budget_ns: i96 = 1 * std.time.ns_per_ms;
const max_budget_ns: i96 = 20 * std.time.ns_per_ms;

/// The engine's time for one tick. It ends at the next present deadline, so
/// presents stay on time when frames are always due (unthrottled, or a high
/// speed). It is never shorter than the last present took (up to
/// `max_budget_ns`): when presents cost more than the present period (a
/// large frame, zlib, a slow terminal, a Debug build), every present is
/// overdue, and without that floor the engine got 1 ms per loop, so
/// unthrottled play fell to about one frame per present, below 1×. With it,
/// emulation gets at least half of each loop while a present takes up to
/// `max_budget_ns`.
pub fn engineBudget(now: i96, next_present_ns: i96, present_cost_ns: i96) u64 {
    const until_present = std.math.clamp(next_present_ns - now, min_budget_ns, max_budget_ns);
    return @intCast(@max(until_present, @min(present_cost_ns, max_budget_ns)));
}

pub fn earliest(a: ?i96, b: ?i96) ?i96 {
    const x = a orelse return b;
    const y = b orelse return x;
    return @min(x, y);
}

fn awakeNow(ctx: ?*anyopaque) i96 {
    const io: *const std.Io = @ptrCast(@alignCast(ctx.?));
    return std.Io.Clock.awake.now(io.*).nanoseconds;
}

fn writeTerminal(_: ?*anyopaque, bytes: []const u8) error{WriteFailed}!void {
    return session.writeOut(bytes);
}

const SpeedFmt = struct {
    s: Engine.Speed,

    pub fn format(f: SpeedFmt, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (f.s) {
            .max => try w.writeAll("max"),
            .x => |x| try w.print("{d}x", .{x}),
        }
    }
};

test "the exit summary's audio line" {
    var buf: [128]u8 = undefined;
    const cases = [_]struct { AudioSummary, []const u8 }{
        .{ .{ .on = .{ .rate = 48000, .underruns = 0, .overruns = 2 } }, "audio: 48000 Hz, 0 underruns, 2 overruns\n" },
        .{ .{ .off = .off }, "audio: none (turned off with --no-audio)\n" },
        .{ .{ .off = .{ .failed = .{ .bad_rate = 0 } } }, "audio: none (the core's sample rate (0) isn't usable)\n" },
    };
    for (cases) |c| {
        var w: std.Io.Writer = .fixed(&buf);
        try writeAudioSummary(&w, c[0]);
        try std.testing.expectEqualStrings(c[1], w.buffered());
    }
}

test "engine budget: up to the next present, never less than the last present took" {
    const ms = std.time.ns_per_ms;
    // Cheap presents: time left until the next one, within the bounds.
    try std.testing.expectEqual(10 * ms, engineBudget(0, 10 * ms, 2 * ms));
    try std.testing.expectEqual(1 * ms, engineBudget(50 * ms, 10 * ms, 0)); // overdue
    try std.testing.expectEqual(20 * ms, engineBudget(0, 5000 * ms, 2 * ms)); // long period
    // Slow presents: at least as long as the last one took...
    try std.testing.expectEqual(16 * ms, engineBudget(50 * ms, 10 * ms, 16 * ms));
    try std.testing.expectEqual(16 * ms, engineBudget(0, 10 * ms, 16 * ms));
    // ...but never past the upper bound.
    try std.testing.expectEqual(20 * ms, engineBudget(50 * ms, 10 * ms, 80 * ms));
}

// ---- Saving, in process (test core, a temporary save directory) --------

const lr = @import("libretro");
const testing = std.testing;

/// A `Game` on the test core with saving in a temporary directory, drawing
/// nowhere and silent.
const SaveHarness = struct {
    tmp: testing.TmpDir,
    dir: [:0]u8,
    g: Game = undefined,
    modes: Modes,
    started: bool = false,

    fn init(h: *SaveHarness) !void {
        h.* = .{ .tmp = testing.tmpDir(.{}), .dir = undefined, .modes = .init(.{ .path = .kitty }) };
        h.dir = try h.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    }

    fn deinit(h: *SaveHarness) void {
        if (h.started) h.g.stop();
        testing.allocator.free(h.dir);
        h.tmp.cleanup();
    }

    fn start(h: *SaveHarness, o: struct {
        paused: bool = true,
        dir: ?[]const u8 = null,
        options: []const env.Override = &.{},
        @"resume": bool = true,
        state: ?StartState = null,
        diag: ?*host.Diagnostic = null,
    }) !void {
        const opts = @import("test_options");
        var own_diag: host.Diagnostic = .{};
        const diag = o.diag orelse &own_diag;
        try h.g.start(testing.allocator, testing.io, .{
            .core_path = opts.test_core_path,
            .rom_path = opts.testcore_rom,
            .options = o.options,
            .paused = o.paused,
            .audio = false,
            .choice = .{ .backend = .ascii, .ascii_color = .none, .cell_px = .{ .w = 10, .h = 20 } },
            .window = .{ .cols = 40, .rows = 12, .px_w = 0, .px_h = 0 },
            .saves = .{ .dir = o.dir orelse h.dir, .system = .other, .@"resume" = o.@"resume" },
            .output = .{ .writeFn = discard },
            .state = o.state,
        }, diag);
        h.started = true;
        // The first iteration: a paused start's step runs.
        try h.tick();
    }

    fn stop(h: *SaveHarness) void {
        h.g.stop();
        h.started = false;
    }

    fn tick(h: *SaveHarness) !void {
        var diag: host.Diagnostic = .{};
        try h.g.tick(h.g.clock().now(), &h.modes, &diag);
    }

    /// Makes the autosave check due, ticks, waits for the writes and takes
    /// their results in. Returns how many SRAM writes were queued.
    fn autosave(h: *SaveHarness) !u24 {
        const s = &h.g.saves.?;
        const before = s.sram.?.seq;
        s.next_check = 0;
        try h.tick();
        s.writer.drain();
        try h.tick();
        return s.sram.?.seq -% before;
    }

    fn sram(h: *SaveHarness, name: []const u8) ![]u8 {
        var pb: layout.PathBuf = undefined;
        return h.tmp.dir.readFileAlloc(testing.io, layout.join(&pb, "saves/other", name), testing.allocator, .limited(1 << 20));
    }

    fn writeSramFile(h: *SaveHarness, counter: u32) ![8192]u8 {
        var bytes: [8192]u8 = @splat(0);
        std.mem.writeInt(u32, bytes[0..4], counter, .little);
        try h.tmp.dir.createDirPath(testing.io, "saves/other");
        try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "saves/other/testcore.srm", .data = &bytes });
        return bytes;
    }

    fn discard(_: ?*anyopaque, _: []const u8) error{WriteFailed}!void {}
};

fn counterOf(bytes: []const u8) u32 {
    return std.mem.readInt(u32, bytes[0..4], .little);
}

fn liveCounter() u32 {
    return counterOf(host.memory(lr.RETRO_MEMORY_SAVE_RAM).?);
}

test "SRAM is loaded before the first frame, --paused's included" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    _ = try h.writeSramFile(500);
    try h.start(.{});
    // The test core's frame counter picks up from SRAM: one step ran.
    try testing.expectEqual(@as(u32, 501), liveCounter());
}

test "autosave writes once per change, never without one, and keeps the old file as .srm.bak" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    const before = try h.writeSramFile(500);
    try h.start(.{});
    // The paused start's step changed SRAM: one write (and the .bak).
    try testing.expectEqual(@as(u24, 1), try h.autosave());
    // Paused: no change, no write.
    try testing.expectEqual(@as(u24, 0), try h.autosave());
    const got = try h.sram("testcore.srm");
    defer testing.allocator.free(got);
    try testing.expectEqual(@as(u32, 501), counterOf(got));
    const bak = try h.sram("testcore.srm.bak");
    defer testing.allocator.free(bak);
    try testing.expectEqualSlices(u8, &before, bak);
    try testing.expect(h.modes.view().notice == null);
}

test "reset and stop write SRAM; stop waits for the write" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{});
    var fx: Modes.Effects = .{};
    fx.push(.{ .engine = .reset });
    const seq = h.g.saves.?.sram.?.seq;
    _ = h.g.applyEffects(&fx, h.g.clock().now());
    try testing.expectEqual(seq +% 1, h.g.saves.?.sram.?.seq);
    // Two frames after the reset, then unload.
    h.g.engine.apply(.step, h.g.clock().now());
    try h.tick();
    h.g.engine.apply(.step, h.g.clock().now());
    try h.tick();
    const live = liveCounter();
    h.stop();
    const got = try h.sram("testcore.srm");
    defer testing.allocator.free(got);
    try testing.expectEqual(live, counterOf(got));
}

test "an unusable save directory turns saving off with a notice; the game runs" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    const prev = testing.log_level;
    testing.log_level = .err; // the warning is expected
    defer testing.log_level = prev;
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "" });
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const bad = try std.fmt.bufPrint(&pb, "{s}{c}file{c}saves", .{ h.dir, std.fs.path.sep, std.fs.path.sep });
    try h.start(.{ .dir = bad });
    try testing.expect(h.g.saves == null);
    try h.tick();
    try testing.expectStringStartsWith(h.modes.view().notice.?, "Saving is off");
    try testing.expectEqual(@as(u32, 1), liveCounter());
}

test "a failed SRAM write shows a notice and is retried at the next check" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    const prev = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = prev;
    try h.start(.{});
    // A file where the directory was: the write fails.
    try h.tmp.dir.deleteTree(testing.io, "saves/other");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "saves/other", .data = "" });
    try testing.expectEqual(@as(u24, 1), try h.autosave());
    try testing.expectStringStartsWith(h.modes.view().notice.?, "Couldn't save SRAM");
    try h.tmp.dir.deleteFile(testing.io, "saves/other");
    // Paused, so SRAM is as it was: written only because the last one failed.
    try testing.expectEqual(@as(u24, 1), try h.autosave());
    const got = try h.sram("testcore.srm");
    defer testing.allocator.free(got);
    try testing.expectEqual(@as(u32, 1), counterOf(got));
}

test "a core without SRAM writes nothing" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .options = &.{.{ .key = "temui_test_sram", .value = "off" }} });
    try testing.expect(h.g.saves.?.sram == null);
    try testing.expectEqual(@as(?i96, null), h.g.saves.?.next_check);
    h.stop();
    try testing.expectError(error.FileNotFound, h.tmp.dir.statFile(testing.io, "saves/other/testcore.srm", .{}));
}

test "a notice is shown after one already showing, and replaces our own" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{});
    h.modes.showNotice("config.lua: unknown key x", 0);
    h.g.setNotice("first", .{});
    try h.tick();
    try testing.expectEqualStrings("config.lua: unknown key x; first", h.modes.view().notice.?);
    h.g.setNotice("second", .{});
    try h.tick();
    try testing.expectEqualStrings("second", h.modes.view().notice.?);
}

/// Waits for the writer's results and ticks them into notices.
fn settleSaves(h: *SaveHarness) !void {
    h.g.saves.?.writer.drain();
    try h.tick();
}

test "a state saved and loaded through the game, with its notices" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{});
    h.g.saveState(.{ .slot = 3 });
    try settleSaves(&h);
    try testing.expectEqualStrings("Saved slot 3", h.modes.view().notice.?);
    const saved = liveCounter();
    h.g.engine.apply(.step, h.g.clock().now());
    try h.tick();
    h.g.loadState(.{ .slot = 4 });
    try h.tick();
    try testing.expectEqualStrings("slot 4 is empty", h.modes.view().notice.?);
    h.g.loadState(.{ .slot = 3 });
    try h.tick();
    try testing.expectEqualStrings("Loaded slot 3", h.modes.view().notice.?);
    try testing.expectEqual(saved, liveCounter());
}

test "a load while paused shows the state and leaves it exact" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{});
    h.g.saveState(.quick);
    const saved = liveCounter();
    for (0..3) |_| {
        h.g.engine.apply(.step, h.g.clock().now());
        try h.tick();
    }
    const seq = h.g.engine.frameSeq();
    h.g.loadState(.quick);
    // One frame ran to draw it, then the state was loaded again.
    try testing.expectEqual(seq + 1, h.g.engine.frameSeq());
    try testing.expectEqual(saved, liveCounter());
    h.g.engine.apply(.step, h.g.clock().now());
    try h.tick();
    try testing.expectEqual(saved + 1, liveCounter());
}

test "a core without save states, and saving off, say so" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .options = &.{.{ .key = "temui_test_serialize", .value = "off" }} });
    h.g.saveState(.quick);
    try h.tick();
    try testing.expectEqualStrings("Can't save: this core doesn't support save states", h.modes.view().notice.?);
    h.g.loadState(.quick);
    try h.tick();
    try testing.expectEqualStrings("Can't load: this core doesn't support save states", h.modes.view().notice.?);
    h.stop();

    const prev = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = prev;
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "" });
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    try h.start(.{ .dir = try std.fmt.bufPrint(&pb, "{s}{c}file", .{ h.dir, std.fs.path.sep }) });
    h.g.saveState(.quick);
    try h.tick();
    try testing.expectStringEndsWith(h.modes.view().notice.?, "Can't save: saving is off (see the log)");
}

/// Feeds a key press through `Modes` to the game.
fn pressKey(h: *SaveHarness, e: keys.Event) void {
    var fx: Modes.Effects = .{};
    _ = h.g.handle(&h.modes, .{ .key = e }, h.g.clock().now(), &fx);
}

test "Space s 3 then Space l 3 restores; the menus show the slot's time" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{});
    pressKey(&h, keys.Event.char(' '));
    pressKey(&h, keys.Event.char('s'));
    try testing.expect(h.g.slot_times[2] == .empty);
    pressKey(&h, keys.Event.char('3'));
    try testing.expect(h.modes.view().menu == null);
    try settleSaves(&h);
    try testing.expectEqualStrings("Saved slot 3", h.modes.view().notice.?);
    const saved = liveCounter();
    h.g.engine.apply(.step, h.g.clock().now());
    try h.tick();
    try testing.expect(liveCounter() != saved);
    pressKey(&h, keys.Event.char(' '));
    pressKey(&h, keys.Event.char('l'));
    try testing.expect(h.g.slot_times[2] == .saved and h.g.slot_times[3] == .empty);
    pressKey(&h, keys.Event.char('3'));
    try h.tick();
    try testing.expectEqualStrings("Loaded slot 3", h.modes.view().notice.?);
    try testing.expectEqual(saved, liveCounter());
    // An empty slot.
    pressKey(&h, keys.Event.char(' '));
    pressKey(&h, keys.Event.char('l'));
    pressKey(&h, keys.Event.char('4'));
    try h.tick();
    try testing.expectEqualStrings("slot 4 is empty", h.modes.view().notice.?);
}

test "quick keys through the game: no quick save, then Quick saved and Quick loaded" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{});
    const ctrl_s: keys.Event = .{ .key = .{ .char = 's' }, .mods = .{ .ctrl = true } };
    const ctrl_l: keys.Event = .{ .key = .{ .char = 'l' }, .mods = .{ .ctrl = true } };
    pressKey(&h, ctrl_l);
    try h.tick();
    try testing.expectEqualStrings("no quick save", h.modes.view().notice.?);
    pressKey(&h, ctrl_s);
    try settleSaves(&h);
    try testing.expectEqualStrings("Quick saved", h.modes.view().notice.?);
    const saved = liveCounter();
    h.g.engine.apply(.step, h.g.clock().now());
    try h.tick();
    pressKey(&h, ctrl_l);
    try h.tick();
    try testing.expectEqualStrings("Quick loaded", h.modes.view().notice.?);
    try testing.expectEqual(saved, liveCounter());
}

/// Types `s` into the game through `Modes` (the explorer while it is open).
fn typeKeys(h: *SaveHarness, s: []const u8) void {
    for (s) |c| pressKey(h, keys.Event.char(c));
}

test "the explorer from game mode: opening pauses the game, a name saves that frame, closing resumes" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .paused = false });
    try testing.expectEqual(common.Mode.game, h.modes.view().mode);
    try testing.expect(!h.g.engine.paused());

    typeKeys(&h, " se");
    try testing.expect(h.g.explorerOpen() and h.g.engine.paused());
    try testing.expectEqual(common.StateDir.save, h.g.ex.x.mode);
    // Paused: the frame doesn't move while it is open, and it draws.
    try h.tick();
    const saved = liveCounter();
    try h.tick();
    try testing.expectEqual(saved, liveCounter());
    try testing.expect(h.g.ex.out.written().len > 0);

    typeKeys(&h, "boss");
    pressKey(&h, keys.Event.named(.enter));
    try testing.expect(!h.g.explorerOpen() and !h.g.engine.paused());
    try testing.expectEqual(common.Mode.game, h.modes.view().mode);
    try settleSaves(&h);
    try testing.expectEqualStrings("Saved 'boss'", h.modes.view().notice.?);

    // Move on, then load it from the load explorer.
    h.g.engine.apply(.pause, h.g.clock().now());
    h.g.engine.apply(.step, h.g.clock().now());
    try h.tick();
    try testing.expect(liveCounter() != saved);
    typeKeys(&h, " le");
    try testing.expect(h.g.explorerOpen());
    try testing.expectEqual(@as(usize, 1), h.g.ex.x.entries.len);
    pressKey(&h, keys.Event.named(.enter));
    try testing.expect(!h.g.explorerOpen());
    // It was paused when opened: it stays paused.
    try testing.expect(h.g.engine.paused());
    try h.tick();
    try testing.expectEqualStrings("Loaded 'boss'", h.modes.view().notice.?);
    try testing.expectEqual(saved, liveCounter());
}

test "the explorer from TUI mode stays paused; delete; Ctrl-C reaches the quit prompt" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .paused = false });
    h.g.saveState(.{ .named = "boss" });
    h.g.saveState(.{ .named = "alpha" });
    try settleSaves(&h);
    // The mode key: TUI mode, which pauses.
    pressKey(&h, .{ .key = .{ .char = ']' }, .mods = .{ .ctrl = true } });
    try testing.expectEqual(common.Mode.tui, h.modes.view().mode);
    try testing.expect(h.g.engine.paused());

    typeKeys(&h, " le");
    try testing.expect(h.g.explorerOpen());
    try testing.expectEqual(@as(usize, 2), h.g.ex.x.entries.len);
    // Delete the selected (newest) one: asked, then gone from the listing.
    const first = try testing.allocator.dupe(u8, h.g.ex.x.selected().?.name);
    defer testing.allocator.free(first);
    pressKey(&h, keys.Event.char('d'));
    pressKey(&h, keys.Event.named(.enter));
    try testing.expectEqual(@as(usize, 1), h.g.ex.x.entries.len);
    try testing.expect(!std.mem.eql(u8, first, h.g.ex.x.entries[0].name));
    try testing.expectStringStartsWith(h.g.ex.x.message().?, "Deleted '");

    // Esc closes: back to TUI mode, still paused.
    pressKey(&h, keys.Event.named(.escape));
    try testing.expect(!h.g.explorerOpen() and h.g.engine.paused());
    try testing.expectEqual(common.Mode.tui, h.modes.view().mode);
    try h.tick();

    // Ctrl-C closes it and is handed to `Modes`: the quit prompt.
    typeKeys(&h, " se");
    try testing.expect(h.g.explorerOpen());
    pressKey(&h, .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } });
    try testing.expect(!h.g.explorerOpen());
    try testing.expect(h.modes.view().box != null);
}

test "the quick keys in the explorer's list act on the game; it stays open" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{});
    typeKeys(&h, " le");
    try testing.expect(h.g.explorerOpen());
    pressKey(&h, .{ .key = .{ .char = 's' }, .mods = .{ .ctrl = true } });
    try testing.expect(h.g.explorerOpen());
    try settleSaves(&h);
    try testing.expectEqualStrings("Quick saved", h.modes.view().notice.?);
    try testing.expectEqualStrings("Quick saved", h.g.ex.view.notice.?);
}

test "a core without save states opens no explorer" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .options = &.{.{ .key = "temui_test_serialize", .value = "off" }} });
    typeKeys(&h, " se");
    try testing.expect(!h.g.explorerOpen());
    try h.tick();
    try testing.expectEqualStrings("Can't save: this core doesn't support save states", h.modes.view().notice.?);
}

// ---- Resume (roadmap 25, step 9) ------------------------------------------

const resume_path = "states/other/testcore/resume.state";

fn stepFrames(h: *SaveHarness, n: usize) !void {
    for (0..n) |_| {
        h.g.engine.apply(.step, h.g.clock().now());
        try h.tick();
    }
}

test "a resume state written at quit is loaded at the next start, after SRAM; it stays, and the next one keeps it as .bak" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{});
    try stepFrames(&h, 2);
    const saved = liveCounter();
    try testing.expect(h.g.quitResumes());
    h.g.writeResume();
    // SRAM moves on past the resume point before the unload writes it.
    try stepFrames(&h, 3);
    h.stop();
    _ = try h.tmp.dir.statFile(testing.io, resume_path, .{});

    // SRAM (later), then the resume state (earlier), then `--paused`'s step.
    try h.start(.{});
    try testing.expectEqual(saved + 1, liveCounter());
    try testing.expectEqualStrings("Resumed", h.modes.view().notice.?);
    const first = try h.tmp.dir.readFileAlloc(testing.io, resume_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(first);

    h.g.writeResume();
    h.stop();
    const bak = try h.tmp.dir.readFileAlloc(testing.io, resume_path ++ ".bak", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bak);
    try testing.expectEqualSlices(u8, first, bak);
}

test "a resume state that fails its checks is left as it is; the game starts fresh with a notice" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    const prev = testing.log_level;
    testing.log_level = .err; // the refusal is logged as a warning
    defer testing.log_level = prev;
    try h.tmp.dir.createDirPath(testing.io, "states/other/testcore");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = resume_path, .data = "not a state" });
    try h.start(.{});
    try testing.expectEqual(@as(u32, 1), liveCounter());
    try testing.expectEqualStrings("Can't load the resume state: not a temui save state; starting fresh", h.modes.view().notice.?);
    const got = try h.tmp.dir.readFileAlloc(testing.io, resume_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("not a state", got);
}

test "saves.resume off, or a core without save states: no resume state, and quitting asks" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .@"resume" = false });
    try testing.expect(!h.g.quitResumes());
    h.g.writeResume();
    h.stop();
    try testing.expectError(error.FileNotFound, h.tmp.dir.statFile(testing.io, resume_path, .{}));

    try h.start(.{ .options = &.{.{ .key = "temui_test_serialize", .value = "off" }} });
    try testing.expect(!h.g.quitResumes());
    h.g.writeResume();
    h.stop();
    try testing.expectError(error.FileNotFound, h.tmp.dir.statFile(testing.io, resume_path, .{}));
}

// ---- --state (roadmap 25, step 11) -----------------------------------------

test "--state loads in place of the resume state, which is left as it is" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{});
    try stepFrames(&h, 2);
    const saved = liveCounter();
    h.g.saveState(.{ .slot = 3 });
    try stepFrames(&h, 2);
    h.g.writeResume();
    h.stop();
    const before = try h.tmp.dir.readFileAlloc(testing.io, resume_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(before);

    const file = try std.fs.path.join(testing.allocator, &.{ h.dir, "states/other/testcore/slot3.state" });
    defer testing.allocator.free(file);
    try h.start(.{ .state = .{ .path = file, .arg = .{ .which = .{ .slot = 3 } } } });
    // The state, then `--paused`'s step.
    try testing.expectEqual(saved + 1, liveCounter());
    try testing.expectEqualStrings("Loaded slot 3", h.modes.view().notice.?);
    const after = try h.tmp.dir.readFileAlloc(testing.io, resume_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(after);
    try testing.expectEqualSlices(u8, before, after);
    h.stop();

    // A path names the file in the notice.
    try h.start(.{ .state = .{ .path = file, .arg = .{ .path = file } } });
    try testing.expectEqualStrings("Loaded slot3.state", h.modes.view().notice.?);
}

test "a --state that fails its checks fails the start, and nothing stays loaded" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    const prev = testing.log_level;
    testing.log_level = .err; // the refusal is logged as a warning
    defer testing.log_level = prev;
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.state", .data = "not a state" });
    const file = try std.fs.path.join(testing.allocator, &.{ h.dir, "bad.state" });
    defer testing.allocator.free(file);
    var diag: host.Diagnostic = .{};
    try testing.expectError(error.StateLoadFailed, h.start(.{ .state = .{ .path = file, .arg = .{ .path = file } }, .diag = &diag }));
    try testing.expect(!host.isLoaded());
    try testing.expectStringEndsWith(diag.message(), "bad.state: not a temui save state");
    // A missing file (gone since `main` checked it).
    try h.tmp.dir.deleteFile(testing.io, "bad.state");
    try testing.expectError(error.StateLoadFailed, h.start(.{ .state = .{ .path = file, .arg = .{ .path = file } }, .diag = &diag }));
    try testing.expectStringEndsWith(diag.message(), "bad.state: there is no such file");
}
