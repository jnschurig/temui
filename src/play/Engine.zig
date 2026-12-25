const std = @import("std");
const time = @import("../time.zig");
const host = @import("../libretro/host.zig");
const Output = @import("../audio/Output.zig");
const pace = @import("../audio/pace.zig");
const Pacer = @import("Pacer.zig");
const Stats = @import("Stats.zig");
const InputQueue = @import("../control/InputQueue.zig");

const log = std.log.scoped(.play);

pub const Speed = Pacer.Speed;

const Engine = @This();

pub const Config = struct {
    speed: Speed = .normal,
    paused: bool = false,
};

pub const Command = union(enum) {
    pause,
    @"resume",
    step,
    step_n: u64,
    set_speed: Speed,
    faster,
    slower,
    reset_speed,
    set_input: PortInput,
    reset,
};

pub const PortInput = struct {
    port: u8,
    buttons: host.Buttons,
};

pub const Hook = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, ran: Ran) void,
};

pub const Ran = struct {
    number: u64,
    samples: []const i16,
    position: u64,
};

const fallback_fps = 60;

const max_silent_frames = 8;

clock: time.Clock,
pacer: Pacer,
stats_: Stats,
frame_seq: u64 = 0,
frame_number: u64 = 0,
frame_limit: ?u64 = null,
on_schedule: bool = true,
input: InputQueue.Ports = @splat(@splat(false)),
socket_input: InputQueue.Ports = @splat(@splat(false)),
client_input: InputQueue.Ports = @splat(@splat(false)),
queue: ?*InputQueue = null,
after_frame: ?Hook = null,
sound_position: u64 = 0,
audio: ?*Output = null,
audio_paced: bool = false,
refilling: bool = false,
silent_frames: u32 = 0,
silent_logged: bool = false,

pub fn init(clock: time.Clock, config: Config) Engine {
    const now = clock.now();
    var fps = host.avInfo().timing.fps;
    if (!(fps > 0) or !std.math.isFinite(fps)) {
        log.warn("core reports {d} fps; pacing at {d}", .{ fps, fallback_fps });
        fps = fallback_fps;
    }
    return .{
        .clock = clock,
        .pacer = .init(fps, config.speed, config.paused, now),
        .stats_ = .init(now),
    };
}

pub fn apply(e: *Engine, cmd: Command, now: i96) void {
    const p = &e.pacer;
    switch (cmd) {
        .pause => p.pause(),
        .@"resume" => p.resumeAt(now),
        .step => p.stepN(1),
        .step_n => |n| p.stepN(n),
        .set_speed => |s| p.setSpeed(s, now),
        .faster => p.setSpeed(p.speed.faster(), now),
        .slower => p.setSpeed(p.speed.slower(), now),
        .reset_speed => p.setSpeed(.normal, now),
        .set_input => |in| e.input[in.port] = in.buttons,
        .reset => {
            log.info("reset", .{});
            host.reset();
        },
    }
    e.syncAudio(now);
}

pub fn setAudio(e: *Engine, o: ?*Output, now: i96) void {
    if (e.audio_paced) e.leaveAudio(now);
    e.audio = o;
    e.syncAudio(now);
}

pub fn audioPaced(e: *Engine) bool {
    const o = e.audio orelse return false;
    if (o.failed()) return false;
    return !e.pacer.paused and e.pacer.speed.eql(.normal) and e.silent_frames < max_silent_frames;
}

fn syncAudio(e: *Engine, now: i96) void {
    const want = e.audioPaced();
    if (want == e.audio_paced) return;
    if (want) {
        e.audio_paced = true;
        e.refilling = true;
        e.audio.?.setPlaying(false);
    } else e.leaveAudio(now);
}

fn leaveAudio(e: *Engine, now: i96) void {
    e.audio_paced = false;
    e.refilling = false;
    if (e.audio) |o| o.setPlaying(false);
    e.pacer.rebaseAt(now);
}

