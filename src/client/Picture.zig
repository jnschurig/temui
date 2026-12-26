const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const time = @import("../time.zig");
const reason = @import("../fs/reason.zig");
const caps = @import("../term/caps.zig");
const proto = @import("../control/proto.zig");
const registry = @import("../control/registry.zig");
const frame_shm = @import("../control/frame_shm.zig");
const schema = @import("../config/schema.zig");
const Renderer = @import("../render/Renderer.zig");
const Modes = @import("../play/Modes.zig");
const Stats = @import("../play/Stats.zig");
const Viewer = @import("../play/Viewer.zig");
const stats_line = @import("../play/stats_line.zig");
const statusline = @import("../ui/statusline.zig");
const States = @import("../saves/States.zig");
const Link = @import("Link.zig");
const Remote = @import("Remote.zig");

const log = std.log.scoped(.client);

const Picture = @This();

const paused_poll_ns: i96 = 250 * std.time.ns_per_ms;

pub const Config = struct {
    dir: Io.Dir,
    fps: ?f64 = null,
    detailed_stats: bool = false,
    window: caps.WinSize,
    layout: statusline.Layout = statusline.default_layout,
    icons: statusline.Icons = .ascii,
};

pub const Around = struct {
    view: Modes.View,
    game: []const u8 = "",
    audio: Viewer.AudioStatus,
    sound: ?stats_line.Audio = null,
    slots: *const [9]States.Slot = &no_slots,

    const no_slots: [9]States.Slot = @splat(.empty);
};

gpa: Allocator,
io: Io,
dir: Io.Dir,
fps: ?f64,
viewer: Viewer,
stats: Stats,
reader: ?frame_shm.Reader = null,
attaching: ?Link.Ticket = null,
attached: bool = false,
over: bool = false,
newest: ?proto.ShmFrame = null,
read_last: ?proto.ShmFrame = null,
grabbing: ?Link.Ticket = null,
grab_again: bool = false,
poll_period_ns: i96 = paused_poll_ns,
poll_at: ?i96 = null,
frame: Renderer.Frame = .{ .width = 0, .height = 0, .rgb = &.{} },
number: u64 = 0,
seq: u64 = 0,
pixels: std.ArrayList(u8) = .empty,
spare: std.ArrayList(u8) = .empty,
aspect: ?f64 = null,

pub fn init(gpa: Allocator, io: Io, choice: caps.Choice, clock: time.Clock, output: Viewer.Output, cfg: Config) !Picture {
    return .{
        .gpa = gpa,
        .io = io,
        .dir = cfg.dir,
        .fps = cfg.fps,
        .viewer = try .init(gpa, io, choice, clock, output, .{
            .present_fps = null,
            .detailed_stats = cfg.detailed_stats,
            .window = cfg.window,
            .layout = cfg.layout,
            .icons = cfg.icons,
        }),
        .stats = .init(clock.now()),
    };
}

pub fn deinit(p: *Picture) void {
    p.viewer.deinit(&p.stats);
    p.closeReader();
    p.pixels.deinit(p.gpa);
    p.spare.deinit(p.gpa);
    p.* = undefined;
}

pub fn take(p: *Picture, r: *Remote, event: Remote.Event, now: i96) Allocator.Error!void {
    switch (event) {
        .ready, .status => {
            p.viewer.statusChanged();
            if (r.status) |s| if (!p.attached) try p.attach(r, s.core_fps);
        },
        .frame => |f| if (p.reader != null) {
            p.newest = f;
        } else try p.grab(r),
        .reply => |reply| {
            if (reply.ticket == p.attaching) p.attachDone(reply.result, now);
            if (reply.ticket == p.grabbing) try p.grabbed(r, reply.result);
        },
        .ended => {
            p.over = true;
            p.poll_at = null;
        },
        .audio, .exit => {},
    }
}

fn attach(p: *Picture, r: *Remote, core_fps: f64) Allocator.Error!void {
    p.attached = true;
    const id = r.session.id;
    if (id.len == registry.id_len) {
        p.reader = frame_shm.Reader.open(p.io, p.dir, &registry.nameOf(id[0..registry.id_len].*, .frame)) catch |err| none: {
            log.warn("can't open the session's frame file, so frames come over the socket: {s}", .{reason.of(err)});
            break :none null;
        };
    }
    const fps = std.math.clamp(p.fps orelse core_fps, schema.min_number, proto.max_fps);
    p.poll_period_ns = Viewer.periodOf(fps);
    p.attaching = r.ask(.{ .attach = .{ .fps = fps } }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Unsupported => null,
    };
}

