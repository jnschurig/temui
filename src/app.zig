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
//! file), else the working directory. A saved directory that can't be read,
//! or isn't read within 3 s, is dropped for the working directory, under the
//! same 3 s rule (`Startup`).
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
const Modes = @import("play/Modes.zig");
const Terminal = @import("play/Terminal.zig");
const stdio = @import("play/stdio.zig");
const Browser = @import("browse/Browser.zig");
const View = @import("browse/View.zig");
const Reader = @import("browse/Reader.zig");
const Listing = @import("browse/Listing.zig");
const pathinput = @import("browse/pathinput.zig");
const path = @import("browse/path.zig");
const state = @import("browse/state.zig");

const log = std.log.scoped(.app);
const os = builtin.os.tag;
const is_windows = os == .windows;
const ns_per_ms = std.time.ns_per_ms;

/// How long the startup read of a directory may take before it is dropped.
pub const startup_timeout_ns: i96 = 3 * std.time.ns_per_s;
/// How often a pending read is polled.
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
    try term.enter(arena, io, env, .{ .renderer = opts.renderer, .keyboard = b.keyboard, .what = "temui" }, diag);
    var term_up = true;
    defer if (term_up) term.leave();

    var state_dir = openStateDir(gpa, io, env);
    defer if (state_dir) |*d| d.close(io);
    const saved = loadSaved(io, gpa, state_dir);
    defer if (saved) |s| gpa.free(s);
    const cwd = try workingDir(gpa, io, env);
    defer gpa.free(cwd);

    var a: App = .{
        .io = io,
        .term = &term,
        .modes = .init(.{ .path = term.path, .mode_key = b.mode_key, .browser = true }),
        // Reads outlive `gpa` when stuck: they use their own allocator.
        .reader = .init(io, std.heap.smp_allocator),
        .browser = .init(gpa, .{ .home = home(env) }),
        .view = undefined,
        .out = .init(gpa),
        .saved = saved,
        .cwd = cwd,
        .startup = undefined,
    };
    defer a.browser.deinit();
    defer a.out.deinit();
    const ws = term.window();
    a.view = .init(.{
        .cols = ws.cols,
        .rows = ws.rows,
        .basic_color = term.choice.backend == .ascii and term.choice.ascii_color == .none,
        .flag = a.modes.view().flag,
    });

    const now = a.now();
    a.startup = .init(saved != null, now);
    const start_dir = saved orelse cwd;
    if (saved != null) {
        log.info("starting in the saved directory {f}", .{text.escaped(start_dir)});
    } else log.info("no saved directory: starting in the working directory {f}", .{text.escaped(start_dir)});
    try a.browser.open(start_dir, .first, now, &a.fx);
    a.dirty = true;

    try a.loop(diag);

    if (a.reader.pending()) {
        // A thread may be inside a call that never returns (a hard NFS
        // mount): don't let `main` tear down what it uses.
        log.info("a directory read is still running; exiting without waiting for it", .{});
        term.leave();
        term_up = false;
        log_mod.deinit();
        std.process.exit(0);
    }
    a.reader.deinit();
}