fn heard(e: *Engine, n: usize) void {
    if (n > 0) {
        e.silent_frames = 0;
        return;
    }
    e.silent_frames +|= 1;
    if (e.silent_frames == max_silent_frames and e.audio != null and !e.silent_logged) {
        log.info("the core produced no audio for {d} frames; wall-clock pacing until it does", .{max_silent_frames});
        e.silent_logged = true;
    }
}

pub fn tick(e: *Engine, now: i96, budget_ns: u64) error{OutOfMemory}!u64 {
    e.syncAudio(now);
    if (e.audio_paced) return e.tickAudio(now, budget_ns);
    const rebases = e.pacer.rebases;
    const due = @min(e.pacer.due(now), e.framesLeft());
    if (e.pacer.rebases != rebases) {
        e.stats_.rebased();
        log.info("fell more than {d} ms behind; schedule re-based ({d} so far)", .{
            @divTrunc(Pacer.max_lag_ns, std.time.ns_per_ms), e.pacer.rebases,
        });
    }
    var ran: u64 = 0;
    var end = now;
    while (ran < due) {
        e.heard((try e.runOne()).len);
        ran += 1;
        end = e.clock.now();
        if (end - now >= @as(i96, budget_ns)) break;
    }
    e.finish(ran, end);
    e.on_schedule = e.pacer.speed == .max or e.pacer.paused or ran == due;
    return ran;
}

fn framesLeft(e: *const Engine) u64 {
    const limit = e.frame_limit orelse return std.math.maxInt(u64);
    return limit -| e.frame_number;
}

pub fn limitReached(e: *const Engine) bool {
    return e.framesLeft() == 0;
}

fn runOne(e: *Engine) error{OutOfMemory}![]const i16 {
    if (e.queue) |q| q.take(e.frame_number + 1, &e.socket_input);
    const samples = try e.runCore();
    e.frame_number += 1;
    if (e.after_frame) |h| h.run(h.ctx, .{ .number = e.frame_number, .samples = samples, .position = e.sound_position });
    e.sound_position += samples.len / 2;
    return samples;
}

fn runCore(e: *Engine) error{OutOfMemory}![]const i16 {
    for (e.input, e.socket_input, e.client_input, 0..) |player, socket, clients, port| {
        var b = player;
        for (&b, socket, clients) |*down, s, held| down.* = down.* or s or held;
        host.setInput(@intCast(port), b);
    }
    try host.runFrame();
    e.frame_seq += 1;
    return host.drainAudio();
}

fn finish(e: *Engine, ran: u64, end: i96) void {
    e.pacer.ran(ran);
    if (ran > 0) e.stats_.emulated(end, ran);
}

fn tickAudio(e: *Engine, now: i96, budget_ns: u64) error{OutOfMemory}!u64 {
    const o = e.audio.?;
    const tgt = pace.target(o.rate);
    var ran: u64 = 0;
    var end = now;
    var cut_short = false;
    while (pace.due(o.fillFrames(), tgt) and e.silent_frames < max_silent_frames and !e.limitReached()) {
        if (end - now >= @as(i96, budget_ns)) {
            cut_short = true;
            break;
        }
        const samples = try e.runOne();
        e.heard(samples.len);
        o.push(samples);
        ran += 1;
        end = e.clock.now();
    }
    e.finish(ran, end);
    e.on_schedule = !cut_short;
    if (e.refilling and !pace.due(o.fillFrames(), tgt)) {
        e.refilling = false;
        o.setPlaying(true);
    }
    return ran;
}

pub fn preview(e: *Engine) error{OutOfMemory}!void {
    _ = try e.runCore();
}

pub fn nextDeadline(e: *const Engine, now: i96) ?i96 {
    if (e.limitReached()) return null;
    if (e.pacer.step_credit > 0) return now;
    if (e.audio_paced) {
        const o = e.audio.?;
        return pace.deadline(now, o.fillFrames(), pace.target(o.rate), o.rate);
    }
    return e.pacer.nextDeadline();
}

