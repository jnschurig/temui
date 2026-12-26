const std = @import("std");
const time = @import("time.zig");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cli = @import("cli.zig");
const dirs = @import("fs/dirs.zig");
const layout = @import("saves/layout.zig");
const log_mod = @import("log.zig");
const host = @import("libretro/host.zig");
const session = @import("term/session.zig");
const keys = @import("term/keys.zig");
const text = @import("term/text.zig");
const Game = @import("play/Game.zig");
const Session = @import("play/Session.zig");
const Modes = @import("play/Modes.zig");
const map = @import("controls/map.zig");
const ControlsHost = @import("controls/Host.zig");
const Terminal = @import("play/Terminal.zig");
const statusline = @import("ui/statusline.zig");
const Browser = @import("browse/Browser.zig");
const View = @import("browse/View.zig");
const panel = @import("ui/panel.zig");
const Reader = @import("browse/Reader.zig");
const Listing = @import("browse/Listing.zig");
const Installer = @import("browse/Installer.zig");
const path = @import("fs/path.zig");
const state = @import("state.zig");
const working = @import("fs/cwd.zig");
const fs_reason = @import("fs/reason.zig");
const resolve = @import("cores/resolve.zig");
const catalog = @import("cores/catalog.zig");
const CoreContext = @import("cores/Context.zig");
const commands = @import("cores/commands.zig");

const log = std.log.scoped(.app);
const os = builtin.os.tag;
const is_windows = os == .windows;
const ns_per_ms = std.time.ns_per_ms;

const startup_timeout_ns: i96 = 3 * std.time.ns_per_s;
const poll_ns: i96 = 100 * ns_per_ms;

pub fn run(
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    opts: *const cli.Options,
    cores_path: ?[]const u8,
    diag: *host.Diagnostic,
) !void {
    const b = &opts.browse;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var term: Terminal = undefined;
    try term.enter(arena, io, env, .{ .renderer = opts.video_renderer, .renderer_flag = opts.renderer_flag, .icons = opts.status_line.icons, .keyboard = b.keyboard, .what = "temui" }, diag);
    var term_up = true;
    defer if (term_up) term.leave();

    var store: state.Store = .open(gpa, io, env);
    defer store.deinit();
    const cwd = try working.logicalWorkingDir(gpa, io, env);
    defer gpa.free(cwd);
    const roms_dir: ?[]u8 = if (b.roms_dir) |d| try path.join(gpa, cwd, d, os) else null;
    defer if (roms_dir) |d| gpa.free(d);
    const last: ?OpenLast = if (b.open_last) try openLast(arena, io, store.state.last_rom, b.core.len > 0) else null;
    const saved: ?[]u8 = if (store.state.dir) |d| try arena.dupe(u8, d) else null;
    const first: ?StartDir = if (last) |l| .{ .path = l.dir, .what = .last_rom } else if (saved) |s| .{ .path = s, .what = .saved } else if (roms_dir) |r| .{ .path = r, .what = .roms_dir } else null;
    const save_dir = try layout.saveDir(arena, b.tuning.saves.dir, env);

    var a: App = .{
        .gpa = gpa,
        .io = io,
        .env = env,
        .opts = b,
        .game_layout = opts.status_line.game,
        .sess = .{ .modes = .init(.{ .path = term.path, .keys = b.tuning.keys, .browser = true }), .store = &store, .term = &term, .diag = diag },
        .reader = .init(io, std.heap.smp_allocator),
        .browser = .init(gpa, .{ .home = dirs.homeDir(os, dirs.envFromProcess(env)), .leader = b.tuning.keys.leader, .roms_dir = roms_dir }),
        .view = undefined,
        .out = .init(gpa),
        .save_dir = save_dir,
        .cores_path = cores_path,
        .first = first,
        .cwd = cwd,
        .startup = undefined,
    };
    defer a.browser.deinit();
    defer a.out.deinit();
    const ws = term.window();
    const frame: panel.Frame = .{
        .cols = ws.cols,
        .rows = ws.rows,
        .basic_color = term.choice.backend == .ascii and term.choice.ascii_color == .none,
        .flag = a.sess.modes.view().flag,
        .layout = opts.status_line.browser,
        .icons = term.icons,
    };
    a.view = .init(frame);
    a.sess.controls.init(gpa, io, opts.controls, b.tuning.keys, frame);
    defer a.sess.controls.deinit();
    defer a.shutdown();

    const now = a.now();
    const notice = if (last) |l| try joinNotices(arena, opts.startup_notice, l.notice) else opts.startup_notice;
    if (notice.len > 0) a.browser.setNoticeFor(notice, now, Modes.status_notice_ns);
    a.startup = .init(first != null, now);
    const start_dir = if (first) |f| f.path else cwd;
    if (first) |f| {
        log.info("starting in {s} {f}", .{ f.label(), text.escaped(start_dir) });
    } else log.info("no saved directory or roms.dir: starting in the working directory {f}", .{text.escaped(start_dir)});
    try a.browser.open(start_dir, .first, now, &a.fx);
    a.dirty = true;
    if (last) |l| if (l.launch) {
        log.info("roms.open_last: launching {f}", .{text.escaped(l.rom)});
        if (b.core.len > 0) {
            try a.launch(l.rom);
        } else {
            const rom = try gpa.dupe(u8, l.rom);
            const core = gpa.dupe(u8, l.core) catch |e| {
                gpa.free(rom);
                return e;
            };
            try a.switchTo(rom, core, false);
        }
        if (a.gameShown() and notice.len > 0) a.sess.modes.showNotice(notice, a.now());
    };

    if (a.loop()) |_| {} else |e| {
        if (session.endRequested()) {
            log.info("{t}: the terminal is gone, or a termination signal came; ending gracefully", .{e});
        } else {
            if (!a.reader.pending()) return e;
            const msg = if (diag.len > 0) diag.message() else @errorName(e);
            log.err("browser failed: {s}; a directory read is still running: exiting without waiting for it", .{msg});
            a.shutdown();
            term.leave();
            term_up = false;
            log_mod.deinit();
            std.debug.print("temui: {s}\n", .{msg});
            std.process.exit(1);
        }
    }

    if (a.game()) |g| g.writeResume();

    if (a.reader.pending()) {
        log.info("a directory read is still running; exiting without waiting for it", .{});
        a.shutdown();
        term.leave();
        term_up = false;
        log_mod.deinit();
        session.reraiseTermination();
        std.process.exit(0);
    }
    a.reader.deinit();
}

