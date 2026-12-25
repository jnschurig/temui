const std = @import("std");
const time = @import("time.zig");
const builtin = @import("builtin");
const cli = @import("cli.zig");
const host = @import("libretro/host.zig");
const Game = @import("play/Game.zig");
const Session = @import("play/Session.zig");
const ControlsHost = @import("controls/Host.zig");
const keys = @import("term/keys.zig");
const Terminal = @import("play/Terminal.zig");
const stats_line = @import("play/stats_line.zig");
const state = @import("state.zig");
const working = @import("fs/cwd.zig");
const path = @import("fs/path.zig");
const layout = @import("saves/layout.zig");
const session = @import("term/session.zig");

const log = std.log.scoped(.play);
const is_windows = builtin.os.tag == .windows;
const ns_per_s = std.time.ns_per_s;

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

    var store: state.Store = .open(gpa, io, env);
    defer {
        store.flush();
        store.deinit();
    }
    const level = store.startAudio(p.tuning.volume);
    const save_dir = try layout.saveDir(arena_state.allocator(), p.tuning.saves.dir, env);

    var cfg = Session.gameConfig(.{
        .core = p.core,
        .rom = p.rom,
        .overlay = p.overlay,
        .audio = p.audio,
        .layout = opts.status_line.game,
        .panel_layout = opts.status_line.browser,
        .save_dir = save_dir,
        .save_system = p.save_system,
        .system = p.system,
        .kind = .play,
        .env = env,
    }, &p.tuning, &term, level);
    cfg.system_dir = p.system_dir;
    cfg.save_dir = p.save_dir;
    cfg.options = p.options();
    cfg.paused = p.paused;
    cfg.state = if (p.state_file) |f| .{ .path = f, .arg = p.state.? } else null;
    var s: Session = .{ .modes = undefined, .store = &store, .term = &term, .diag = diag };
    const game = try s.startGame(gpa, io, cfg, diag);
    defer s.stopGame();
    try remember(gpa, io, env, &store, p.rom, p.core);

    const clock = game.clock();
    const ws = term.window();
    s.controls.init(gpa, io, opts.controls, p.tuning.keys, .{
        .cols = ws.cols,
        .rows = ws.rows,
        .basic_color = term.choice.backend == .ascii and term.choice.ascii_color == .none,
        .layout = opts.status_line.browser,
        .icons = term.icons,
    });
    defer s.controls.deinit();
    log.info("controls: {t}", .{p.system});
    const name = std.Io.Dir.path.stem(p.rom);
    s.modes = .init(.{ .path = term.path, .keys = p.tuning.keys, .mapping = s.controls.mapping(p.system), .game_name = name, .paused = p.paused, .quit_resumes = game.quitResumes() });
    if (opts.startup_notice.len > 0) s.modes.showNotice(opts.startup_notice, clock.now());
    const start = clock.now();
    const end_ns: ?i96 = if (p.duration_s) |d| start + @as(i96, @intFromFloat(d * ns_per_s)) else null;
    var l: Loop = .{ .s = &s, .end_ns = end_ns, .over = s.over(name, p.system) };

    l.run() catch |err| {
        if (!session.endRequested()) return err;
        log.info("{t}: the terminal is gone, or a termination signal came; ending gracefully", .{err});
    };

    game.writeResume();

    const now = clock.now();
    var buf: [stats_line.max_len]u8 = undefined;
    log.info("final stats: {s}", .{stats_line.format(&buf, game.status(now), stats_line.max_len)});
    try game.engine.stats().summary(summary, now);
    try game.audioSummary(summary);
    var lines = std.mem.tokenizeScalar(u8, summary.buffered(), '\n');
    while (lines.next()) |line| log.info("summary: {s}", .{line});
}

fn remember(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, store: *state.Store, rom: []const u8, core: []const u8) !void {
    const cwd = try working.logicalWorkingDir(gpa, io, env);
    defer gpa.free(cwd);
    const abs_rom = try path.join(gpa, cwd, rom, builtin.os.tag);
    defer gpa.free(abs_rom);
    const abs_core = try path.join(gpa, cwd, core, builtin.os.tag);
    defer gpa.free(abs_core);
    store.launched(null, abs_rom, abs_core);
}

const Loop = struct {
    s: *Session,
    end_ns: ?i96,
    over: ControlsHost.Over,

    fn run(l: *Loop) !void {
        const s = l.s;
        const game = s.loadedGame().?;
        while (true) {
            if (Session.terminated(log)) return;
            const now = game.clock().now();
            if (l.end_ns) |e| if (now >= e) return log.info("--duration reached", .{});

            var deadline: ?i96 = null;
            if (s.controls.isOpen()) {
                try s.drawControls(game);
            } else deadline = try s.tickGame(now);
            s.store.tick(now);

            deadline = time.earliest(deadline, l.end_ns);
            deadline = time.earliest(deadline, s.store.deadline());
            if (!is_windows) deadline = time.earliest(deadline, s.term.decoder.deadline());

            const wake = try s.wait(deadline, game, true, log) orelse return;
            const served = game.clock().now();
            if (l.finish(s.serve(game, wake, served), served)) return;
            if (wake.resized) try s.resized(s.term.events.winSize(), true);

            const t = game.clock().now();
            if (try s.feedKeys(wake, t, l, log)) return;
            _ = s.afterKeys(game.engine.paused(), t);
            const o = if (s.controls.isOpen()) s.applyEffects(t) else s.tickModes(t);
            if (l.finish(o, t)) return;
        }
    }

    pub fn key(l: *Loop, in: keys.Input, t: i96) !bool {
        const s = l.s;
        if (!s.controls.isOpen()) return l.finish(s.gameKey(in, t), t);
        const o = s.controlsKey(in, t);
        if (o.closed == null) return false;
        return l.finish(try s.backToGame(o.handoff, t), t);
    }

    fn finish(l: *Loop, o_in: Game.Outcome, t: i96) bool {
        const s = l.s;
        const o = s.outcome(o_in, t);
        std.debug.assert(!o.open_browser and !o.close_game);
        if (o.quit) return true;
        if (o.open_controls) s.openControls(s.gameOrigin(), l.over, t);
        return false;
    }
};