fn attachDone(p: *Picture, result: Link.Reply.Result, now: i96) void {
    p.attaching = null;
    const f = switch (result) {
        .ok => return,
        .failed => |f| f,
    };
    log.warn("the session announces no frames, so they are asked for: {s}", .{f.message});
    p.closeReader();
    p.poll_at = now;
}

fn closeReader(p: *Picture) void {
    if (p.reader) |*reader| reader.close();
    p.reader = null;
    p.newest = null;
}

fn grab(p: *Picture, r: *Remote) Allocator.Error!void {
    if (p.over) return;
    if (p.grabbing != null) {
        p.grab_again = true;
        return;
    }
    p.grabbing = r.ask(.{ .grab_frame = .{ .transport = if (p.reader != null) .shm else .@"inline" } }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Unsupported => null,
    };
}

fn grabbed(p: *Picture, r: *Remote, result: Link.Reply.Result) Allocator.Error!void {
    p.grabbing = null;
    switch (result) {
        .ok => |ok| switch (ok.grab_frame) {
            .shm => |f| if (p.reader != null) {
                p.newest = f;
            },
            .@"inline" => |f| try p.showInline(f),
        },
        .failed => |f| if (f.known() != .invalid_state) {
            log.warn("no picture from the session: {s}", .{f.message});
            p.poll_at = null;
        },
    }
    const again = p.grab_again;
    p.grab_again = false;
    if (again and p.reader == null) try p.grab(r);
}

fn showInline(p: *Picture, f: proto.InlineFrame) Allocator.Error!void {
    const rgb = f.data.bytes;
    if (@as(u128, f.width) * f.height * 3 != rgb.len) {
        log.warn("the session sent a frame of {d}x{d} in {d} bytes", .{ f.width, f.height, rgb.len });
        return;
    }
    if (p.seq > 0 and f.frame == p.number and f.width == p.frame.width and f.height == p.frame.height and std.mem.eql(u8, rgb, p.frame.rgb)) return;
    p.spare.clearRetainingCapacity();
    try p.spare.appendSlice(p.gpa, rgb);
    p.show(.{ .width = f.width, .height = f.height, .rgb = p.spare.items }, f.frame);
}

fn readNewest(p: *Picture, r: *Remote) Allocator.Error!void {
    const reader = if (p.reader) |*x| x else return;
    const f = p.newest orelse return;
    p.newest = null;
    if (p.read_last) |last| if (last.slot == f.slot and last.seq == f.seq) return;
    const got = reader.read(p.gpa, &p.spare, f.slot, f.seq) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Torn => return p.grab(r),
        else => {
            log.warn("can't read the session's frame file, so frames come over the socket: {s}", .{reason.of(err)});
            p.closeReader();
            return p.grab(r);
        },
    };
    p.read_last = f;
    p.show(Renderer.frameFrom(got.image), got.number);
}

fn show(p: *Picture, frame: Renderer.Frame, number: u64) void {
    std.mem.swap(std.ArrayList(u8), &p.pixels, &p.spare);
    p.frame = frame;
    p.number = number;
    p.seq += 1;
}

pub fn update(p: *Picture, r: *Remote, around: Around, now: i96) !void {
    const status = r.status orelse return;
    try p.readNewest(r);
    if (p.poll_at) |at| if (now >= at) {
        try p.grab(r);
        p.poll_at = now + if (status.paused) @max(p.poll_period_ns, paused_poll_ns) else p.poll_period_ns;
    };
    if (p.aspect != status.aspect_ratio) {
        p.aspect = status.aspect_ratio;
        p.viewer.forcePresent();
    }
    try p.viewer.update(.{
        .frame = p.frame,
        .seq = p.seq,
        .aspect = if (p.aspect) |a| @floatCast(a) else null,
        .status = p.statusAt(status, around.sound, now),
        .view = around.view,
        .game = around.game,
        .audio = around.audio,
        .slots = around.slots,
    }, &p.stats, now);
}

pub fn statusAt(p: *const Picture, status: proto.Status, sound: ?stats_line.Audio, now: i96) stats_line.State {
    var rates = p.stats.rates(now);
    rates.emulated_fps = status.stats.fps;
    return .{
        .rates = rates,
        .speed = status.speed.value,
        .paused = status.paused,
        .rebases = status.stats.rebases,
        .audio = sound,
    };
}

pub fn nextDeadline(p: *const Picture, r: *const Remote, now: i96) ?i96 {
    if (r.status == null) return null;
    if (p.newest != null) return now;
    return time.earliest(p.viewer.nextDeadline(p.seq, now), p.poll_at);
}

