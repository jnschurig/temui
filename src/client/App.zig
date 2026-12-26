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
const process = @import("../control/process.zig");
const proto = @import("../control/proto.zig");
const registry = @import("../control/registry.zig");
const rundir = @import("../control/rundir.zig");
const Events = @import("../play/Events.zig");
const Terminal = @import("../play/Terminal.zig");
const Viewer = @import("../play/Viewer.zig");
const stats_line = @import("../play/stats_line.zig");
const stdio = @import("../play/stdio.zig");
const Client = @import("Client.zig");
const Farewell = @import("Farewell.zig");
const Link = @import("Link.zig");
const Player = @import("Player.zig");

const log = std.log.scoped(.client);
const is_windows = builtin.os.tag == .windows;

const App = @This();

const connect_timeout_s = 5;
const max_notice = 512;
const last_words: Io.Duration = .fromMilliseconds(500);
const gone_within: Io.Duration = .fromSeconds(2);
const poll: Io.Duration = .fromMilliseconds(5);

term: *Terminal,
store: *state.Store,
client: *Client,
player: Player,
gpa: Allocator,
io: Io,
dir: Io.Dir,
meta: *const registry.Metadata,
leaving: ?Farewell = null,
clock: time.Clock,
diag: *host.Diagnostic,
next_log: i96,
notice: [max_notice]u8 = undefined,

const Closed = union(enum) {
    ended: Link.End,
    as_asked,
    terminal_gone,
    detached,
    others_stay: u32,
    still_saving,
    stopped,
    told_to_stop,
    unanswered,

    fn sessionIsOver(c: Closed) bool {
        return switch (c) {
            .as_asked, .stopped => true,
            .ended => |end| end == .exit or end == .lost,
            else => false,
        };
    }
};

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

    const closed: Closed = if (entry.meta.protocol != proto.version)
        .{ .ended = .other_protocol }
    else
        try show(gpa, arena, io, env, &entry.meta, dir.dir, opts, diag);
    if (closed.sessionIsOver()) waitUntilGone(gpa, io, dir.dir, entry.id);
    const which: pick.Which = .{ .meta = &entry.meta };
    const end = switch (closed) {
        .ended => |end| end,
        .as_asked, .terminal_gone => return 0,
        .detached => {
            try stderr.print("temui: detached from session {f}; it keeps running\n", .{which});
            return 0;
        },
        .others_stay => |n| {
            try stderr.print("temui: session {f} keeps running: {d} other client{s} it\n", .{ which, n, if (n == 1) " shows" else "s show" });
            return 0;
        },
        .still_saving => {
            try stderr.print("temui: session {f} is still saving\n", .{which});
            return 0;
        },
        .stopped => {
            try stderr.print("temui: session {f} didn't answer, so it was stopped; what it hadn't saved is lost\n", .{which});
            return 1;
        },
        .told_to_stop => {
            try stderr.print("temui: session {f} hasn't answered; it was told to stop\n", .{which});
            return 1;
        },
        .unanswered => {
            try stderr.print("temui: session {f} hasn't answered, so it may still be running\n", .{which});
            return 1;
        },
    };
    const ending: Ending = .{ .meta = &entry.meta, .end = end };
    if (ending.code() == 0) log.info("{f}", .{ending}) else log.err("{f}", .{ending});
    try stderr.print("temui: {f}\n", .{ending});
    return ending.code();
}

fn waitUntilGone(gpa: Allocator, io: Io, dir: Io.Dir, id: registry.Id) void {
    const give_up = Io.Clock.awake.now(io).addDuration(gone_within);
    while (registry.isLive(gpa, io, dir, id, .zero) catch |err| err == error.RegistryBusy) {
        if (Io.Clock.awake.now(io).nanoseconds >= give_up.nanoseconds) return log.warn("session {s} still has its entry", .{id});
        io.sleep(poll, .awake) catch return;
    }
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
) !Closed {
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
        .gpa = gpa,
        .io = io,
        .dir = dir,
        .meta = meta,
        .term = &term,
        .store = &store,
        .client = &client,
        .player = .init(.{ .path = term.path, .keys = t.keys }, &opts.controls),
        .clock = clock,
        .diag = diag,
        .next_log = clock.now(),
    };
    if (opts.startup_notice.len > 0) a.player.modes.showNotice(opts.startup_notice, clock.now());
    const closed = a.run() catch |err| closed: {
        if (!session.endRequested()) return err;
        log.info("{t}: the terminal is gone, or a termination signal came", .{err});
        break :closed .terminal_gone;
    };
    if (closed == .terminal_gone) a.leaveAtOnce();
    return closed;
}

