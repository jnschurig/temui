const std = @import("std");
const time = @import("../time.zig");
const Pinned = @import("../Pinned.zig");
const builtin = @import("builtin");
const cli = @import("../cli.zig");
const Config = @import("../config/Config.zig");
const log_mod = @import("../log.zig");
const host = @import("../libretro/host.zig");
const caps = @import("../term/caps.zig");
const detect = @import("../term/detect.zig");
const session = @import("../term/session.zig");
const key_decoder = @import("../term/key_decoder.zig");
const Events = @import("Events.zig");
const Modes = @import("Modes.zig");
const Watchdog = @import("Watchdog.zig");
const stdio = @import("stdio.zig");
const statusline = @import("../ui/statusline.zig");

const Terminal = @This();

const log = std.log.scoped(.play);
const is_windows = builtin.os.tag == .windows;

const kitty_flags: u8 = 15;

const fallback_window: caps.WinSize = .{ .cols = 80, .rows = 24, .px_w = 0, .px_h = 0 };

pub const Options = struct {
    renderer: Config.Renderer,
    renderer_flag: bool = false,
    icons: Config.Icons = .auto,
    keyboard: cli.Keyboard,
    what: []const u8,
};

pinned: Pinned,
choice: caps.Choice,
icons: statusline.Icons,
path: Modes.Path,
detected_window: ?caps.WinSize,
pipe_fd: ?session.Fd,
drain: ?stdio.Drain,
watchdog: Watchdog,
events: Events,
decoder: key_decoder.Decoder,

pub fn enter(t: *Terminal, arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, opts: Options, diag: *host.Diagnostic) !void {
    const cs = detect.run(arena, io, env, .{}) catch |err| {
        if (comptime builtin.os.tag != .windows) if (err == error.Interrupted) return error.Interrupted;
        if (err == error.InputNotPollable) {
            diag.set("{s}", .{detect.input_not_pollable_msg});
        } else diag.set("terminal detection failed: {t}", .{err});
        return err;
    };
    if (!cs.is_tty) {
        diag.set("{s} needs a terminal on stdin and stdout", .{opts.what});
        return error.NotATerminal;
    }
    const pick = opts.renderer.pick(cs.terminalName(), cs.term_program);
    t.choice = caps.select(cs, pick.backend, caps.osOf(builtin.os.tag));
    log.info("renderer: {t} ({f}) transports={any} kitty_z={d} cell_px={d}x{d}", .{
        t.choice.backend,            Why{ .pick = pick, .flag = opts.renderer_flag },
        t.choice.transports.slice(), t.choice.kitty_z,
        t.choice.cell_px.w,          t.choice.cell_px.h,
    });
    t.icons = resolveIcons(opts.icons, cs.xtversion, cs.term_program);
    t.detected_window = cs.winsize;

    t.path = inputPath(opts.keyboard, cs.kitty_keyboard_flags != null, is_windows);
    if (is_windows) {
        log.info("keyboard: console input{s}", .{if (opts.keyboard != .auto) " (--keyboard is ignored on Windows)" else ""});
    } else {
        switch (t.path) {
            .kitty => log.info("keyboard: kitty ({s}), pushing flags {d}", .{ if (opts.keyboard == .auto) "detected" else "--keyboard", kitty_flags }),
            .legacy => log.info("keyboard: legacy (--keyboard, fixed 100 ms hold)", .{}),
            .disabled => log.info("keyboard: disabled (no kitty keyboard protocol detected)", .{}),
            .console => unreachable,
        }
    }

    session.enter(.{
        .alt_screen = true,
        .contain_stdio = if (log_mod.isActive()) .pipe else .discard,
        .kitty_keyboard_flags = if (t.path == .kitty) kitty_flags else null,
        .focus_events = true,
        .bracketed_paste = true,
        .vt_input = false,
    }) catch |err| {
        diag.set("cannot set up the terminal: {t}", .{err});
        return err;
    };
    t.pipe_fd = session.stdioPipe();
    errdefer if (t.pipe_fd) |fd| closeFd(fd);
    errdefer session.restore();
    t.drain = if (t.pipe_fd) |fd| .{ .fd = fd } else null;
    errdefer {
        session.flushContained();
        if (t.drain) |*d| d.finish(stdio.LogSink{});
    }

    t.watchdog = .init(io, .{ .in = session.inFd(), .clock = time.awake(io) });
    t.events = Events.init(io, .{
        .in = session.inFd(),
        .out = session.outFd(),
        .stdio = t.pipe_fd,
        .handback = t.watchdog.handback(),
    }) catch |err| {
        diag.set("cannot wait for terminal events: {t}", .{err});
        return err;
    };
    session.enableGracefulTermination(t.events.wakeFd());
    t.decoder = .init(if (t.path == .kitty) .kitty else .legacy);
    t.pinned.pin();
}

