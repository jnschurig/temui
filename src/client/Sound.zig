const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Output = @import("../audio/Output.zig");
const pace = @import("../audio/pace.zig");
const Viewer = @import("../play/Viewer.zig");
const stats_line = @import("../play/stats_line.zig");
const proto = @import("../control/proto.zig");
const Link = @import("Link.zig");
const Remote = @import("Remote.zig");

const log = std.log.scoped(.client);

const Sound = @This();

pub const OpenFn = *const fn (Allocator, Output.Config, *Output.Reason) error{ NoAudio, OutOfMemory }!*Output;

pub const Config = struct {
    on: bool = true,
    buffer_ms: u32 = pace.default_buffer_ms,
    period_ms: u32 = pace.default_period_ms,
    volume_step: u8 = 20,
    volume: u8 = 100,
    muted: bool = false,
    open: OpenFn = Output.open,
};

const Off = union(enum) {
    waiting,
    turned_off,
    not_offered,
    no_device: Output.Reason,
    stopped,

    pub fn format(o: Off, w: *Io.Writer) Io.Writer.Error!void {
        switch (o) {
            .waiting => try w.writeAll("not connected yet"),
            .turned_off => try w.writeAll("turned off with --no-audio"),
            .not_offered => try w.writeAll("the session offers no sound"),
            .no_device => |why| try why.format(w),
            .stopped => try w.writeAll("the audio device stopped"),
        }
    }
};

gpa: Allocator,
io: Io,
cfg: Config,
output: ?*Output = null,
off: Off,
off_buf: [160]u8 = undefined,
asking: ?Link.Ticket = null,
elsewhere: bool = false,
playing: bool = false,
held: std.ArrayList(i16) = .empty,
next_position: ?u64 = null,
frame_samples: usize = 0,
follower: Follower = .{},
dry_seen: u64 = 0,
underruns: u64 = 0,
restarts: u64 = 0,

pub fn init(gpa: Allocator, io: Io, cfg: Config) Sound {
    return .{ .gpa = gpa, .io = io, .cfg = cfg, .off = if (cfg.on) .waiting else .turned_off };
}

pub fn deinit(s: *Sound) void {
    if (s.output) |o| o.close(s.gpa, s.io);
    s.held.deinit(s.gpa);
    s.* = undefined;
}

pub fn take(s: *Sound, r: *Remote, event: Remote.Event, now: i96) Allocator.Error!void {
    switch (event) {
        .ready => try s.ask(r),
        .reply => |reply| {
            if (reply.ticket == s.asking) try s.answered(r, reply.result);
            if (reply.result == .ok and reply.result.ok == .leave) s.stop();
        },
        .status => |st| {
            s.elsewhere = st.sound == .elsewhere;
            if (s.elsewhere or st.paused or !st.speed.value.eql(.normal)) s.stop();
        },
        .audio => |a| try s.receive(a, if (r.status) |st| st.core_fps else 60, now),
        .exit, .ended => s.stop(),
        .frame => {},
    }
}

pub fn update(s: *Sound, r: *Remote) Allocator.Error!void {
    const o = s.output orelse return;
    if (o.failed()) {
        s.close(.stopped);
        return s.giveUp(r);
    }
    if (s.playing or s.frame_samples == 0 or s.held.items.len < s.needed()) return;
    s.follower = .{ .fill = @floatFromInt(o.target) };
    o.correct(1);
    o.push(s.held.items);
    s.held.clearRetainingCapacity();
    s.dry_seen = o.shared.underruns.load(.monotonic);
    o.setPlaying(true);
    s.playing = true;
}

fn ask(s: *Sound, r: *Remote) Allocator.Error!void {
    if (!s.cfg.on) return;
    s.asking = if (r.joined) r.ask(.{ .listen = .{ .on = true } }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Unsupported => null,
    } else null;
    if (s.asking == null) s.off = .not_offered;
}

fn answered(s: *Sound, r: *Remote, result: Link.Reply.Result) Allocator.Error!void {
    s.asking = null;
    const rate = switch (result) {
        .ok => |ok| ok.listen.sample_rate,
        .failed => |f| none: {
            log.warn("no sound from the session: {s}", .{f.message});
            break :none null;
        },
    } orelse {
        s.off = .not_offered;
        return;
    };
    var why: Output.Reason = undefined;
    const o = s.cfg.open(s.gpa, .{ .core_rate = rate, .buffer_ms = s.cfg.buffer_ms, .period_ms = s.cfg.period_ms }, &why) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.NoAudio => {
            log.warn("no sound: {f}", .{why});
            s.off = .{ .no_device = why };
            return s.giveUp(r);
        },
    };
    o.main.volume_step = s.cfg.volume_step;
    o.setVolume(s.cfg.volume);
    o.shared.muted.store(s.cfg.muted, .monotonic);
    s.output = o;
}