fn writeTerminal(_: ?*anyopaque, bytes: []const u8) error{WriteFailed}!void {
    return session.writeOut(bytes);
}

fn run(a: *App) !Closed {
    while (true) {
        if (session.terminationRequested()) {
            log.info("termination signal; closing", .{});
            return .terminal_gone;
        }
        const now = a.clock.now();
        while (try a.client.next(now)) |e| {
            a.player.take(&a.client.remote, e);
            switch (e) {
                .status => |s| if (a.leaving == null) if (s.notice) |n| a.showNotice(n, now),
                .reply => |reply| if (a.answered(reply, now)) |closed| return closed,
                .ended => |end| return a.over(end),
                else => {},
            }
        }
        if (try a.keepWaiting(now)) |closed| return closed;
        a.client.update(a.player.modes.view(), now) catch |err| {
            a.diag.set("drawing failed: {t}", .{err});
            return err;
        };
        if (a.term.drainPtr()) |d| d.drain(stdio.LogSink{});
        a.logStats(now);
        a.store.tick(now);

        const wake = try a.wait() orelse return .terminal_gone;
        if (wake.link) a.client.remote.link.service(a.clock.now());
        if (wake.resized) try a.resize();
        const t = a.clock.now();
        if (try a.feedKeys(wake, t)) |closed| return closed;
        _ = a.term.afterKeys(&a.player.modes, a.player.paused(&a.client.remote), t, &a.player.fx);
        if (try a.act(try a.player.tick(&a.client.remote, t), t)) |closed| return closed;
    }
}