const StartDir = struct {
    path: []const u8,
    what: enum { last_rom, saved, roms_dir },

    fn label(s: StartDir) []const u8 {
        return switch (s.what) {
            .last_rom => "the last ROM's directory",
            .saved => "the saved directory",
            .roms_dir => "roms.dir",
        };
    }
};

const OpenLast = struct {
    dir: []const u8,
    rom: []const u8,
    core: []const u8,
    launch: bool,
    notice: []const u8 = "",
};

fn openLast(arena: Allocator, io: Io, saved: ?state.LastRom, core_flag: bool) Allocator.Error!?OpenLast {
    const lr = saved orelse {
        log.info("roms.open_last: no ROM played yet", .{});
        return null;
    };
    const dir = (path.parent(lr.path, os) orelse return null).dir;
    var l: OpenLast = .{ .dir = try arena.dupe(u8, dir), .rom = try arena.dupe(u8, lr.path), .core = try arena.dupe(u8, lr.core), .launch = false };
    const name = Io.Dir.path.basename(lr.path);
    if (try missing(arena, io, lr.path)) |why| {
        log.warn("roms.open_last: the last ROM {f} {s}; opening its directory", .{ text.escaped(lr.path), why });
        l.notice = try arena.print("Last ROM {s} {s}; showing its directory", .{ name, why });
    } else if (if (core_flag) null else try missing(arena, io, lr.core)) |why| {
        log.warn("roms.open_last: the core {f} of {f} {s}; opening its directory", .{ text.escaped(lr.core), text.escaped(lr.path), why });
        l.notice = try arena.print("Last ROM {s}: its core {s} {s}; showing its directory", .{ name, Io.Dir.path.basename(lr.core), why });
    } else l.launch = true;
    return l;
}

fn missing(arena: Allocator, io: Io, p: []const u8) Allocator.Error!?[]const u8 {
    const st = Io.Dir.cwd().statFile(io, p, .{}) catch |err| return switch (err) {
        error.FileNotFound => "is missing",
        else => try arena.print("can't be opened ({s})", .{fs_reason.of(err)}),
    };
    return if (st.kind == .directory) "is a directory" else null;
}

fn joinNotices(arena: Allocator, a: []const u8, b: []const u8) Allocator.Error![]const u8 {
    if (a.len == 0) return b;
    if (b.len == 0) return a;
    return std.mem.concat(arena, u8, &.{ b, "; ", a });
}

const Loaded = struct {
    rom: []u8,
    core: []u8,
    stem: []u8,
    system: map.System,
    shown: bool = true,
    was_running: bool = false,
};

const PendingLaunch = struct {
    rom: []u8,
    core: []const u8,
    system: ?catalog.System,
    installing: bool = false,
};