fn giveUp(_: *Sound, r: *Remote) Allocator.Error!void {
    _ = r.ask(.{ .listen = .{ .on = false } }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Unsupported => {},
    };
}

fn close(s: *Sound, off: Off) void {
    s.stop();
    s.output.?.close(s.gpa, s.io);
    s.output = null;
    s.off = off;
}

fn stop(s: *Sound) void {
    s.held.clearRetainingCapacity();
    s.next_position = null;
    if (!s.playing) return;
    s.playing = false;
    s.output.?.setPlaying(false);
}

fn restart(s: *Sound, why: []const u8) void {
    log.debug("sound starts over: {s}", .{why});
    s.restarts += 1;
    s.stop();
}

fn needed(s: *const Sound) usize {
    const o = s.output.?;
    const frames: usize = @ceil(@as(f64, @floatFromInt(o.target)) * o.core_rate / @as(f64, @floatFromInt(o.rate)));
    return 2 * (frames + s.frame_samples);
}

fn receive(s: *Sound, a: proto.Audio, core_fps: f64, now: i96) Allocator.Error!void {
    const o = s.output orelse return;
    const bytes = a.data.bytes;
    if (bytes.len == 0 or bytes.len % (2 * @sizeOf(i16)) != 0) {
        log.warn("the session sent {d} bytes of sound", .{bytes.len});
        return;
    }
    s.frame_samples = @ceil(o.core_rate / @max(core_fps, 1));

    if (s.playing) {
        const dry = o.shared.underruns.load(.monotonic);
        if (dry != s.dry_seen) {
            s.underruns += 1;
            s.restart("the buffer ran empty");
        } else if (!s.follower.follow(o, now)) s.restart("the buffer is too far from its target");
    }
    if (s.next_position) |at| if (at != a.position) s.restart("some of it is missing");
    s.next_position = a.position + bytes.len / (2 * @sizeOf(i16));

    @memcpy(std.mem.sliceAsBytes(try s.held.addManyAsSlice(s.gpa, bytes.len / @sizeOf(i16))), bytes);
    if (s.playing) {
        o.push(s.held.items);
        s.held.clearRetainingCapacity();
    } else {
        const excess = s.held.items.len -| s.needed();
        s.held.replaceRangeAssumeCapacity(0, excess, &.{});
    }
}

const Follower = struct {
    fill: f64 = 0,
    last: ?i96 = null,

    const smoothing_s = 1.0;
    const gain_per_s = 0.5;
    const max_correction = 0.005;
    const max_off_s = 0.03;

    fn follow(f: *Follower, o: *Output, now: i96) bool {
        const rate: f64 = @floatFromInt(o.rate);
        const dt: f64 = if (f.last) |t| @as(f64, @floatFromInt(@max(now - t, 0))) / std.time.ns_per_s else 0;
        f.last = now;
        f.fill += (@as(f64, @floatFromInt(o.fillFrames())) - f.fill) * (1 - @exp(-dt / smoothing_s));
        const off_s = (f.fill - @as(f64, @floatFromInt(o.target))) / rate;
        const period_s = if (o.device) |*d| @as(f64, @floatFromInt(d.info.bufferFrames())) / rate else 0;
        if (@abs(off_s) > max_off_s + period_s) return false;
        o.correct(1 + std.math.clamp(off_s * gain_per_s, -max_correction, max_correction));
        return true;
    }
};

pub fn status(s: *Sound) Viewer.AudioStatus {
    if (s.output) |o| {
        if (s.elsewhere) return .{ .none = "it plays in another terminal" };
        return .{ .on = .{ .volume = o.volumePercent(), .muted = o.isMuted() } };
    }
    var w: Io.Writer = .fixed(&s.off_buf);
    s.off.format(&w) catch {};
    return .{ .none = w.buffered() };
}

pub fn stats(s: *const Sound) ?stats_line.Audio {
    const o = s.output orelse return null;
    return .{
        .delay_ms = @intCast(@min(o.delayNs() / std.time.ns_per_ms, std.math.maxInt(u32))),
        .underruns = s.underruns,
        .overruns = o.main.overruns,
    };
}

const testing = std.testing;
const ms = std.time.ns_per_ms;
const wait = @import("../testing/wait.zig");
const logs = @import("../testing/logs.zig");
const Peer = @import("../testing/Peer.zig");
const Driven = @import("../testing/Driven.zig");
const Instances = @import("../testing/Instances.zig");
const testcore = @import("testcore_spec");
const rom = @import("test_options").testcore_rom;