fn wait(a: *App) !?Events.Wake {
    const now = a.clock.now();
    var deadline = time.earliest(a.client.nextDeadline(now), a.player.modes.nextDeadline());
    deadline = time.earliest(deadline, a.store.deadline());
    deadline = time.earliest(deadline, a.next_log);
    if (a.leaving) |*l| deadline = time.earliest(deadline, l.nextDeadline());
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

fn feedKeys(a: *App, wake: Events.Wake, t: i96) !?Closed {
    if (is_windows) {
        for (wake.keys) |in| if (try a.key(in, t)) |closed| return closed;
        return null;
    }
    var it = a.term.decoder.feed(wake.input, t);
    while (it.next()) |in| if (try a.key(in, t)) |closed| return closed;
    if (a.term.decoder.expire(t)) |in| if (try a.key(in, t)) |closed| return closed;
    return null;
}

fn key(a: *App, in: keys.Input, t: i96) !?Closed {
    if (a.leaving != null) {
        if (in != .key or !in.key.isCtrlC() or in.key.kind != .press) return null;
        log.info("Ctrl-C: not waiting for the session any longer", .{});
        return a.stopWaiting();
    }
    return a.act(try a.player.handle(&a.client.remote, in, t), t);
}

fn act(a: *App, o: Player.Outcome, t: i96) !?Closed {
    const v = &a.client.picture.viewer;
    if (o.toggle_stats) v.toggleStats();
    if (o.force_present) v.forcePresent();
    if (o.redraw) v.statusChanged();
    if (o.recheck_keyboard and !is_windows) a.term.recheckKeyboard(t);
    if (o.unavailable) a.showNotice("Not available in 'attach' yet", t);
    return if (o.leave) |how| a.startLeaving(how, t) else null;
}

fn startLeaving(a: *App, how: Player.Leave, now: i96) !?Closed {
    const r = &a.client.remote;
    const ends_by_kill = how == .end or how == .end_for_all;
    if (!r.joined and !ends_by_kill) return .detached;
    const ticket = r.ask(switch (how) {
        .quit => .{ .leave = .{ .end = true } },
        .detach => .{ .leave = .{ .end = false } },
        .end => .{ .kill = .{} },
        .end_for_all => .{ .kill = .{ .force = true } },
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Unsupported => return .detached,
    };
    a.leaving = .init(how, ticket, now);
    return null;
}

fn over(a: *const App, end: Link.End) Closed {
    const l = a.leaving orelse return .{ .ended = end };
    if (end == .exit and end.exit.reason != .@"error") return .as_asked;
    return if (l.stopped and end == .lost) .stopped else .{ .ended = end };
}

fn keepWaiting(a: *App, now: i96) !?Closed {
    if (a.leaving == null) return null;
    const l = &a.leaving.?;
    switch (l.due(now)) {
        .nothing => {},
        .show => {
            a.player.modes.holdNotice(l.text());
            a.client.picture.viewer.statusChanged();
        },
        .stop => {
            if (l.how == .detach) return .detached;
            if (!a.mayStop()) return .unanswered;
            a.stopSession() catch |err| switch (err) {
                error.RegistryBusy => l.tryAgain(now),
                else => return .unanswered,
            };
        },
    }
    return null;
}

fn mayStop(a: *const App) bool {
    const l = a.leaving orelse return false;
    if (l.how == .end_for_all) return true;
    const r = &a.client.remote;
    const alone = if (r.status) |s| s.clients <= 1 else false;
    return r.joined and alone;
}

fn stopSession(a: *App) !void {
    const id = a.meta.id;
    if (!try registry.isLive(a.gpa, a.io, a.dir, id[0..registry.id_len].*, .zero)) return a.leaving.?.tryAgain(a.clock.now());
    log.warn("session {s} doesn't answer; stopping its process, {d}", .{ id, a.meta.pid });
    process.end(a.meta.pid) catch |err| {
        log.warn("cannot stop process {d}: {t}", .{ a.meta.pid, err });
        return err;
    };
    a.leaving.?.stop();
}

fn stopWaiting(a: *App) Closed {
    const l = a.leaving.?;
    if (l.answered) return .still_saving;
    if (l.how == .detach) return .detached;
    if (l.stopped) return .told_to_stop;
    return if (a.stopIfGraceful()) .told_to_stop else .unanswered;
}

fn stopIfGraceful(a: *App) bool {
    if (!process.ends_gracefully or !a.mayStop()) return false;
    a.stopSession() catch return false;
    return true;
}

fn leaveAtOnce(a: *App) void {
    const r = &a.client.remote;
    if (a.leaving == null) {
        if (!r.joined) return;
        const ticket = r.ask(.{ .leave = .{ .end = true } }) catch return;
        a.leaving = .init(.quit, ticket, a.clock.now());
    }
    const l = &a.leaving.?;
    if (!l.unanswered() or l.how == .detach and r.link.unsent() == 0) return;
    const give_up = a.clock.now() + last_words.nanoseconds;
    while (a.clock.now() < give_up) {
        r.link.service(a.clock.now());
        while (r.next() catch return) |e| switch (e) {
            .ended => return,
            .reply => |reply| if (reply.ticket == l.ticket) return log.info("the session heard that this client leaves", .{}),
            else => {},
        };
        a.io.sleep(poll, .awake) catch break;
    }
    if (l.how != .detach) _ = a.stopIfGraceful();
}

fn answered(a: *App, reply: Link.Reply, now: i96) ?Closed {
    if (a.leaving) |l| if (l.ticket == reply.ticket) switch (reply.result) {
        .ok => |ok| {
            if (ok != .leave or ok.leave.ended) {
                a.leaving.?.answer();
                return null;
            }
            return if (l.how == .detach) .detached else .{ .others_stay = ok.leave.clients };
        },
        .failed => |f| {
            if (l.how == .quit or l.how == .detach) {
                log.warn("the session refused to let this client leave: {s}", .{f.message});
                return .detached;
            }
            a.leaving = null;
            a.player.modes.holdNotice(null);
            if (f.known() == .in_use) {
                a.player.modes.askEndForAll(f.viewers orelse 1, &a.player.fx);
                return null;
            }
        },
    };
    const f = switch (reply.result) {
        .ok => return null,
        .failed => |f| f,
    };
    switch (reply.cmd) {
        .kill, .pause, .@"resume", .step, .set_speed, .reset => {
            var buf: [max_notice]u8 = undefined;
            var w: Io.Writer = .fixed(&buf);
            w.print("Can't {s}: {s}", .{ switch (reply.cmd) {
                .kill => "end the session",
                .set_speed => "change the speed",
                else => |c| @tagName(c),
            }, f.message }) catch {};
            a.showNotice(w.buffered(), now);
        },
        else => log.debug("{t} refused: {s}", .{ reply.cmd, f.message }),
    }
    return null;
}

fn showNotice(a: *App, notice: []const u8, now: i96) void {
    const cut = text.utf8Cut(notice, a.notice.len);
    @memcpy(a.notice[0..cut.len], cut);
    a.player.modes.showNotice(a.notice[0..cut.len], now);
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
const Deadline = @import("../testing/wait.zig").Deadline;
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
        return runIn(in, id, extra, &.{}, script);
    }

    fn runIn(in: *const Instances, id: *const registry.Id, extra: []const [:0]const u8, env: []const [:0]const u8, script: []const pty.Step) !Attached {
        const gpa = testing.allocator;
        const log_path = try Io.Dir.path.joinZ(gpa, &.{ Io.Dir.path.dirname(in.path).?, "attach.log" });
        defer gpa.free(log_path);
        const runtime = try gpa.printSentinel("TEMUI_RUNTIME_DIR={s}", .{in.path}, 0);
        defer gpa.free(runtime);
        const ref = try gpa.dupeSentinel(u8, id, 0);
        defer gpa.free(ref);
        var envs: std.ArrayList([:0]const u8) = .empty;
        defer envs.deinit(gpa);
        try envs.append(gpa, runtime);
        try envs.appendSlice(gpa, env);
        var args: std.ArrayList([:0]const u8) = .empty;
        defer args.deinit(gpa);
        try args.appendSlice(gpa, &.{ "attach", ref, "--renderer", "ascii", "--no-config", "--log-file", log_path });
        try args.appendSlice(gpa, extra);
        return .{ .in = in, .r = try pty.runTemui(gpa, .{ .args = args.items, .log_path = log_path, .env = envs.items }, script) };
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
        .{ .bytes = "\x1b[32u", .log = first_picture ++ "5, " },
        .{ .bytes = "\x1b[113u", .out = "quit / close" },
        .{ .bytes = "\x1b[100u", .out = "detach: it keeps running" },
    });
    defer a.deinit();
    try a.expectEnd(0, "it keeps running");
    const out = a.r.out.items;
    const from = std.mem.find(u8, out, "\x1b[?1049h").?;
    const to = std.mem.find(u8, out, "pause / resume").?;
    var screen: TestScreen = .init(80, 24);
    try screen.feed(out[from..std.mem.findScalarLast(u8, out[0..to], 0x1b).?]);
    var drawn: usize = 0;
    for (screen.cells[0 .. 80 * 23]) |c| drawn += @intFromBool(c.cp != ' ' or c.bg);
    try testing.expect(drawn > 100);
    try pty.expectBetween(out, from, out.len, "paused");
    try in.expectCtl(&.{"info"}, 0, "paused");
    try in.expectCtl(&.{ "step", "1" }, 0, "frame 6");
}

