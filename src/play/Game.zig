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
//! With `Config.serve` the game is also an instance other programs can find
//! and drive (`control/Instance.zig`), from the end of `start` to `stop`.
//! `beforeWait` and `serve` are its part of a loop's iteration, on either
//! side of the wait, also while something covers the game and it isn't
//! ticked.
//!
//! A `Game` must not move once started: its notices, the saves explorer and
//! the instance point into it.

const std = @import("std");
const time = @import("../time.zig");
const Pinned = @import("../Pinned.zig");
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
const States = @import("../saves/States.zig");
const Explorer = @import("../saves/Explorer.zig");
const ExplorerView = @import("../saves/ExplorerView.zig");
const GameSaves = @import("GameSaves.zig");
const Instance = @import("../control/Instance.zig");
const Server = @import("../control/Server.zig");
const registry = @import("../control/registry.zig");
const proto = @import("../control/proto.zig");
const dirs = @import("../fs/dirs.zig");
const panel = @import("../ui/panel.zig");
const Sync = @import("../control/Sync.zig");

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
    saves: ?GameSaves.Config = null,
    /// `--state`: loaded after SRAM instead of the resume state. A failure
    /// to load it fails the start.
    state: ?GameSaves.StartState = null,
    /// Where the viewer draws; null: the terminal.
    output: ?Viewer.Output = null,
    /// The named-state explorer's keys (`input.leader`, `input.quick_save`
    /// and `input.quick_load`).
    explorer_keys: Explorer.Config = .{},
    /// The explorer's status line (`status_line.browser`, as the controls
    /// screen's).
    panel_layout: statusline.Layout = statusline.browser_layout,
    /// Register the game and serve its control socket; null: neither.
    serve: ?Serve = null,
};

pub const Serve = struct {
    /// `play` ends when a client kills the game; the browser unloads it.
    kind: registry.Kind,
    system: layout.System,
    /// Where the runtime directory is found.
    env: dirs.Env,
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
    /// A client paused the game: whatever covers it doesn't resume it.
    stay_paused: bool = false,

    fn merge(a: *Outcome, b: Outcome) void {
        inline for (@typeInfo(Outcome).@"struct".field_names) |name| @field(a, name) = @field(a, name) or @field(b, name);
    }
};

pinned: Pinned,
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
/// Saving, off or on.
saves: GameSaves,
/// A status-line notice for `Modes`, shown at the next tick.
notice: GameSaves.Notice,
/// What `Modes` shows of ours: the notice, after another one already
/// showing (`showNotice`). `Modes` keeps a slice of it.
shown_buf: [512]u8,
/// Where the viewer and the explorer draw.
output: Viewer.Output,
/// The window, as last known.
window: caps.WinSize,
/// The named-state explorer, hosted here so `play` and the app route to it
/// through `handle`, `tick` and `resize` as they do to the game.
ex: ExplorerHost,
/// The game as an instance, if `serving`.
instance: Instance,
serving: bool,
/// What clients did in the current `serve`.
remote: Remote,
/// The sync menu's operations on every running temui.
sync: Sync,
/// The frame the last sync's steps end with.
synced_to: u64,
/// Something is over the game, as of the last `beforeWait`.
covered: bool,
/// `writeResume` was called: the game ends on purpose, not on an error.
ending: bool,

const Remote = struct {
    /// `kill`. Stays set.
    kill: ?registry.Kind = null,
    /// The last `pause` (true) or `resume`.
    paused: ?bool = null,
};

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

/// Why a game has no audio output.
const NoAudio = union(enum) {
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
    g.pinned.pin();
    g.io = io;
    g.gpa = gpa;
    g.drain = cfg.drain;
    g.notice = .{};
    g.saves = .init(gpa, io, &g.notice);
    g.output = cfg.output orelse .{ .writeFn = writeTerminal };
    g.window = cfg.window;
    const rom_dir = std.Io.Dir.path.dirname(cfg.rom_path) orelse ".";
    // The core's own files go under `saves/<system>/` too.
    const core_save_dir = if (cfg.saves) |sc| try g.saves.open(sc, cfg.rom_path) else null;
    defer if (core_save_dir) |d| gpa.free(d);
    errdefer g.saves.close();
    try host.load(gpa, io, .{
        .core_path = cfg.core_path,
        .rom_path = cfg.rom_path,
        .system_dir = cfg.system_dir orelse rom_dir,
        .save_dir = GameSaves.coreSaveDir(cfg.save_dir, core_save_dir, cfg.rom_path),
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
    g.label = try gpa.print("{s} · {s} {s}", .{ std.Io.Dir.path.stem(cfg.rom_path), si.name, si.version });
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
    try g.saves.start(clk.now());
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
            .game = g.label[0..std.Io.Dir.path.stem(cfg.rom_path).len],
        },
        .out = .init(gpa),
    };
    errdefer {
        g.ex.x.deinit();
        g.ex.out.deinit();
    }

    // After SRAM, before `--paused`'s first frame, so that shows it.
    if (cfg.state) |st| try g.saves.loadStartState(st, diag) else g.saves.loadResume();
    // `--paused` shows the first frame: one step, presented at once.
    if (cfg.paused) g.engine.apply(.step, clk.now());
    g.next_log = clk.now() + ns_per_s;
    g.remote = .{};
    g.ending = false;
    g.serving = false;
    g.covered = false;
    g.synced_to = 0;
    g.sync = .init(gpa, io, if (cfg.serve) |sv| sv.env else null);
    // Last: whoever finds it finds a game that is ready.
    if (cfg.serve) |sv| try g.startServing(sv, clk.now());
}