pub fn frame(_: *const Engine) host.Frame {
    return host.frame();
}

pub fn frameSeq(e: *const Engine) u64 {
    return e.frame_seq;
}

pub fn aspect(_: *const Engine) ?f64 {
    const a: f64 = host.avInfo().geometry.aspect_ratio;
    return if (a > 0 and std.math.isFinite(a)) a else null;
}

pub fn stats(e: *Engine) *Stats {
    return &e.stats_;
}

pub fn speed(e: *const Engine) Speed {
    return e.pacer.speed;
}

pub fn paused(e: *const Engine) bool {
    return e.pacer.paused;
}

pub fn onSchedule(e: *const Engine) bool {
    return e.on_schedule;
}

const testing = std.testing;
const logs = @import("../testing/logs.zig");
const ns_per_s = std.time.ns_per_s;

const FakeClock = time.FakeClock;

const testcore = @import("testcore_spec");
const lr = @import("libretro");

fn coreFrames() u32 {
    return testcore.sramFrames(host.memory(lr.RETRO_MEMORY_SAVE_RAM).?);
}

pub fn coreButtons(port: u1) u16 {
    return testcore.sramButtons(host.memory(lr.RETRO_MEMORY_SAVE_RAM).?, port);
}

pub const no_budget = std.math.maxInt(u64);

test "N steps while paused advance the core's frame counter by exactly N" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    try testing.expectEqual(0, try e.tick(fc.t, no_budget));
    const before = coreFrames();
    for (0..7) |_| {
        e.apply(.step, fc.t);
        try testing.expectEqual(1, try e.tick(fc.t, no_budget));
        try testing.expectEqual(0, try e.tick(fc.t, no_budget));
    }
    try testing.expectEqual(before + 7, coreFrames());
    try testing.expectEqual(7, e.frameSeq());
    try testing.expectEqual(null, e.nextDeadline(fc.t));
}

test "reset starts the test core over from its SRAM and keeps the pause" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    for (0..5) |_| {
        e.apply(.step, fc.t);
        _ = try e.tick(fc.t, no_budget);
    }
    const before = coreFrames();
    try testing.expect(before >= 5);
    testcore.setSramFrames(host.memory(lr.RETRO_MEMORY_SAVE_RAM).?, 40);
    e.apply(.reset, fc.t);
    try testing.expect(e.paused());
    e.apply(.step, fc.t);
    try testing.expectEqual(1, try e.tick(fc.t, no_budget));
    try testing.expectEqual(41, coreFrames());
    try testing.expect(e.paused());
}

test "one simulated second at 1x runs 60 frames" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{ .t = 10 * ns_per_s };
    var e: Engine = .init(fc.clock(), .{});
    const end = fc.t + ns_per_s;
    var now = fc.t;
    while (now < end) {
        _ = try e.tick(now, no_budget);
        try testing.expect(e.onSchedule());
        now = e.nextDeadline(now).?;
    }
    try testing.expectEqual(60, e.frameSeq());
    try testing.expectEqual(60, e.stats().totals.emulated);
    try testing.expectEqual(0, e.stats().rebases);
    try testing.expectEqual(null, e.aspect());
}

test "unthrottled stops at the budget" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{ .per_read = std.time.ns_per_ms };
    var e: Engine = .init(fc.clock(), .{ .speed = .max });
    try testing.expectEqual(null, e.nextDeadline(fc.t));
    try testing.expectEqual(16, try e.tick(fc.t, 16 * std.time.ns_per_ms));
    try testing.expect(e.onSchedule());
}

test "a catch-up burst cut by the budget is off schedule until it finishes" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{});
    _ = try e.tick(fc.t, no_budget);
    fc.per_read = std.time.ns_per_ms;
    const now = e.nextDeadline(fc.t).? + 90 * std.time.ns_per_ms;
    fc.t = now;
    try testing.expectEqual(3, try e.tick(now, 3 * std.time.ns_per_ms));
    try testing.expect(!e.onSchedule());
    try testing.expectEqual(3, try e.tick(fc.t, no_budget));
    try testing.expect(e.onSchedule());
    try testing.expectEqual(0, e.stats().rebases);
}

