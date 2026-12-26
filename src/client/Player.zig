const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const proto = @import("../control/proto.zig");
const keys = @import("../term/keys.zig");
const map = @import("../controls/map.zig");
const Store = @import("../controls/Store.zig");
const Modes = @import("../play/Modes.zig");
const Link = @import("Link.zig");
const Remote = @import("Remote.zig");

const log = std.log.scoped(.client);

const Player = @This();

pub const Leave = enum { quit, end, end_for_all, detach };

pub const Outcome = struct {
    leave: ?Leave = null,
    recheck_keyboard: bool = false,
    toggle_stats: bool = false,
    force_present: bool = false,
    redraw: bool = false,
    unavailable: bool = false,
};

const Asked = struct { ticket: Link.Ticket, paused: bool };

modes: Modes,
fx: Modes.Effects = .{},
controls: *const Store,
asked: ?Asked = null,
answered: ?bool = null,
passed_over: bool = false,

pub fn init(modes: Modes.Config, controls: *const Store) Player {
    var cfg = modes;
    cfg.of_session = true;
    return .{ .modes = .init(cfg), .controls = controls };
}

pub fn take(p: *Player, r: *const Remote, event: Remote.Event) void {
    switch (event) {
        .ready => {
            const system: map.System = .named(r.session.system);
            p.modes.config.mapping = p.controls.mapping(system);
            p.modes.config.game_name = Io.Dir.path.stem(r.session.rom);
            log.info("controls: {t}", .{system});
            if (r.watchOnly()) p.modes.watch();
            if (!r.joined) p.follow(r, null);
        },
        .status => {
            p.answered = null;
            if (p.asked == null) p.follow(r, null) else p.passed_over = true;
        },
        .reply => |reply| {
            const asked = p.asked orelse return;
            if (reply.ticket != asked.ticket) return;
            p.asked = null;
            defer p.passed_over = false;
            const done: ?@FieldType(proto.Result, "set_mode") = if (reply.result == .ok and reply.result.ok == .set_mode) reply.result.ok.set_mode else null;
            if (reply.result == .ok) p.answered = if (done) |d| d.paused else asked.paused;
            const mode: ?proto.Mode = if (done) |d| d.mode else null;
            if (mode != null or p.passed_over or reply.result == .failed) p.follow(r, mode);
        },
        else => {},
    }
}

fn follow(p: *Player, r: *const Remote, newer: ?proto.Mode) void {
    const st = r.status orelse return;
    const held = if (newer != null and !p.passed_over) p.modes.held_pause else st.paused_by == .pause;
    p.modes.follow(newer orelse st.mode orelse p.modes.mode, held);
}

pub fn paused(p: *const Player, r: *const Remote) bool {
    if (p.asked) |a| return a.paused;
    if (p.answered) |was| return was;
    return if (r.status) |s| s.paused else false;
}

pub fn handle(p: *Player, r: *Remote, in: keys.Input, now: i96) Allocator.Error!Outcome {
    if (r.status == null and !(in == .key and in.key.isCtrlC())) return .{};
    p.modes.handle(in, now, p.paused(r), &p.fx);
    return p.apply(r);
}

pub fn tick(p: *Player, r: *Remote, now: i96) Allocator.Error!Outcome {
    p.modes.tick(now, &p.fx);
    return p.apply(r);
}

pub fn apply(p: *Player, r: *Remote) Allocator.Error!Outcome {
    defer p.fx.clear();
    var out: Outcome = .{};
    for (p.fx.slice()) |e| switch (e) {
        .engine => |cmd| switch (cmd) {
            .set_input => |in| _ = try ask(r, .{ .hold = .{ .port = in.port, .buttons = .{ .down = in.buttons } } }),
            .pause => try p.askPause(r, .{ .pause = .{} }, true),
            .@"resume" => try p.askPause(r, .{ .@"resume" = .{} }, false),
            .step => _ = try ask(r, .{ .step = .{ .n = 1 } }),
            .faster => _ = try ask(r, .{ .set_speed = .{ .step = .faster } }),
            .slower => _ = try ask(r, .{ .set_speed = .{ .step = .slower } }),
            .reset_speed => _ = try ask(r, .{ .set_speed = .{ .speed = .{ .value = .{ .x = 1 } } } }),
            .reset => _ = try ask(r, .{ .reset = .{} }),
            else => unreachable,
        },
        .set_mode => |m| try p.askPause(r, .{ .set_mode = .{ .mode = m.mode, .stay_paused = m.stay_paused } }, m.mode == .tui or p.modes.held_pause),
        .can_play => |can| {
            r.can_play = can;
            if (r.has(.join)) _ = try ask(r, .{ .join = .{ .can_play = can } });
            const alone = if (r.status) |s| s.clients <= 1 else false;
            if (!can and alone and !r.watchOnly() and !p.paused(r)) try p.askPause(r, .{ .pause = .{} }, true);
        },
        .layers_changed => out.redraw = true,
        .toggle_stats => out.toggle_stats = true,
        .force_present => out.force_present = true,
        .recheck_keyboard => out.recheck_keyboard = true,
        .quit => out.leave = .quit,
        .end_session => out.leave = .end,
        .end_for_all => out.leave = .end_for_all,
        .detach => out.leave = .detach,
        .state => |s| if (s != .read_slots) {
            out.unavailable = true;
        },
        .audio, .sync, .open_controls => out.unavailable = true,
        .open_browser, .close_game => unreachable,
    };
    return out;
}