/// Registers the game. Failing that it is played without, with a notice.
fn startServing(g: *Game, sv: Serve, now: i96) error{OutOfMemory}!void {
    var why: host.Diagnostic = .{};
    g.instance.start(g.gpa, g.io, &g.engine, &g.saves, .{
        .kind = sv.kind,
        .system = sv.system,
        .env = sv.env,
        .hooks = .{ .ctx = g, .statusChangedFn = remoteChange, .killFn = remoteKill },
    }, now, &why) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Neither has a name of its own to be taken.
        error.NameTaken, error.CantServe => {
            log.warn("no control socket: {s}", .{why.message()});
            const text = "No control socket: other programs can't reach this game (see the log)";
            const before = g.notice;
            if (before.pending) g.notice.set("{s}; {s}", .{ text, before.msg.message() }) else g.notice.set(text, .{});
            return;
        },
    };
    g.serving = true;
    g.sync.own = g.instance.claim.id;
}

/// Queues SRAM's last write, removes the image, fades the audio out and
/// closes its device, says goodbye to the control socket's clients (once all
/// is written), unloads the core (cores print in `retro_deinit` too),
/// flushes C stdio and drains the pipe into the log, then waits for the
/// writes still pending. The caller stops the watchdog first, and stops
/// waiting on `controlServer`.
pub fn stop(g: *Game) void {
    g.pinned.assertNotMoved();
    g.sync.deinit();
    g.ex.x.deinit();
    g.ex.out.deinit();
    g.saves.writeSram();
    g.viewer.deinit(g.engine.stats());
    g.closeAudio();
    if (g.serving) g.instance.stop(g.exitReason());
    host.unload();
    session.flushContained();
    if (g.drain) |d| d.drain(stdio.LogSink{});
    g.saves.close();
    g.gpa.free(g.label);
    g.* = undefined;
}

/// Why the game ends, for the control socket's clients.
fn exitReason(g: *const Game) proto.ExitReason {
    if (g.remote.kill != null) return .kill;
    if (session.terminationRequested()) return .signal;
    return if (g.ending) .quit else .@"error";
}

// ---- The control socket ----------------------------------------------------

/// What the loop's wait listens to, if the game has a socket.
pub fn controlServer(g: *const Game) ?*const Server {
    return if (g.serving) &g.instance.server else null;
}

/// The last thing before the loop waits: starts the next sync, answers
/// clients whose steps and saves are done, and sends them the frames due.
/// `covered`: a screen of the caller's is over the game, which isn't ticked.
/// Returns when to come back at the latest.
pub fn beforeWait(g: *Game, covered: bool) ?i96 {
    const now = g.clock().now();
    g.covered = covered or g.explorerOpen();
    // Not before the last one's steps have run: a pause would cut them.
    const stepping = g.engine.pacer.step_credit > 0 and g.engine.frame_number < g.synced_to;
    if (g.covered or !stepping) g.sync.start(!g.engine.paused());
    const synced = if (g.sync.working()) now + Sync.poll_ns else null;
    return time.earliest(synced, g.tickInstance(covered, now));
}

fn tickInstance(g: *Game, covered: bool, now: i96) ?i96 {
    if (!g.serving) return null;
    const i = &g.instance;
    if (i.covered != g.covered) i.setCovered(g.covered, now);
    // Nothing else takes a client's save in then.
    if (covered and g.saves.writerPending()) g.saves.tick(now);
    i.tick(now);
    // A client may be waiting for its state to be written.
    return if (g.saves.writerPending()) now + writer_poll_ns else null;
}