test "pause runs nothing; a long stall is counted as a re-base" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{});
    _ = try e.tick(0, no_budget);
    e.apply(.pause, 0);
    try testing.expect(e.paused());
    try testing.expectEqual(0, try e.tick(5 * ns_per_s, no_budget));
    e.apply(.@"resume", 5 * ns_per_s);
    try testing.expectEqual(1, try e.tick(5 * ns_per_s, no_budget));
    try testing.expectEqual(0, e.stats().rebases);
    try testing.expectEqual(1, try e.tick(5 * ns_per_s + 200 * std.time.ns_per_ms, no_budget));
    try testing.expectEqual(1, e.stats().rebases);
}

test "speed commands walk the ladder" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .speed = .{ .x = 3 } });
    e.apply(.faster, 0);
    try testing.expect(e.speed().eql(.{ .x = 4 }));
    e.apply(.slower, 0);
    e.apply(.slower, 0);
    try testing.expect(e.speed().eql(.{ .x = 1 }));
    e.apply(.{ .set_speed = .max }, 0);
    try testing.expect(e.speed().eql(.max));
    e.apply(.reset_speed, 0);
    try testing.expect(e.speed().eql(.normal));
}

test "set_input reaches the core on the next frame and stays until changed" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    var b: host.Buttons = @splat(false);
    b[lr.RETRO_DEVICE_ID_JOYPAD_A] = true;
    b[lr.RETRO_DEVICE_ID_JOYPAD_UP] = true;
    const mask = (@as(u16, 1) << lr.RETRO_DEVICE_ID_JOYPAD_A) | (@as(u16, 1) << lr.RETRO_DEVICE_ID_JOYPAD_UP);

    e.apply(.{ .set_input = .{ .port = 0, .buttons = b } }, fc.t);
    e.apply(.step, fc.t);
    try testing.expectEqual(1, try e.tick(fc.t, no_budget));
    try testing.expectEqual(mask, coreButtons(0));
    try testing.expectEqual(0, coreButtons(1));
    e.apply(.step, fc.t);
    _ = try e.tick(fc.t, no_budget);
    try testing.expectEqual(mask, coreButtons(0));

    e.apply(.{ .set_input = .{ .port = 0, .buttons = @splat(false) } }, fc.t);
    e.client_input[1][lr.RETRO_DEVICE_ID_JOYPAD_A] = true;
    e.apply(.step, fc.t);
    _ = try e.tick(fc.t, no_budget);
    try testing.expectEqual(0, coreButtons(0));
    try testing.expectEqual(@as(u16, 1) << lr.RETRO_DEVICE_ID_JOYPAD_A, coreButtons(1));
}

test "set_input on port 1 reaches the core's port 1, and zeroing it reads 0" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    var b: host.Buttons = @splat(false);
    b[lr.RETRO_DEVICE_ID_JOYPAD_B] = true;

    e.apply(.{ .set_input = .{ .port = 1, .buttons = b } }, fc.t);
    e.apply(.step, fc.t);
    _ = try e.tick(fc.t, no_budget);
    try testing.expectEqual(@as(u16, 1) << lr.RETRO_DEVICE_ID_JOYPAD_B, coreButtons(1));
    try testing.expectEqual(0, coreButtons(0));

    e.apply(.{ .set_input = .{ .port = 1, .buttons = @splat(false) } }, fc.t);
    e.apply(.step, fc.t);
    _ = try e.tick(fc.t, no_budget);
    try testing.expectEqual(0, coreButtons(1));
}

fn bit(id: u4) u16 {
    return @as(u16, 1) << id;
}

fn pressed(id: u4) host.Buttons {
    var b: host.Buttons = @splat(false);
    b[id] = true;
    return b;
}

