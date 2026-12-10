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
const statusline = @import("statusline.zig");
const Modes = @import("Modes.zig");
const overlay = @import("overlay.zig");
const stdio = @import("stdio.zig");
const Output = @import("../audio/Output.zig");
const state = @import("../state.zig");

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
};

/// What the caller does after effects are applied.
pub const Outcome = struct {
    quit: bool = false,
    /// `e`: suspend this game and show the browser.
    open_browser: bool = false,
    /// Leader `c`: show the controls screen over this game.
    open_controls: bool = false,
    /// Ask the terminal for the kitty keyboard protocol again (POSIX).
    recheck_keyboard: bool = false,
    /// The volume or mute changed: `audioLevel` has the new one, to save.
    audio_changed: bool = false,

    fn merge(a: *Outcome, b: Outcome) void {
        a.quit = a.quit or b.quit;
        a.open_browser = a.open_browser or b.open_browser;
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
    const rom_dir = std.fs.path.dirname(cfg.rom_path) orelse ".";
    try host.load(gpa, io, .{
        .core_path = cfg.core_path,
        .rom_path = cfg.rom_path,
        .system_dir = cfg.system_dir orelse rom_dir,
        .save_dir = cfg.save_dir orelse rom_dir,
        .options = cfg.options,
    }, diag);
    errdefer host.unload();
    // stderr is contained, so warnings go to the log only.
    for (host.optionWarnings()) |w| log.warn("{s}", .{w});

    g.io = io;
    g.gpa = gpa;
    g.drain = cfg.drain;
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

    g.viewer = Viewer.init(gpa, io, cfg.choice, clk, .{ .writeFn = writeTerminal }, .{
        .present_fps = present_fps,
        .detailed_stats = cfg.detailed_stats,
        .window = cfg.window,
        .layout = cfg.layout,
        .icons = cfg.icons,
    }) catch |err| {
        diag.set("cannot start the {t} renderer: {t}", .{ cfg.choice.backend, err });
        return err;
    };

    // `--paused` shows the first frame: one step, presented at once.
    if (cfg.paused) g.engine.apply(.step, clk.now());
    g.next_log = clk.now() + ns_per_s;
}

/// Removes the image, fades the audio out and closes its device, unloads
/// the core (cores print in `retro_deinit` too), then flushes C stdio and
/// drains the pipe into the log. The caller stops the watchdog first.
pub fn stop(g: *Game) void {
    g.viewer.deinit(g.engine.stats());
    g.closeAudio();
    host.unload();
    session.flushContained();
    if (g.drain) |d| d.drain(stdio.LogSink{});
    g.gpa.free(g.label);
    g.* = undefined;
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

/// One iteration's work: runs the frames due, drains the core's stdio, and
/// presents and redraws the boxes and status line as due. On failure `diag`
/// says why.
pub fn tick(g: *Game, now_in: i96, view: Modes.View, diag: *host.Diagnostic) !void {
    var now = now_in;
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
    }, g.engine.stats(), now) catch |err| {
        diag.set("drawing failed: {t}", .{err});
        return err;
    };

    if (now >= g.next_log) {
        var buf: [overlay.max_len]u8 = undefined;
        log.info("stats: {s}", .{overlay.format(&buf, g.status(now), overlay.max_len)});
        g.next_log = Viewer.nextPresent(g.next_log, now, ns_per_s);
    }
}

/// When the game next needs a tick: a frame, a present, the status line or
/// the stats log. Unthrottled and running, frames are always due.
pub fn deadline(g: *const Game, now: i96) ?i96 {
    var d: ?i96 = if (g.engine.speed() == .max and !g.engine.paused()) now else g.engine.nextDeadline(now);
    d = earliest(d, g.viewer.nextDeadline(g.engine.frameSeq(), now));
    return earliest(d, g.next_log);
}

/// The window changed size. On failure `diag` says why.
pub fn resize(g: *Game, ws: ?caps.WinSize, diag: *host.Diagnostic) !void {
    g.viewer.resize(ws, g.engine.stats()) catch |err| {
        diag.set("redrawing after a resize failed: {t}", .{err});
        return err;
    };
}

/// Removes the image and clears the screen, for the browser to draw over.
pub fn @"suspend"(g: *Game) !void {
    try g.viewer.resize(null, g.engine.stats());
}

/// Clears the screen and draws the paused game, dimmed, around the
/// browser's `panel` (see `Viewer.backdrop`), in `ws`.
pub fn backdrop(g: *Game, panel: Renderer.Rect, ws: ?caps.WinSize) !void {
    try g.viewer.backdrop(
        Renderer.frameFrom(g.engine.frame()),
        if (g.engine.aspect()) |a| @floatCast(a) else null,
        panel,
        ws,
        g.engine.stats(),
    );
}

/// Shows the game again in `ws`: a full repaint on the next tick.
pub fn resumeView(g: *Game, ws: ?caps.WinSize) !void {
    try g.viewer.resize(ws, g.engine.stats());
}

/// Routes one key to the shared `Modes`, then applies its effects.
pub fn handle(g: *Game, modes: *Modes, in: keys.Input, t: i96, fx: *Modes.Effects) Outcome {
    modes.handle(in, t, g.engine.paused(), fx);
    return g.applyEffects(fx, t);
}

/// Carries out `Modes`' effects, then clears them.
pub fn applyEffects(g: *Game, fx: *Modes.Effects, t: i96) Outcome {
    defer fx.clear();
    var out: Outcome = .{};
    for (fx.slice()) |e| switch (e) {
        .engine => |cmd| {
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
        .quit => out.quit = true,
        .open_browser => out.open_browser = true,
        .open_controls => out.open_controls = true,
    };
    return out;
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

pub fn status(g: *Game, now: i96) overlay.State {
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