const App = struct {
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    opts: *const cli.Browse,
    game_layout: statusline.Layout,
    sess: Session,
    reader: Reader,
    browser: Browser,
    view: View,
    out: Io.Writer.Allocating,
    fx: Browser.Effects = .{},
    dirty: bool = false,
    backdrop_stale: bool = false,
    quit: bool = false,
    audio_level: ?state.Audio = null,
    cores_path: ?[]const u8,
    save_dir: ?[]const u8,
    installer: ?Installer = null,
    pending_launch: ?PendingLaunch = null,
    loaded: ?Loaded = null,
    first: ?StartDir,
    cwd: []const u8,
    startup: Startup,
    read_since: i96 = 0,
    startup_err: anyerror = error.Unexpected,

    fn now(a: *const App) i96 {
        return Io.Clock.awake.now(a.io).nanoseconds;
    }

    fn gameShown(a: *const App) bool {
        return if (a.loaded) |l| l.shown else false;
    }

    fn installing(a: *const App) bool {
        return if (a.installer) |i| i.job != null else false;
    }

    fn loop(a: *App) !void {
        const sess = &a.sess;
        while (true) {
            if (Session.terminated(log)) return;
            const now_ns = a.now();
            sess.store.tick(now_ns);
            try a.pollReader(now_ns);
            if (a.startup.active()) _ = try a.startupEvent(.tick, now_ns);
            if (a.installing()) try a.pollInstaller();
            if (!a.gameShown() and !sess.controls.isOpen()) a.browser.tick(now_ns, &a.fx);
            try a.applyEffects(now_ns);
            if (a.quit) return;

            var deadline: ?i96 = null;
            if (sess.controls.isOpen()) {
                try sess.drawControls(a.game());
            } else if (a.gameShown()) {
                deadline = try sess.tickGame(now_ns);
            } else {
                if (a.dirty) try a.draw();
                deadline = a.browser.nextDeadline();
            }
            if (a.reader.current != null or a.installing()) deadline = time.earliest(deadline, now_ns + poll_ns);
            if (a.startup.active()) deadline = time.earliest(deadline, a.startup.deadline);
            deadline = time.earliest(deadline, sess.store.deadline());
            if (!is_windows) deadline = time.earliest(deadline, sess.term.decoder.deadline());

            const wake = try sess.wait(deadline, a.game(), a.gameShown(), log) orelse return;
            const served = a.now();
            if (try a.gameOutcome(sess.serve(a.game(), wake, served), served)) return;
            if (wake.resized) if (sess.term.events.winSize()) |s| {
                a.view.frame.resize(s.cols, s.rows);
                if (!a.gameShown()) {
                    a.dirty = true;
                    a.backdrop_stale = true;
                }
                try sess.resized(s, a.gameShown());
            };

            const t = a.now();
            if (try sess.feedKeys(wake, t, a, log)) return;
            const paused = if (a.game()) |g| g.engine.paused() else false;
            if (sess.afterKeys(paused, t)) {
                if (a.gameShown()) {
                    if (try a.gameOutcome(sess.applyEffects(t), t)) return;
                } else {
                    sess.mfx.clear();
                    a.view.frame.flag = sess.modes.view().flag;
                    a.dirty = true;
                }
            }
            if (a.gameShown() and !sess.controls.isOpen()) {
                if (try a.gameOutcome(sess.tickModes(t), t)) return;
            }
        }
    }

    fn game(a: *App) ?*Game {
        return a.sess.loadedGame();
    }

    pub fn key(a: *App, in: keys.Input, t: i96) !bool {
        if (a.sess.controls.isOpen()) return a.controlsKey(in, t);
        if (a.gameShown()) return a.gameOutcome(a.sess.gameKey(in, t), t);
        try a.browser.handle(in, t, &a.fx);
        try a.applyEffects(t);
        return a.quit;
    }

    fn gameOutcome(a: *App, o_in: Game.Outcome, t: i96) !bool {
        const o = a.sess.outcome(o_in, t);
        if (o.audio_changed) if (a.game().?.audioLevel()) |l| {
            a.audio_level = l;
        };
        if (o.stay_paused) if (a.loaded) |*l| {
            l.was_running = false;
        };
        if (o.quit) {
            a.quit = true;
            return true;
        }
        if (o.open_browser) try a.openBrowser(t);
        if (o.close_game) try a.closeGame(t);
        if (o.open_controls) a.openControls(a.sess.gameOrigin(), t);
        return false;
    }

    fn openControls(a: *App, origin: ControlsHost.Origin, t: i96) void {
        const over: ?ControlsHost.Over = if (a.loaded) |l| a.sess.over(l.stem, l.system) else null;
        a.sess.openControls(origin, over, t);
    }

    fn controlsKey(a: *App, in: keys.Input, t: i96) !bool {
        const o = a.sess.controlsKey(in, t);
        const origin = o.closed orelse return false;
        if (origin != .browser) return a.gameOutcome(try a.sess.backToGame(o.handoff, t), t);
        a.dirty = true;
        a.backdrop_stale = true;
        if (o.handoff) |e| {
            try a.browser.handle(.{ .key = e }, t, &a.fx);
            try a.applyEffects(t);
        }
        return a.quit;
    }

    fn applyEffects(a: *App, t: i96) !void {
        while (a.fx.len > 0) {
            const batch = a.fx;
            a.fx.clear();
            const s = batch.slice();
            for (s, 0..) |e, i| switch (e) {
                .redraw => a.dirty = true,
                .read_dir => |p| try a.startRead(p, .{}, t),
                .complete => |p| try a.startRead(p, .{ .include_hidden = true }, t),
                .abandon_read => {
                    a.reader.abandon();
                    if (a.startup.active()) {
                        const replaced = for (s[i + 1 ..]) |later| {
                            if (later == .read_dir or later == .complete) break true;
                        } else false;
                        _ = try a.startupEvent(if (replaced) .took_over else .abandoned, t);
                    }
                },
                .launch => |p| try a.launch(p),
                .resume_game => try a.resumeGame(t),
                .open_controls => a.openControls(.browser, t),
                .install => try a.startInstall(),
                .install_declined => if (a.pending_launch) |pl| {
                    log.info("launch of {f} dropped: {s} not installed", .{ text.escaped(pl.rom), pl.core });
                    a.dropPendingLaunch();
                },
                .cancel_install => a.cancelInstall(t),
                .quit => a.quit = true,
            };
        }
    }

    fn launch(a: *App, rom_in: []const u8) !void {
        const rom = try a.gpa.dupe(u8, rom_in);
        var owned = true;
        defer if (owned) a.gpa.free(rom);

        var why: resolve.Reason = .{};
        const outcome = a.resolveCore(rom, &why) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.Reported => return a.launchFailed(rom, why.message(), false),
            else => {
                log.err("checking the installed cores for {f}: {t}", .{ text.escaped(rom), e });
                return a.launchFailed(rom, @errorName(e), false);
            },
        };
        switch (outcome) {
            .path => |core| {
                owned = false;
                try a.switchTo(rom, core, false);
            },
            .not_installed => |ni| {
                const platform: catalog.Platform = .native();
                if (platform.buildbotDir() == null) return a.launchFailed(rom, commands.windows_aarch64_msg, false);
                log.info("{f}: {s} isn't installed; asking to install it", .{ text.escaped(rom), ni.core });
                owned = false;
                a.dropPendingLaunch();
                a.pending_launch = .{ .rom = rom, .core = ni.core, .system = ni.system };
                try a.browser.askInstall(ni.core, !platform.signed(), &a.fx);
            },
        }
    }

    fn switchTo(a: *App, rom: []u8, core: []u8, installed: bool) !void {
        const stopped = a.loaded != null;
        if (stopped) {
            a.game().?.writeResume();
            a.stopGame();
        }
        try a.startGame(rom, core, installed, stopped);
    }

    fn resolveCore(a: *App, rom: []const u8, why: *resolve.Reason) !resolve.Outcome {
        const cores = try resolve.openCoresFor(a.io, a.cores_path, a.opts.core, why);
        defer resolve.closeCores(cores);
        return resolve.resolveOutcome(a.gpa, cores, a.opts.core, rom, why);
    }

    fn startGame(a: *App, rom: []u8, core: []u8, installed: bool, stopped: bool) !void {
        var keep = false;
        defer if (!keep) {
            a.gpa.free(core);
            a.gpa.free(rom);
        };
        var diag: host.Diagnostic = .{};
        const system: map.System = .forRom(rom, a.opts.core);
        const level = a.audio_level orelse a.sess.store.startAudio(a.opts.tuning.volume);
        const started = a.sess.startGame(a.gpa, a.io, Session.gameConfig(.{
            .core = core,
            .rom = rom,
            .overlay = a.opts.overlay,
            .audio = a.opts.audio,
            .layout = a.game_layout,
            .panel_layout = a.view.frame.layout,
            .save_dir = a.save_dir,
            .save_system = .forRom(rom, a.opts.core),
            .system = system,
            .kind = .browser,
            .env = a.env,
        }, &a.opts.tuning, a.sess.term, level), &diag) catch |e| {
            if (e == error.OutOfMemory) return e;
            const msg = if (diag.len > 0) diag.message() else @errorName(e);
            return a.launchFailed(rom, msg, stopped);
        };
        const stem = a.gpa.dupe(u8, Io.Dir.path.stem(rom)) catch |e| {
            a.sess.stopGame();
            return e;
        };
        keep = true;
        a.loaded = .{ .rom = rom, .core = core, .stem = stem, .system = system };
        log.info("launched {f} with {f}{s}", .{ text.escaped(rom), text.escaped(core), if (installed) " (installed just now)" else "" });
        log.info("controls: {t}", .{system});
        try a.browser.setLoaded(rom, stem);
        a.sess.modes.prepareLaunch(stem, a.sess.controls.mapping(system), started.quitResumes());
        try started.resumeView(a.sess.term.window(), a.sess.diag);

        const dir = if (path.parent(rom, os)) |p| p.dir else null;
        const abs_core = try path.join(a.gpa, a.cwd, core, os);
        defer a.gpa.free(abs_core);
        a.sess.store.launched(dir, rom, abs_core);
    }

    fn stopGame(a: *App) void {
        const l = a.loaded orelse return;
        log.info("stopping {f}", .{text.escaped(l.rom)});
        a.sess.stopGame();
        a.browser.clearLoaded();
        a.sess.modes.config.game_name = "";
        a.sess.modes.config.quit_resumes = false;
        a.gpa.free(l.rom);
        a.gpa.free(l.core);
        a.gpa.free(l.stem);
        a.loaded = null;
        a.dirty = true;
    }

    fn openBrowser(a: *App, t: i96) !void {
        const l = &(a.loaded orelse return);
        const engine = &a.game().?.engine;
        l.was_running = !engine.paused();
        if (l.was_running) engine.apply(.pause, t);
        for (0..host.max_ports) |port| engine.apply(.{ .set_input = .{ .port = @intCast(port), .buttons = @splat(false) } }, t);
        log.info("to the browser: game paused{s}", .{if (l.was_running) "" else " (it already was)"});
        l.shown = false;
        a.backdrop_stale = true;
        a.view.frame.flag = a.sess.modes.view().flag;
        a.dirty = true;

        if (a.browser.pending != null) {
            a.reader.abandon();
            a.browser.dropRead(&a.fx);
        }
        const p = path.parent(l.rom, os) orelse return;
        const name = try a.gpa.dupe(u8, p.child_name);
        a.browser.open(p.dir, .{ .name = name }, t, &a.fx) catch |e| {
            a.gpa.free(name);
            return e;
        };
    }

    fn closeGame(a: *App, t: i96) !void {
        const l = a.loaded orelse return;
        log.info("closing {f}", .{text.escaped(l.rom)});
        if (a.sess.controls.isOpen()) {
            a.sess.controls.gameGone();
            a.sess.controls_dirty = true;
        }
        if (!l.shown) {
            a.game().?.writeResume();
            a.backdrop_stale = true;
            return a.stopGame();
        }
        const p = path.parent(l.rom, os);
        const dir = if (p) |x| try a.gpa.dupe(u8, x.dir) else null;
        defer if (dir) |d| a.gpa.free(d);
        const name = if (p) |x| try a.gpa.dupe(u8, x.child_name) else null;
        errdefer if (name) |n| a.gpa.free(n);

        a.game().?.writeResume();
        a.stopGame();
        a.view.frame.flag = a.sess.modes.view().flag;
        if (a.browser.pending != null) {
            a.reader.abandon();
            a.browser.dropRead(&a.fx);
        }
        if (dir) |d| try a.browser.open(d, .{ .name = name.? }, t, &a.fx);
    }

    fn resumeGame(a: *App, t: i96) !void {
        const l = &(a.loaded orelse return);
        if (l.shown) return;
        l.shown = true;
        const g = a.game().?;
        try g.resumeView(a.sess.term.window(), a.sess.diag);
        if (l.was_running) g.engine.apply(.@"resume", t);
        log.info("back to the game{s}", .{if (l.was_running) ", running" else ", paused"});
    }

    fn launchFailed(a: *App, rom: []const u8, reason: []const u8, stopped: bool) !void {
        log.err("cannot launch {f}: {f}", .{ text.escaped(rom), text.escaped(reason) });
        var first: text.Message(256) = .{};
        first.set("Cannot launch {s}", .{Io.Dir.path.stem(rom)});
        if (stopped) {
            try a.browser.showError(&.{ first.message(), reason, "No game is loaded." }, &a.fx);
        } else try a.browser.showError(&.{ first.message(), reason }, &a.fx);
    }

    fn dropPendingLaunch(a: *App) void {
        const pl = a.pending_launch orelse return;
        a.gpa.free(pl.rom);
        a.pending_launch = null;
    }

    fn startInstall(a: *App) !void {
        const pl = a.pending_launch orelse return;
        var why: text.Message(256) = .{};
        const inst = a.getInstaller(&why) orelse {
            defer a.dropPendingLaunch();
            return a.launchFailed(pl.rom, why.message(), false);
        };
        const started = inst.start(pl.core, pl.system) catch |e| {
            if (e == error.OutOfMemory) return e;
            log.err("cannot start the install of {s}: {t}", .{ pl.core, e });
            defer a.dropPendingLaunch();
            return a.launchFailed(pl.rom, @errorName(e), false);
        };
        switch (started) {
            .started => {
                a.pending_launch.?.installing = true;
                try a.browser.installStarted(pl.core, &a.fx);
            },
            .refused => |msg| {
                defer a.dropPendingLaunch();
                try a.launchFailed(pl.rom, msg, false);
            },
            .busy => {
                log.info("install of {s} not started: a cancelled one is still ending", .{pl.core});
                a.dropPendingLaunch();
                a.browser.setNotice("A cancelled install is still ending; try again in a moment", a.now());
                a.dirty = true;
            },
        }
    }

    fn getInstaller(a: *App, why: *text.Message(256)) ?*Installer {
        if (a.installer) |*i| return i;
        const cores_path = a.cores_path orelse {
            why.set("no cores directory (home directory not set)", .{});
            return null;
        };
        const source = CoreContext.Source.fromProcess(a.env, a.opts.buildbot_url) catch {
            why.set("{f}", .{CoreContext.badBaseUrl(a.env.get(CoreContext.base_url_env).?)});
            return null;
        };
        a.installer = .init(.{ .io = a.io, .gpa = a.gpa, .cores_path = cores_path, .source = source });
        return &a.installer.?;
    }

    fn cancelInstall(a: *App, t: i96) void {
        if (a.installer) |*inst| inst.cancel();
        const pl = a.pending_launch orelse return;
        log.info("install of {s} cancelled; {f} not launched", .{ pl.core, text.escaped(pl.rom) });
        a.dropPendingLaunch();
        a.browser.setNotice("Install cancelled", t);
        a.dirty = true;
    }

    fn installingLaunch(a: *App) ?PendingLaunch {
        const pl = a.pending_launch orelse return null;
        return if (pl.installing) pl else null;
    }

    fn pollInstaller(a: *App) !void {
        const inst = &(a.installer orelse return);
        switch (inst.poll()) {
            .idle => {},
            .running => |r| if (a.installingLaunch() != null) try a.browser.installProgress(r.received, r.total, &a.fx),
            .done => {
                const pl = a.installingLaunch() orelse return log.info("a cancelled install ended", .{});
                a.browser.installEnded(&a.fx);
                a.pending_launch = null;
                log.info("installed {s}; launching {f}", .{ pl.core, text.escaped(pl.rom) });
                var why: resolve.Reason = .{};
                const outcome = a.resolveCore(pl.rom, &why) catch |e| {
                    defer a.gpa.free(pl.rom);
                    if (e == error.OutOfMemory) return e;
                    return a.launchFailed(pl.rom, if (e == error.Reported) why.message() else @errorName(e), false);
                };
                switch (outcome) {
                    .path => |core| try a.switchTo(pl.rom, core, true),
                    .not_installed => {
                        defer a.gpa.free(pl.rom);
                        try a.launchFailed(pl.rom, "the core was installed but can't be found", false);
                    },
                }
            },
            .failed => |msg| {
                const pl = a.installingLaunch() orelse return log.info("a cancelled install ended", .{});
                a.browser.installEnded(&a.fx);
                defer a.dropPendingLaunch();
                log.err("install of {s} failed: {s}", .{ pl.core, msg });
                try a.launchFailed(pl.rom, msg, false);
            },
            .canceled => log.info("a cancelled install ended", .{}),
        }
    }

    fn shutdown(a: *App) void {
        if (a.installer) |*inst| {
            if (inst.job != null) log.info("quitting: cancelling the install", .{});
            inst.cancel();
            inst.join();
        }
        a.dropPendingLaunch();
        a.stopGame();
        a.sess.store.flush();
    }

    fn startRead(a: *App, p: []const u8, opts: Listing.Options, t: i96) !void {
        const started = a.reader.start(p, opts) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                log.err("cannot start a reader thread for {f}: {t}", .{ text.escaped(p), err });
                return a.browser.readFailed(err, &a.fx);
            },
        };
        switch (started) {
            .started => a.read_since = t,
            .readopted => log.info("waiting for the earlier read of {f}", .{text.escaped(p)}),
            .busy => a.browser.readBusy(t, &a.fx),
        }
    }

    fn pollReader(a: *App, t: i96) !void {
        switch (a.reader.poll()) {
            .idle => {},
            .reading => |entries| a.browser.readProgress(entries, t, &a.fx),
            .done => |listing| {
                const dir = a.browser.pending.?.path;
                log.info("read {f}: {d} entries{s} in {d} ms", .{
                    text.escaped(dir),                             listing.entries.len,
                    if (listing.truncated) " (truncated)" else "", @divTrunc(t - a.read_since, ns_per_ms),
                });
                if (a.startup.active()) _ = try a.startupEvent(.done, t);
                try a.browser.listingReady(listing, &a.fx);
            },
            .failed => |err| {
                if (a.startup.active()) {
                    a.startup_err = err;
                    if (!try a.startupEvent(.failed, t)) return;
                }
                try a.browser.readFailed(err, &a.fx);
            },
        }
    }

    fn startupEvent(a: *App, ev: Startup.Event, t: i96) !bool {
        switch (a.startup.step(ev, t)) {
            .accept => return true,
            .wait, .stop => {},
            .fallback => |why| {
                const f = a.first.?;
                const dir = f.path;
                const what: []const u8 = if (f.what == .roms_dir) "roms.dir " else "";
                var msg: text.Message(256) = .{};
                switch (why) {
                    .slow => {
                        a.reader.abandon();
                        a.browser.dropRead(&a.fx);
                        log.warn("{s} {f} didn't answer within 3 s; opening the working directory", .{ f.label(), text.escaped(dir) });
                        msg.set("{s}{s} didn't answer within 3 s; showing the working directory", .{ what, dir });
                    },
                    .failed => {
                        a.browser.dropRead(&a.fx);
                        const reason = Listing.reason(a.startup_err);
                        log.warn("cannot read {s} {f}: {s}; opening the working directory", .{ f.label(), text.escaped(dir), reason });
                        msg.set("Cannot read {s}{s}: {s}; showing the working directory", .{ what, dir, reason });
                    },
                    .abandoned => {
                        log.info("stopped reading {s} {f}; opening the working directory", .{ f.label(), text.escaped(dir) });
                        msg.set("Stopped reading {s}{s}; showing the working directory", .{ what, dir });
                    },
                }
                a.browser.setNotice(msg.message(), t);
                try a.browser.open(a.cwd, .first, t, &a.fx);
            },
            .give_up => {
                log.warn("the working directory {f} didn't answer within 3 s", .{text.escaped(a.cwd)});
                a.reader.abandon();
                try a.browser.readFailed(error.Timeout, &a.fx);
            },
        }
        return false;
    }

    fn draw(a: *App) !void {
        Game.showPanel(a.game(), &a.view.frame, a.sess.term.window(), &a.backdrop_stale) catch |e| {
            a.sess.diag.set("drawing failed: {t}", .{e});
            return e;
        };
        a.out.clearRetainingCapacity();
        try a.view.draw(&a.out.writer, &a.browser);
        session.writeOut(a.out.written()) catch |err| {
            a.sess.diag.set("drawing failed: {t}", .{err});
            return err;
        };
        a.dirty = false;
    }
};

