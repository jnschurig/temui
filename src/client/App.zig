const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const time = @import("../time.zig");
const cli = @import("../cli.zig");
const dirs = @import("../fs/dirs.zig");
const reason = @import("../fs/reason.zig");
const host = @import("../libretro/host.zig");
const keys = @import("../term/keys.zig");
const session = @import("../term/session.zig");
const text = @import("../term/text.zig");
const state = @import("../state.zig");
const pick = @import("../control/pick.zig");
const proto = @import("../control/proto.zig");
const registry = @import("../control/registry.zig");
const rundir = @import("../control/rundir.zig");
const Events = @import("../play/Events.zig");
const Modes = @import("../play/Modes.zig");
const Terminal = @import("../play/Terminal.zig");
const Viewer = @import("../play/Viewer.zig");
const stats_line = @import("../play/stats_line.zig");
const stdio = @import("../play/stdio.zig");
const Client = @import("Client.zig");
const Link = @import("Link.zig");

const log = std.log.scoped(.client);
const is_windows = builtin.os.tag == .windows;

const App = @This();

const connect_timeout_s = 5;
const max_notice = 512;

term: *Terminal,
store: *state.Store,
client: *Client,
modes: Modes,
clock: time.Clock,
diag: *host.Diagnostic,
next_log: i96,
notice: [max_notice]u8 = undefined,

pub fn attach(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, opts: *const cli.Options, stderr: *Io.Writer, diag: *host.Diagnostic) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var dir = switch (try rundir.open(arena, io, dirs.envFromProcess(env))) {
        .ok => |d| d,
        .err => |f| {
            try stderr.print("temui: {f}\n", .{f});
            return 1;
        },
    };
    defer dir.deinit(arena, io);
    const running = try registry.list(arena, io, dir.dir);
    const entry = try pick.one(arena, running.entries, opts.attach.session, "session", stderr) orelse return 1;

    const end: Link.End = if (entry.meta.protocol != proto.version)
        .other_protocol
    else
        try show(gpa, arena, io, env, &entry.meta, dir.dir, opts, diag) orelse return 0;
    const ending: Ending = .{ .meta = &entry.meta, .end = end };
    if (ending.code() == 0) log.info("{f}", .{ending}) else log.err("{f}", .{ending});
    try stderr.print("temui: {f}\n", .{ending});
    return ending.code();
}

fn show(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    meta: *const registry.Metadata,
    dir: Io.Dir,
    opts: *const cli.Options,
    diag: *host.Diagnostic,
) !?Link.End {
    const o = &opts.attach;
    const t = &o.tuning;
    var term: Terminal = undefined;
    try term.enter(arena, io, env, .{ .renderer = opts.video_renderer, .renderer_flag = opts.renderer_flag, .icons = opts.status_line.icons, .keyboard = o.keyboard, .what = "attach" }, diag);
    defer term.leave();

    var store: state.Store = .open(gpa, io, env);
    defer {
        store.flush();
        store.deinit();
    }
    const level = store.startAudio(t.volume);
    const clock = time.awake(io);
    var client = Client.open(gpa, io, meta, clock, .{
        .can_play = term.path != .disabled,
        .timeout = .fromSeconds(connect_timeout_s),
        .choice = term.choice,
        .output = .{ .writeFn = writeTerminal },
        .present_fps = t.present_fps,
        .picture = .{
            .dir = dir,
            .detailed_stats = o.overlay,
            .window = term.window(),
            .layout = opts.status_line.game,
            .icons = term.icons,
        },
        .sound = .{
            .on = o.audio,
            .buffer_ms = t.audio_buffer_ms,
            .period_ms = t.audio_period_ms,
            .volume_step = t.volume_step,
            .volume = level.volume_pct,
            .muted = level.muted,
        },
    }) catch |err| {
        diag.set("cannot show the session: {s}", .{reason.of(err)});
        return err;
    };
    defer client.deinit();

    var a: App = .{
        .term = &term,
        .store = &store,
        .client = &client,
        .modes = .init(.{ .path = term.path, .keys = t.keys }),
        .clock = clock,
        .diag = diag,
        .next_log = clock.now(),
    };
    if (opts.startup_notice.len > 0) a.modes.showNotice(opts.startup_notice, clock.now());
    return a.run() catch |err| {
        if (!session.endRequested()) return err;
        log.info("{t}: the terminal is gone, or a termination signal came", .{err});
        return null;
    };
}

fn writeTerminal(_: ?*anyopaque, bytes: []const u8) error{WriteFailed}!void {
    return session.writeOut(bytes);
}

