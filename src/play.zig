//! `temui play <rom> --core <path>`: run a game in the terminal (item 05).
//!
//! One thread, one loop (D8), over one `Game` (`play/Game.zig`). Each
//! iteration runs the frames the engine has
//! due, drains the core's contained stdio into the log, lets the viewer
//! present and redraw the boxes and status line, then waits for the earliest of the next
//! frame, the next present, the status-line check, the per-second stats log,
//! the `--duration` end, a key or a resize.
//!
//! Leader `c` opens the controls screen (`controls/Host.zig`) over the
//! paused game: until it closes, keys go to it and it does the drawing, and
//! the game doesn't tick.
//!
//! The named-state explorer (leader `s` `e`, `l` `e`) is hosted by `Game`
//! itself: keys, ticks and resizes reach it through `Game` as usual.
//!
//! Startup order: the terminal (`play/Terminal.zig`: detection, renderer
//! choice, the session with stdio contained), and only then the core, so
//! anything it prints while loading is contained. Teardown runs in reverse:
//! viewer cleared, core unloaded (cores print in `retro_deinit` too), C
//! stdio flushed and drained into the log, session restored. The summary is
//! returned for the caller to print afterwards.
//!
//! The ROM and core are remembered as the last ROM played, and the audio
//! level is restored at start (`audio.volume = "last"`) and saved a second
//! after a change and on exit (`state.zig`).

const std = @import("std");
const time = @import("time.zig");
const builtin = @import("builtin");
const cli = @import("cli.zig");
const host = @import("libretro/host.zig");
const Game = @import("play/Game.zig");
const Modes = @import("play/Modes.zig");
const map = @import("controls/map.zig");
const ControlsHost = @import("controls/Host.zig");
const keys = @import("term/keys.zig");
const Terminal = @import("play/Terminal.zig");
const stats_line = @import("play/stats_line.zig");
const stdio = @import("play/stdio.zig");
const state = @import("state.zig");
const working = @import("fs/cwd.zig");
const path = @import("fs/path.zig");
const layout = @import("saves/layout.zig");
const session = @import("term/session.zig");
const statusline = @import("ui/statusline.zig");

const log = std.log.scoped(.play);
const is_windows = builtin.os.tag == .windows;
const ns_per_s = std.time.ns_per_s;

/// What a launch adds to `gameConfig`'s shared values, from `play`'s
/// command line or the browser's.
pub const Launch = struct {
    core: []const u8,
    rom: []const u8,
    /// `--overlay`: the detailed stats.
    overlay: bool,
    /// False with `--no-audio`.
    audio: bool,
    /// `status_line.game` and `status_line.browser` (the explorer's).
    layout: statusline.Layout,
    panel_layout: statusline.Layout,
    /// `layout.saveDir`'s; null: saving is off.
    save_dir: ?[]const u8,
    save_system: layout.System,
};

/// `Game.start`'s config, as `play` and the browser launch a game: from
/// the config-derived `t`, the terminal and the start volume. `play` adds
/// what only it takes (`--option`, `--paused`, `--state` and the dirs).
pub fn gameConfig(l: Launch, t: *const cli.Tuning, term: *Terminal, level: state.Audio) Game.Config {
    return .{
        .core_path = l.core,
        .rom_path = l.rom,
        .speed = t.speed,
        .present_fps = t.present_fps,
        .detailed_stats = l.overlay,
        .audio = l.audio,
        .volume_step = t.volume_step,
        .volume = level.volume_pct,
        .muted = level.muted,
        .choice = term.choice,
        .window = term.window(),
        .layout = l.layout,
        .icons = term.icons,
        .explorer_keys = t.keys,
        .panel_layout = l.panel_layout,
        .drain = term.drainPtr(),
        .saves = .{
            .dir = l.save_dir,
            .system = l.save_system,
            .autosave_interval = t.saves.autosave_interval,
            .@"resume" = t.saves.@"resume",
        },
    };
}

