//! Bare `temui`: the ROM browser and at most one game over one terminal
//! session (roadmap 08, D15).
//!
//! One thread, one loop (D8), as in `play`: the terminal side is shared
//! (`play/Terminal.zig`), and the loop alone touches the terminal and the
//! browser's state. Directories are read on the `Reader`'s threads, which
//! hand results back through `poll`; while a read is pending the loop
//! wakes every 100 ms to poll it.
//!
//! Startup opens the directory a ROM was last launched from (the state
//! file), else `roms.dir`, else the working directory. A first choice that
//! can't be read, or isn't read within 3 s, is dropped for the working
//! directory, under the same 3 s rule (`Startup`).
//!
//! Quitting never waits for a stuck read: while one is still running, `run`
//! restores the terminal, closes the log and exits the process instead of
//! returning, so `main` never tears down the `io` a reader thread may still
//! be inside.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cli = @import("cli.zig");
const paths = @import("paths.zig");
const log_mod = @import("log.zig");
const host = @import("libretro/host.zig");
const caps = @import("term/caps.zig");
const session = @import("term/session.zig");
const keys = @import("term/keys.zig");
const text = @import("play/text.zig");
const Game = @import("play/Game.zig");
const Modes = @import("play/Modes.zig");
const Terminal = @import("play/Terminal.zig");
const stdio = @import("play/stdio.zig");
const statusline = @import("play/statusline.zig");
const Browser = @import("browse/Browser.zig");
const View = @import("browse/View.zig");
const Reader = @import("browse/Reader.zig");
const Listing = @import("browse/Listing.zig");
const Installer = @import("browse/Installer.zig");
const path = @import("browse/path.zig");
const state = @import("browse/state.zig");
const resolve = @import("cores/resolve.zig");
const catalog = @import("cores/catalog.zig");
const CoreContext = @import("cores/Context.zig");
const commands = @import("cores/commands.zig");
const sig = @import("cores/sig.zig");
const fetch = @import("cores/fetch.zig");

const log = std.log.scoped(.app);
const os = builtin.os.tag;
const is_windows = os == .windows;
const ns_per_ms = std.time.ns_per_ms;

/// How long the startup read of a directory may take before it is dropped.
pub const startup_timeout_ns: i96 = 3 * std.time.ns_per_s;
/// How often a pending read or a running install is polled.
const poll_ns: i96 = 100 * ns_per_ms;

