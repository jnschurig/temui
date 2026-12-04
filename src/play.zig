//! `temui play <rom> --core <path>`: run a game in the terminal (item 05).
//!
//! One thread, one loop (D8), over one `Game` (`play/Game.zig`). Each
//! iteration runs the frames the engine has
//! due, drains the core's contained stdio into the log, lets the viewer
//! present and redraw the boxes and status line, then waits for the earliest of the next
//! frame, the next present, the status-line check, the per-second stats log,
//! the `--duration` end, a key or a resize.
//!
//! Startup order: detection (raw mode only while it queries), renderer
//! choice, the session (alternate screen, raw mode, stdio contained), and
//! only then the core, so anything it prints while loading is contained.
//! Teardown runs in reverse: viewer cleared, core unloaded (cores print in
//! `retro_deinit` too), C stdio flushed and drained into the log, session
//! restored. The summary is returned for the caller to print afterwards.

const std = @import("std");
const builtin = @import("builtin");
const cli = @import("cli.zig");
const log_mod = @import("log.zig");
const host = @import("libretro/host.zig");
const caps = @import("term/caps.zig");
const detect = @import("term/detect.zig");
const session = @import("term/session.zig");
const Game = @import("play/Game.zig");
const Events = @import("play/events.zig");
const Modes = @import("play/Modes.zig");
const Watchdog = @import("play/Watchdog.zig");
const key_decoder = @import("term/key_decoder.zig");
const overlay = @import("play/overlay.zig");
const stdio = @import("play/stdio.zig");

const log = std.log.scoped(.play);
const is_windows = builtin.os.tag == .windows;

/// The kitty keyboard flags pushed (D9): disambiguate, event types,
/// alternate keys and all keys as escape codes.
const kitty_flags: u8 = 15;

/// The input path: Windows console input always; otherwise `--keyboard`,
/// with `auto` following detection. Without the kitty protocol, `auto`
/// disables game input (D9); only `--keyboard legacy` gives the fixed hold.
fn inputPath(k: cli.Keyboard, detected: bool, windows: bool) Modes.Path {
    if (windows) return .console;
    return switch (k) {
        .kitty => .kitty,
        .legacy => .legacy,
        .auto => if (detected) .kitty else .disabled,
    };
}
const ns_per_s = std.time.ns_per_s;

/// The window size assumed when the terminal reports none.
const fallback_window: caps.WinSize = .{ .cols = 80, .rows = 24, .px_w = 0, .px_h = 0 };