const Keys = struct {
    const esc = "\x1b[27u";
    const space = "\x1b[32u";
    const a_down = "\x1b[108u";
    const a_up = "\x1b[108;1:3u";

    fn typed(comptime c: u8) []const u8 {
        return std.fmt.comptimePrint("\x1b[{d}u", .{c});
    }
};

const menu_shown = "quit / close";
const session_menu_shown = "detach: it keeps running";

const Info = struct { frame: u64, paused: bool, speed: f64 };

fn info(in: *const Instances, id: *const registry.Id) !Info {
    const r = try in.run(&.{ "ctl", id, "info", "--json" });
    defer r.deinit();
    const got = try std.json.parseFromSlice(struct { result: Info }, testing.allocator, r.stdout, .{ .ignore_unknown_fields = true });
    defer got.deinit();
    return got.value.result;
}

test "attach: detaching and attaching again keep the frame, pause, speed and mode" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--rom", rom });
    const quiet: []const [:0]const u8 = &.{ "--no-audio", "--keyboard", "kitty" };
    {
        var a: Attached = try .run(&in, &id, quiet, &.{
            .{ .bytes = Keys.typed('+'), .log = first_picture },
            .{ .bytes = Keys.space, .out = "2×" },
            .{ .bytes = Keys.typed('q'), .out = menu_shown },
            .{ .bytes = Keys.typed('d'), .out = session_menu_shown },
        });
        defer a.deinit();
        try a.expectEnd(0, "temui: detached from session ");
    }
    const running = try info(&in, &id);
    try testing.expect(!running.paused);
    try testing.expectEqual(2, running.speed);
    const d: Deadline = .start(testing.io, "the detached session to run on");
    while ((try info(&in, &id)).frame <= running.frame) try d.tick();

    {
        var a: Attached = try .run(&in, &id, quiet, &.{
            .{ .bytes = Keys.esc, .out = "GAME" },
            .{ .bytes = Keys.space, .out = "paused" },
            .{ .bytes = Keys.typed('q'), .out = menu_shown },
            .{ .bytes = Keys.typed('d'), .out = session_menu_shown },
        });
        defer a.deinit();
        try a.expectEnd(0, "temui: detached from session ");
    }
    const stopped = try info(&in, &id);
    try testing.expect(stopped.paused and stopped.frame > running.frame);
    try testing.expectEqual(2, stopped.speed);

    var a: Attached = try .run(&in, &id, quiet, &.{
        .{ .bytes = Keys.typed('i'), .out = "TUI" },
        .{ .bytes = Keys.space, .out = "GAME" },
        .{ .bytes = Keys.typed('q'), .out = menu_shown },
        .{ .bytes = Keys.typed('x'), .out = session_menu_shown },
    });
    defer a.deinit();
    try a.r.expectExit(0);
    var buf: [64]u8 = undefined;
    try pty.expectContains(a.r.log_text, try std.mem.print(&buf, first_picture ++ "{d}, ", .{stopped.frame}));
    try in.waitForNone();
}

