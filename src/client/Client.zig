const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const time = @import("../time.zig");
const caps = @import("../term/caps.zig");
const registry = @import("../control/registry.zig");
const PresentFps = @import("../config/Config.zig").PresentFps;
const Modes = @import("../play/Modes.zig");
const Viewer = @import("../play/Viewer.zig");
const stats_line = @import("../play/stats_line.zig");
const Remote = @import("Remote.zig");
const Picture = @import("Picture.zig");
const Sound = @import("Sound.zig");

const log = std.log.scoped(.client);

const Client = @This();

pub const Config = struct {
    can_play: bool,
    timeout: Io.Duration,
    choice: caps.Choice,
    output: Viewer.Output,
    present_fps: PresentFps = .{},
    picture: Picture.Config,
    sound: Sound.Config = .{},
};

gpa: Allocator,
remote: Remote,
picture: Picture,
sound: Sound,
present_fps: PresentFps,
can_play: bool,
label: []const u8 = "",
drawn: bool = false,

pub fn open(gpa: Allocator, io: Io, meta: *const registry.Metadata, clock: time.Clock, cfg: Config) !Client {
    var remote: Remote = try .open(gpa, meta, cfg.can_play, cfg.timeout, clock.now());
    errdefer remote.deinit();
    return .{
        .gpa = gpa,
        .remote = remote,
        .picture = try .init(gpa, io, cfg.choice, clock, cfg.output, cfg.picture),
        .sound = .init(gpa, io, cfg.sound),
        .present_fps = cfg.present_fps,
        .can_play = cfg.can_play,
    };
}

pub fn deinit(c: *Client) void {
    c.sound.deinit();
    c.picture.deinit();
    c.remote.deinit();
    c.gpa.free(c.label);
    c.* = undefined;
}

pub fn next(c: *Client, now: i96) Allocator.Error!?Remote.Event {
    const e = try c.remote.next() orelse return null;
    if (e == .ready) try c.ready();
    try c.sound.take(&c.remote, e, now);
    try c.picture.take(&c.remote, e, now);
    return e;
}

fn ready(c: *Client) Allocator.Error!void {
    const s = &c.remote.session;
    c.label = try c.gpa.print("{s} · {s}", .{ Io.Dir.path.stem(s.rom), s.core });
    c.picture.fps = c.present_fps.of(.named(s.system));
    log.info("session {s}: {s}{s}", .{ s.id, c.label, if (c.remote.watchOnly()) ", watching only" else "" });
}

pub fn update(c: *Client, modes: Modes.View, now: i96) !void {
    try c.sound.update(&c.remote);
    try c.picture.update(&c.remote, .{
        .view = c.shown(modes),
        .game = c.label,
        .audio = c.sound.status(),
        .sound = c.sound.stats(),
    }, now);
    if (c.drawn or c.picture.seq == 0) return;
    c.drawn = true;
    log.info("first picture: frame {d}, {d}x{d}", .{ c.picture.number, c.picture.frame.width, c.picture.frame.height });
}

fn shown(c: *const Client, modes: Modes.View) Modes.View {
    const st = c.remote.status orelse return modes;
    var v = modes;
    v.mode = if (c.remote.watchOnly()) .game else if (!c.can_play) .tui else st.mode orelse .game;
    v.held_pause = st.paused_by == .pause;
    return v;
}

pub fn stats(c: *const Client, now: i96) ?stats_line.State {
    return c.picture.statusAt(c.remote.status orelse return null, c.sound.stats(), now);
}

pub fn nextDeadline(c: *const Client, now: i96) ?i96 {
    return c.picture.nextDeadline(&c.remote, now);
}

const testing = std.testing;
const wait = @import("../testing/wait.zig");
const Events = @import("../play/Events.zig");
const Instances = @import("../testing/Instances.zig");
const rom = @import("test_options").testcore_rom;

fn discard(_: ?*anyopaque, _: []const u8) error{WriteFailed}!void {}

test "a client shows a paused session's picture, in the session's mode, and leaves it as it was" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    _ = try in.start(&.{ "--playable", "--paused", "--rom", rom });
    try in.expectCtl(&.{ "step", "7" }, 0, "frame 7");
    var entries = try in.list();
    defer entries.deinit();
    var dir = try Io.Dir.cwd().openDir(testing.io, in.path, .{});
    defer dir.close(testing.io);

    {
        var c: Client = try .open(testing.allocator, testing.io, &entries.entries[0].meta, time.awake(testing.io), .{
            .can_play = true,
            .timeout = wait.default_timeout,
            .choice = .{ .backend = .ascii, .ascii_color = .none, .cell_px = .{ .w = 10, .h = 20 } },
            .output = .{ .writeFn = discard },
            .picture = .{ .dir = dir, .window = .{ .cols = 40, .rows = 12, .px_w = 0, .px_h = 0 } },
            .sound = .{ .on = false },
        });
        defer c.deinit();
        var ev: Events = try .init(testing.io, .{ .in = null, .out = undefined, .link = &c.remote.link });
        defer ev.deinit();
        const clock = time.awake(testing.io);
        const modes: Modes = .init(.{ .path = .kitty });
        const patience: wait.Deadline = .start(testing.io, "the session's picture");
        while (!c.drawn) {
            while (try c.next(clock.now())) |e| try testing.expect(e != .ended);
            try c.update(modes.view(), clock.now());
            if (patience.expired()) return error.TestTimeout;
            const w = try ev.wait(time.earliest(c.nextDeadline(clock.now()), patience.at.nanoseconds));
            if (w.link) c.remote.link.service(clock.now());
        }
        try testing.expectEqual(7, c.picture.number);
        try testing.expect(c.picture.frame.width > 0);
        try testing.expect(std.mem.startsWith(u8, c.label, "testcore · "));
        const v = c.shown(modes.view());
        try testing.expect(v.mode == .game and v.held_pause);
        c.can_play = false;
        try testing.expectEqual(.tui, c.shown(modes.view()).mode);
        try testing.expect(c.stats(clock.now()).?.paused);
    }
    try in.expectCtl(&.{"info"}, 0, "paused");
    try in.expectCtl(&.{ "step", "1" }, 0, "frame 8");
}
