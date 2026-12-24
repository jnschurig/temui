//! The game half of the loop that `play` and the browser (bare `temui`)
//! share (D8): the loaded game, the shared `Modes` and the controls screen
//! (leader `c`) over one terminal. Each host keeps its own loop and calls in
//! here for the parts that are the same: the game's tick and deadline, the
//! wait, the key feed, the resize, the controls screen and the outcome arms
//! both have. The host finishes each outcome itself (quit, and the
//! browser's own arms).
//!
//! A `Session` must not move once its game is started or its controls host
//! initialized: the game's notices and explorer, the controls screen and
//! `Modes`' mapping point into it.

const std = @import("std");
const builtin = @import("builtin");
const time = @import("../time.zig");
const cli = @import("../cli.zig");
const host = @import("../libretro/host.zig");
const caps = @import("../term/caps.zig");
const keys = @import("../term/keys.zig");
const session = @import("../term/session.zig");
const state = @import("../state.zig");
const layout = @import("../saves/layout.zig");
const dirs = @import("../fs/dirs.zig");
const registry = @import("../control/registry.zig");
const map = @import("../controls/map.zig");
const ControlsHost = @import("../controls/Host.zig");
const statusline = @import("../ui/statusline.zig");
const Game = @import("Game.zig");
const Modes = @import("Modes.zig");
const Terminal = @import("Terminal.zig");
const Events = @import("Events.zig");
const stdio = @import("stdio.zig");

const Session = @This();
const is_windows = builtin.os.tag == .windows;

game: ?Game = null,
modes: Modes,
mfx: Modes.Effects = .{},
/// The controls screen and every system's mapping; a game plays with its
/// system's (`mapping`), so a remap applies at once. Initialized in place.
controls: ControlsHost = undefined,
/// The controls screen must be drawn again.
controls_dirty: bool = false,
/// `state.json`.
store: *state.Store,
term: *Terminal,
diag: *host.Diagnostic,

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
    /// `play` or the browser, as other programs see the game.
    kind: registry.Kind,
    env: *const std.process.Environ.Map,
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
            .load_resume = t.saves.@"resume",
            .write_resume = t.saves.@"resume",
        },
        .serve = .{ .kind = l.kind, .system = l.save_system, .env = dirs.envFromProcess(l.env) },
    };
}

pub fn startGame(s: *Session, gpa: std.mem.Allocator, io: std.Io, cfg: Game.Config, diag: *host.Diagnostic) !*Game {
    std.debug.assert(s.game == null);
    s.game = @as(Game, undefined);
    errdefer s.game = null;
    const g = &s.game.?;
    try g.start(gpa, io, cfg, diag);
    return g;
}

pub fn stopGame(s: *Session) void {
    s.game.?.stop();
    s.game = null;
}

pub fn loadedGame(s: *Session) ?*Game {
    return if (s.game) |*g| g else null;
}

/// The shown game's part of an iteration: its tick, then when it next
/// needs one, `Modes`' deadlines included. On failure `diag` says why.
pub fn tickGame(s: *Session, now: i96) !?i96 {
    const g = &s.game.?;
    try g.tick(now, &s.modes, s.diag);
    return time.earliest(g.deadline(g.clock().now()), s.modes.nextDeadline());
}

/// Draws the open controls screen if it must be drawn again, over `game`
/// (paused) if there is one.
pub fn drawControls(s: *Session, game: ?*Game) !void {
    if (!s.controls_dirty) return;
    s.controls.draw(game, s.term.window()) catch |err| {
        s.diag.set("drawing failed: {t}", .{err});
        return err;
    };
    s.controls_dirty = false;
}

/// Arms the watchdog and waits for `deadline`, a key, a resize, the control
/// socket of `game` (the loaded one, if any; `game_shown`: not behind the
/// browser) or a termination, then drains the core's stdio if it has output.
/// Null: quit (a termination signal, or the terminal input closed), logged
/// to `log` (the host's `std.log.scoped`). The host then calls `serve`.
pub fn wait(s: *Session, deadline: ?i96, game: ?*Game, game_shown: bool, log: type) !?Events.Wake {
    const socket = if (game) |g| g.beforeWait(!game_shown or s.controls.isOpen()) else null;
    // Set for each wait: a game comes and goes with its server.
    s.term.events.opts.control = if (game) |g| g.controlServer() else null;
    try s.term.armWatchdog(s.diag);
    const wake = s.term.events.wait(time.earliest(deadline, socket)) catch |err| {
        s.diag.set("waiting for input failed: {t}", .{err});
        return err;
    };
    if (wake.terminate) {
        log.info("termination signal; quitting", .{});
        return null;
    }
    if (wake.eof) {
        log.info("terminal input closed; quitting", .{});
        return null;
    }
    if (wake.stdio_ready) if (s.term.drainPtr()) |d| d.drain(stdio.LogSink{});
    return wake;
}

/// Runs what the control socket's clients of `game` asked for, if `wake`
/// says they did, and the game's part of a finished sync.
pub fn serve(s: *Session, game: ?*Game, wake: Events.Wake, t: i96) Game.Outcome {
    const g = game orelse return .{};
    return g.serve(&s.modes, wake.control, t, &s.mfx);
}