test "attach: Ctrl-C twice and Space q q end the session with its last client" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    for ([_][]const pty.Step{
        &.{
            .{ .bytes = "\x1b[99;5u", .log = first_picture },
            .{ .bytes = "\x1b[99;5u", .out = "Press Ctrl-C again to quit" },
        },
        &.{
            .{ .bytes = Keys.space, .log = first_picture },
            .{ .bytes = Keys.typed('q'), .out = menu_shown },
            .{ .bytes = Keys.typed('q'), .out = session_menu_shown },
        },
    }) |script| {
        const id = try in.start(&.{ "--playable", "--rom", rom });
        var a: Attached = try .run(&in, &id, &.{ "--no-audio", "--keyboard", "kitty" }, script);
        defer a.deinit();
        try a.r.expectExit(0);
        try in.waitForNone();
        try in.expectNoFiles();
    }
}

const quiet_kitty: []const [:0]const u8 = &.{ "--no-audio", "--keyboard", "kitty" };

fn sessionMenuThen(comptime last: []const u8) [3]pty.Step {
    return .{
        .{ .bytes = Keys.space, .log = first_picture },
        .{ .bytes = Keys.typed('q'), .out = menu_shown },
        .{ .bytes = last, .out = session_menu_shown },
    };
}

fn isListed(in: *const Instances, id: *const registry.Id) !bool {
    var l = try in.list();
    defer l.deinit();
    for (l.entries) |*e| if (std.mem.eql(u8, &e.id, id)) return true;
    return false;
}

fn waitUntilUnlisted(in: *const Instances, id: *const registry.Id) !void {
    const d: Deadline = .start(testing.io, "the session to end");
    while (try isListed(in, id)) try d.tick();
}

fn expectRunsOn(in: *const Instances, id: *const registry.Id) !void {
    const before = (try info(in, id)).frame;
    const d: Deadline = .start(testing.io, "the session to run on");
    while ((try info(in, id)).frame <= before) try d.tick();
}

test "attach: each way of leaving ends the attached session only, or none" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const other = try in.start(&.{ "--playable", "--speed", "1", "--rom", rom });
    const Way = struct {
        name: []const u8,
        script: []const pty.Step,
        exit: union(enum) { code: u8, signal: std.posix.SIG, any },
        ends: bool,
    };
    const ways = [_]Way{
        .{ .name = "q q", .script = &sessionMenuThen(Keys.typed('q')), .exit = .{ .code = 0 }, .ends = true },
        .{ .name = "q x", .script = &sessionMenuThen(Keys.typed('x')), .exit = .{ .code = 0 }, .ends = true },
        .{ .name = "q d", .script = &sessionMenuThen(Keys.typed('d')), .exit = .{ .code = 0 }, .ends = false },
        .{ .name = "SIGTERM", .script = &.{.{ .bytes = "", .log = first_picture, .signal = .TERM }}, .exit = .{ .signal = .TERM }, .ends = true },
        .{ .name = "closed window", .script = &.{.{ .bytes = "", .log = first_picture, .hangup = .with_sighup }}, .exit = .any, .ends = true },
        .{ .name = "closed window, no SIGHUP", .script = &.{.{ .bytes = "", .log = first_picture, .hangup = .without_sighup }}, .exit = .any, .ends = true },
        .{ .name = "SIGKILL", .script = &.{.{ .bytes = "", .log = first_picture, .signal = .KILL }}, .exit = .{ .signal = .KILL }, .ends = false },
    };
    for (ways) |way| {
        errdefer std.debug.print("leaving by {s}\n", .{way.name});
        const id = try in.start(&.{ "--playable", "--speed", "1", "--rom", rom });
        var a: Attached = try .run(&in, &id, quiet_kitty, way.script);
        defer a.deinit();
        switch (way.exit) {
            .code => |code| try a.r.expectExit(code),
            .signal => |sig| try testing.expect(std.posix.W.IFSIGNALED(a.r.status) and std.posix.W.TERMSIG(a.r.status) == sig),
            .any => {},
        }
        if (way.ends) {
            if (way.exit == .code) try testing.expect(!try isListed(&in, &id)) else try waitUntilUnlisted(&in, &id);
        } else try expectRunsOn(&in, &id);
        try expectRunsOn(&in, &other);
    }
    in.killAll();
    try in.waitForNone();
    try in.expectNoFiles();
}