/// The window to start in: the first size that is known and non-empty. A
/// pty whose size was never set reports 0x0 (a container's `-t` before its
/// first resize), which would draw nothing until a resize. A 0x0 resize
/// later on is taken as given: the window really is too small.
fn startWindow(now: ?caps.WinSize, at_detect: ?caps.WinSize) caps.WinSize {
    for ([_]?caps.WinSize{ now, at_detect }) |ws| {
        if (ws) |s| if (s.cols > 0 and s.rows > 0) return s;
    }
    return fallback_window;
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

    const cs = detect.run(arena_state.allocator(), io, env, .{}) catch |err| {
        // Windows sends no queries, so it can't be interrupted.
        if (comptime builtin.os.tag != .windows) if (err == error.Interrupted) return error.Interrupted;
        if (err == error.InputNotPollable) {
            diag.set("{s}", .{detect.input_not_pollable_msg});
        } else diag.set("terminal detection failed: {t}", .{err});
        return err;
    };
    if (!cs.is_tty) {
        diag.set("play needs a terminal on stdin and stdout", .{});
        return error.NotATerminal;
    }
    const choice = caps.select(cs, opts.renderer, caps.osOf(builtin.os.tag));
    log.info("renderer: {t} ({s}) transports={any} kitty_z={d} cell_px={d}x{d}", .{
        choice.backend,            if (opts.renderer != null) "--renderer" else "auto",
        choice.transports.slice(), choice.kitty_z,
        choice.cell_px.w,          choice.cell_px.h,
    });

    const path = inputPath(p.keyboard, cs.kitty_keyboard_flags != null, is_windows);
    if (is_windows) {
        log.info("keyboard: console input{s}", .{if (p.keyboard != .auto) " (--keyboard is ignored on Windows)" else ""});
    } else {
        switch (path) {
            .kitty => log.info("keyboard: kitty ({s}), pushing flags 15", .{if (p.keyboard == .auto) "detected" else "--keyboard"}),
            .legacy => log.info("keyboard: legacy (--keyboard, fixed 100 ms hold)", .{}),
            .disabled => log.info("keyboard: disabled (no kitty keyboard protocol detected)", .{}),
            .console => unreachable,
        }
    }

    session.enter(.{
        .alt_screen = true,
        .contain_stdio = if (log_mod.isActive()) .pipe else .discard,
        .kitty_keyboard_flags = if (path == .kitty) kitty_flags else null,
        .focus_events = true,
        // A paste is discarded, never read as keys (D9).
        .bracketed_paste = true,
        .vt_input = false,
    }) catch |err| {
        diag.set("cannot set up the terminal: {t}", .{err});
        return err;
    };
    // Closed only after `restore`: fds 1 and 2 point at its write end until
    // then, and writing to a pipe with no reader raises SIGPIPE.
    const pipe_fd = session.stdioPipe();
    defer if (pipe_fd) |fd| closeFd(fd);
    defer session.restore();
    var drain: ?stdio.Drain = if (pipe_fd) |fd| .{ .fd = fd } else null;
    defer {
        session.flushContained();
        if (drain) |*d| d.finish(stdio.LogSink{});
    }

    // Armed just before the first wait; stopped (below) before teardown.
    var watchdog: Watchdog = .init(io, .{ .in = session.inFd() });
    var events: Events = Events.init(io, .{
        .in = session.inFd(),
        .out = session.outFd(),
        .stdio = pipe_fd,
        .handback = watchdog.handback(),
    }) catch |err| {
        diag.set("cannot wait for terminal events: {t}", .{err});
        return err;
    };
    defer events.deinit();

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
        .choice = choice,
        .window = startWindow(events.winSize(), cs.winsize),
        .drain = if (drain) |*d| d else null,
    }, diag);
    defer game.stop();
    // Runs before the teardown above: nothing below may race the thread.
    defer watchdog.stop();

    const clock = game.clock();
    var fx: Modes.Effects = .{};
    var modes: Modes = .init(.{ .path = path, .mode_key = p.mode_key, .game_name = std.fs.path.stem(p.rom) });
    var decoder: key_decoder.Decoder = .init(if (path == .kitty) .kitty else .legacy);

    const start = clock.now();
    const end_ns: ?i96 = if (p.duration_s) |s| start + @as(i96, @intFromFloat(s * ns_per_s)) else null;

    loop: while (true) {
        const now = clock.now();
        if (end_ns) |e| if (now >= e) {
            log.info("--duration reached", .{});
            break;
        };

        try game.tick(now, modes.view(), diag);

        const after = clock.now();
        var deadline = game.deadline(after);
        deadline = Game.earliest(deadline, end_ns);
        deadline = Game.earliest(deadline, modes.nextDeadline());
        if (!is_windows) deadline = Game.earliest(deadline, decoder.deadline());

        // Armed once the loop runs, so detection and core loading never count.
        if (watchdog.thread == null) watchdog.start() catch |err| {
            diag.set("cannot start the watchdog thread: {t}", .{err});
            return err;
        };

        const wake = events.wait(deadline) catch |err| {
            diag.set("waiting for input failed: {t}", .{err});
            return err;
        };
        if (wake.eof) {
            log.info("terminal input closed; quitting", .{});
            break;
        }
        if (wake.resized) try game.resize(events.winSize(), diag);
        if (wake.stdio_ready) if (drain) |*d| d.drain(stdio.LogSink{});

        const t = clock.now();
        if (is_windows) {
            for (wake.keys) |in| {
                if (game.handle(&modes, in, t, &fx).quit) break :loop;
            }
        } else {
            // Raw bytes, for recording terminals' key sequences as test
            // fixtures (`--verbose`).
            if (wake.input.len > 0) log.debug("input: \"{f}\"", .{std.ascii.hexEscape(wake.input, .lower)});
            var it = decoder.feed(wake.input, t);
            while (it.next()) |in| {
                if (outcome(game.handle(&modes, in, t, &fx), &decoder, t)) break :loop;
            }
            if (decoder.expire(t)) |in| modes.handle(in, t, game.engine.paused(), &fx);
            if (decoder.wantsQuery()) {
                // A key in legacy form: maybe the protocol is gone, maybe
                // the tail of a split sequence. The terminal says which.
                log.info("a key arrived in legacy form; asking the terminal for the kitty keyboard flags", .{});
                session.writeOut(session.kitty_query) catch |err| log.warn("kitty keyboard query: {t}", .{err});
                decoder.querySent(t);
            }
            if (decoder.takeAnswer()) |answer| keyboardAnswer(answer, &decoder, &modes, game.engine.paused(), t, &fx);
        }
        modes.tick(t, &fx);
        if (outcome(game.applyEffects(&fx, t), &decoder, t)) break :loop;
    }

    const now = clock.now();
    var buf: [overlay.max_len]u8 = undefined;
    log.info("final stats: {s}", .{overlay.format(&buf, game.status(now), overlay.max_len)});
    try game.engine.stats().summary(summary, now);
    log.info("summary: {s}", .{std.mem.trimEnd(u8, summary.buffered(), "\n")});
}