const testing = std.testing;
const wait = @import("../testing/wait.zig");
const logs = @import("../testing/logs.zig");
const Peer = @import("../testing/Peer.zig");
const Driven = @import("../testing/Driven.zig");
const Instances = @import("../testing/Instances.zig");
const ms = std.time.ns_per_ms;
const rom = @import("test_options").testcore_rom;

const nothing_around: Around = .{ .view = .{ .mode = .game, .menu = null, .box = null }, .audio = .{ .none = "" } };

const Screen = struct {
    out: std.ArrayList(u8) = .empty,
    clock: time.FakeClock = .{},
    during_write: ?struct { ctx: *Session, func: *const fn (*Session) anyerror!void } = null,

    fn deinit(s: *Screen) void {
        s.out.deinit(testing.allocator);
    }

    fn write(ctx: ?*anyopaque, bytes: []const u8) error{WriteFailed}!void {
        const s: *Screen = @ptrCast(@alignCast(ctx.?));
        s.out.appendSlice(testing.allocator, bytes) catch return error.WriteFailed;
        const d = s.during_write orelse return;
        s.during_write = null;
        d.func(d.ctx) catch return error.WriteFailed;
    }

    fn picture(s: *Screen, dir: Io.Dir, fps: ?f64) !Picture {
        return .init(testing.allocator, testing.io, .{
            .backend = .ascii,
            .ascii_color = .truecolor,
            .cell_px = .{ .w = 10, .h = 20 },
        }, s.clock.clock(), .{ .ctx = s, .writeFn = write }, .{
            .dir = dir,
            .fps = fps,
            .window = .{ .cols = 40, .rows = 12, .px_w = 0, .px_h = 0 },
        });
    }
};

const all_commands = "[\"hello\",\"info\",\"attach\",\"grab_frame\",\"join\",\"leave\",\"set_mode\",\"hold\",\"panel\"]";

const Session = struct {
    peer: Peer,
    frames: ?frame_shm.Writer,
    screen: Screen,
    r: Remote,
    p: Picture,
    said: [1024]u8,

    fn init(s: *Session, opts: struct { fps: ?f64 = null, asked_fps: []const u8 = "60", frame_file: bool = true }) !void {
        try s.peer.init();
        errdefer s.peer.deinit();
        s.frames = if (opts.frame_file) try .create(testing.io, s.peer.tmp.dir, "abcdef.frame".*, 4, 4) else null;
        errdefer if (s.frames) |*f| f.close();
        s.r = try .open(testing.allocator, &s.peer.meta(), true, wait.default_timeout, 0);
        errdefer s.r.deinit();
        s.screen = .{};
        errdefer s.screen.deinit();
        s.p = try s.screen.picture(s.peer.tmp.dir, opts.fps);
        errdefer s.p.deinit();
        try s.peer.accept(&s.r.link);
        try s.expect("\"cmd\":\"hello\"");
        try s.say("{{\"id\":1,\"ok\":true,\"result\":{{\"protocol\":1,\"temui\":\"9\",\"instance\":{{\"id\":\"abcdef\",\"pid\":7,\"kind\":\"run\",\"playable\":true,\"protocol\":1,\"temui\":\"9\",\"rom\":\"/a\",\"core\":\"c\",\"started\":1,\"socket\":\"s\"}},\"commands\":" ++ all_commands ++ "}}}}\n", .{});
        try s.expect("\"cmd\":\"join\"");
        try s.say("{{\"id\":2,\"ok\":true,\"result\":{{\"mode\":\"game\",\"paused\":false,\"clients\":1}}}}\n", .{});
        try testing.expectEqual(null, s.p.nextDeadline(&s.r, 0));
        try s.update(0);
        try testing.expectEqual(0, s.screen.out.items.len);
        try s.status(false, "null");
        var want: [64]u8 = undefined;
        try s.expect(try std.mem.print(&want, "{{\"id\":3,\"cmd\":\"attach\",\"fps\":{s}}}", .{opts.asked_fps}));
        try s.update(0);
        s.screen.out.clearRetainingCapacity();
    }

    fn deinit(s: *Session) void {
        s.p.deinit();
        s.r.deinit();
        s.screen.deinit();
        if (s.frames) |*f| f.close();
        s.peer.deinit();
    }

    fn say(s: *Session, comptime fmt: []const u8, args: anytype) !void {
        try s.peer.say(&s.r.link, try std.mem.print(&s.said, fmt, args));
        while (try s.r.next()) |e| try s.p.take(&s.r, e, s.screen.clock.t);
    }

    fn expect(s: *Session, part: []const u8) !void {
        try s.peer.expect(&s.r.link, part);
    }

    fn status(s: *Session, paused: bool, aspect: []const u8) !void {
        try s.say("{{\"event\":\"status\",\"mode\":\"game\",\"paused\":{},\"speed\":1,\"aspect_ratio\":{s},\"core_fps\":60,\"clients\":1,\"panel_elsewhere\":false,\"stats\":{{\"frame\":1,\"fps\":60,\"rebases\":0}}}}\n", .{ paused, aspect });
    }

    fn put(s: *Session, value: u8) !proto.ShmFrame {
        const rgb: [4 * 4 * 3]u8 = @splat(value);
        return s.frames.?.publish(.{ .width = 4, .height = 4, .rgb = &rgb }, value);
    }

    fn announce(s: *Session, f: proto.ShmFrame) !void {
        try s.say("{{\"event\":\"frame\",\"transport\":\"shm\",\"frame\":{d},\"width\":4,\"height\":4,\"slot\":{d},\"seq\":{d}}}\n", .{ f.frame, f.slot, f.seq });
    }

    fn inlineReply(s: *Session, id: u32, value: u8) !void {
        const rgb: [4 * 4 * 3]u8 = @splat(value);
        try s.say("{{\"id\":{d},\"ok\":true,\"result\":{{\"transport\":\"inline\",\"frame\":{d},\"width\":4,\"height\":4,\"data\":\"{b64}\"}}}}\n", .{ id, value, &rgb });
    }

    fn update(s: *Session, now: i96) !void {
        s.screen.clock.t = now;
        try s.p.update(&s.r, nothing_around, now);
    }

    fn expectDrawn(s: *Session, value: u8, presented: u64) !void {
        errdefer std.debug.print("frame {d}, drawn {d} times\n", .{ s.p.number, s.p.stats.totals.presented });
        try testing.expectEqual(presented, s.p.stats.totals.presented);
        try testing.expectEqual(value, s.p.number);
        try testing.expect(std.mem.allEqual(u8, s.p.frame.rgb, value));
        var color: [16]u8 = undefined;
        try testing.expect(std.mem.find(u8, s.screen.out.items, try std.mem.print(&color, "2;{d};{d};{d}", .{ value, value, value })) != null);
        s.screen.out.clearRetainingCapacity();
    }
};