const Why = struct {
    pick: Config.Renderer.Pick,
    flag: bool,

    pub fn format(w: Why, out: *std.Io.Writer) std.Io.Writer.Error!void {
        if (w.flag) return out.writeAll("--renderer");
        switch (w.pick.why) {
            .terminal => |n| try out.print("video.renderer.{s} = {s}", .{ n, if (w.pick.backend) |b| @tagName(b) else "auto" }),
            .default => try out.writeAll("video.renderer"),
            .auto => try out.writeAll("auto"),
        }
    }
};

pub fn leave(t: *Terminal) void {
    t.pinned.assertNotMoved();
    t.watchdog.stop();
    session.disableGracefulTermination();
    t.events.deinit();
    session.flushContained();
    if (t.drain) |*d| d.finish(stdio.LogSink{});
    session.restore();
    if (t.pipe_fd) |fd| closeFd(fd);
    t.* = undefined;
}

pub fn drainPtr(t: *Terminal) ?*stdio.Drain {
    return if (t.drain) |*d| d else null;
}

pub fn window(t: *const Terminal) caps.WinSize {
    return startWindow(t.events.winSize(), t.detected_window);
}

pub fn armWatchdog(t: *Terminal, diag: *host.Diagnostic) !void {
    t.pinned.assertNotMoved();
    if (t.watchdog.thread != null) return;
    t.watchdog.start() catch |err| {
        diag.set("cannot start the watchdog thread: {t}", .{err});
        return err;
    };
}

pub fn afterKeys(t: *Terminal, modes: *Modes, paused: bool, now: i96, fx: *Modes.Effects) bool {
    if (is_windows) return false;
    if (t.decoder.wantsQuery()) {
        log.info("a key arrived in legacy form; asking the terminal for the kitty keyboard flags", .{});
        session.writeOut(session.kitty_query) catch |err| log.warn("kitty keyboard query: {t}", .{err});
        t.decoder.querySent(now);
    }
    const answer = t.decoder.takeAnswer() orelse return false;
    keyboardAnswer(answer, &t.decoder, modes, paused, now, fx);
    return true;
}

pub fn recheckKeyboard(t: *Terminal, now: i96) void {
    session.requestKittyFlags(kitty_flags) catch |err| log.warn("kitty keyboard recheck: {t}", .{err});
    t.decoder.querySent(now);
}

fn keyboardAnswer(answer: key_decoder.Answer, decoder: *key_decoder.Decoder, modes: *Modes, paused: bool, t: i96, fx: *Modes.Effects) void {
    if (modes.rechecking) {
        if (answer == .active) decoder.switchToKitty();
        modes.recheckDone(answer == .active, paused, t, fx);
        return;
    }
    switch (answer) {
        .active => log.debug("kitty keyboard protocol active", .{}),
        .inactive => if (modes.path == .kitty) {
            log.warn("the kitty keyboard protocol isn't active", .{});
            decoder.switchToLegacy();
            modes.switchToDisabled(paused, fx);
        },
    }
}

fn resolveIcons(setting: Config.Icons, xtversion: ?[]const u8, term_program: ?[]const u8) statusline.Icons {
    switch (setting) {
        .ascii, .nerdfont => {
            log.info("status line icons: {t} (status_line.icons)", .{setting});
            return if (setting == .ascii) .ascii else .nerdfont;
        },
        .auto => if (nerdFontTerminal(xtversion, term_program)) |name| {
            log.info("status line icons: nerdfont ({s} ships Nerd Font symbols)", .{name});
            return .nerdfont;
        } else {
            log.info("status line icons: ascii (no terminal known to ship Nerd Font symbols)", .{});
            return .ascii;
        },
    }
}

fn nerdFontTerminal(xtversion: ?[]const u8, term_program: ?[]const u8) ?[]const u8 {
    if (xtversion) |v| {
        var it = std.mem.tokenizeAny(u8, v, " (");
        if (it.next()) |name| {
            if (shipsNerdFont(name)) return name;
            if (std.ascii.eqlIgnoreCase(name, "kitty") and kittyHasNerdFont(it.rest())) return name;
        }
    }
    if (term_program) |n| if (shipsNerdFont(n)) return n;
    return null;
}

