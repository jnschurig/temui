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
controls: ControlsHost = undefined,
controls_dirty: bool = false,
store: *state.Store,
term: *Terminal,
diag: *host.Diagnostic,

pub const Launch = struct {
    core: []const u8,
    rom: []const u8,
    overlay: bool,
    audio: bool,
    layout: statusline.Layout,
    panel_layout: statusline.Layout,
    save_dir: ?[]const u8,
    save_system: layout.System,
    system: map.System,
    kind: registry.Kind,
    env: *const std.process.Environ.Map,
};

pub fn gameConfig(l: Launch, t: *const cli.Tuning, term: *Terminal, level: state.Audio) Game.Config {
    return .{
        .core_path = l.core,
        .rom_path = l.rom,
        .speed = t.speed,
        .present_fps = t.present_fps.of(l.system),
        .detailed_stats = l.overlay,
        .audio = l.audio,
        .audio_buffer_ms = t.audio_buffer_ms,
        .audio_period_ms = t.audio_period_ms,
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
    s.term.watchdog.stop();
    s.game.?.stop();
    s.game = null;
}

pub fn loadedGame(s: *Session) ?*Game {
    return if (s.game) |*g| g else null;
}

pub fn tickGame(s: *Session, now: i96) !?i96 {
    const g = &s.game.?;
    try g.tick(now, &s.modes, s.diag);
    return time.earliest(g.deadline(g.clock().now()), s.modes.nextDeadline());
}

pub fn drawControls(s: *Session, game: ?*Game) !void {
    if (!s.controls_dirty) return;
    s.controls.draw(game, s.term.window()) catch |err| {
        s.diag.set("drawing failed: {t}", .{err});
        return err;
    };
    s.controls_dirty = false;
}

pub fn wait(s: *Session, deadline: ?i96, game: ?*Game, game_shown: bool, log: type) !?Events.Wake {
    const socket = if (game) |g| g.beforeWait(!game_shown or s.controls.isOpen()) else null;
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

pub fn serve(s: *Session, game: ?*Game, wake: Events.Wake, t: i96) Game.Outcome {
    const g = game orelse return .{};
    return g.serve(&s.modes, wake.control, t, &s.mfx);
}

pub fn resized(s: *Session, ws: ?caps.WinSize, game_shown: bool) !void {
    if (ws) |w| s.controls.resize(w.cols, w.rows);
    if (s.controls.isOpen()) {
        s.controls_dirty = true;
    } else if (game_shown) try s.game.?.resize(ws, s.diag);
}

pub fn feedKeys(s: *Session, wake: Events.Wake, t: i96, h: anytype, log: type) !bool {
    if (is_windows) {
        for (wake.keys) |in| if (try h.key(in, t)) return true;
        return false;
    }
    if (wake.input.len > 0) log.debug("input: \"{f}\"", .{std.ascii.hexEscape(wake.input, .lower)});
    var it = s.term.decoder.feed(wake.input, t);
    while (it.next()) |in| if (try h.key(in, t)) return true;
    if (s.term.decoder.expire(t)) |in| if (try h.key(in, t)) return true;
    return false;
}

pub fn afterKeys(s: *Session, paused: bool, t: i96) bool {
    if (!s.term.afterKeys(&s.modes, paused, t, &s.mfx)) return false;
    if (s.controls.isOpen()) {
        s.controls.view.frame.flag = s.modes.view().flag;
        s.controls_dirty = true;
    }
    return true;
}

pub fn gameKey(s: *Session, in: keys.Input, t: i96) Game.Outcome {
    return s.game.?.handle(&s.modes, in, t, &s.mfx);
}

pub fn tickModes(s: *Session, t: i96) Game.Outcome {
    s.modes.tick(t, &s.mfx);
    return s.applyEffects(t);
}

pub fn applyEffects(s: *Session, t: i96) Game.Outcome {
    return s.game.?.applyEffects(&s.mfx, t);
}

pub fn outcome(s: *Session, o: Game.Outcome, t: i96) Game.Outcome {
    if (o.recheck_keyboard) s.term.recheckKeyboard(t);
    if (o.audio_changed) if (s.game.?.audioLevel()) |l| s.store.setAudio(l, t);
    if (o.stay_paused) s.controls.was_running = false;
    return o;
}

pub fn gameOrigin(s: *const Session) ControlsHost.Origin {
    return if (s.modes.view().mode == .game) .game_mode else .tui_mode;
}

pub fn over(s: *Session, name: []const u8, system: map.System) ControlsHost.Over {
    return .{ .engine = &s.game.?.engine, .name = name, .system = system };
}

pub fn openControls(s: *Session, origin: ControlsHost.Origin, game: ?ControlsHost.Over, t: i96) void {
    s.controls.view.frame.flag = s.modes.view().flag;
    const opened = s.controls.open(origin, game, t);
    std.debug.assert(opened.closed == null);
    s.controls_dirty = true;
}

pub fn controlsKey(s: *Session, in: keys.Input, t: i96) ControlsHost.Outcome {
    const o = s.controls.handle(in, t);
    if (o.redraw) s.controls_dirty = true;
    if (o.closed != null) s.controls_dirty = false;
    return o;
}

pub fn backToGame(s: *Session, handoff: ?keys.Event, t: i96) !Game.Outcome {
    try s.game.?.resumeView(s.term.window(), s.diag);
    const e = handoff orelse return .{};
    return s.gameKey(.{ .key = e }, t);
}

pub fn terminated(log: type) bool {
    if (!session.terminationRequested()) return false;
    log.info("termination signal; quitting", .{});
    return true;
}