test "a frame is drawn when it arrives, however soon after the last one" {
    var s: Session = undefined;
    try s.init(.{});
    defer s.deinit();
    for (1..6) |n| {
        const value: u8 = @intCast(n * 40);
        try s.announce(try s.put(value));
        try testing.expectEqual(1 * ms, s.p.nextDeadline(&s.r, 1 * ms));
        try s.update(1 * ms);
        try s.expectDrawn(value, n);
        try testing.expect(s.p.nextDeadline(&s.r, 1 * ms).? > 1 * ms);
    }
}

test "the session is asked for the client's rate, within what the protocol takes" {
    for ([_]struct { f64, []const u8 }{ .{ 30, "30" }, .{ 1000, "240" } }) |case| {
        var s: Session = undefined;
        try s.init(.{ .fps = case[0], .asked_fps = case[1] });
        s.deinit();
    }
}

test "while the terminal is busy only the newest frame is kept" {
    var s: Session = undefined;
    try s.init(.{});
    defer s.deinit();
    s.screen.during_write = .{ .ctx = &s, .func = struct {
        fn run(x: *Session) anyerror!void {
            for (2..8) |n| try x.announce(try x.put(@intCast(n * 30)));
        }
    }.run };
    try s.announce(try s.put(30));
    try s.update(0);
    try s.expectDrawn(30, 1);
    try s.update(0);
    try s.expectDrawn(210, 2);
    try testing.expectEqual(null, s.p.newest);
}

test "a frame that was overwritten is replaced by the newest, drawn once" {
    var s: Session = undefined;
    try s.init(.{});
    defer s.deinit();
    const gone = try s.put(10);
    _ = try s.put(20);
    const last = try s.put(30);
    try s.announce(gone);
    try s.update(0);
    try testing.expectEqual(0, s.p.stats.totals.presented);
    try s.expect("{\"id\":4,\"cmd\":\"grab_frame\",\"transport\":\"shm\"}");
    try s.announce(last);
    try s.update(0);
    try s.expectDrawn(30, 1);
    try s.say("{{\"id\":4,\"ok\":true,\"result\":{{\"transport\":\"shm\",\"frame\":30,\"width\":4,\"height\":4,\"slot\":{d},\"seq\":{d}}}}}\n", .{ last.slot, last.seq });
    try s.update(0);
    try testing.expectEqual(1, s.p.stats.totals.presented);
}