/// Runs the commands clients have sent, if they have (`control`:
/// `Wake.control`), and this game's part of a sync that has finished.
pub fn serve(g: *Game, modes: *Modes, control: bool, t: i96, fx: *Modes.Effects) Outcome {
    g.pinned.assertNotMoved();
    g.remote.paused = null;
    if (control and g.serving) g.instance.service(t);
    if (g.sync.take()) |r| g.finishSync(r, t);
    var out: Outcome = .{};
    if (g.remote.paused) |paused| {
        modes.pausedOutside(paused, fx);
        if (paused) {
            g.ex.was_running = false;
            out.stay_paused = true;
        }
    }
    out.merge(g.applyEffects(fx, t));
    if (g.remote.kill) |kind| switch (kind) {
        .browser => out.close_game = true,
        .play, .run => out.quit = true,
    };
    return out;
}

/// Does a sync's operation on this game, as a client's command would, and
/// says what came of it.
fn finishSync(g: *Game, others: Sync.Result, t: i96) void {
    var r = others;
    const cmd: ?Engine.Command = switch (r.act) {
        .normal_speed => .reset_speed,
        .faster => .faster,
        .slower => .slower,
        .pause => .pause,
        .@"resume" => if (g.covered) null else .@"resume",
        .step => |n| if (g.covered or !g.engine.paused()) null else .{ .step_n = n },
    };
    if (cmd) |c| {
        g.engine.apply(c, t);
        r.changed += 1;
    } else r.skipped += 1;
    switch (r.act) {
        .pause => g.remote.paused = true,
        .@"resume" => if (cmd != null) {
            g.remote.paused = false;
        },
        .step => {
            g.synced_to = g.engine.frame_number + g.engine.pacer.step_credit;
            g.viewer.forcePresent();
        },
        else => {},
    }
    log.info("{f}", .{r});
    g.notice.set("{f}", .{r});
    g.viewer.statusChanged();
}

/// `Instance.Hooks`: the engine has done it already.
fn remoteChange(ctx: *anyopaque, change: Instance.Change) void {
    const g: *Game = @ptrCast(@alignCast(ctx));
    switch (change) {
        .paused => g.remote.paused = true,
        .resumed => g.remote.paused = false,
        // Its frames are presented at the usual rate, however fast a client
        // steps, and the status line shows nothing new.
        .stepped => return,
        .speed => {},
    }
    g.viewer.statusChanged();
}

fn remoteKill(ctx: *anyopaque) void {
    const g: *Game = @ptrCast(@alignCast(ctx));
    g.remote.kill = g.instance.meta.kind;
}

// ---- Saves ---------------------------------------------------------------

/// Whether quitting writes a resume state (`GameSaves.quitResumes`). Then
/// quitting needs no confirmation.
pub fn quitResumes(g: *const Game) bool {
    return g.saves.quitResumes();
}

/// Queues the resume state's write, when quitting resumes (`quitResumes`).
/// Every graceful exit or unload calls it before `stop`, which then writes
/// SRAM and waits for both; an exit on an error doesn't.
pub fn writeResume(g: *Game) void {
    g.ending = true;
    g.saves.writeResume();
}