/// The window changed to `ws`: the controls screen lays out again, and is
/// drawn again if open; else the game, if `game_shown`, redraws.
pub fn resized(s: *Session, ws: ?caps.WinSize, game_shown: bool) !void {
    if (ws) |w| s.controls.resize(w.cols, w.rows);
    if (s.controls.isOpen()) {
        s.controls_dirty = true;
    } else if (game_shown) try s.game.?.resize(ws, s.diag);
    // Else closing the screen repaints the game at the size then.
}

/// Hands each of `wake`'s keys to `h.key(in, t)` (`!bool`, true to quit),
/// including the decoder's held key once it expires (POSIX). Returns true
/// to quit. The raw bytes go to `log` (debug).
pub fn feedKeys(s: *Session, wake: Events.Wake, t: i96, h: anytype, log: type) !bool {
    if (is_windows) {
        for (wake.keys) |in| if (try h.key(in, t)) return true;
        return false;
    }
    // Raw bytes, for recording terminals' key sequences as test fixtures
    // (`--verbose`).
    if (wake.input.len > 0) log.debug("input: \"{f}\"", .{std.ascii.hexEscape(wake.input, .lower)});
    var it = s.term.decoder.feed(wake.input, t);
    while (it.next()) |in| if (try h.key(in, t)) return true;
    if (s.term.decoder.expire(t)) |in| if (try h.key(in, t)) return true;
    return false;
}

/// After a wait's keys (POSIX): the terminal's keyboard answer, if any,
/// applied to `Modes` (its effects in `mfx`). Returns true when `Modes`
/// changed; an open controls screen then shows its flag.
pub fn afterKeys(s: *Session, paused: bool, t: i96) bool {
    if (!s.term.afterKeys(&s.modes, paused, t, &s.mfx)) return false;
    if (s.controls.isOpen()) {
        s.controls.view.frame.flag = s.modes.view().flag;
        s.controls_dirty = true;
    }
    return true;
}

/// One key to the game (or its explorer), then its effects.
pub fn gameKey(s: *Session, in: keys.Input, t: i96) Game.Outcome {
    return s.game.?.handle(&s.modes, in, t, &s.mfx);
}

/// `Modes`' timers, then the effects queued so far.
pub fn tickModes(s: *Session, t: i96) Game.Outcome {
    s.modes.tick(t, &s.mfx);
    return s.applyEffects(t);
}

/// The effects queued so far (a keyboard answer's, `Modes`' timers').
pub fn applyEffects(s: *Session, t: i96) Game.Outcome {
    return s.game.?.applyEffects(&s.mfx, t);
}

/// The arms of a game's outcome both hosts take: the keyboard recheck,
/// saving the level and a client's pause under the controls screen. Returns
/// `o` for the host to finish: quit, the browser's arms, then
/// `open_controls` (`openControls` from `gameOrigin`).
pub fn outcome(s: *Session, o: Game.Outcome, t: i96) Game.Outcome {
    if (o.recheck_keyboard) s.term.recheckKeyboard(t);
    if (o.audio_changed) if (s.game.?.audioLevel()) |l| s.store.setAudio(l, t);
    if (o.stay_paused) s.controls.was_running = false;
    return o;
}

/// Where leader `c` from the game returns to: `Modes` stays in its mode.
pub fn gameOrigin(s: *const Session) ControlsHost.Origin {
    return if (s.modes.view().mode == .game) .game_mode else .tui_mode;
}

/// The loaded game, named `name`, for the controls screen to open over.
pub fn over(s: *Session, name: []const u8, system: map.System) ControlsHost.Over {
    return .{ .engine = &s.game.?.engine, .name = name, .system = system };
}

/// Opens the controls screen from `origin`, over the loaded game if any.
pub fn openControls(s: *Session, origin: ControlsHost.Origin, game: ?ControlsHost.Over, t: i96) void {
    s.controls.view.frame.flag = s.modes.view().flag;
    const opened = s.controls.open(origin, game, t);
    std.debug.assert(opened.closed == null);
    s.controls_dirty = true;
}

/// One key to the open controls screen. When it closed (`closed`), the
/// host returns to that origin: `backToGame` for the game's.
pub fn controlsKey(s: *Session, in: keys.Input, t: i96) ControlsHost.Outcome {
    const o = s.controls.handle(in, t);
    if (o.redraw) s.controls_dirty = true;
    if (o.closed != null) s.controls_dirty = false;
    return o;
}

/// The controls screen closed back to the game: a full repaint over the
/// panel, at the window's size now, then `handoff` (Ctrl-C: the quit
/// prompt, as from the game), if any. Returns its outcome.
pub fn backToGame(s: *Session, handoff: ?keys.Event, t: i96) !Game.Outcome {
    try s.game.?.resumeView(s.term.window(), s.diag);
    const e = handoff orelse return .{};
    return s.gameKey(.{ .key = e }, t);
}

/// A termination signal came: nothing more is drawn (logged to `log`).
pub fn terminated(log: type) bool {
    if (!session.terminationRequested()) return false;
    log.info("termination signal; quitting", .{});
    return true;
}