const Sim = struct {
    const core_rate = 6000;
    const device_rate = 8000;
    const frame = core_rate / 60;
    const period_ms = 10;

    s: Sound,
    now: i96 = 0,
    frame_at: i96 = 0,
    device_at: f64 = 0,
    device_speed: f64 = 1,
    position: u64 = 0,
    min: usize = std.math.maxInt(usize),
    max: usize = 0,
    quietest: f32 = 1,

    fn init(cfg: Config) !Sim {
        var s: Sound = .init(testing.allocator, testing.io, cfg);
        s.output = try .openWithoutDevice(testing.allocator, .{ .core_rate = core_rate, .buffer_ms = cfg.buffer_ms }, device_rate);
        return .{ .s = s };
    }

    fn send(m: *Sim) !void {
        const samples: [2 * frame]i16 = @splat(8192);
        try m.s.receive(.{
            .frame = m.position / frame + 1,
            .position = m.position,
            .sample_rate = core_rate,
            .data = .{ .bytes = std.mem.sliceAsBytes(&samples) },
        }, 60, m.now);
        m.position += frame;
    }

    fn note(m: *Sim) void {
        const fill = m.s.output.?.fillFrames();
        m.min = @min(m.min, fill);
        m.max = @max(m.max, fill);
    }

    fn settle(m: *Sim) void {
        m.min = std.math.maxInt(usize);
        m.max = 0;
        m.quietest = 1;
    }

    fn render(m: *Sim) void {
        var buf: [2 * device_rate * period_ms / 1000]f32 = undefined;
        m.s.output.?.render(&buf);
        for (buf) |x| m.quietest = @min(m.quietest, x);
        m.device_at += period_ms * ms / m.device_speed;
        m.note();
    }

    fn run(m: *Sim, seconds: f64) !void {
        const end = m.now + @as(i96, @trunc(seconds * std.time.ns_per_s));
        while (true) {
            const device_at: i96 = @trunc(m.device_at);
            const at = @min(m.frame_at, device_at);
            if (at >= end) break;
            m.now = at;
            if (at == device_at) {
                m.render();
                continue;
            }
            try m.send();
            try m.settleOutput();
            m.frame_at += std.time.ns_per_s / 60;
            m.note();
        }
        m.now = end;
    }

    fn settleOutput(m: *Sim) !void {
        var unused: Remote = undefined;
        try m.s.update(&unused);
    }

    fn expectWithinSetting(m: *const Sim) !void {
        const target = m.s.output.?.target;
        const spread = device_rate / 60 + device_rate * period_ms / 1000 + 2;
        if (m.min + spread >= target and m.max <= target + spread) return;
        std.debug.print("buffered {d} to {d} frames, want {d} give or take {d}\n", .{ m.min, m.max, target, spread });
        return error.TestUnexpectedResult;
    }
};

test "the buffered sound stays within a frame and a period of the setting" {
    for ([_]u32{ 10, 30, 64, 200 }) |buffer_ms| {
        var m: Sim = try .init(.{ .buffer_ms = buffer_ms });
        defer m.s.deinit();
        try m.run(1);
        try testing.expect(m.s.playing);
        m.settle();
        try m.run(20);
        try m.expectWithinSetting();
        try testing.expectApproxEqAbs(0.25, m.quietest, 0.001);
        try testing.expectEqual(0, m.s.underruns);
        try testing.expectEqual(0, m.s.restarts);
        try testing.expectEqual(0, m.s.output.?.main.overruns);
    }
}

test "10 minutes with clocks 0.1 % apart: no drift either way" {
    for ([_]f64{ 0.999, 1.001 }) |speed| {
        var m: Sim = try .init(.{});
        defer m.s.deinit();
        m.device_speed = speed;
        try m.run(10);
        m.settle();
        try m.run(50);
        const early_min, const early_max = .{ m.min, m.max };
        try m.expectWithinSetting();
        try m.run(480);
        try m.expectWithinSetting();
        m.settle();
        try m.run(60);
        try m.expectWithinSetting();
        try testing.expectApproxEqAbs(@as(f64, @floatFromInt(early_min)), @as(f64, @floatFromInt(m.min)), Sim.device_rate / 1000);
        try testing.expectApproxEqAbs(@as(f64, @floatFromInt(early_max)), @as(f64, @floatFromInt(m.max)), Sim.device_rate / 1000);
        try testing.expectEqual(0, m.s.underruns);
        try testing.expectEqual(0, m.s.restarts);
    }
}