/// Loads a state, with a notice either way; a paused game shows it
/// (`GameSaves.load`).
fn loadState(g: *Game, which: layout.Which) void {
    g.saves.load(which, &g.engine);
    g.viewer.statusChanged();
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
    o.main.volume_step = cfg.volume_step;
    o.setVolume(cfg.volume);
    o.shared.muted.store(cfg.muted, .monotonic);
    log.info("audio: volume {d} %{s}, step {d}", .{ o.volumePercent(), if (cfg.muted) " (muted)" else "", o.main.volume_step });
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

pub fn clock(g: *const Game) time.Clock {
    return time.awake(g.io);
}

/// One iteration's work: takes in finished save writes and checks SRAM
/// when due, runs the frames due, drains the core's stdio, and presents and
/// redraws the boxes and status line as due. A notice goes to `modes`. On
/// failure `diag` says why.
pub fn tick(g: *Game, now_in: i96, modes: *Modes, diag: *host.Diagnostic) !void {
    g.pinned.assertNotMoved();
    if (g.explorerOpen()) return g.tickExplorer(now_in, modes, diag);
    if (g.ex.repaint) {
        g.ex.repaint = false;
        // A full repaint over the panel, at the window's size now.
        try g.resumeView(g.window, diag);
    }
    var now = now_in;
    g.saves.tick(now);
    if (g.notice.take()) |n| g.showNotice(modes, n, now);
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
        .slots = &g.saves.slot_times,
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
    d = time.earliest(d, g.viewer.nextDeadline(g.engine.frameSeq(), now));
    d = time.earliest(d, g.saves.nextCheck());
    if (g.notice.pending) d = now;
    return time.earliest(d, g.next_log);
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

/// Lays out a panel (the browser, the controls screen, the explorer) over
/// `game`, if any: around its paused frame, dimmed, or over a cleared
/// screen when the window has no room for one (`panel.panelFor`). The
/// backdrop is drawn again when `stale.*` or the panel moved. Without a
/// game the panel is the whole window.
pub fn showPanel(game: ?*Game, frame: *panel.Frame, ws: ?caps.WinSize, stale: *bool) !void {
    const rect = if (game != null) panel.panelFor(frame.cols, frame.rows) else null;
    if (game) |g| if (stale.* or !std.meta.eql(rect, frame.panel)) {
        if (rect) |p| try g.backdrop(p, ws) else try g.viewer.resize(null, g.engine.stats());
    };
    stale.* = false;
    frame.panel = rect;
}

/// Clears the screen and draws the paused game, dimmed, around `area`
/// (see `Viewer.backdrop`), in `ws`.
fn backdrop(g: *Game, area: Renderer.Rect, ws: ?caps.WinSize) !void {
    try g.viewer.backdrop(
        Renderer.frameFrom(g.engine.frame()),
        if (g.engine.aspect()) |a| @floatCast(a) else null,
        area,
        ws,
        g.engine.stats(),
    );
}

/// Shows the game again in `ws`: a full repaint on the next tick. On
/// failure `diag` says why.
pub fn resumeView(g: *Game, ws: ?caps.WinSize, diag: *host.Diagnostic) !void {
    if (ws) |s| g.window = s;
    g.viewer.resize(ws, g.engine.stats()) catch |err| {
        diag.set("drawing failed: {t}", .{err});
        return err;
    };
}

/// Routes one key to the explorer while it is open, else to the shared
/// `Modes`, then applies the effects.
pub fn handle(g: *Game, modes: *Modes, in: keys.Input, t: i96, fx: *Modes.Effects) Outcome {
    g.pinned.assertNotMoved();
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
            if (cmd == .reset) g.saves.writeSram();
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
        .recheck_keyboard => if (builtin.os.tag != .windows) {
            out.recheck_keyboard = true;
        },
        .state => |cmd| g.applyState(cmd),
        .sync => |op| g.sync.push(op),
        .quit => out.quit = true,
        .open_browser => out.open_browser = true,
        .close_game => out.close_game = true,
        .open_controls => out.open_controls = true,
    };
    return out;
}

fn applyState(g: *Game, cmd: Modes.StateCmd) void {
    switch (cmd) {
        .save_slot => |n| g.saves.save(.{ .slot = n }),
        .load_slot => |n| g.loadState(.{ .slot = n }),
        .quick_save => g.saves.save(.quick),
        .quick_load => g.loadState(.quick),
        .read_slots => g.saves.readSlots(),
        .open_explorer => |mode| g.openExplorer(mode, g.clock().now()),
    }
    g.viewer.statusChanged();
}

// ---- The named-state explorer ---------------------------------------------

fn explorerOpen(g: *const Game) bool {
    return g.ex.x.is_open;
}

/// Opens the explorer over this game (a notice instead when there are no
/// save states to name). A running game is paused and every port let go of.
fn openExplorer(g: *Game, mode: common.StateDir, t: i96) void {
    const verb = @tagName(mode);
    const st = g.saves.statesOrNotice(verb) orelse return;
    if (!States.supported()) return g.notice.set("Can't {s}: this core doesn't support save states", .{verb});
    const listing = st.listNamed(g.gpa) catch return g.notice.set("Can't open the named states: out of memory", .{});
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
        return g.notice.set("Can't open the named states: out of memory", .{});
    };
    log.info("saves: {t} explorer opened{s}", .{ mode, if (e.was_running) ": game paused" else "" });
}