/// Runs `play` until the user quits, `--duration` ends or input closes.
/// On success the exit summary is written to `summary` (print it once this
/// returns: the terminal is restored by then). On failure `diag` says why,
/// when known. `error.Interrupted`: Ctrl-C during detection.
pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    opts: *const cli.Options,
    summary: *std.Io.Writer,
    diag: *host.Diagnostic,
) !void {
    const p = &opts.play;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    var term: Terminal = undefined;
    try term.enter(arena_state.allocator(), io, env, .{ .renderer = opts.video_renderer, .renderer_flag = opts.renderer_flag, .icons = opts.status_line.icons, .keyboard = p.keyboard, .what = "play" }, diag);
    defer term.leave();

    // `state.json`: the start volume for `audio.volume = "last"`, and where
    // the last ROM and volume changes are remembered.
    var store: state.Store = .open(gpa, io, env);
    defer {
        store.flush();
        store.deinit();
    }
    const level = store.startAudio(p.tuning.volume);
    const save_dir = try layout.saveDir(arena_state.allocator(), p.tuning.saves.dir, env);

    var cfg = gameConfig(.{
        .core = p.core,
        .rom = p.rom,
        .overlay = p.overlay,
        .audio = p.audio,
        .layout = opts.status_line.game,
        .panel_layout = opts.status_line.browser,
        .save_dir = save_dir,
        .save_system = p.save_system,
    }, &p.tuning, &term, level);
    cfg.system_dir = p.system_dir;
    cfg.save_dir = p.save_dir;
    cfg.options = p.options();
    cfg.paused = p.paused;
    cfg.state = if (p.state_file) |f| .{ .path = f, .arg = p.state.? } else null;
    var game: Game = undefined;
    try game.start(gpa, io, cfg, diag);
    defer game.stop();
    // Runs before the teardown above: nothing below may race the thread.
    defer term.watchdog.stop();
    try remember(gpa, io, env, &store, p.rom, p.core);

    const clock = game.clock();
    var fx: Modes.Effects = .{};
    // Leader `c`; games play with its store's mappings, so a remap applies
    // at once.
    var controls: ControlsHost = undefined;
    const ws = term.window();
    controls.init(gpa, io, opts.controls, p.tuning.keys, .{
        .cols = ws.cols,
        .rows = ws.rows,
        .basic_color = term.choice.backend == .ascii and term.choice.ascii_color == .none,
        .layout = opts.status_line.browser,
        .icons = term.icons,
    });
    defer controls.deinit();
    log.info("controls: {t}", .{p.system});
    const name = std.fs.path.stem(p.rom);
    var modes: Modes = .init(.{ .path = term.path, .keys = p.tuning.keys, .mapping = controls.mapping(p.system), .game_name = name, .paused = p.paused, .quit_resumes = game.quitResumes() });
    if (opts.startup_notice.len > 0) modes.showNotice(opts.startup_notice, clock.now());
    const start = clock.now();
    const end_ns: ?i96 = if (p.duration_s) |s| start + @as(i96, @intFromFloat(s * ns_per_s)) else null;
    var sess: Session = .{ .game = &game, .modes = &modes, .fx = &fx, .controls = &controls, .store = &store, .term = &term, .diag = diag, .system = p.system, .name = name, .end_ns = end_ns };

    sess.loop() catch |err| {
        // After SIGHUP the terminal is gone and a draw fails: still a
        // graceful end, so the saves are written.
        if (!session.terminationRequested()) return err;
        log.info("{t} after a termination signal; ending gracefully", .{err});
    };

    // A graceful end (quit, `--duration`, input closed, a termination
    // signal): `stop` then writes SRAM and waits for both. An error return
    // skips it.
    game.writeResume();

    const now = clock.now();
    var buf: [stats_line.max_len]u8 = undefined;
    log.info("final stats: {s}", .{stats_line.format(&buf, game.status(now), stats_line.max_len)});
    try game.engine.stats().summary(summary, now);
    try game.audioSummary(summary);
    var lines = std.mem.tokenizeScalar(u8, summary.buffered(), '\n');
    while (lines.next()) |line| log.info("summary: {s}", .{line});
}

/// Remembers `rom` and `core` (made absolute) as the last ROM played.
fn remember(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, store: *state.Store, rom: []const u8, core: []const u8) !void {
    const cwd = try working.workingDir(gpa, io, env);
    defer gpa.free(cwd);
    const abs_rom = try path.join(gpa, cwd, rom, builtin.os.tag);
    defer gpa.free(abs_rom);
    const abs_core = try path.join(gpa, cwd, core, builtin.os.tag);
    defer gpa.free(abs_core);
    store.launched(null, abs_rom, abs_core);
}