fn askPause(p: *Player, r: *Remote, args: proto.Args, then_paused: bool) Allocator.Error!void {
    const ticket = try ask(r, args) orelse return;
    p.asked = .{ .ticket = ticket, .paused = then_paused };
}

fn ask(r: *Remote, args: proto.Args) Allocator.Error!?Link.Ticket {
    return r.ask(args) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Unsupported => {
            log.warn("the session doesn't know {t}", .{@as(proto.Command, args)});
            return null;
        },
    };
}

const testing = std.testing;
const wait = @import("../testing/wait.zig");
const Instances = @import("../testing/Instances.zig");
const Driven = @import("../testing/Driven.zig");
const Config = @import("../config/Config.zig");
const rom = @import("test_options").testcore_rom;

const Rig = struct {
    in: Instances,
    entries: @import("../control/registry.zig").List,
    r: Remote,
    d: Driven,
    cfg: Config,
    controls: Store,
    p: Player,

    fn init(f: *Rig, args: []const []const u8) !void {
        f.in = try .init();
        errdefer f.in.deinit();
        errdefer f.in.killAll();
        _ = try f.in.start(args);
        f.entries = try f.in.list();
        errdefer f.entries.deinit();
        f.r = try .open(testing.allocator, &f.entries.entries[0].meta, true, wait.default_timeout, Io.Clock.awake.now(testing.io).nanoseconds);
        errdefer f.r.deinit();
        f.d = try .init(&f.r);
        f.cfg = try .init(testing.allocator);
        f.controls = .init(&f.cfg, null);
        f.p = .init(.{ .path = .kitty }, &f.controls);
    }

    fn deinit(f: *Rig) void {
        f.cfg.deinit();
        f.d.deinit();
        f.r.deinit();
        f.entries.deinit();
        f.in.killAll();
        f.in.deinit();
    }

    fn until(f: *Rig, comptime field: []const u8, want: @FieldType(proto.Status, field)) !void {
        while (f.r.status == null or f.p.asked != null or !std.meta.eql(@field(f.r.status.?, field), want)) f.p.take(&f.r, try f.d.next());
    }

    fn key(f: *Rig, e: keys.Event) !Outcome {
        return f.p.handle(&f.r, .{ .key = e }, 0);
    }
};

test "a player's switches and pauses reach the session, and the session's reach the player" {
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try testing.expectEqual(Outcome{}, try f.key(.named(.escape)));
    try f.until("mode", .game);
    _ = try f.key(.named(.escape));
    try testing.expect(f.p.paused(&f.r));
    _ = try f.key(.char('p'));
    try f.until("paused_by", .pause);
    try testing.expect(f.p.modes.view().mode == .tui and f.p.modes.view().held_pause);
    _ = try f.key(.char('p'));
    _ = try f.key(.char('i'));
    try testing.expect(!f.p.paused(&f.r));
    try f.until("mode", .game);
    try testing.expect(!f.r.status.?.paused and f.p.modes.view().mode == .game);

    try f.in.expectCtl(&.{"pause"}, 0, "");
    try f.until("paused_by", .pause);
    try testing.expect(f.p.modes.view().held_pause and f.p.paused(&f.r));
    const before = f.r.status.?.stats.frame;
    _ = try f.key(.char('.'));
    while (f.r.status.?.stats.frame == before) f.p.take(&f.r, try f.d.next());
    try testing.expectEqual(before + 1, f.r.status.?.stats.frame);
}

test "a terminal that stops reporting key releases pauses the game of its only client" {
    const logs = @import("../testing/logs.zig");
    const lv = logs.quiet();
    defer logs.restore(lv);
    var f: Rig = undefined;
    try f.init(&.{ "--playable", "--rom", rom });
    defer f.deinit();
    try f.until("mode", .game);
    f.p.modes.switchToDisabled(f.p.paused(&f.r), &f.p.fx);
    _ = try f.p.apply(&f.r);
    try f.until("paused_by", .pause);
    try testing.expectEqual(proto.Mode.game, f.r.status.?.mode.?);
    try testing.expectEqual(proto.Mode.tui, f.p.modes.view().mode);
}