fn namedExists(ctx: *anyopaque, name: []const u8) bool {
    const g: *Game = @ptrCast(@alignCast(ctx));
    return g.saves.saving.?.states.?.namedExists(name);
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
        .save => |name| g.saves.save(.{ .named = name }),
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
    const st = &g.saves.saving.?.states.?;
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
    g.saves.tick(now);
    if (g.notice.take()) |n| {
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
    try showPanel(g, &e.view.frame, g.window, &e.backdrop_stale);
    e.out.clearRetainingCapacity();
    try e.view.draw(&e.out.writer, &e.x);
    try g.output.writeFn(g.output.ctx, e.out.written());
}

/// While the explorer is open: a redraw or a notice due, the autosave
/// check, and the writer's results (polled while it has work).
fn explorerDeadline(g: *const Game, now: i96) ?i96 {
    if (g.ex.dirty or g.notice.pending) return now;
    const next = g.saves.nextCheck();
    if (g.saves.writerPending()) return time.earliest(next, now + writer_poll_ns);
    return next;
}

const writer_poll_ns: i96 = 20 * std.time.ns_per_ms;

/// The level to remember, or null without an audio output (nothing to
/// change).
pub fn audioLevel(g: *const Game) ?state.Audio {
    const o = g.audio orelse return null;
    return .{ .volume_pct = o.volumePercent(), .muted = o.isMuted() };
}

/// For the audio menu and the status line.
fn audioStatus(g: *const Game) Viewer.AudioStatus {
    const o = g.audio orelse return .{ .none = g.no_audio_text };
    if (o.deviceLost()) return .{ .none = "the audio device stopped" };
    return .{ .on = .{ .volume = o.volumePercent(), .muted = o.isMuted() } };
}

/// The exit summary's audio line: `audio: 48000 Hz, 0 underruns, 0
/// overruns`, or why there was none.
pub fn audioSummary(g: *const Game, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (g.audio) |o| return writeAudioSummary(w, .{ .on = .{
        .rate = o.rate,
        .underruns = o.shared.underruns.load(.monotonic),
        .overruns = o.main.overruns,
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
            .underruns = o.shared.underruns.load(.monotonic),
            .overruns = o.main.overruns,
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
const logs = @import("../testing/logs.zig");
const testcore = @import("testcore_spec");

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
        state: ?GameSaves.StartState = null,
        diag: ?*host.Diagnostic = null,
        serve: ?Serve = null,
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
            .saves = .{ .dir = o.dir orelse h.dir, .system = .other, .load_resume = o.@"resume", .write_resume = o.@"resume" },
            .output = .{ .writeFn = discard },
            .state = o.state,
            .serve = o.serve,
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
        const s = &h.g.saves.saving.?;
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

    fn writeSramFile(h: *SaveHarness, counter: u32) ![testcore.sram_size]u8 {
        var bytes: [testcore.sram_size]u8 = @splat(0);
        testcore.setSramFrames(&bytes, counter);
        try h.tmp.dir.createDirPath(testing.io, "saves/other");
        try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "saves/other/testcore.srm", .data = &bytes });
        return bytes;
    }

    fn discard(_: ?*anyopaque, _: []const u8) error{WriteFailed}!void {}
};

fn liveCounter() u32 {
    return testcore.sramFrames(host.memory(lr.RETRO_MEMORY_SAVE_RAM).?);
}

/// Steps the paused engine `n` frames, ticking after each.
fn stepFrames(h: *SaveHarness, n: usize) !void {
    for (0..n) |_| {
        h.g.engine.apply(.step, h.g.clock().now());
        try h.tick();
    }
}

fn ctrl(c: u21) keys.Event {
    return .{ .key = .{ .char = c }, .mods = .{ .ctrl = true } };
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
    try testing.expectEqual(@as(u32, 501), testcore.sramFrames(got));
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
    const seq = h.g.saves.saving.?.sram.?.seq;
    _ = h.g.applyEffects(&fx, h.g.clock().now());
    try testing.expectEqual(seq +% 1, h.g.saves.saving.?.sram.?.seq);
    // Two frames after the reset, then unload.
    try stepFrames(&h, 2);
    const live = liveCounter();
    h.stop();
    const got = try h.sram("testcore.srm");
    defer testing.allocator.free(got);
    try testing.expectEqual(live, testcore.sramFrames(got));
}

test "an unusable save directory turns saving off with a notice; the game runs" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    const lv = logs.quiet(); // the warning is expected
    defer logs.restore(lv);
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "" });
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const bad = try std.mem.print(&pb, "{s}{c}file{c}saves", .{ h.dir, std.Io.Dir.path.sep, std.Io.Dir.path.sep });
    try h.start(.{ .dir = bad });
    try testing.expect(h.g.saves.saving == null);
    try h.tick();
    try testing.expectStringStartsWith(h.modes.view().notice.?, "Saving is off");
    try testing.expectEqual(@as(u32, 1), liveCounter());
}

test "a failed SRAM write shows a notice and is retried at the next check" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    const lv = logs.quiet();
    defer logs.restore(lv);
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
    try testing.expectEqual(@as(u32, 1), testcore.sramFrames(got));
}

