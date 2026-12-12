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
const builtin = @import("builtin");
const cli = @import("cli.zig");
const host = @import("libretro/host.zig");
const Game = @import("play/Game.zig");
const Modes = @import("play/Modes.zig");
const map = @import("controls/map.zig");
const ControlsHost = @import("controls/Host.zig");
const keys = @import("term/keys.zig");
const Terminal = @import("play/Terminal.zig");
const overlay = @import("play/overlay.zig");
const stdio = @import("play/stdio.zig");
const state = @import("state.zig");
const working = @import("cwd.zig");
const path = @import("browse/path.zig");
const layout = @import("saves/layout.zig");

const log = std.log.scoped(.play);
const is_windows = builtin.os.tag == .windows;
const ns_per_s = std.time.ns_per_s;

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
    const level = store.startAudio(p.volume);
    const save_dir = try layout.saveDir(arena_state.allocator(), p.saves.dir, env);

    var game: Game = undefined;
    try game.start(gpa, io, .{
        .core_path = p.core,
        .rom_path = p.rom,
        .system_dir = p.system_dir,
        .save_dir = p.save_dir,
        .options = p.options(),
        .speed = p.speed,
        .paused = p.paused,
        .present_fps = p.present_fps,
        .detailed_stats = p.overlay,
        .audio = p.audio,
        .volume_step = p.volume_step,
        .volume = level.volume_pct,
        .muted = level.muted,
        .choice = term.choice,
        .window = term.window(),
        .layout = opts.status_line.game,
        .icons = term.icons,
        .explorer_keys = .{ .leader = p.leader, .quick_save = p.quick_save, .quick_load = p.quick_load },
        .panel_layout = opts.status_line.browser,
        .drain = term.drainPtr(),
        .saves = .{
            .dir = save_dir,
            .system = p.save_system,
            .autosave_interval = p.saves.autosave_interval,
            .@"resume" = p.saves.@"resume",
        },
    }, diag);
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
    controls.init(gpa, io, opts.controls, .{ .leader = p.leader, .mode_key = p.mode_key, .quick_save = p.quick_save, .quick_load = p.quick_load }, .{
        .cols = ws.cols,
        .rows = ws.rows,
        .basic_color = term.choice.backend == .ascii and term.choice.ascii_color == .none,
        .layout = opts.status_line.browser,
        .icons = term.icons,
    });
    defer controls.deinit();
    log.info("controls: {t}", .{p.system});
    const name = std.fs.path.stem(p.rom);
    var modes: Modes = .init(.{ .path = term.path, .mode_key = p.mode_key, .leader = p.leader, .quick_save = p.quick_save, .quick_load = p.quick_load, .mapping = controls.mapping(p.system), .game_name = name, .paused = p.paused, .quit_resumes = game.quitResumes() });
    if (opts.startup_notice.len > 0) modes.showNotice(opts.startup_notice, clock.now());
    const decoder = &term.decoder;
    var sess: Session = .{ .game = &game, .modes = &modes, .fx = &fx, .controls = &controls, .store = &store, .term = &term, .diag = diag, .system = p.system, .name = name };

    const start = clock.now();
    const end_ns: ?i96 = if (p.duration_s) |s| start + @as(i96, @intFromFloat(s * ns_per_s)) else null;

    loop: while (true) {
        const now = clock.now();
        if (end_ns) |e| if (now >= e) {
            log.info("--duration reached", .{});
            break;
        };

        // The controls screen is drawn over the paused game, which doesn't
        // tick until it closes.
        var deadline: ?i96 = null;
        if (controls.isOpen()) {
            if (sess.dirty) {
                controls.draw(&game, term.window()) catch |err| {
                    diag.set("drawing failed: {t}", .{err});
                    return err;
                };
                sess.dirty = false;
            }
        } else {
            try game.tick(now, &modes, diag);
            deadline = game.deadline(clock.now());
            deadline = Game.earliest(deadline, modes.nextDeadline());
        }
        store.tick(now);

        deadline = Game.earliest(deadline, end_ns);
        deadline = Game.earliest(deadline, store.deadline());
        if (!is_windows) deadline = Game.earliest(deadline, decoder.deadline());

        try term.armWatchdog(diag);

        const wake = term.events.wait(deadline) catch |err| {
            diag.set("waiting for input failed: {t}", .{err});
            return err;
        };
        if (wake.eof) {
            log.info("terminal input closed; quitting", .{});
            break;
        }
        if (wake.resized) {
            if (term.events.winSize()) |w| controls.resize(w.cols, w.rows);
            if (controls.isOpen()) sess.dirty = true else try game.resize(term.events.winSize(), diag);
        }
        if (wake.stdio_ready) if (term.drainPtr()) |d| d.drain(stdio.LogSink{});

        const t = clock.now();
        if (is_windows) {
            for (wake.keys) |in| if (try sess.key(in, t)) break :loop;
        } else {
            // Raw bytes, for recording terminals' key sequences as test
            // fixtures (`--verbose`).
            if (wake.input.len > 0) log.debug("input: \"{f}\"", .{std.ascii.hexEscape(wake.input, .lower)});
            var it = decoder.feed(wake.input, t);
            while (it.next()) |in| if (try sess.key(in, t)) break :loop;
            if (decoder.expire(t)) |in| if (try sess.key(in, t)) break :loop;
            if (term.afterKeys(&modes, game.engine.paused(), t, &fx) and controls.isOpen()) {
                controls.view.cfg.flag = modes.view().flag;
                sess.dirty = true;
            }
        }
        if (!controls.isOpen()) modes.tick(t, &fx);
        if (sess.outcome(game.applyEffects(&fx, t), t)) break :loop;
    }

    // A graceful end (quit, `--duration`, input closed): `stop` then
    // writes SRAM and waits for both. An error return skips it.
    game.writeResume();

    const now = clock.now();
    var buf: [overlay.max_len]u8 = undefined;
    log.info("final stats: {s}", .{overlay.format(&buf, game.status(now), overlay.max_len)});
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
    /// The controls screen must be drawn again.
    dirty: bool = false,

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
        // `play` has no browser: `Config.browser` is false, so `e` is unbound.
        std.debug.assert(!o.open_browser);
        if (o.quit) return true;
        if (o.open_controls) {
            // `Modes` stays in its mode: closing returns to it.
            const v = s.modes.view();
            s.controls.view.cfg.flag = v.flag;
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