fn stepOnce(e: *Engine) !u16 {
    e.apply(.step, 0);
    try testing.expectEqual(1, try e.tick(0, no_budget));
    return coreButtons(0);
}

test "queued input reaches the core on its frame, not before, whatever the order it came in" {
    const gpa = testing.allocator;
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    var q: InputQueue = .{};
    defer q.deinit(gpa);
    e.queue = &q;
    const a = lr.RETRO_DEVICE_ID_JOYPAD_A;
    const b = lr.RETRO_DEVICE_ID_JOYPAD_B;
    try q.put(gpa, e.frame_number, 0, @splat(false), 6);
    try q.put(gpa, e.frame_number, 0, pressed(a), 3);
    try q.put(gpa, e.frame_number, 0, pressed(b), 5);
    for ([_]u16{ 0, 0, bit(a), bit(a), bit(b), 0, 0 }, 1..) |want, n| {
        try testing.expectEqual(want, try stepOnce(&e));
        try testing.expectEqual(n, e.frame_number);
    }
    try testing.expectError(error.FrameInPast, q.put(gpa, e.frame_number, 0, pressed(a), 7));
}

test "the player's and the socket's buttons add up; neither clears the other" {
    const gpa = testing.allocator;
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    var q: InputQueue = .{};
    defer q.deinit(gpa);
    e.queue = &q;
    const a = lr.RETRO_DEVICE_ID_JOYPAD_A;
    const up = lr.RETRO_DEVICE_ID_JOYPAD_UP;
    e.apply(.{ .set_input = .{ .port = 0, .buttons = pressed(up) } }, 0);
    try q.put(gpa, 0, 0, pressed(a), null);
    try testing.expectEqual(bit(a) | bit(up), try stepOnce(&e));
    e.apply(.{ .set_input = .{ .port = 0, .buttons = @splat(false) } }, 0);
    try testing.expectEqual(bit(a), try stepOnce(&e));
    e.apply(.{ .set_input = .{ .port = 0, .buttons = pressed(up) } }, 0);
    try q.put(gpa, e.frame_number, 0, @splat(false), null);
    try testing.expectEqual(bit(up), try stepOnce(&e));
}

test "preview counts no frame and leaves queued input for the next one" {
    const gpa = testing.allocator;
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    var q: InputQueue = .{};
    defer q.deinit(gpa);
    e.queue = &q;
    const a = lr.RETRO_DEVICE_ID_JOYPAD_A;
    _ = try stepOnce(&e);
    try q.put(gpa, e.frame_number, 0, pressed(a), null);
    const seq = e.frameSeq();
    try e.preview();
    try testing.expectEqual(0, coreButtons(0));
    try testing.expectEqual(seq + 1, e.frameSeq());
    try testing.expectEqual(1, e.frame_number);
    try testing.expectEqual(1, q.len());
    try testing.expectEqual(bit(a), try stepOnce(&e));
}

test "a reset and loading a state leave the frame number" {
    const gpa = testing.allocator;
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    _ = try stepOnce(&e);
    const state = try gpa.alloc(u8, host.serializeSize());
    defer gpa.free(state);
    try host.serialize(state);
    for (0..3) |_| _ = try stepOnce(&e);
    try host.unserialize(state);
    try testing.expectEqual(4, e.frame_number);
    e.apply(.reset, 0);
    try testing.expectEqual(4, e.frame_number);
}

test "a step cut by the budget is due now until its credit is used" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{ .per_read = ms };
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    try testing.expectEqual(null, e.nextDeadline(fc.t));
    e.apply(.{ .step_n = 10 }, fc.t);
    var ticks: usize = 0;
    while (e.nextDeadline(fc.t)) |at| : (ticks += 1) {
        try testing.expectEqual(fc.t, at);
        try testing.expect(try e.tick(fc.t, 4 * ms) > 0);
    }
    try testing.expectEqual(3, ticks);
    try testing.expectEqual(10, e.frame_number);
    try testing.expect(e.paused());

    e.apply(.{ .step_n = 10 }, fc.t);
    _ = try e.tick(fc.t, 4 * ms);
    e.apply(.pause, fc.t);
    try testing.expectEqual(null, e.nextDeadline(fc.t));
    try testing.expectEqual(14, e.frame_number);
}

