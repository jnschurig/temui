//! `temui play <rom> --core <path>`: run a game in the terminal (item 05).
//!
//! One thread, one loop (D8), over one `Game` (`play/Game.zig`). Each
//! iteration runs the frames the engine has
//! due, drains the core's contained stdio into the log, lets the viewer
//! present and redraw the boxes and status line, then waits for the earliest of the next
//! frame, the next present, the status-line check, the per-second stats log,
//! the `--duration` end, a key or a resize.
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
const Terminal = @import("play/Terminal.zig");
const overlay = @import("play/overlay.zig");
const stdio = @import("play/stdio.zig");
const state = @import("state.zig");
const working = @import("cwd.zig");
const path = @import("browse/path.zig");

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
        .drain = term.drainPtr(),
    }, diag);
    defer game.stop();
    // Runs before the teardown above: nothing below may race the thread.
    defer term.watchdog.stop();
    try remember(gpa, io, env, &store, p.rom, p.core);

    const clock = game.clock();
    var fx: Modes.Effects = .{};
    const mapping = opts.mappings.get(p.system);
    log.info("controls: {t}", .{p.system});
    var modes: Modes = .init(.{ .path = term.path, .mode_key = p.mode_key, .leader = p.leader, .mapping = &mapping, .game_name = std.fs.path.stem(p.rom) });
    if (opts.startup_notice.len > 0) modes.showNotice(opts.startup_notice, clock.now());
    const decoder = &term.decoder;

    const start = clock.now();
    const end_ns: ?i96 = if (p.duration_s) |s| start + @as(i96, @intFromFloat(s * ns_per_s)) else null;

    loop: while (true) {
        const now = clock.now();
        if (end_ns) |e| if (now >= e) {
            log.info("--duration reached", .{});
            break;
        };

        try game.tick(now, modes.view(), diag);
        store.tick(now);

        const after = clock.now();
        var deadline = game.deadline(after);
        deadline = Game.earliest(deadline, end_ns);
        deadline = Game.earliest(deadline, modes.nextDeadline());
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
        if (wake.resized) try game.resize(term.events.winSize(), diag);
        if (wake.stdio_ready) if (term.drainPtr()) |d| d.drain(stdio.LogSink{});

        const t = clock.now();
        if (is_windows) {
            for (wake.keys) |in| {
                if (outcome(game.handle(&modes, in, t, &fx), &game, &store, &term, t)) break :loop;
            }
        } else {
            // Raw bytes, for recording terminals' key sequences as test
            // fixtures (`--verbose`).
            if (wake.input.len > 0) log.debug("input: \"{f}\"", .{std.ascii.hexEscape(wake.input, .lower)});
            var it = decoder.feed(wake.input, t);
            while (it.next()) |in| {
                if (outcome(game.handle(&modes, in, t, &fx), &game, &store, &term, t)) break :loop;
            }
            if (decoder.expire(t)) |in| modes.handle(in, t, game.engine.paused(), &fx);
            _ = term.afterKeys(&modes, game.engine.paused(), t, &fx);
        }
        modes.tick(t, &fx);
        if (outcome(game.applyEffects(&fx, t), &game, &store, &term, t)) break :loop;
    }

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

/// Acts on what applying `Modes`' effects asked for. Returns true to quit.
fn outcome(o: Game.Outcome, game: *const Game, store: *state.Store, term: *Terminal, t: i96) bool {
    if (o.recheck_keyboard) term.recheckKeyboard(t);
    if (o.audio_changed) if (game.audioLevel()) |l| store.setAudio(l, t);
    // `play` has no browser: `Config.browser` is false, so `e` is unbound.
    std.debug.assert(!o.open_browser);
    return o.quit;
}