test "after a lost event the sound fades out and starts over at the setting" {
    var m: Sim = try .init(.{});
    defer m.s.deinit();
    try m.run(2);
    m.position += Sim.frame;
    m.frame_at += std.time.ns_per_s / 60;
    try m.run(0.04);
    try testing.expectEqual(1, m.s.restarts);
    try testing.expect(!m.s.playing);
    try m.run(0.2);
    try testing.expect(m.s.playing);
    m.settle();
    try m.run(5);
    try m.expectWithinSetting();
    try testing.expectApproxEqAbs(0.25, m.quietest, 0.001);
    try testing.expectEqual(1, m.s.restarts);
    try testing.expectEqual(0, m.s.underruns);
}

test "a stall counts one underrun, and what came late is cut down to the setting" {
    var m: Sim = try .init(.{});
    defer m.s.deinit();
    try m.run(2);
    const late = 15;
    m.frame_at += late * std.time.ns_per_s / 60;
    try m.run(@as(f64, late) / 60);
    for (0..late) |_| try m.send();
    try m.settleOutput();
    try testing.expectEqual(1, m.s.underruns);
    try testing.expect(m.s.playing);
    m.settle();
    try m.run(5);
    try m.expectWithinSetting();
    try testing.expectEqual(1, m.s.underruns);
    try testing.expectEqual(1, m.s.restarts);
}

test "a device that stood still doesn't leave the sound late" {
    var m: Sim = try .init(.{});
    defer m.s.deinit();
    try m.run(2);
    m.device_at += 200 * ms;
    try m.run(3);
    try testing.expectEqual(1, m.s.restarts);
    m.settle();
    try m.run(3);
    try m.expectWithinSetting();
    try testing.expectEqual(0, m.s.underruns);
}

fn deviceless(gpa: Allocator, cfg: Output.Config, why: *Output.Reason) error{ NoAudio, OutOfMemory }!*Output {
    return Output.openWithoutDevice(gpa, cfg, 48000) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Resampler => {
            why.* = .{ .bad_rate = cfg.core_rate };
            return error.NoAudio;
        },
    };
}

test "a client hears a real session; pausing it isn't an underrun" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    _ = try in.start(&.{ "--playable", "--rom", rom });
    var entries = try in.list();
    defer entries.deinit();
    var r: Remote = try .open(testing.allocator, &entries.entries[0].meta, true, wait.default_timeout, Io.Clock.awake.now(testing.io).nanoseconds);
    defer r.deinit();
    var d: Driven = try .init(&r);
    defer d.deinit();
    var s: Sound = .init(testing.allocator, testing.io, .{ .buffer_ms = 30, .open = deviceless, .volume = 60, .muted = true });
    defer s.deinit();

    try testing.expectEqualStrings("not connected yet", s.status().none);
    while (!s.playing) {
        try s.take(&r, try d.next(), Io.Clock.awake.now(testing.io).nanoseconds);
        try s.update(&r);
    }
    try testing.expectEqual(testcore.audio_frames, s.frame_samples);
    try testing.expectEqual(60, s.status().on.volume);
    try testing.expect(s.status().on.muted);
    try testing.expect(s.stats().?.delay_ms >= 30);

    _ = try r.ask(.{ .set_mode = .{ .mode = .tui } });
    while (s.playing) try s.take(&r, try d.next(), Io.Clock.awake.now(testing.io).nanoseconds);
    try testing.expectEqual(0, s.output.?.fillFrames());
    try testing.expectEqual(0, s.underruns);
}

const hello = "{\"id\":1,\"ok\":true,\"result\":{\"protocol\":1,\"temui\":\"9\",\"instance\":{\"id\":\"abcdef\",\"pid\":7,\"kind\":\"run\",\"playable\":true,\"protocol\":1,\"temui\":\"9\",\"rom\":\"/a\",\"core\":\"c\",\"started\":1,\"socket\":\"s\"},\"commands\":[\"hello\",\"info\",\"join\",\"leave\",\"set_mode\",\"hold\",\"panel\",\"listen\"]}}\n";

fn noDevice(_: Allocator, _: Output.Config, why: *Output.Reason) error{ NoAudio, OutOfMemory }!*Output {
    why.* = .{ .bad_rate = 0 };
    return error.NoAudio;
}

fn joinedPeer(p: *Peer, r: *Remote, s: *Sound) !void {
    try p.accept(&r.link);
    try p.expect(&r.link, "\"cmd\":\"hello\"");
    try p.say(&r.link, hello);
    try testing.expectEqual(null, try r.next());
    try p.expect(&r.link, "\"cmd\":\"join\"");
    try p.say(&r.link, "{\"id\":2,\"ok\":true,\"result\":{\"mode\":\"game\",\"paused\":false,\"clients\":1}}\n");
    try s.take(r, (try r.next()).?, 0);
    try p.expect(&r.link, "\"cmd\":\"listen\",\"on\":true");
}