const Startup = struct {
    stage: Stage,
    deadline: i96,

    pub const Stage = enum { first, cwd, done };

    pub const Event = enum {
        done,
        failed,
        abandoned,
        took_over,
        tick,
    };

    pub const Why = enum { failed, slow, abandoned };

    pub const Action = union(enum) {
        wait,
        accept,
        stop,
        fallback: Why,
        give_up,
    };

    pub fn init(has_first: bool, now: i96) Startup {
        return .{ .stage = if (has_first) .first else .cwd, .deadline = now + startup_timeout_ns };
    }

    pub fn active(s: *const Startup) bool {
        return s.stage != .done;
    }

    pub fn step(s: *Startup, ev: Event, now: i96) Action {
        const stage = s.stage;
        if (stage == .done) return .wait;
        switch (ev) {
            .tick => if (now < s.deadline) return .wait,
            .done => {
                s.stage = .done;
                return .accept;
            },
            .took_over => {
                s.stage = .done;
                return .stop;
            },
            .failed, .abandoned => {},
        }
        if (stage == .first) {
            s.stage = .cwd;
            s.deadline = now + startup_timeout_ns;
            return .{ .fallback = switch (ev) {
                .tick => .slow,
                .failed => .failed,
                .abandoned => .abandoned,
                .done, .took_over => unreachable,
            } };
        }
        s.stage = .done;
        return switch (ev) {
            .tick => .give_up,
            .failed => .accept,
            .abandoned => .stop,
            .done, .took_over => unreachable,
        };
    }
};