fn shipsNerdFont(name: []const u8) bool {
    for ([_][]const u8{ "ghostty", "rex", "wezterm" }) |t| if (std.ascii.eqlIgnoreCase(name, t)) return true;
    return false;
}

fn kittyHasNerdFont(version: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, version, ".)");
    const major = std.fmt.parseInt(u32, it.next() orelse return false, 10) catch return false;
    const minor = std.fmt.parseInt(u32, it.next() orelse return false, 10) catch return false;
    return major > 0 or minor >= 36;
}

fn inputPath(k: cli.Keyboard, detected: bool, windows: bool) Modes.Path {
    if (windows) return .console;
    return switch (k) {
        .kitty => .kitty,
        .legacy => .legacy,
        .auto => if (detected) .kitty else .disabled,
    };
}

fn startWindow(now: ?caps.WinSize, at_detect: ?caps.WinSize) caps.WinSize {
    for ([_]?caps.WinSize{ now, at_detect }) |ws| {
        if (ws) |s| if (s.cols > 0 and s.rows > 0) return s;
    }
    return fallback_window;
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

test "the renderer's reason, as logged" {
    const cases = [_]struct { Why, []const u8 }{
        .{ .{ .pick = .{ .backend = .ascii, .why = .default }, .flag = true }, "--renderer" },
        .{ .{ .pick = .{ .backend = .halfblock, .why = .{ .terminal = "wezterm" } }, .flag = false }, "video.renderer.wezterm = halfblock" },
        .{ .{ .pick = .{ .backend = null, .why = .{ .terminal = "xterm" } }, .flag = false }, "video.renderer.xterm = auto" },
        .{ .{ .pick = .{ .backend = .ascii, .why = .default }, .flag = false }, "video.renderer" },
        .{ .{ .pick = .{ .backend = null, .why = .auto }, .flag = false }, "auto" },
    };
    for (cases) |c| {
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try w.print("{f}", .{c[0]});
        try std.testing.expectEqualStrings(c[1], w.buffered());
    }
}

test "resolveIcons: a set value wins; auto follows the terminal" {
    const t = std.testing;
    try t.expectEqual(statusline.Icons.ascii, resolveIcons(.ascii, "ghostty 1.2.3", "ghostty"));
    try t.expectEqual(statusline.Icons.nerdfont, resolveIcons(.nerdfont, null, null));
    try t.expectEqual(statusline.Icons.nerdfont, resolveIcons(.auto, "kitty(0.39.1)", null));
    try t.expectEqual(statusline.Icons.ascii, resolveIcons(.auto, "XTerm(390)", null));
}

test "nerdFontTerminal: XTVERSION, then TERM_PROGRAM; kitty from 0.36" {
    const Case = struct { xt: ?[]const u8, tp: ?[]const u8, want: ?[]const u8 };
    const cases = [_]Case{
        .{ .xt = "ghostty 1.2.3", .tp = null, .want = "ghostty" },
        .{ .xt = "rex 0.1.0-preview.19", .tp = "Rex", .want = "rex" },
        .{ .xt = "WezTerm 20240203-110809-5046fc22", .tp = null, .want = "WezTerm" },
        .{ .xt = "kitty(0.39.1)", .tp = null, .want = "kitty" },
        .{ .xt = "kitty(0.36.0)", .tp = null, .want = "kitty" },
        .{ .xt = "kitty(1.0.0)", .tp = null, .want = "kitty" },
        .{ .xt = "kitty(0.35.2)", .tp = null, .want = null },
        .{ .xt = "kitty(odd)", .tp = null, .want = null },
        .{ .xt = "kitty", .tp = null, .want = null },
        .{ .xt = null, .tp = "ghostty", .want = "ghostty" },
        .{ .xt = null, .tp = "WezTerm", .want = "WezTerm" },
        .{ .xt = "tmux 3.5a", .tp = "Rex", .want = "Rex" },
        .{ .xt = "tmux 3.5a", .tp = "tmux", .want = null },
        .{ .xt = "XTerm(390)", .tp = null, .want = null },
        .{ .xt = null, .tp = "iTerm.app", .want = null },
        .{ .xt = null, .tp = null, .want = null },
    };
    for (cases) |c| {
        const got = nerdFontTerminal(c.xt, c.tp);
        if (c.want) |w| try std.testing.expectEqualStrings(w, got.?) else try std.testing.expectEqual(@as(?[]const u8, null), got);
    }
}