test "nothing runs past the frame limit: unthrottled, at 1x, or stepping" {
    try host.loadTestCore(&.{});
    defer host.unload();
    const configs = [_]Config{ .{ .speed = .max }, .{}, .{ .paused = true } };
    for (configs) |cfg| {
        var fc: FakeClock = .{};
        var e: Engine = .init(fc.clock(), cfg);
        e.frame_limit = 5;
        if (cfg.paused) e.apply(.{ .step_n = 100 }, 0);
        var ran: u64 = 0;
        for (0..20) |_| {
            try testing.expectEqual(ran == 5, e.limitReached());
            ran += try e.tick(fc.t, no_budget);
            fc.t += 16_666_667;
        }
        try testing.expectEqual(5, ran);
        try testing.expectEqual(5, e.frame_number);
        try testing.expect(e.limitReached());
        try testing.expectEqual(null, e.nextDeadline(fc.t));
    }
}

test "audio-paced, the frame limit holds too" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var s: Sim = .{};
    try s.init(.{});
    defer s.deinit();
    s.e.frame_limit = 30;
    try s.run(s.fc.t + 2 * ns_per_s);
    try testing.expectEqual(30, s.e.frame_number);
    try testing.expect(s.e.limitReached());
}

const HookLog = struct {
    calls: u64 = 0,
    in_step: bool = true,
    core_offset: u32 = 0,
    position: u64 = 0,

    fn hook(l: *HookLog) Hook {
        return .{ .ctx = l, .run = note };
    }

    fn note(ctx: *anyopaque, ran: Ran) void {
        const l: *HookLog = @ptrCast(@alignCast(ctx));
        l.calls += 1;
        if (ran.number != l.calls or coreFrames() != ran.number + l.core_offset) l.in_step = false;
        if (ran.position != l.position or ran.samples.len != 2 * testcore.audio_frames) l.in_step = false;
        l.position += ran.samples.len / 2;
    }

    fn expectFrames(l: *const HookLog, n: u64) !void {
        try testing.expectEqual(n, l.calls);
        try testing.expect(l.in_step);
    }
};

test "the after-frame hook runs once per frame, before the next: 1x, unthrottled and by step" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var l: HookLog = .{ .core_offset = coreFrames() };
    var e: Engine = .init(fc.clock(), .{});
    e.after_frame = l.hook();
    while (fc.t < ns_per_s) {
        _ = try e.tick(fc.t, no_budget);
        fc.t = e.nextDeadline(fc.t).?;
    }
    try l.expectFrames(60);

    e.apply(.{ .set_speed = .max }, fc.t);
    fc.per_read = ms;
    try testing.expectEqual(16, try e.tick(fc.t, 16 * ms));
    try l.expectFrames(76);

    fc.per_read = 0;
    e.apply(.pause, fc.t);
    _ = try e.tick(fc.t, no_budget);
    try l.expectFrames(76);
    e.apply(.{ .step_n = 5 }, fc.t);
    try testing.expectEqual(5, try e.tick(fc.t, no_budget));
    try l.expectFrames(81);
    try testing.expectEqual(81, e.frame_number);
}

test "the after-frame hook runs on the audio-paced path" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var s: Sim = .{};
    try s.init(.{});
    defer s.deinit();
    var l: HookLog = .{ .core_offset = coreFrames() };
    s.e.after_frame = l.hook();
    try s.run(s.fc.t + ns_per_s);
    try testing.expect(s.e.audio_paced);
    try testing.expect(s.e.frame_number >= 60);
    try l.expectFrames(s.e.frame_number);
}