fn run(a: *App) !?Link.End {
    while (true) {
        if (session.terminationRequested()) {
            log.info("termination signal; closing", .{});
            return null;
        }
        const now = a.clock.now();
        while (try a.client.next(now)) |e| switch (e) {
            .status => |s| if (s.notice) |n| a.showNotice(n, now),
            .ended => |end| return end,
            else => {},
        };
        a.client.update(a.modes.view(), now) catch |err| {
            a.diag.set("drawing failed: {t}", .{err});
            return err;
        };
        if (a.term.drainPtr()) |d| d.drain(stdio.LogSink{});
        a.logStats(now);
        a.store.tick(now);

        const wake = try a.wait() orelse return null;
        if (wake.link) a.client.remote.link.service(a.clock.now());
        if (wake.resized) try a.resize();
        const t = a.clock.now();
        if (a.feedKeys(wake, t)) return null;
        var fx: Modes.Effects = .{};
        a.modes.tick(t, &fx);
        if (a.apply(&fx)) return null;
    }
}

fn wait(a: *App) !?Events.Wake {
    const now = a.clock.now();
    var deadline = time.earliest(a.client.nextDeadline(now), a.modes.nextDeadline());
    deadline = time.earliest(deadline, a.store.deadline());
    deadline = time.earliest(deadline, a.next_log);
    if (!is_windows) deadline = time.earliest(deadline, a.term.decoder.deadline());
    a.term.events.opts.link = &a.client.remote.link;
    try a.term.armWatchdog(a.diag);
    const wake = a.term.events.wait(deadline) catch |err| {
        a.diag.set("waiting for input failed: {t}", .{err});
        return err;
    };
    if (wake.terminate or wake.eof) {
        log.info("{s}; closing", .{if (wake.terminate) "termination signal" else "terminal input closed"});
        return null;
    }
    return wake;
}

fn resize(a: *App) !void {
    const p = &a.client.picture;
    p.viewer.resize(a.term.events.winSize(), &p.stats) catch |err| {
        a.diag.set("redrawing after a resize failed: {t}", .{err});
        return err;
    };
}

fn feedKeys(a: *App, wake: Events.Wake, t: i96) bool {
    if (is_windows) {
        for (wake.keys) |in| if (a.key(in, t)) return true;
        return false;
    }
    var it = a.term.decoder.feed(wake.input, t);
    while (it.next()) |in| if (a.key(in, t)) return true;
    if (a.term.decoder.expire(t)) |in| if (a.key(in, t)) return true;
    return false;
}

fn key(a: *App, in: keys.Input, t: i96) bool {
    if (in != .key or !in.key.isCtrlC()) return false;
    var fx: Modes.Effects = .{};
    a.modes.handle(in, t, false, &fx);
    return a.apply(&fx);
}

fn apply(a: *App, fx: *const Modes.Effects) bool {
    for (fx.slice()) |e| switch (e) {
        .quit => return true,
        .layers_changed => a.client.picture.viewer.statusChanged(),
        else => {},
    };
    return false;
}

fn showNotice(a: *App, notice: []const u8, now: i96) void {
    const cut = text.utf8Cut(notice, a.notice.len);
    @memcpy(a.notice[0..cut.len], cut);
    a.modes.showNotice(a.notice[0..cut.len], now);
}

fn logStats(a: *App, now: i96) void {
    if (now < a.next_log) return;
    a.next_log = Viewer.nextPresent(a.next_log, now, std.time.ns_per_s);
    const st = a.client.stats(now) orelse return;
    var buf: [stats_line.max_len]u8 = undefined;
    log.info("stats: {s}", .{stats_line.format(&buf, st, stats_line.max_len)});
}

const Ending = struct {
    meta: *const registry.Metadata,
    end: Link.End,

    fn code(e: Ending) u8 {
        return if (e.end == .exit and e.end.exit.reason != .@"error") 0 else 1;
    }

    pub fn format(e: Ending, w: *Io.Writer) Io.Writer.Error!void {
        const which: pick.Which = .{ .meta = e.meta };
        switch (e.end) {
            .exit => |x| {
                try w.print("session {f} {s} at frame {d}", .{ which, if (x.reason == .@"error") "failed" else "ended", x.frame });
                try w.writeAll(switch (x.reason) {
                    .frame_limit => ": it has run all its frames",
                    .kill => ": it was killed",
                    .signal => ": a signal stopped it",
                    .quit => ": it was closed",
                    .@"error" => "; its log says why",
                });
            },
            .lost => try w.print("session {f} is gone: it crashed, or was killed", .{which}),
            .garbled => try w.print("session {f} sent something that isn't the protocol", .{which}),
            .busy => try w.print("session {f} has as many clients as it takes", .{which}),
            .other_protocol => try w.print("session {f} (temui {f}) speaks another protocol than this temui: {d}, not {d}", .{ which, text.escaped(e.meta.temui), e.meta.protocol, proto.version }),
            .unresponsive => try w.print("session {f} didn't answer within {d} s", .{ which, connect_timeout_s }),
            .refused => try w.print("session {f} takes no more clients: it is ending", .{which}),
            .cant_connect => |err| switch (err) {
                error.FileNotFound, error.ConnectionRefused => try w.print("session {f} has ended", .{which}),
                else => try w.print("can't reach session {f}: {s}", .{ which, reason.of(err) }),
            },
        }
    }
};