fn takeAll(r: *Remote, s: *Sound) !void {
    while (try r.next()) |e| try s.take(r, e, 0);
    try s.update(r);
}

const listening = "{\"id\":3,\"ok\":true,\"result\":{\"on\":true,\"sample_rate\":48000}}\n";

test "without a device, or when it stops, another client may have the sound" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    for ([_]OpenFn{ noDevice, deviceless }) |opener| {
        var p: Peer = undefined;
        try p.init();
        defer p.deinit();
        var r: Remote = try .open(testing.allocator, &p.meta(), true, wait.default_timeout, 0);
        defer r.deinit();
        var s: Sound = .init(testing.allocator, testing.io, .{ .open = opener });
        defer s.deinit();
        try joinedPeer(&p, &r, &s);
        try p.say(&r.link, listening);
        try takeAll(&r, &s);
        if (opener == noDevice) {
            try testing.expectEqualStrings("the core's sample rate (0) isn't usable", s.status().none);
        } else {
            try testing.expect(s.status() == .on);
            const lost: Output.Events = .{ .run = .init(.lost) };
            s.output.?.events = &lost;
            try s.update(&r);
            try testing.expectEqualStrings("the audio device stopped", s.status().none);
        }
        try p.expect(&r.link, "\"cmd\":\"listen\",\"on\":false");
        try testing.expectEqual(null, s.stats());
    }
}

test "no sound: turned off, not offered, or no sample rate" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var off: Sound = .init(testing.allocator, testing.io, .{ .on = false });
    defer off.deinit();
    try testing.expectEqualStrings("turned off with --no-audio", off.status().none);

    var p: Peer = undefined;
    try p.init();
    defer p.deinit();
    var r: Remote = try .open(testing.allocator, &p.meta(), true, wait.default_timeout, 0);
    defer r.deinit();
    var s: Sound = .init(testing.allocator, testing.io, .{ .open = deviceless });
    defer s.deinit();
    try joinedPeer(&p, &r, &s);
    try off.take(&r, .ready, 0);
    try testing.expectEqual(null, off.asking);
    try p.say(&r.link, "{\"id\":3,\"ok\":false,\"error\":{\"code\":\"unsupported\",\"message\":\"no\"}}\n");
    try takeAll(&r, &s);
    try testing.expectEqualStrings("the session offers no sound", s.status().none);
}

fn told(sound: []const u8, buf: []u8) ![]const u8 {
    return std.mem.print(buf, "{{\"event\":\"status\",\"mode\":\"game\",\"paused\":false,\"paused_by\":null,\"speed\":1,\"aspect_ratio\":null,\"core_fps\":60,\"clients\":2,\"panel_elsewhere\":false,\"sound\":\"{s}\",\"saving\":null,\"notice\":null,\"stats\":{{\"frame\":9,\"fps\":60,\"rebases\":0}}}}\n", .{sound});
}

test "when another client takes the sound this one falls silent, and starts over when it is back" {
    var p: Peer = undefined;
    try p.init();
    defer p.deinit();
    var r: Remote = try .open(testing.allocator, &p.meta(), true, wait.default_timeout, 0);
    defer r.deinit();
    var s: Sound = .init(testing.allocator, testing.io, .{ .buffer_ms = 1, .open = deviceless });
    defer s.deinit();
    try joinedPeer(&p, &r, &s);
    try p.say(&r.link, listening);
    try takeAll(&r, &s);

    const samples: [2 * 2400]i16 = @splat(1);
    var a: proto.Audio = .{ .frame = 1, .position = 0, .sample_rate = 48000, .data = .{ .bytes = std.mem.sliceAsBytes(&samples) } };
    var buf: [512]u8 = undefined;
    for (0..2) |_| {
        try s.take(&r, .{ .audio = a }, 0);
        try s.update(&r);
        try testing.expect(s.playing);
        try p.say(&r.link, try told("elsewhere", &buf));
        try takeAll(&r, &s);
        try testing.expect(!s.playing);
        try testing.expectEqualStrings("it plays in another terminal", s.status().none);
        try p.say(&r.link, try told("here", &buf));
        try takeAll(&r, &s);
        try testing.expect(s.status() == .on);
        a.position += 48000;
    }
    try testing.expectEqual(0, s.underruns);
    try testing.expectEqual(0, s.restarts);
}