const testing = std.testing;
const logs = @import("testing/logs.zig");
const s_ns = std.time.ns_per_s;

test "startup: the saved directory read in time is used" {
    var s: Startup = .init(true, 0);
    try testing.expectEqual(Startup.Action.wait, s.step(.tick, 2 * s_ns));
    try testing.expectEqual(Startup.Action.accept, s.step(.done, 2 * s_ns));
    try testing.expect(!s.active());
}

test "startup: a missing saved directory falls back to the working directory" {
    var s: Startup = .init(true, 0);
    try testing.expectEqual(Startup.Action{ .fallback = .failed }, s.step(.failed, s_ns));
    try testing.expectEqual(Startup.Stage.cwd, s.stage);
    try testing.expectEqual(Startup.Action.wait, s.step(.tick, 3 * s_ns));
    try testing.expectEqual(Startup.Action.accept, s.step(.done, 3 * s_ns));
    try testing.expect(!s.active());
}

test "startup: a slow saved directory is dropped after 3 s, then the working directory read" {
    var s: Startup = .init(true, 0);
    try testing.expectEqual(Startup.Action.wait, s.step(.tick, startup_timeout_ns - 1));
    try testing.expectEqual(Startup.Action{ .fallback = .slow }, s.step(.tick, startup_timeout_ns));
    try testing.expectEqual(2 * startup_timeout_ns, s.deadline);
    try testing.expectEqual(Startup.Action.accept, s.step(.done, startup_timeout_ns + s_ns));
}