const testing = std.testing;
const pty = @import("../testing/pty.zig");
const Instances = @import("../testing/Instances.zig");
const TestScreen = @import("../testing/TestScreen.zig");
const testcore = @import("testcore_spec");
const rom = @import("test_options").testcore_rom;

test "how a session's end is told, and the exit code" {
    const meta: registry.Metadata = .{ .id = "abcdef", .name = "bot", .pid = 1, .kind = .run, .protocol = 2, .temui = "9.1", .rom = "", .core = "", .started = 0, .socket = "" };
    const cases = [_]struct { Link.End, u8, []const u8 }{
        .{ .{ .exit = .{ .reason = .frame_limit, .frame = 600 } }, 0, "session abcdef (bot) ended at frame 600: it has run all its frames" },
        .{ .{ .exit = .{ .reason = .kill, .frame = 7 } }, 0, "session abcdef (bot) ended at frame 7: it was killed" },
        .{ .{ .exit = .{ .reason = .signal, .frame = 7 } }, 0, "session abcdef (bot) ended at frame 7: a signal stopped it" },
        .{ .{ .exit = .{ .reason = .quit, .frame = 7 } }, 0, "session abcdef (bot) ended at frame 7: it was closed" },
        .{ .{ .exit = .{ .reason = .@"error", .frame = 7 } }, 1, "session abcdef (bot) failed at frame 7; its log says why" },
        .{ .lost, 1, "session abcdef (bot) is gone: it crashed, or was killed" },
        .{ .garbled, 1, "session abcdef (bot) sent something that isn't the protocol" },
        .{ .busy, 1, "session abcdef (bot) has as many clients as it takes" },
        .{ .other_protocol, 1, "session abcdef (bot) (temui 9.1) speaks another protocol than this temui: 2, not 1" },
        .{ .unresponsive, 1, "session abcdef (bot) didn't answer within 5 s" },
        .{ .refused, 1, "session abcdef (bot) takes no more clients: it is ending" },
        .{ .{ .cant_connect = error.ConnectionRefused }, 1, "session abcdef (bot) has ended" },
        .{ .{ .cant_connect = error.AccessDenied }, 1, "can't reach session abcdef (bot): permission denied" },
    };
    for (cases) |c| {
        const e: Ending = .{ .meta = &meta, .end = c[0] };
        try testing.expectEqual(c[1], e.code());
        var buf: [256]u8 = undefined;
        try testing.expectEqualStrings(c[2], try std.mem.print(&buf, "{f}", .{e}));
    }
}

test "attach: a session that isn't there, and no terminal" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    try in.expectRun(&.{ "attach", "nope" }, 1, "", "temui: no session 'nope': none are running\n");
    const id = try in.start(&.{ "--paused", "--rom", rom });
    try in.expectRun(&.{ "attach", "nope" }, 1, "", &("temui: no session 'nope'; running: ".* ++ id));
    try in.expectRun(&.{ "attach", &id }, 1, "", "temui: attach needs a terminal on stdin and stdout\n");
}

const Attached = struct {
    in: *const Instances,
    r: pty.Run,

    fn run(in: *const Instances, id: *const registry.Id, extra: []const [:0]const u8, script: []const pty.Step) !Attached {
        const gpa = testing.allocator;
        const log_path = try Io.Dir.path.joinZ(gpa, &.{ Io.Dir.path.dirname(in.path).?, "attach.log" });
        defer gpa.free(log_path);
        const runtime = try gpa.printSentinel("TEMUI_RUNTIME_DIR={s}", .{in.path}, 0);
        defer gpa.free(runtime);
        const ref = try gpa.dupeSentinel(u8, id, 0);
        defer gpa.free(ref);
        var args: std.ArrayList([:0]const u8) = .empty;
        defer args.deinit(gpa);
        try args.appendSlice(gpa, &.{ "attach", ref, "--renderer", "ascii", "--no-config", "--log-file", log_path });
        try args.appendSlice(gpa, extra);
        return .{ .in = in, .r = try pty.runTemui(gpa, .{ .args = args.items, .log_path = log_path, .env = &.{runtime} }, script) };
    }

    fn deinit(a: *Attached) void {
        a.r.deinit(testing.allocator);
    }

    fn expectEnd(a: *const Attached, code: u8, message: []const u8) !void {
        try a.r.expectExit(code);
        const leave = try a.r.leaveAt();
        try pty.expectBetween(a.r.out.items, leave, a.r.out.items.len, message);
    }
};