const SlowEnd = struct {
    in: *const Instances,
    lock: ?Io.File = null,

    fn hold(ctx: *const anyopaque) anyerror!void {
        const s: *SlowEnd = @ptrCast(@alignCast(@constCast(ctx)));
        var dir = try Io.Dir.cwd().openDir(testing.io, s.in.path, .{});
        defer dir.close(testing.io);
        s.lock = try dir.createFile(testing.io, registry.guard_name, .{ .truncate = false, .lock = .exclusive });
    }

    fn release(ctx: *const anyopaque) anyerror!void {
        const s: *SlowEnd = @ptrCast(@alignCast(@constCast(ctx)));
        s.letGo();
    }

    fn letGo(s: *SlowEnd) void {
        if (s.lock) |f| f.close(testing.io);
        s.lock = null;
    }
};

test "attach: a session that is slow to save is waited for; Ctrl-C stops the waiting, not the saving" {
    if (is_windows) return error.SkipZigTest;
    for ([_]bool{ true, false }) |patient| {
        var in: Instances = try .init();
        defer in.deinit();
        defer in.killAll();
        const saves = try Io.Dir.path.join(testing.allocator, &.{ Io.Dir.path.dirname(in.path).?, "saves" });
        defer testing.allocator.free(saves);
        const id = try in.start(&.{ "--playable", "--rom", rom, "--saves.dir", saves });
        var slow: SlowEnd = .{ .in = &in };
        defer slow.letGo();
        const last: pty.Step = if (patient)
            .{ .bytes = "", .out = "Saving", .act = .{ .ctx = &slow, .func = SlowEnd.release } }
        else
            .{ .bytes = "\x1b[99;5u", .out = "Saving" };
        var a: Attached = try .run(&in, &id, quiet_kitty, &.{
            .{ .bytes = Keys.space, .log = first_picture, .act = .{ .ctx = &slow, .func = SlowEnd.hold } },
            .{ .bytes = Keys.typed('q'), .out = menu_shown },
            .{ .bytes = Keys.typed('q'), .out = session_menu_shown },
            last,
        });
        defer a.deinit();
        if (patient) try a.r.expectExit(0) else try a.expectEnd(0, " is still saving");
        slow.letGo();
        if (patient) try in.expectNone() else try in.waitForNone();
        try in.expectNoFiles();
        try in.tmp.dir.access(testing.io, "saves/saves/other/testcore.srm", .{});
        try in.tmp.dir.access(testing.io, "saves/states/other/testcore/resume.state", .{});
    }
}

const Hang = struct {
    in: *const Instances,

    fn do(ctx: *const anyopaque) anyerror!void {
        const h: *const Hang = @ptrCast(@alignCast(ctx));
        try h.in.expectCtl(&.{"resume"}, 0, "");
        const d: Deadline = .start(testing.io, "the core to hang");
        while (true) : (try d.tick()) {
            const session_log = try h.in.tmp.dir.readFileAlloc(testing.io, "temui.log", testing.allocator, .limited(4 << 20));
            defer testing.allocator.free(session_log);
            if (std.mem.find(u8, session_log, "hanging after 30 frames") != null) return;
        }
    }
};