/// Where keys go: the controls screen while it is open, else the game.
const Session = struct {
    game: *Game,
    modes: *Modes,
    fx: *Modes.Effects,
    controls: *ControlsHost,
    store: *state.Store,
    term: *Terminal,
    diag: *host.Diagnostic,
    system: map.System,
    name: []const u8,
    /// `--duration`'s end, on the game's clock.
    end_ns: ?i96,
    /// The controls screen must be drawn again.
    dirty: bool = false,

    /// Runs until the user quits, `--duration` ends, input closes or a
    /// termination signal comes. Each iteration runs the frames the engine
    /// has due, drains the core's contained stdio into the log, lets the
    /// viewer present, then waits for the earliest deadline, a key, a
    /// resize or a termination.
    fn loop(s: *Session) !void {
        while (true) {
            // Checked first: once a termination signal came, nothing more
            // is drawn.
            if (session.terminationRequested()) return log.info("termination signal; quitting", .{});
            const now = s.game.clock().now();
            if (s.end_ns) |e| if (now >= e) return log.info("--duration reached", .{});

            // The controls screen is drawn over the paused game, which doesn't
            // tick until it closes.
            var deadline: ?i96 = null;
            if (s.controls.isOpen()) {
                if (s.dirty) {
                    s.controls.draw(s.game, s.term.window()) catch |err| {
                        s.diag.set("drawing failed: {t}", .{err});
                        return err;
                    };
                    s.dirty = false;
                }
            } else {
                try s.game.tick(now, s.modes, s.diag);
                deadline = s.game.deadline(s.game.clock().now());
                deadline = time.earliest(deadline, s.modes.nextDeadline());
            }
            s.store.tick(now);

            deadline = time.earliest(deadline, s.end_ns);
            deadline = time.earliest(deadline, s.store.deadline());
            if (!is_windows) deadline = time.earliest(deadline, s.term.decoder.deadline());

            try s.term.armWatchdog(s.diag);

            const wake = s.term.events.wait(deadline) catch |err| {
                s.diag.set("waiting for input failed: {t}", .{err});
                return err;
            };
            if (wake.terminate) return log.info("termination signal; quitting", .{});
            if (wake.eof) return log.info("terminal input closed; quitting", .{});
            if (wake.resized) {
                if (s.term.events.winSize()) |w| s.controls.resize(w.cols, w.rows);
                if (s.controls.isOpen()) s.dirty = true else try s.game.resize(s.term.events.winSize(), s.diag);
            }
            if (wake.stdio_ready) if (s.term.drainPtr()) |d| d.drain(stdio.LogSink{});

            const t = s.game.clock().now();
            if (is_windows) {
                for (wake.keys) |in| if (try s.key(in, t)) return;
            } else {
                // Raw bytes, for recording terminals' key sequences as test
                // fixtures (`--verbose`).
                if (wake.input.len > 0) log.debug("input: \"{f}\"", .{std.ascii.hexEscape(wake.input, .lower)});
                var it = s.term.decoder.feed(wake.input, t);
                while (it.next()) |in| if (try s.key(in, t)) return;
                if (s.term.decoder.expire(t)) |in| if (try s.key(in, t)) return;
                if (s.term.afterKeys(s.modes, s.game.engine.paused(), t, s.fx) and s.controls.isOpen()) {
                    s.controls.view.frame.flag = s.modes.view().flag;
                    s.dirty = true;
                }
            }
            if (!s.controls.isOpen()) s.modes.tick(t, s.fx);
            if (s.outcome(s.game.applyEffects(s.fx, t), t)) return;
        }
    }

    /// One key. Returns true to quit.
    fn key(s: *Session, in: keys.Input, t: i96) !bool {
        if (s.controls.isOpen()) return s.controlsOutcome(s.controls.handle(in, t), t);
        return s.outcome(s.game.handle(s.modes, in, t, s.fx), t);
    }

    /// Acts on what applying `Modes`' effects asked for. Returns true to
    /// quit.
    fn outcome(s: *Session, o: Game.Outcome, t: i96) bool {
        if (o.recheck_keyboard) s.term.recheckKeyboard(t);
        if (o.audio_changed) if (s.game.audioLevel()) |l| s.store.setAudio(l, t);
        // `play` has no browser: `Config.browser` is false, so `e` and the
        // quit menu's `r` are unbound.
        std.debug.assert(!o.open_browser and !o.close_game);
        if (o.quit) return true;
        if (o.open_controls) {
            // `Modes` stays in its mode: closing returns to it.
            const v = s.modes.view();
            s.controls.view.frame.flag = v.flag;
            const origin: ControlsHost.Origin = if (v.mode == .game) .game_mode else .tui_mode;
            const over: ControlsHost.Over = .{ .engine = &s.game.engine, .name = s.name, .system = s.system };
            const opened = s.controls.open(origin, over, t);
            std.debug.assert(opened.closed == null);
            s.dirty = true;
        }
        return false;
    }

    /// Acts on what a key to the controls screen asked for. Returns true
    /// to quit.
    fn controlsOutcome(s: *Session, o: ControlsHost.Outcome, t: i96) !bool {
        if (o.redraw) s.dirty = true;
        if (o.closed == null) return false;
        s.dirty = false;
        // A full repaint over the panel, at the window's size now.
        s.game.resumeView(s.term.window()) catch |err| {
            s.diag.set("drawing failed: {t}", .{err});
            return err;
        };
        // Ctrl-C: the quit prompt, as from the game.
        if (o.handoff) |e| return s.outcome(s.game.handle(s.modes, .{ .key = e }, t, s.fx), t);
        return false;
    }
};