test "a core without SRAM writes nothing" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .options = &.{.{ .key = testcore.sram_key, .value = "off" }} });
    try testing.expect(h.g.saves.saving.?.sram == null);
    try testing.expectEqual(@as(?i96, null), h.g.saves.saving.?.next_check);
    h.stop();
    try testing.expectError(error.FileNotFound, h.tmp.dir.statFile(testing.io, "saves/other/testcore.srm", .{}));
}

test "a notice is shown after one already showing, and replaces our own" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{});
    h.modes.showNotice("config.lua: unknown key x", 0);
    h.g.notice.set("first", .{});
    try h.tick();
    try testing.expectEqualStrings("config.lua: unknown key x; first", h.modes.view().notice.?);
    h.g.notice.set("second", .{});
    try h.tick();
    try testing.expectEqualStrings("second", h.modes.view().notice.?);
}

/// Waits for the writer's results and ticks them into notices.
fn settleSaves(h: *SaveHarness) !void {
    h.g.saves.saving.?.writer.drain();
    try h.tick();
}

test "a state saved and loaded through the game, with its notices" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{});
    h.g.saves.save(.{ .slot = 3 });
    try settleSaves(&h);
    try testing.expectEqualStrings("Saved slot 3", h.modes.view().notice.?);
    const saved = liveCounter();
    try stepFrames(&h, 1);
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
    h.g.saves.save(.quick);
    const saved = liveCounter();
    try stepFrames(&h, 3);
    const seq = h.g.engine.frameSeq();
    h.g.loadState(.quick);
    // One frame ran to draw it, then the state was loaded again.
    try testing.expectEqual(seq + 1, h.g.engine.frameSeq());
    try testing.expectEqual(saved, liveCounter());
    try stepFrames(&h, 1);
    try testing.expectEqual(saved + 1, liveCounter());
}

test "a core without save states, and saving off, say so" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .options = &.{.{ .key = testcore.serialize_key, .value = "off" }} });
    h.g.saves.save(.quick);
    try h.tick();
    try testing.expectEqualStrings("Can't save: this core doesn't support save states", h.modes.view().notice.?);
    h.g.loadState(.quick);
    try h.tick();
    try testing.expectEqualStrings("Can't load: this core doesn't support save states", h.modes.view().notice.?);
    h.stop();

    const lv = logs.quiet();

    defer logs.restore(lv);
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "" });
    var pb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try h.start(.{ .dir = try std.mem.print(&pb, "{s}{c}file", .{ h.dir, std.Io.Dir.path.sep }) });
    h.g.saves.save(.quick);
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
    try testing.expect(h.g.saves.slot_times[2] == .empty);
    pressKey(&h, keys.Event.char('3'));
    try testing.expect(h.modes.view().menu == null);
    try settleSaves(&h);
    try testing.expectEqualStrings("Saved slot 3", h.modes.view().notice.?);
    const saved = liveCounter();
    try stepFrames(&h, 1);
    try testing.expect(liveCounter() != saved);
    pressKey(&h, keys.Event.char(' '));
    pressKey(&h, keys.Event.char('l'));
    try testing.expect(h.g.saves.slot_times[2] == .saved and h.g.saves.slot_times[3] == .empty);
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
    const ctrl_s = ctrl('s');
    const ctrl_l = ctrl('l');
    pressKey(&h, ctrl_l);
    try h.tick();
    try testing.expectEqualStrings("no quick save", h.modes.view().notice.?);
    pressKey(&h, ctrl_s);
    try settleSaves(&h);
    try testing.expectEqualStrings("Quick saved", h.modes.view().notice.?);
    const saved = liveCounter();
    try stepFrames(&h, 1);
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
    try stepFrames(&h, 1);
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

/// A host's loop over the harness's game, for a client of its socket.
const Served = struct {
    h: *SaveHarness,
    /// A screen of the host's is over the game.
    covered: bool = false,
    out: Outcome = .{},

    fn turn(ctx: *anyopaque) anyerror!void {
        const s: *Served = @ptrCast(@alignCast(ctx));
        const g = &s.h.g;
        if (!s.covered) try s.h.tick();
        _ = g.beforeWait(s.covered);
        var fx: Modes.Effects = .{};
        s.out.merge(g.serve(&s.h.modes, true, g.clock().now(), &fx));
    }
};