test "startup: the working directory failing too shows it can't be read" {
    var s: Startup = .init(true, 0);
    _ = s.step(.failed, 0);
    try testing.expectEqual(Startup.Action.accept, s.step(.failed, s_ns));
    try testing.expect(!s.active());
    s = .init(false, 0);
    try testing.expectEqual(Startup.Stage.cwd, s.stage);
    try testing.expectEqual(Startup.Action.wait, s.step(.tick, startup_timeout_ns - 1));
    try testing.expectEqual(Startup.Action.give_up, s.step(.tick, startup_timeout_ns));
    try testing.expect(!s.active());
    try testing.expectEqual(Startup.Action.wait, s.step(.tick, 10 * startup_timeout_ns));
}

test "startup: Esc falls back from the saved directory; the path prompt takes over" {
    var s: Startup = .init(true, 0);
    try testing.expectEqual(Startup.Action{ .fallback = .abandoned }, s.step(.abandoned, s_ns));
    try testing.expectEqual(Startup.Action.stop, s.step(.abandoned, s_ns));
    s = .init(true, 0);
    try testing.expectEqual(Startup.Action.stop, s.step(.took_over, s_ns));
    try testing.expectEqual(Startup.Action.wait, s.step(.tick, 10 * startup_timeout_ns));
}