test "preview doesn't run the after-frame hook" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var fc: FakeClock = .{};
    var l: HookLog = .{ .core_offset = coreFrames() };
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    e.after_frame = l.hook();
    _ = try stepOnce(&e);
    try e.preview();
    try l.expectFrames(1);
    l.core_offset += 1;
    _ = try stepOnce(&e);
    try l.expectFrames(2);
}

const ms = std.time.ns_per_ms;
const device_rate = 48000;
const period = 480;

const Sim = struct {
    fc: FakeClock = .{ .t = 10 * ns_per_s },
    o: Output = undefined,
    e: Engine = undefined,
    dev_t: i96 = 10 * ns_per_s,
    buf: [2 * period]f32 = undefined,
    checking: bool = false,
    min_fill: usize = std.math.maxInt(usize),
    max_fill: usize = 0,
    max_ran: u64 = 0,

    fn init(s: *Sim, cfg: Config) !void {
        var failure: @import("../audio/ma.zig").Failure = undefined;
        s.o = try Output.init(testing.allocator, host.avInfo().timing.sample_rate, device_rate, &failure);
        s.e = .init(s.fc.clock(), cfg);
        s.e.setAudio(&s.o, s.fc.t);
    }

    fn deinit(s: *Sim) void {
        s.o.deinit(testing.allocator);
    }

    fn noteFill(s: *Sim) void {
        if (!s.checking) return;
        const f = s.o.fillFrames();
        s.min_fill = @min(s.min_fill, f);
        s.max_fill = @max(s.max_fill, f);
    }

    fn run(s: *Sim, end: i96) !void {
        while (s.fc.t < end) {
            s.max_ran = @max(s.max_ran, try s.e.tick(s.fc.t, no_budget));
            s.noteFill();
            const next = @min(end, s.e.nextDeadline(s.fc.t) orelse s.fc.t + 10 * ms);
            while (s.dev_t <= next) : (s.dev_t += 10 * ms) {
                s.o.render(&s.buf);
                s.noteFill();
            }
            s.fc.t = next;
        }
    }
};

test "120 s at 1x, audio-paced: no underruns, steady fill, fps within 0.1 %" {
    const secs = 120;
    try host.loadTestCore(&.{});
    defer host.unload();
    var s: Sim = .{};
    try s.init(.{});
    defer s.deinit();
    const start = s.fc.t;

    try s.run(start + ns_per_s);
    try testing.expect(s.e.audio_paced);
    try testing.expect(s.o.shared.playing.load(.monotonic));
    const underruns = s.o.shared.underruns.load(.monotonic);
    const frames = s.e.frameSeq();
    s.checking = true;
    try s.run(start + secs * ns_per_s);

    try testing.expectEqual(underruns, s.o.shared.underruns.load(.monotonic));
    try testing.expectEqual(0, s.o.main.overruns);
    const tgt = pace.target(device_rate);
    const per_frame = device_rate / 60;
    try testing.expect(s.min_fill >= tgt - period);
    try testing.expect(s.max_fill <= tgt + per_frame + period);
    const want: f64 = 60 * (secs - 1);
    const got: f64 = @floatFromInt(s.e.frameSeq() - frames);
    try testing.expect(@abs(got - want) <= want * 0.001);
    try testing.expectEqual(0, s.e.stats().rebases);
}