test "a served game: pause and resume reach the modes, a covered one still answers, kill ends it" {
    const wait = @import("../testing/wait.zig");
    const Client = @import("../testing/ControlClient.zig");
    const Instances = @import("../testing/Instances.zig");
    var in: Instances = try .init();
    defer in.deinit();
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .paused = false, .serve = .{ .kind = .browser, .system = .other, .env = in.env() } });
    try testing.expect(h.g.controlServer() != null);
    var s: Served = .{ .h = &h };
    var loop: Client.Loop = .{ .server = &h.g.instance.server, .ctx = &s, .turnFn = Served.turn };
    var c: Client = try .open(&loop, h.g.instance.meta.socket);
    defer c.close();

    try c.send("{\"id\":1,\"cmd\":\"pause\"}\n");
    try c.expect("\"ok\":true");
    try testing.expect(h.g.engine.paused() and h.modes.view().held_pause and s.out.stay_paused);
    try c.send("{\"id\":2,\"cmd\":\"step\",\"n\":2}\n");
    try c.expect("\"ok\":true");
    try c.send("{\"id\":3,\"cmd\":\"resume\"}\n");
    try c.expect("\"ok\":true");
    try testing.expect(!h.g.engine.paused() and !h.modes.view().held_pause);

    // The explorer: a pause meanwhile outlasts it.
    typeKeys(&h, " le");
    try testing.expect(h.g.explorerOpen());
    try c.send("{\"id\":4,\"cmd\":\"resume\"}\n");
    try c.expect("covered");
    try c.send("{\"id\":5,\"cmd\":\"pause\"}\n");
    try c.expect("\"ok\":true");
    while (h.g.explorerOpen()) pressKey(&h, keys.Event.named(.escape));
    try testing.expect(h.g.engine.paused() and h.modes.view().held_pause);

    // A step under way when a screen of the host's covers the game.
    try c.send("{\"id\":6,\"cmd\":\"step\",\"n\":1000000}\n");
    const stepping: wait.Deadline = .start(testing.io, "the step to begin");
    while (h.g.engine.pacer.step_credit == 0) {
        try Served.turn(&s);
        try stepping.tick();
    }
    s.covered = true;
    try c.expect("covered before the step's last frame");
    // Its state is written though the game isn't ticked.
    try c.send("{\"id\":7,\"cmd\":\"save_state\",\"slot\":4}\n");
    try c.expect("slot4.state");

    try testing.expect(!s.out.close_game);
    try c.send("{\"id\":8,\"cmd\":\"attach\",\"fps\":60}\n");
    try c.expect("\"ok\":true");
    try c.send("{\"id\":9,\"cmd\":\"kill\",\"force\":true}\n");
    const dying: wait.Deadline = .start(testing.io, "the kill to arrive");
    while (!s.out.close_game) {
        try Served.turn(&s);
        try dying.tick();
    }
    try testing.expect(!s.out.quit);
    h.g.writeResume();
    loop.server = null;
    h.stop();
    try c.expectLast("\"reason\":\"kill\"");
    try in.expectNoFiles();
}

test "the sync menu on this game: speed, pause and step in order; covered, it neither steps nor resumes" {
    const wait = @import("../testing/wait.zig");
    const Instances = @import("../testing/Instances.zig");
    var in: Instances = try .init();
    defer in.deinit();
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .paused = false, .serve = .{ .kind = .play, .system = .other, .env = in.env() } });
    h.g.sync.timeout = wait.default_timeout;
    var s: Served = .{ .h = &h };
    const settle = struct {
        fn settle(sv: *Served) !void {
            const d: wait.Deadline = .start(testing.io, "the sync to finish");
            while (sv.h.g.sync.working() or sv.h.g.engine.pacer.step_credit > 0) {
                try Served.turn(sv);
                try d.tick();
            }
            try sv.h.tick();
        }
    }.settle;

    typeKeys(&h, " fs=p");
    try settle(&s);
    try testing.expect(h.g.engine.speed().eql(.{ .x = 2 }));
    try testing.expect(h.g.engine.paused() and h.modes.view().held_pause and s.out.stay_paused);
    try testing.expectEqualStrings("Sync: paused 1 instance", h.modes.view().notice.?);
    const at = h.g.engine.frame_number;
    typeKeys(&h, "...");
    try settle(&s);
    try testing.expectEqual(at + 3, h.g.engine.frame_number);
    try testing.expect(h.modes.view().menu != null);

    s.covered = true;
    typeKeys(&h, ".p");
    const d: wait.Deadline = .start(testing.io, "the covered sync to finish");
    while (h.g.sync.working()) {
        try Served.turn(&s);
        try d.tick();
    }
    try testing.expect(h.g.engine.paused());
    try testing.expectEqual(at + 3, h.g.engine.frame_number);
    s.covered = false;
    try h.tick();
    try testing.expectEqualStrings("Sync: resumed 0 instances, 1 skipped", h.modes.view().notice.?);
    typeKeys(&h, "p");
    try settle(&s);
    try testing.expect(!h.g.engine.paused() and !h.modes.view().held_pause);
}