/// Acts on what applying `Modes`' effects asked for. Returns true to quit.
fn outcome(o: Game.Outcome, decoder: *key_decoder.Decoder, t: i96) bool {
    if (o.recheck_keyboard) recheckKeyboard(decoder, t);
    // `play` has no browser: `Config.browser` is false, so `e` is unbound.
    std.debug.assert(!o.open_browser);
    return o.quit;
}

/// The terminal's answer to a kitty keyboard query (POSIX): the one at
/// enter, one after a key in legacy form, or a recheck before game mode.
fn keyboardAnswer(answer: key_decoder.Answer, decoder: *key_decoder.Decoder, modes: *Modes, paused: bool, t: i96, fx: *Modes.Effects) void {
    if (modes.rechecking) {
        if (answer == .active) decoder.switchToKitty();
        modes.recheckDone(answer == .active, t, fx);
        return;
    }
    switch (answer) {
        .active => log.debug("kitty keyboard protocol active", .{}),
        .inactive => if (modes.path == .kitty) {
            log.warn("the kitty keyboard protocol isn't active", .{});
            // TUI keys still arrive, in legacy form.
            decoder.switchToLegacy();
            modes.switchToDisabled(paused, fx);
        },
    }
}

/// Asks the terminal for the kitty keyboard protocol again, for a recheck
/// before game mode (POSIX). A failed write leaves the query to time out.
fn recheckKeyboard(decoder: *key_decoder.Decoder, t: i96) void {
    session.requestKittyFlags(kitty_flags) catch |err| log.warn("kitty keyboard recheck: {t}", .{err});
    decoder.querySent(t);
}

fn closeFd(fd: session.Fd) void {
    if (builtin.os.tag != .windows) _ = std.c.close(fd);
}

test "input path: Windows is always console; auto follows detection" {
    try std.testing.expectEqual(Modes.Path.console, inputPath(.legacy, true, true));
    try std.testing.expectEqual(Modes.Path.console, inputPath(.auto, false, true));
    try std.testing.expectEqual(Modes.Path.kitty, inputPath(.auto, true, false));
    try std.testing.expectEqual(Modes.Path.disabled, inputPath(.auto, false, false));
    try std.testing.expectEqual(Modes.Path.kitty, inputPath(.kitty, false, false));
    try std.testing.expectEqual(Modes.Path.legacy, inputPath(.legacy, true, false));
}

test "start window: a 0x0 size counts as unknown" {
    const zero: caps.WinSize = .{ .cols = 0, .rows = 0, .px_w = 0, .px_h = 0 };
    const at_detect: caps.WinSize = .{ .cols = 100, .rows = 30, .px_w = 0, .px_h = 0 };
    const now: caps.WinSize = .{ .cols = 120, .rows = 40, .px_w = 0, .px_h = 0 };
    try std.testing.expectEqual(now, startWindow(now, at_detect));
    try std.testing.expectEqual(at_detect, startWindow(zero, at_detect));
    try std.testing.expectEqual(at_detect, startWindow(null, at_detect));
    try std.testing.expectEqual(fallback_window, startWindow(zero, zero));
    try std.testing.expectEqual(fallback_window, startWindow(null, null));
    try std.testing.expectEqual(fallback_window, startWindow(.{ .cols = 80, .rows = 0, .px_w = 0, .px_h = 0 }, null));
}