test "pause, resume and speed changes: refill of at most 4 frames, no burst leaving" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var s: Sim = .{};
    try s.init(.{});
    defer s.deinit();
    try s.run(s.fc.t + ns_per_s);
    try testing.expectEqual(4, s.max_ran);

    s.e.apply(.pause, s.fc.t);
    try testing.expect(!s.e.audio_paced);
    try testing.expect(!s.o.shared.playing.load(.monotonic));
    try testing.expectEqual(0, s.o.fillFrames());
    const frames = s.e.frameSeq();
    s.max_ran = 0;
    try s.run(s.fc.t + ns_per_s);
    try testing.expectEqual(frames, s.e.frameSeq());
    try testing.expect(!s.o.ring.cutPending());

    s.e.apply(.step, s.fc.t);
    try testing.expectEqual(1, try s.e.tick(s.fc.t, no_budget));
    try testing.expectEqual(0, s.o.fillFrames());

    s.e.apply(.@"resume", s.fc.t);
    try testing.expect(try s.e.tick(s.fc.t, no_budget) <= 4);
    try testing.expect(s.o.shared.playing.load(.monotonic));
    try s.run(s.fc.t + ns_per_s);

    s.e.apply(.faster, s.fc.t);
    try testing.expect(!s.e.audio_paced);
    try testing.expect(!s.o.shared.playing.load(.monotonic));
    try testing.expectEqual(1, try s.e.tick(s.fc.t, no_budget));
    const at_2x = s.e.frameSeq();
    s.max_ran = 0;
    try s.run(s.fc.t + ns_per_s);
    try testing.expect(s.max_ran <= 1);
    try testing.expect(s.e.frameSeq() - at_2x >= 119 and s.e.frameSeq() - at_2x <= 121);
    try testing.expectEqual(0, s.o.fillFrames());

    s.e.apply(.reset_speed, s.fc.t);
    try testing.expect(s.e.audio_paced);
    try testing.expect(try s.e.tick(s.fc.t, no_budget) <= 4);
    try testing.expect(s.o.shared.playing.load(.monotonic));
    const underruns = s.o.shared.underruns.load(.monotonic);
    try s.run(s.fc.t + ns_per_s);
    try testing.expectEqual(underruns, s.o.shared.underruns.load(.monotonic));
    try testing.expectEqual(0, s.e.stats().rebases);
}

fn framesIn(secs: i96, muted: bool, volume_pct: u8) !u64 {
    var s: Sim = .{};
    try s.init(.{});
    defer s.deinit();
    s.o.shared.muted.store(muted, .monotonic);
    s.o.setVolume(volume_pct);
    try s.run(s.fc.t + secs * ns_per_s);
    return s.e.frameSeq();
}

test "mute and volume 0 don't change pacing" {
    try host.loadTestCore(&.{});
    defer host.unload();
    const audible = try framesIn(10, false, 100);
    try testing.expectEqual(audible, try framesIn(10, true, 100));
    try testing.expectEqual(audible, try framesIn(10, false, 0));
}

test "a device failure mid-run goes on with the wall clock, no stall or burst" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    try host.loadTestCore(&.{});
    defer host.unload();
    var s: Sim = .{};
    try s.init(.{});
    defer s.deinit();
    try s.run(s.fc.t + 5 * ns_per_s);
    try testing.expect(s.e.audio_paced);

    const lost: Output.Events = .{ .run = .init(.lost) };
    s.o.events = &lost;
    const at = s.e.frameSeq();
    try testing.expectEqual(1, try s.e.tick(s.fc.t, no_budget));
    try testing.expect(!s.e.audio_paced);
    try testing.expectEqual(s.fc.t + 16_666_666, s.e.nextDeadline(s.fc.t).?);
    s.max_ran = 0;
    try s.run(s.fc.t + 5 * ns_per_s);
    try testing.expect(s.max_ran <= 1);
    const n = s.e.frameSeq() - at;
    try testing.expect(n >= 300 and n <= 301);
    try testing.expectEqual(0, s.e.stats().rebases);
}

test "a core that produces no samples is paced by the wall clock until it does" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var s: Sim = .{};
    try s.init(.{});
    defer s.deinit();
    try s.run(s.fc.t + ns_per_s);
    try testing.expect(s.e.audio_paced);
    for (0..max_silent_frames) |_| s.e.heard(0);
    try testing.expect(!s.e.audioPaced());
    _ = try s.e.tick(s.fc.t, no_budget);
    try testing.expect(!s.e.audio_paced);
    s.e.heard(1600);
    try testing.expect(s.e.audioPaced());
}