/// Runs the browser until the user quits. On failure `diag` says why, with
/// the terminal restored. `error.Interrupted`: Ctrl-C during detection.
pub fn run(
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    opts: *const cli.Options,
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

    var state_dir = openStateDir(gpa, io, env);
    defer if (state_dir) |*d| d.close(io);
    const saved = loadSaved(io, gpa, state_dir);
    defer if (saved) |s| gpa.free(s);
    const cwd = try workingDir(gpa, io, env);
    defer gpa.free(cwd);
    const roms_dir: ?[]u8 = if (b.roms_dir) |d| try path.join(gpa, cwd, d, os) else null;
    defer if (roms_dir) |d| gpa.free(d);
    const first: ?StartDir = if (saved) |s| .{ .path = s, .what = .saved } else if (roms_dir) |r| .{ .path = r, .what = .roms_dir } else null;
    const cores_path: ?[]const u8 = paths.coresDir(arena, os, paths.envFromProcess(env)) catch |err| switch (err) {
        error.NoHomeDirectory => null,
        error.OutOfMemory => return err,
    };

    var a: App = .{
        .gpa = gpa,
        .io = io,
        .env = env,
        .opts = b,
        .game_layout = opts.status_line.game,
        .diag = diag,
        .term = &term,
        .modes = .init(.{ .path = term.path, .mode_key = b.mode_key, .leader = b.leader, .browser = true }),
        // Reads outlive `gpa` when stuck: they use their own allocator.
        .reader = .init(io, std.heap.smp_allocator),
        .browser = .init(gpa, .{ .home = home(env), .leader = b.leader, .roms_dir = roms_dir }),
        .view = undefined,
        .out = .init(gpa),
        .state_dir = state_dir,
        .cores_path = cores_path,
        .first = first,
        .cwd = cwd,
        .startup = undefined,
    };
    defer a.browser.deinit();
    defer a.out.deinit();
    // Before the terminal is left: cores print in `retro_deinit` too.
    defer a.shutdown();
    const ws = term.window();
    a.view = .init(.{
        .cols = ws.cols,
        .rows = ws.rows,
        .basic_color = term.choice.backend == .ascii and term.choice.ascii_color == .none,
        .flag = a.modes.view().flag,
        .layout = opts.status_line.browser,
        .icons = term.icons,
    });

    const now = a.now();
    if (opts.startup_notice.len > 0) a.browser.setNoticeFor(opts.startup_notice, now, Modes.status_notice_ns);
    a.startup = .init(first != null, now);
    const start_dir = if (first) |f| f.path else cwd;
    if (first) |f| {
        log.info("starting in {s} {f}", .{ f.label(), text.escaped(start_dir) });
    } else log.info("no saved directory or roms.dir: starting in the working directory {f}", .{text.escaped(start_dir)});
    try a.browser.open(start_dir, .first, now, &a.fx);
    a.dirty = true;

    a.loop() catch |e| {
        if (!a.reader.pending()) return e;
        // As below: a stuck read keeps `main` from tearing down `io`.
        const msg = if (diag.len > 0) diag.message() else @errorName(e);
        log.err("browser failed: {s}; a directory read is still running: exiting without waiting for it", .{msg});
        a.shutdown();
        term.leave();
        term_up = false;
        log_mod.deinit();
        std.debug.print("temui: {s}\n", .{msg});
        std.process.exit(1);
    };

    if (a.reader.pending()) {
        // A thread may be inside a call that never returns (a hard NFS
        // mount): don't let `main` tear down what it uses.
        log.info("a directory read is still running; exiting without waiting for it", .{});
        a.shutdown();
        term.leave();
        term_up = false;
        log_mod.deinit();
        std.process.exit(0);
    }
    a.reader.deinit();
}

/// Startup's first choice, ahead of the working directory.
const StartDir = struct {
    path: []const u8,
    what: enum { saved, roms_dir },

    fn label(s: StartDir) []const u8 {
        return switch (s.what) {
            .saved => "the saved directory",
            .roms_dir => "roms.dir",
        };
    }
};

/// The loaded game, if any (D5: at most one).
const Loaded = struct {
    /// The ROM's logical path. Owned.
    rom: []u8,
    /// The library it was loaded with. Owned.
    core: []u8,
    /// Its name, for `Modes`' prompts. Owned.
    stem: []u8,
    /// The game is on screen; else the browser is, over it.
    shown: bool = true,
    /// The game was running when the browser was opened over it: going
    /// back resumes it.
    was_running: bool = false,
};

/// A launch waiting for its core's install: the confirmation, then the
/// install itself.
const PendingLaunch = struct {
    /// Owned.
    rom: []u8,
    /// Points into `--core` or static memory.
    core: []const u8,
    system: ?catalog.System,
    /// Its install has started: the job's result is this launch's.
    installing: bool = false,
};