const Ctl = struct {
    in: *const Instances,
    args: []const []const u8,

    fn act(c: *const Ctl) pty.Act {
        return .{ .ctx = c, .func = do };
    }

    fn do(ctx: *const anyopaque) anyerror!void {
        const c: *const Ctl = @ptrCast(@alignCast(ctx));
        try c.in.expectCtl(c.args, 0, "");
    }
};

const Kill = struct {
    pid: std.c.pid_t,

    fn do(ctx: *const anyopaque) anyerror!void {
        const k: *const Kill = @ptrCast(@alignCast(ctx));
        try testing.expectEqual(0, std.c.kill(k.pid, .KILL));
    }
};

const first_picture = "info(client): first picture: frame ";

test "attach: a run that reaches its frame limit closes the client with exit 0" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--paused", "--frames", "40", "--rom", rom });
    try in.expectCtl(&.{ "step", "1" }, 0, "frame 1");
    const go: Ctl = .{ .in = &in, .args = &.{"resume"} };
    var a: Attached = try .run(&in, &id, &.{ "--no-audio", "--keyboard", "kitty" }, &.{.{ .bytes = "", .log = first_picture, .act = go.act() }});
    defer a.deinit();
    try a.expectEnd(0, " ended at frame 40: it has run all its frames");
    try in.waitForNone();
}

test "attach: a session that is killed gives exit 1 and a restored terminal" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--rom", rom });
    const pid = pid: {
        var l = try in.list();
        defer l.deinit();
        break :pid l.entries[0].meta.pid;
    };
    const kill: Kill = .{ .pid = @intCast(pid) };
    var a: Attached = try .run(&in, &id, &.{ "--no-audio", "--keyboard", "kitty" }, &.{.{ .bytes = "", .log = first_picture, .act = .{ .ctx = &kill, .func = Kill.do } }});
    defer a.deinit();
    try a.expectEnd(1, " is gone: it crashed, or was killed");
    const leave = try a.r.leaveAt();
    try pty.expectBetween(a.r.out.items, 0, leave + 8, "\x1b[<u");
}

test "attach: a paused session shows its picture, and closing the client leaves it paused" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--paused", "--rom", rom });
    try in.expectCtl(&.{ "step", "5" }, 0, "frame 5");
    var a: Attached = try .run(&in, &id, &.{ "--no-audio", "--keyboard", "kitty" }, &.{
        .{ .bytes = "\x03", .log = first_picture ++ "5, " },
        .{ .bytes = "\x03", .out = "Press Ctrl-C again to quit" },
    });
    defer a.deinit();
    try a.r.expectExit(0);
    const out = a.r.out.items;
    const from = std.mem.find(u8, out, "\x1b[?1049h").?;
    const to = std.mem.find(u8, out, "Press Ctrl-C again").?;
    var screen: TestScreen = .init(80, 24);
    try screen.feed(out[from..std.mem.findScalarLast(u8, out[0..to], 0x1b).?]);
    var drawn: usize = 0;
    for (screen.cells[0 .. 80 * 23]) |c| drawn += @intFromBool(c.cp != ' ' or c.bg);
    try testing.expect(drawn > 100);
    try pty.expectBetween(out, from, out.len, "paused");
    try in.expectCtl(&.{"info"}, 0, "paused");
    try in.expectCtl(&.{ "step", "1" }, 0, "frame 6");
}

test "attach: with sound it plays the session's, or says why there is none" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--paused", "--frames", "90", "--rom", rom, "--option", testcore.tone_key ++ "=off" });
    try in.expectCtl(&.{ "step", "1" }, 0, "frame 1");
    const go: Ctl = .{ .in = &in, .args = &.{"resume"} };
    var a: Attached = try .run(&in, &id, &.{ "--keyboard", "kitty" }, &.{.{ .bytes = "", .log = first_picture, .act = go.act() }});
    defer a.deinit();
    try a.expectEnd(0, " ended at frame 90: it has run all its frames");
    const opened = std.mem.find(u8, a.r.log_text, "info(audio): opened ") != null;
    const none = std.mem.find(u8, a.r.log_text, "warning(client): no sound: ") != null;
    if (opened == none) {
        a.r.dump();
        return error.TestUnexpectedResult;
    }
    if (opened) try pty.expectContains(a.r.log_text, " underruns");
}