test "a game that can't be served is played with a notice, after another one" {
    const lv = logs.quiet(); // the warning is expected
    defer logs.restore(lv);
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{});
    h.g.writeResume();
    h.stop();
    h.modes.notice = null;
    try h.start(.{ .serve = .{ .kind = .play, .system = .other, .env = .{ .temui_runtime_dir = "relative" } } });
    try testing.expect(h.g.controlServer() == null);
    try testing.expectStringStartsWith(h.modes.view().notice.?, "No control socket");
    try testing.expectStringEndsWith(h.modes.view().notice.?, "; Resumed");
}

test "the explorer from TUI mode stays paused; delete; Ctrl-C reaches the quit prompt" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .paused = false });
    h.g.saves.save(.{ .named = "boss" });
    h.g.saves.save(.{ .named = "alpha" });
    try settleSaves(&h);
    // The mode key: TUI mode, which pauses.
    pressKey(&h, ctrl(']'));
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
    const deleted = try testing.allocator.print("Deleted '{s}'", .{first});
    defer testing.allocator.free(deleted);
    try testing.expectEqualStrings(deleted, h.g.ex.x.message().?);

    // Esc closes: back to TUI mode, still paused.
    pressKey(&h, keys.Event.named(.escape));
    try testing.expect(!h.g.explorerOpen() and h.g.engine.paused());
    try testing.expectEqual(common.Mode.tui, h.modes.view().mode);
    try h.tick();

    // Ctrl-C closes it and is handed to `Modes`: the quit prompt.
    typeKeys(&h, " se");
    try testing.expect(h.g.explorerOpen());
    pressKey(&h, ctrl('c'));
    try testing.expect(!h.g.explorerOpen());
    try testing.expect(h.modes.view().box != null);
}

test "an explorer with no memory to open leaves the game running, and frees its listing once" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .paused = false });
    h.g.saves.save(.{ .named = "boss" });
    try settleSaves(&h);
    var none: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    h.g.ex.x.gpa = none.allocator();
    typeKeys(&h, " le");
    try testing.expect(none.has_induced_failure);
    try testing.expect(!h.g.explorerOpen() and !h.g.engine.paused());
    try h.tick();
    try testing.expectEqualStrings("Can't open the named states: out of memory", h.modes.view().notice.?);
    h.g.ex.x.gpa = testing.allocator;
    typeKeys(&h, " le");
    try testing.expect(h.g.explorerOpen());
}

test "the quick keys in the explorer's list act on the game; it stays open" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{});
    typeKeys(&h, " le");
    try testing.expect(h.g.explorerOpen());
    pressKey(&h, ctrl('s'));
    try testing.expect(h.g.explorerOpen());
    try settleSaves(&h);
    try testing.expectEqualStrings("Quick saved", h.modes.view().notice.?);
    try testing.expectEqualStrings("Quick saved", h.g.ex.view.notice.?);
}

test "a core without save states opens no explorer" {
    var h: SaveHarness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .options = &.{.{ .key = testcore.serialize_key, .value = "off" }} });
    typeKeys(&h, " se");
    try testing.expect(!h.g.explorerOpen());
    try h.tick();
    try testing.expectEqualStrings("Can't save: this core doesn't support save states", h.modes.view().notice.?);
}

// ---- Resume (roadmap 25, step 9) ------------------------------------------

const resume_path = "states/other/testcore/resume.state";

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
    const lv = logs.quiet(); // the refusal is logged as a warning
    defer logs.restore(lv);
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

    try h.start(.{ .options = &.{.{ .key = testcore.serialize_key, .value = "off" }} });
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
    h.g.saves.save(.{ .slot = 3 });
    try stepFrames(&h, 2);
    h.g.writeResume();
    h.stop();
    const before = try h.tmp.dir.readFileAlloc(testing.io, resume_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(before);

    const file = try std.Io.Dir.path.join(testing.allocator, &.{ h.dir, "states/other/testcore/slot3.state" });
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
    const lv = logs.quiet(); // the refusal is logged as a warning
    defer logs.restore(lv);
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.state", .data = "not a state" });
    const file = try std.Io.Dir.path.join(testing.allocator, &.{ h.dir, "bad.state" });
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