const App = struct {
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    opts: *const cli.Browse,
    /// `status_line.game`, for launched games.
    game_layout: statusline.Layout,
    diag: *host.Diagnostic,
    term: *Terminal,
    modes: Modes,
    reader: Reader,
    browser: Browser,
    view: View,
    /// The frame being drawn, sent in one write.
    out: Io.Writer.Allocating,
    fx: Browser.Effects = .{},
    mfx: Modes.Effects = .{},
    /// Something the browser shows changed: draw before the next wait.
    dirty: bool = false,
    /// The game behind the browser must be drawn again (the browser was
    /// just opened over it, or the window changed size).
    backdrop_stale: bool = false,
    quit: bool = false,
    state_dir: ?Io.Dir,
    /// Null without a home directory.
    cores_path: ?[]const u8,
    /// Created by the first install.
    installer: ?Installer = null,
    pending_launch: ?PendingLaunch = null,
    /// `game` is started.
    loaded: ?Loaded = null,
    /// Valid while `loaded` is set. Never moves: `App` doesn't.
    game: Game = undefined,
    /// The saved directory, else `roms.dir`, if any.
    first: ?StartDir,
    /// The working directory (logical).
    cwd: []const u8,
    startup: Startup,
    /// When the current read started, for its log line.
    read_since: i96 = 0,
    /// Why the first choice's read failed, for the fallback's notice.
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
        const decoder = &a.term.decoder;
        while (true) {
            const now_ns = a.now();
            try a.pollReader(now_ns);
            if (a.startup.active()) _ = try a.startupEvent(.tick, now_ns);
            if (a.installing()) try a.pollInstaller();
            if (!a.gameShown()) a.browser.tick(now_ns, &a.fx);
            try a.applyEffects(now_ns);
            if (a.quit) return;

            var deadline: ?i96 = null;
            if (a.gameShown()) {
                try a.game.tick(now_ns, a.modes.view(), a.diag);
                const after = a.now();
                deadline = a.game.deadline(after);
                deadline = earliest(deadline, a.modes.nextDeadline());
            } else {
                if (a.dirty) try a.draw();
                deadline = a.browser.nextDeadline();
            }
            if (a.reader.current != null or a.installing()) deadline = earliest(deadline, now_ns + poll_ns);
            if (a.startup.active()) deadline = earliest(deadline, a.startup.deadline);
            if (!is_windows) deadline = earliest(deadline, decoder.deadline());

            try a.term.armWatchdog(a.diag);
            const wake = a.term.events.wait(deadline) catch |err| {
                a.diag.set("waiting for input failed: {t}", .{err});
                return err;
            };
            if (wake.eof) {
                log.info("terminal input closed; quitting", .{});
                return;
            }
            if (wake.resized) if (a.term.events.winSize()) |s| {
                a.view.resize(s.cols, s.rows);
                if (a.gameShown()) try a.game.resize(s, a.diag) else {
                    a.dirty = true;
                    a.backdrop_stale = true;
                }
            };
            if (wake.stdio_ready) if (a.term.drainPtr()) |d| d.drain(stdio.LogSink{});

            const t = a.now();
            if (is_windows) {
                for (wake.keys) |in| if (try a.key(in, t)) return;
            } else {
                if (wake.input.len > 0) log.debug("input: \"{f}\"", .{std.ascii.hexEscape(wake.input, .lower)});
                var it = decoder.feed(wake.input, t);
                while (it.next()) |in| if (try a.key(in, t)) return;
                if (decoder.expire(t)) |in| if (try a.key(in, t)) return;
                const paused = if (a.loaded != null) a.game.engine.paused() else false;
                if (a.term.afterKeys(&a.modes, paused, t, &a.mfx)) {
                    if (a.gameShown()) {
                        if (try a.gameOutcome(a.game.applyEffects(&a.mfx, t), t)) return;
                    } else {
                        // The game, if any, is paused already.
                        a.mfx.clear();
                        a.view.cfg.flag = a.modes.view().flag;
                        a.dirty = true;
                    }
                }
            }
            if (a.gameShown()) {
                a.modes.tick(t, &a.mfx);
                if (try a.gameOutcome(a.game.applyEffects(&a.mfx, t), t)) return;
            }
        }
    }

    /// One key to the game or the browser, whichever is shown. Returns true
    /// to quit.
    fn key(a: *App, in: keys.Input, t: i96) !bool {
        if (a.gameShown()) return a.gameOutcome(a.game.handle(&a.modes, in, t, &a.mfx), t);
        try a.browser.handle(in, t, &a.fx);
        try a.applyEffects(t);
        return a.quit;
    }

    /// Acts on what the game's effects asked for. Returns true to quit.
    fn gameOutcome(a: *App, o: Game.Outcome, t: i96) !bool {
        if (o.recheck_keyboard) a.term.recheckKeyboard(t);
        if (o.quit) {
            a.quit = true;
            return true;
        }
        if (o.open_browser) try a.openBrowser(t);
        return false;
    }

    fn applyEffects(a: *App, t: i96) !void {
        // Answering an effect can push more (a redraw, a read).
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
                        // The path prompt replacing it (its read comes later in
                        // the batch, after a redraw): the user took over.
                        const replaced = for (s[i + 1 ..]) |later| {
                            if (later == .read_dir or later == .complete) break true;
                        } else false;
                        _ = try a.startupEvent(if (replaced) .took_over else .abandoned, t);
                    }
                },
                .launch => |p| try a.launch(p),
                .resume_game => try a.resumeGame(t),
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

    // ---- Games -------------------------------------------------------------

    /// Launches `rom_in` (logical), stopping the loaded game (the switch was
    /// confirmed) once its core is found. A core that isn't installed is
    /// offered for install, and the launch goes on once it is; until then
    /// the loaded game stays.
    fn launch(a: *App, rom_in: []const u8) !void {
        const rom = try a.gpa.dupe(u8, rom_in);
        var owned = true;
        defer if (owned) a.gpa.free(rom);

        var err: Io.Writer.Allocating = .init(a.gpa);
        defer err.deinit();
        const outcome = a.resolveCore(rom, &err.writer) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.Reported => return a.launchFailed(rom, reported(err.written()), false),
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

    /// Stops the loaded game, if any, and starts `rom` with `core` (both
    /// owned).
    fn switchTo(a: *App, rom: []u8, core: []u8, installed: bool) !void {
        const stopped = a.loaded != null;
        if (stopped) a.stopGame();
        try a.startGame(rom, core, installed, stopped);
    }

    /// The library for `rom`: `--core` as a path, else from the cores dir.
    fn resolveCore(a: *App, rom: []const u8, err: *Io.Writer) !resolve.Outcome {
        const core_arg = a.opts.core;
        const cores: resolve.Cores = if (core_arg.len > 0 and resolve.isPath(core_arg))
            .none // unused: a path needs no cores dir
        else
            resolve.openCores(a.io, a.cores_path) catch |e| switch (e) {
                error.Canceled => return e,
                else => {
                    err.print("temui: cannot open the cores directory {s}: {t}\n", .{ a.cores_path.?, e }) catch {};
                    log.warn("cores directory {f}: {t}", .{ text.escaped(a.cores_path.?), e });
                    return error.Reported;
                },
            };
        defer resolve.closeCores(cores);
        return resolve.resolveOutcome(a.gpa, cores, core_arg, rom, err);
    }

    /// Loads `rom` (owned) with `core` (owned) and shows it. On failure an
    /// error box says why and nothing is loaded.
    fn startGame(a: *App, rom: []u8, core: []u8, installed: bool, stopped: bool) !void {
        var keep = false;
        defer if (!keep) {
            a.gpa.free(core);
            a.gpa.free(rom);
        };
        var diag: host.Diagnostic = .{};
        a.game.start(a.gpa, a.io, .{
            .core_path = core,
            .rom_path = rom,
            .speed = a.opts.speed,
            .present_fps = a.opts.present_fps,
            .detailed_stats = a.opts.overlay,
            .audio = a.opts.audio,
            .volume_step = a.opts.volume_step,
            .volume = a.opts.volume,
            .choice = a.term.choice,
            .window = a.term.window(),
            .layout = a.game_layout,
            .icons = a.term.icons,
            .drain = a.term.drainPtr(),
        }, &diag) catch |e| {
            if (e == error.OutOfMemory) return e;
            const msg = if (diag.len > 0) diag.message() else @errorName(e);
            return a.launchFailed(rom, msg, stopped);
        };
        const stem = a.gpa.dupe(u8, std.fs.path.stem(rom)) catch |e| {
            a.game.stop();
            return e;
        };
        keep = true;
        a.loaded = .{ .rom = rom, .core = core, .stem = stem };
        log.info("launched {f} with {f}{s}", .{ text.escaped(rom), text.escaped(core), if (installed) " (installed just now)" else "" });
        try a.browser.setLoaded(rom, stem);
        a.modes.prepareLaunch(stem);
        // Clears the browser off the screen.
        a.game.resumeView(a.term.window()) catch |e| {
            a.diag.set("drawing failed: {t}", .{e});
            return e;
        };

        const dir = (path.parent(rom, os) orelse return).dir;
        if (a.state_dir) |d| state.save(a.io, a.gpa, d, dir) catch |e|
            log.warn("cannot save the launch directory {f}: {t}", .{ text.escaped(dir), e });
    }

    /// Unloads the game. The browser is on screen, or about to be.
    fn stopGame(a: *App) void {
        const l = a.loaded orelse return;
        log.info("stopping {f}", .{text.escaped(l.rom)});
        // Nothing below may race the thread (as `play`); the loop arms it
        // again.
        a.term.watchdog.stop();
        a.game.stop();
        a.browser.clearLoaded();
        a.modes.config.game_name = "";
        a.gpa.free(l.rom);
        a.gpa.free(l.core);
        a.gpa.free(l.stem);
        a.loaded = null;
        a.dirty = true;
    }

    /// `e` in the game: pause it, release its buttons, and show the browser
    /// in the ROM's directory with the ROM selected.
    fn openBrowser(a: *App, t: i96) !void {
        const l = &(a.loaded orelse return);
        l.was_running = !a.game.engine.paused();
        if (l.was_running) a.game.engine.apply(.pause, t);
        a.game.engine.apply(.{ .set_input = @splat(false) }, t);
        log.info("to the browser: game paused{s}", .{if (l.was_running) "" else " (it already was)"});
        l.shown = false;
        a.backdrop_stale = true;
        a.view.cfg.flag = a.modes.view().flag;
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

    /// Back to the loaded game, running again if it was.
    fn resumeGame(a: *App, t: i96) !void {
        const l = &(a.loaded orelse return);
        if (l.shown) return;
        l.shown = true;
        a.game.resumeView(a.term.window()) catch |e| {
            a.diag.set("drawing failed: {t}", .{e});
            return e;
        };
        if (l.was_running) a.game.engine.apply(.@"resume", t);
        log.info("back to the game{s}", .{if (l.was_running) ", running" else ", paused"});
    }

    /// Says why `rom` (owned by the caller) can't be launched.
    fn launchFailed(a: *App, rom: []const u8, reason: []const u8, stopped: bool) !void {
        log.err("cannot launch {f}: {f}", .{ text.escaped(rom), text.escaped(reason) });
        var buf: [256]u8 = undefined;
        const first = std.fmt.bufPrint(&buf, "Cannot launch {s}", .{std.fs.path.stem(rom)}) catch &buf;
        if (stopped) {
            try a.browser.showError(&.{ first, reason, "No game is loaded." }, &a.fx);
        } else try a.browser.showError(&.{ first, reason }, &a.fx);
    }

    fn dropPendingLaunch(a: *App) void {
        const pl = a.pending_launch orelse return;
        a.gpa.free(pl.rom);
        a.pending_launch = null;
    }

    // ---- Installing --------------------------------------------------------

    /// The install confirmation was accepted.
    fn startInstall(a: *App) !void {
        const pl = a.pending_launch orelse return;
        const inst = switch (a.getInstaller()) {
            .ok => |i| i,
            .refused => |reason| {
                defer a.dropPendingLaunch();
                return a.launchFailed(pl.rom, reason, false);
            },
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

    /// The installer, created on first use, else the reason to show.
    fn getInstaller(a: *App) union(enum) { ok: *Installer, refused: []const u8 } {
        if (a.installer) |*i| return .{ .ok = i };
        const cores_path = a.cores_path orelse return .{ .refused = "no cores directory (home directory not set)" };
        const base_url = CoreContext.chooseBaseUrl(a.env.get(CoreContext.base_url_env), a.opts.buildbot_url) catch {
            log.err("{s} is not allowed: {s}", .{ CoreContext.base_url_env, fetch.url_rule });
            return .{ .refused = CoreContext.base_url_env ++ " is not allowed: " ++ fetch.url_rule };
        };
        a.installer = .init(.{
            .io = a.io,
            .gpa = a.gpa,
            .cores_path = cores_path,
            .platform = .native(),
            .base_url = base_url,
            .keys = &sig.libretro_keys,
            .fetch = .{ .proxy_env = a.env },
        });
        return .{ .ok = &a.installer.? };
    }

    /// Esc on the progress box: the launch is dropped now, and the job's
    /// result, whenever it ends, is discarded.
    fn cancelInstall(a: *App, t: i96) void {
        if (a.installer) |*inst| inst.cancel();
        const pl = a.pending_launch orelse return;
        log.info("install of {s} cancelled; {f} not launched", .{ pl.core, text.escaped(pl.rom) });
        a.dropPendingLaunch();
        a.browser.setNotice("Install cancelled", t);
        a.dirty = true;
    }

    /// The launch the running install is for, if it is still wanted.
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
                var err: Io.Writer.Allocating = .init(a.gpa);
                defer err.deinit();
                const outcome = a.resolveCore(pl.rom, &err.writer) catch |e| {
                    defer a.gpa.free(pl.rom);
                    if (e == error.OutOfMemory) return e;
                    return a.launchFailed(pl.rom, if (e == error.Reported) reported(err.written()) else @errorName(e), false);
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
            // Esc already dropped the launch; nothing else cancels.
            .canceled => log.info("a cancelled install ended", .{}),
        }
    }

    /// Ends what may still run, before the terminal is left: a running
    /// install is cancelled and joined (bounded by fetch's timeouts), and the
    /// game unloaded. Idempotent.
    fn shutdown(a: *App) void {
        if (a.installer) |*inst| {
            if (inst.job != null) log.info("quitting: cancelling the install", .{});
            inst.cancel();
            inst.join();
        }
        a.dropPendingLaunch();
        a.stopGame();
    }

    // ---- Reading -----------------------------------------------------------

    fn startRead(a: *App, p: []const u8, opts: Listing.Options, t: i96) !void {
        const started = a.reader.start(p, opts, .{ .nanoseconds = t }) catch |err| switch (err) {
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
        switch (a.reader.poll(.{ .nanoseconds = t })) {
            .idle => {},
            .reading => |r| a.browser.readProgress(r.entries, t, &a.fx),
            .done => |listing| {
                const dir = a.browser.pending.?.path;
                log.info("read {f}: {d} entries{s} in {d} ms", .{
                    text.escaped(dir),                          listing.entries.len,
                    if (listing.truncated) " (truncated)" else "", @divTrunc(t - a.read_since, ns_per_ms),
                });
                // A finished read is always accepted.
                if (a.startup.active()) _ = try a.startupEvent(.done, t);
                try a.browser.listingReady(listing, &a.fx);
            },
            .failed => |err| {
                if (a.startup.active()) {
                    a.startup_err = err;
                    // Falling back drops this read for the next one.
                    if (!try a.startupEvent(.failed, t)) return;
                }
                try a.browser.readFailed(err, &a.fx);
            },
        }
    }

    /// Applies the startup policy to `ev`. Returns true when the read's
    /// outcome goes to the browser as usual (`accept`).
    fn startupEvent(a: *App, ev: Startup.Event, t: i96) !bool {
        switch (a.startup.step(ev, t)) {
            .accept => return true,
            .wait, .stop => {},
            .fallback => |why| {
                const f = a.first.?;
                const dir = f.path;
                // The notice names roms.dir, not the saved directory.
                const what: []const u8 = if (f.what == .roms_dir) "roms.dir " else "";
                var buf: [256]u8 = undefined;
                const msg = switch (why) {
                    .slow => blk: {
                        a.reader.abandon();
                        a.browser.dropRead(&a.fx);
                        log.warn("{s} {f} didn't answer within 3 s; opening the working directory", .{ f.label(), text.escaped(dir) });
                        break :blk std.fmt.bufPrint(&buf, "{s}{s} didn't answer within 3 s; showing the working directory", .{ what, dir });
                    },
                    .failed => blk: {
                        a.browser.dropRead(&a.fx);
                        const reason = Listing.reason(a.startup_err);
                        log.warn("cannot read {s} {f}: {s}; opening the working directory", .{ f.label(), text.escaped(dir), reason });
                        break :blk std.fmt.bufPrint(&buf, "Cannot read {s}{s}: {s}; showing the working directory", .{ what, dir, reason });
                    },
                    .abandoned => blk: {
                        log.info("stopped reading {s} {f}; opening the working directory", .{ f.label(), text.escaped(dir) });
                        break :blk std.fmt.bufPrint(&buf, "Stopped reading {s}{s}; showing the working directory", .{ what, dir });
                    },
                } catch &buf; // cut to the buffer
                a.browser.setNotice(msg, t);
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
        // Over a loaded game the browser is a panel, with the game dimmed
        // around it; in a window too small for one, the whole window.
        const panel = if (a.loaded != null) View.panelFor(a.view.cfg.cols, a.view.cfg.rows) else null;
        if (a.loaded != null and (a.backdrop_stale or !std.meta.eql(panel, a.view.cfg.panel))) {
            const drawn = if (panel) |p| a.game.backdrop(p, a.term.window()) else a.game.@"suspend"();
            drawn catch |e| {
                a.diag.set("drawing failed: {t}", .{e});
                return e;
            };
        }
        a.backdrop_stale = false;
        a.view.cfg.panel = panel;
        a.out.clearRetainingCapacity();
        try a.view.draw(&a.out.writer, &a.browser);
        session.writeOut(a.out.written()) catch |err| {
            a.diag.set("drawing failed: {t}", .{err});
            return err;
        };
        a.dirty = false;
    }
};

/// The reason in `resolve`'s `temui: ` lines: the last one, without the
/// prefix.
fn reported(lines: []const u8) []const u8 {
    const prefix = "temui: ";
    var last: []const u8 = "the core can't be found";
    var it = std.mem.splitScalar(u8, lines, '\n');
    while (it.next()) |line| if (std.mem.startsWith(u8, line, prefix)) {
        last = line[prefix.len..];
    };
    return last;
}

/// The startup policy (pure): read the first choice (the saved directory,
/// else `roms.dir`), else the working directory, each within
/// `startup_timeout_ns`.
pub const Startup = struct {
    stage: Stage,
    /// When the current stage's read is given up.
    deadline: i96,

    pub const Stage = enum { first, cwd, done };

    pub const Event = enum {
        /// The read is done.
        done,
        /// The read failed.
        failed,
        /// The user abandoned the read (Esc).
        abandoned,
        /// The path prompt replaced the read: the user took over.
        took_over,
        /// Time passed.
        tick,
    };

    pub const Why = enum { failed, slow, abandoned };

    pub const Action = union(enum) {
        /// Nothing to do yet.
        wait,
        /// Hand the read's outcome to the browser as usual; startup is over.
        accept,
        /// Startup is over; nothing to do.
        stop,
        /// Drop the first choice's read and read the working directory.
        fallback: Why,
        /// The working directory took too long: abandon its read and show
        /// it as unreadable. Startup is over.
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

/// The per-user state directory, created if needed and opened for
/// iteration, or null (logged) when there is none.
fn openStateDir(gpa: Allocator, io: Io, env: *const std.process.Environ.Map) ?Io.Dir {
    const p = paths.stateDir(gpa, os, paths.envFromProcess(env)) catch |err| {
        log.warn("no state directory: {t}; the launch directory won't be remembered", .{err});
        return null;
    };
    defer gpa.free(p);
    Io.Dir.cwd().createDirPath(io, p) catch |err| {
        log.warn("cannot create the state directory {f}: {t}", .{ text.escaped(p), err });
        return null;
    };
    return Io.Dir.cwd().openDir(io, p, .{ .iterate = true }) catch |err| {
        log.warn("cannot open the state directory {f}: {t}", .{ text.escaped(p), err });
        return null;
    };
}

/// Sweeps stale temporary files, then loads the saved directory, if usable.
fn loadSaved(io: Io, gpa: Allocator, dir: ?Io.Dir) ?[]u8 {
    const d = dir orelse return null;
    if (state.sweep(io, d, Io.Clock.real.now(io))) |n| {
        if (n > 0) log.info("removed {d} stale temporary file(s) from the state directory", .{n});
    } else |err| log.warn("sweeping the state directory: {t}", .{err});
    const saved = state.load(io, gpa, d) orelse return null;
    if (!path.isAbsolute(saved, os)) {
        log.warn("ignoring {s}: its directory is not absolute", .{state.file_name});
        gpa.free(saved);
        return null;
    }
    return saved;
}

/// The working directory, logical where the shell says so: `$PWD` when it
/// is absolute and names the working directory, else the real path. If
/// neither works (the directory was deleted), `$PWD` as given, else the root.
fn workingDir(gpa: Allocator, io: Io, env: *const std.process.Environ.Map) Allocator.Error![]u8 {
    const pwd: ?[]const u8 = if (is_windows) null else if (env.get("PWD")) |p| (if (path.isAbsolute(p, os)) p else null) else null;
    if (pwd) |p| if (sameAsCwd(io, p)) return path.normalize(gpa, p, os);
    const real = std.process.currentPathAlloc(io, gpa) catch |err| {
        log.warn("cannot get the working directory: {t}", .{err});
        if (pwd) |p| return path.normalize(gpa, p, os);
        return gpa.dupe(u8, if (is_windows) "C:\\" else "/");
    };
    defer gpa.free(real);
    return path.normalize(gpa, real, os);
}

/// Whether `p` (absolute) names the working directory. Real paths, not
/// inode numbers: those repeat across filesystems.
fn sameAsCwd(io: Io, p: []const u8) bool {
    var p_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var cwd_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const p_len = Io.Dir.realPathFileAbsolute(io, p, &p_buf) catch return false;
    const cwd_len = Io.Dir.cwd().realPath(io, &cwd_buf) catch return false;
    return std.mem.eql(u8, p_buf[0..p_len], cwd_buf[0..cwd_len]);
}

/// `~` in the path prompt.
fn home(env: *const std.process.Environ.Map) ?[]const u8 {
    return env.get(if (is_windows) "USERPROFILE" else "HOME");
}

fn earliest(a: ?i96, b: ?i96) ?i96 {
    const x = a orelse return b;
    const y = b orelse return x;
    return @min(x, y);
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;
const s_ns = std.time.ns_per_s;

test "sameAsCwd compares real paths" {
    if (is_windows) return error.SkipZigTest;
    const cwd = try std.process.currentPathAlloc(testing.io, testing.allocator);
    defer testing.allocator.free(cwd);
    try testing.expect(sameAsCwd(testing.io, cwd));
    const parent = std.fs.path.dirname(cwd) orelse return error.SkipZigTest;
    try testing.expect(!sameAsCwd(testing.io, parent));
    try testing.expect(!sameAsCwd(testing.io, "/no/such/dir/for/temui"));
}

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
    // The working directory gets its own 3 s.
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
    // Failing: the browser shows the failure as usual.
    var s: Startup = .init(true, 0);
    _ = s.step(.failed, 0);
    try testing.expectEqual(Startup.Action.accept, s.step(.failed, s_ns));
    try testing.expect(!s.active());
    // Slow: given up after its 3 s.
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