test "the picture has the session's aspect ratio, also when it changes while paused" {
    var s: Session = undefined;
    try s.init(.{});
    defer s.deinit();
    try s.announce(try s.put(50));
    try s.update(0);
    try s.expectDrawn(50, 1);
    const square = s.p.viewer.renderer.fitted(s.p.frame, s.p.viewer.rect, null);
    try s.status(true, "1.5");
    try testing.expectEqual(0, s.p.nextDeadline(&s.r, 0));
    try s.update(0);
    try s.expectDrawn(50, 2);
    const wide = s.p.viewer.renderer.fitted(s.p.frame, s.p.viewer.rect, 1.5);
    try testing.expect(wide.cols > square.cols);
    const box = s.p.viewer.renderer.impl.ascii.last.?.box;
    try testing.expectEqual(wide.cols, box.cols);
    try testing.expectEqual(wide.rows, box.rows);
    try s.status(true, "1.5");
    try s.update(0);
    try testing.expectEqual(2, s.p.stats.totals.presented);
}

test "without a frame file here, each announced frame is fetched over the socket" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var s: Session = undefined;
    try s.init(.{ .frame_file = false });
    defer s.deinit();
    try s.announce(.{ .frame = 1, .width = 4, .height = 4, .slot = 0, .seq = 2 });
    try s.expect("{\"id\":4,\"cmd\":\"grab_frame\",\"transport\":\"inline\"}");
    try s.announce(.{ .frame = 2, .width = 4, .height = 4, .slot = 1, .seq = 2 });
    try s.inlineReply(4, 60);
    try s.update(0);
    try s.expectDrawn(60, 1);
    try s.expect("{\"id\":5,\"cmd\":\"grab_frame\",\"transport\":\"inline\"}");
    try s.inlineReply(5, 90);
    try s.update(0);
    try s.expectDrawn(90, 2);
    try testing.expectEqual(null, s.p.grabbing);
}

test "a session without shared memory is asked for its frames at the client's rate, less often while paused" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var s: Session = undefined;
    try s.init(.{ .fps = 50, .asked_fps = "50" });
    defer s.deinit();
    try s.say("{{\"id\":3,\"ok\":false,\"error\":{{\"code\":\"unsupported\",\"message\":\"no\"}}}}\n", .{});
    try s.update(0);
    try s.expect("{\"id\":4,\"cmd\":\"grab_frame\",\"transport\":\"inline\"}");
    try s.inlineReply(4, 70);
    try s.update(0);
    try s.expectDrawn(70, 1);
    try testing.expectEqual(20 * ms, s.p.nextDeadline(&s.r, 0));
    try s.status(true, "null");
    try s.update(20 * ms);
    try s.expect("{\"id\":5,\"cmd\":\"grab_frame\",\"transport\":\"inline\"}");
    try s.inlineReply(5, 70);
    try s.update(20 * ms);
    try testing.expectEqual(1, s.p.stats.totals.presented);
    try testing.expectEqual(270 * ms, s.p.poll_at);
}

test "a paused session shows its picture at once, and stays paused" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--rom", rom, "--paused" });
    try in.expectCtl(&.{ "step", "3" }, 0, "3");
    var entries = try in.list();
    defer entries.deinit();
    try testing.expectEqualStrings(&id, entries.entries[0].meta.id);
    var dir = try Io.Dir.cwd().openDir(testing.io, in.path, .{});
    defer dir.close(testing.io);

    var r: Remote = try .open(testing.allocator, &entries.entries[0].meta, true, wait.default_timeout, Io.Clock.awake.now(testing.io).nanoseconds);
    defer r.deinit();
    var d: Driven = try .init(&r);
    defer d.deinit();
    var screen: Screen = .{};
    defer screen.deinit();
    var p = try screen.picture(dir, null);
    defer p.deinit();
    while (p.stats.totals.presented == 0) {
        try p.take(&r, try d.next(), 0);
        try p.update(&r, nothing_around, 0);
    }
    try testing.expectEqual(3, p.number);
    try testing.expect(p.reader != null);
    try testing.expect(p.frame.width > 0);
    const info = (try d.reply(.{ .info = .{} })).ok.info;
    try testing.expect(info.paused);
    try testing.expectEqual(3, info.frame);
    try testing.expect(info.you_attached);
}