test "attach: a session whose core is stuck is stopped, however its only client leaves" {
    if (is_windows) return error.SkipZigTest;
    for ([_]enum { menu, impatient, sigterm }{ .menu, .impatient, .sigterm }) |by| {
        var in: Instances = try .init();
        defer in.deinit();
        defer in.killAll();
        const id = try in.start(&.{ "--playable", "--paused", "--rom", rom, "--option", testcore.hang_key ++ "=30" });
        try in.expectCtl(&.{ "step", "1" }, 0, "frame 1");
        const hang: Hang = .{ .in = &in };
        const stuck: pty.Act = .{ .ctx = &hang, .func = Hang.do };
        const menu = [_]pty.Step{
            .{ .bytes = "", .log = first_picture, .act = stuck },
            .{ .bytes = Keys.space },
            .{ .bytes = Keys.typed('q'), .out = menu_shown },
            .{ .bytes = Keys.typed('q'), .out = session_menu_shown },
            .{ .bytes = "\x1b[99;5u", .out = "Waiting for the session" },
        };
        var a: Attached = try .run(&in, &id, quiet_kitty, switch (by) {
            .menu => menu[0..4],
            .impatient => &menu,
            .sigterm => &.{ menu[0], .{ .bytes = "", .signal = .TERM } },
        });
        defer a.deinit();
        switch (by) {
            .menu => try a.expectEnd(1, " didn't answer, so it was stopped; what it hadn't saved is lost"),
            .impatient => try a.expectEnd(1, " hasn't answered; it was told to stop"),
            .sigterm => {},
        }
        if (by == .menu) try in.expectNoFiles();
        try in.waitForNone();
        try in.expectNoFiles();
    }
}

test "attach: ending a session that others show asks first; Esc cancels, Enter ends it for all" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--rom", rom });
    const socket = try in.waitForOne();
    defer testing.allocator.free(socket);
    var other = try @import("../testing/ControlClient.zig").remote(socket);
    defer other.close();
    try other.send("{\"id\":1,\"cmd\":\"join\"}\n");
    const asks = "1 other client shows this session";
    const again = sessionMenuThen(Keys.typed('x'));
    var a: Attached = try .run(&in, &id, quiet_kitty, &(sessionMenuThen(Keys.typed('x')) ++ [_]pty.Step{
        .{ .bytes = Keys.esc, .out = asks },
        .{ .bytes = Keys.space, .log = "the session goes on" },
        again[1],
        again[2],
        .{ .bytes = "\x1b[13u", .out = asks },
    }));
    defer a.deinit();
    try a.r.expectExit(0);
    var told = false;
    while (other.line() catch null) |l| told = told or std.mem.find(u8, l, "\"event\":\"exit\"") != null;
    try testing.expect(told);
    try in.expectNone();
}

test "attach: a key reaches a playable core, and none reaches a watch-only one" {
    if (is_windows) return error.SkipZigTest;
    const flash = std.fmt.comptimePrint("\x1b[38;2;{d};{d};{d}m", .{ testcore.flash_rgb[0], testcore.flash_rgb[1], testcore.flash_rgb[2] });
    for ([_]bool{ true, false }) |playable| {
        var in: Instances = try .init();
        defer in.deinit();
        defer in.killAll();
        const args: []const []const u8 = &.{ "--speed", "1", "--rom", rom, "--option", testcore.flash_key ++ "=on", "--playable" };
        const id = try in.start(args[0 .. args.len - @intFromBool(!playable)]);
        const leave_by: []const pty.Step = &.{
            .{ .bytes = Keys.a_down, .log = first_picture },
            .{ .bytes = Keys.a_up ++ Keys.space, .out = if (playable) flash else null, .log = if (playable) null else "info(client): stats: " },
            .{ .bytes = Keys.typed('q'), .out = menu_shown },
            .{ .bytes = Keys.typed('d'), .out = session_menu_shown },
        };
        var a: Attached = try .runIn(&in, &id, &.{ "--no-audio", "--keyboard", "kitty" }, &.{"COLORTERM=truecolor"}, leave_by);
        defer a.deinit();
        try a.expectEnd(0, "temui: detached from session ");
        try testing.expectEqual(playable, std.mem.find(u8, a.r.out.items, flash) != null);
        if (!playable) {
            try testing.expect(std.mem.find(u8, a.r.out.items, "watching") != null);
            try testing.expect(std.mem.find(u8, a.r.out.items, "GAME") == null);
            try testing.expect(std.mem.find(u8, a.r.out.items, "save state") == null);
            try testing.expect(!(try info(&in, &id)).paused);
        }
    }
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