test "openLast: nothing played; the ROM or its core missing; --core skips the core check" {
    if (is_windows) return error.SkipZigTest;
    const lv = logs.quiet();
    defer logs.restore(lv);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "game.sfc", .data = "rom" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "core.so", .data = "core" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const rom = try Io.Dir.path.join(arena, &.{ root, "game.sfc" });
    const core = try Io.Dir.path.join(arena, &.{ root, "core.so" });
    const gone = try Io.Dir.path.join(arena, &.{ root, "gone.sfc" });

    try testing.expectEqual(null, try openLast(arena, testing.io, null, false));

    const ok = (try openLast(arena, testing.io, .{ .path = rom, .core = core }, false)).?;
    try testing.expect(ok.launch);
    try testing.expectEqualStrings(root, ok.dir);
    try testing.expectEqualStrings("", ok.notice);

    const no_rom = (try openLast(arena, testing.io, .{ .path = gone, .core = core }, false)).?;
    try testing.expect(!no_rom.launch);
    try testing.expectEqualStrings(root, no_rom.dir);
    try testing.expectEqualStrings("Last ROM gone.sfc is missing; showing its directory", no_rom.notice);

    const no_core = (try openLast(arena, testing.io, .{ .path = rom, .core = gone }, false)).?;
    try testing.expect(!no_core.launch);
    try testing.expectEqualStrings("Last ROM game.sfc: its core gone.sfc is missing; showing its directory", no_core.notice);
    try testing.expect((try openLast(arena, testing.io, .{ .path = rom, .core = gone }, true)).?.launch);

    const dir = (try openLast(arena, testing.io, .{ .path = root, .core = core }, false)).?;
    try testing.expect(!dir.launch);
    try testing.expect(std.mem.endsWith(u8, dir.notice, " is a directory; showing its directory"));
}

test "joinNotices: the open-last notice first" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("x", try joinNotices(a, "", "x"));
    try testing.expectEqualStrings("y", try joinNotices(a, "y", ""));
    try testing.expectEqualStrings("x; y", try joinNotices(a, "y", "x"));
}