const App = struct {
    io: Io,
    term: *Terminal,
    modes: Modes,
    reader: Reader,
    browser: Browser,
    view: View,
    /// The frame being drawn, sent in one write.
    out: Io.Writer.Allocating,
    fx: Browser.Effects = .{},
    mfx: Modes.Effects = .{},
    /// Something shown changed: draw before the next wait.
    dirty: bool = false,
    quit: bool = false,
    /// The saved directory, if any.
    saved: ?[]const u8,
    /// The working directory (logical).
    cwd: []const u8,
    startup: Startup,
    /// When the current read started, for its log line.
    read_since: i96 = 0,
    /// Why the saved directory's read failed, for the fallback's notice.
    startup_err: anyerror = error.Unexpected,

    fn now(a: *const App) i96 {
        return Io.Clock.awake.now(a.io).nanoseconds;
    }

    fn loop(a: *App, diag: *host.Diagnostic) !void {
        const decoder = &a.term.decoder;
        while (true) {
            const now_ns = a.now();
            try a.pollReader(now_ns);
            if (a.startup.active()) _ = try a.startupEvent(.tick, now_ns);
            a.browser.tick(now_ns, &a.fx);
            try a.applyEffects(now_ns);
            if (a.quit) return;
            if (a.dirty) try a.draw(diag);

            var deadline = a.browser.nextDeadline();
            if (a.reader.current != null) deadline = earliest(deadline, now_ns + poll_ns);
            if (a.startup.active()) deadline = earliest(deadline, a.startup.deadline);
            if (!is_windows) deadline = earliest(deadline, decoder.deadline());

            try a.term.armWatchdog(diag);
            const wake = a.term.events.wait(deadline) catch |err| {
                diag.set("waiting for input failed: {t}", .{err});
                return err;
            };
            if (wake.eof) {
                log.info("terminal input closed; quitting", .{});
                return;
            }
            if (wake.resized) if (a.term.events.winSize()) |s| {
                a.view.resize(s.cols, s.rows);
                a.dirty = true;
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
                if (a.term.afterKeys(&a.modes, false, t, &a.mfx)) {
                    // No game to apply them to; the flag may have changed.
                    a.mfx.clear();
                    a.view.cfg.flag = a.modes.view().flag;
                    a.dirty = true;
                }
            }
        }
    }

    /// One key to the browser. Returns true to quit.
    fn key(a: *App, in: keys.Input, t: i96) !bool {
        try a.browser.handle(in, t, &a.fx);
        try a.applyEffects(t);
        return a.quit;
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
                        // The path prompt replacing it: the user took over.
                        const replaced = i + 1 < s.len and (s[i + 1] == .read_dir or s[i + 1] == .complete);
                        _ = try a.startupEvent(if (replaced) .took_over else .abandoned, t);
                    }
                },
                .path_enter => |p| try a.browser.pathResult(pathinput.classify(a.io, p), t, &a.fx),
                // Launching comes with the game session (roadmap 08, step 13).
                .launch => try a.browser.showError(&.{ "Launching from the browser isn't built yet.", "Use temui play <rom>." }, &a.fx),
                .resume_game, .install, .install_declined, .cancel_install => {},
                .quit => a.quit = true,
            };
        }
    }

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
                const saved = a.saved.?;
                var buf: [256]u8 = undefined;
                const msg = switch (why) {
                    .slow => blk: {
                        a.reader.abandon();
                        a.browser.dropRead(&a.fx);
                        log.warn("the saved directory {f} didn't answer within 3 s; opening the working directory", .{text.escaped(saved)});
                        break :blk std.fmt.bufPrint(&buf, "{s} didn't answer within 3 s; showing the working directory", .{saved});
                    },
                    .failed => blk: {
                        a.browser.dropRead(&a.fx);
                        const reason = Listing.reason(a.startup_err);
                        log.warn("cannot read the saved directory {f}: {s}; opening the working directory", .{ text.escaped(saved), reason });
                        break :blk std.fmt.bufPrint(&buf, "Cannot read {s}: {s}; showing the working directory", .{ saved, reason });
                    },
                    .abandoned => blk: {
                        log.info("stopped reading the saved directory {f}; opening the working directory", .{text.escaped(saved)});
                        break :blk std.fmt.bufPrint(&buf, "Stopped reading {s}; showing the working directory", .{saved});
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

    fn draw(a: *App, diag: *host.Diagnostic) !void {
        a.out.clearRetainingCapacity();
        try a.view.draw(&a.out.writer, &a.browser);
        session.writeOut(a.out.written()) catch |err| {
            diag.set("drawing failed: {t}", .{err});
            return err;
        };
        a.dirty = false;
    }
};

/// The startup policy (pure): read the saved directory, else the working
/// directory, each within `startup_timeout_ns`.
pub const Startup = struct {
    stage: Stage,
    /// When the current stage's read is given up.
    deadline: i96,

    pub const Stage = enum { saved, cwd, done };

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
        /// Drop the saved directory's read and read the working directory.
        fallback: Why,
        /// The working directory took too long: abandon its read and show
        /// it as unreadable. Startup is over.
        give_up,
    };

    pub fn init(has_saved: bool, now: i96) Startup {
        return .{ .stage = if (has_saved) .saved else .cwd, .deadline = now + startup_timeout_ns };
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
        if (stage == .saved) {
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

fn sameAsCwd(io: Io, p: []const u8) bool {
    const a = Io.Dir.cwd().statFile(io, p, .{}) catch return false;
    const b = Io.Dir.cwd().statFile(io, ".", .{}) catch return false;
    return a.kind == .directory and a.inode == b.inode;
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
