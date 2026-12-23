//! The play loop's engine (D5, D8): the loaded core, its frame schedule and
//! the run's stats. It never touches the terminal; the viewer drives it with
//! `Command`s and reads frames and stats back. The commands mirror D6's
//! pause / resume / step / set speed, so item 12 can map socket commands
//! straight onto `apply`.
//!
//! Times come from a `Clock` the caller supplies, so tests use a fake one.
//!
//! A mid-game fps change from the core (`SET_SYSTEM_AV_INFO`) is not
//! followed: the schedule keeps the fps reported at load.
//!
//! Two clocks pace emulation (D8). At 1×, running, with an audio output that
//! hasn't failed, the audio buffer does (`audio/pace.zig`): frames run while
//! less than its target is buffered, and their samples are pushed. Otherwise
//! the wall-clock `Pacer` does and samples are discarded. Entering audio
//! pacing refills the buffer silently, then fades in; leaving it fades out
//! and re-bases the `Pacer` at now.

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
    /// One frame; only while paused.
    step,
    /// That many frames; only while paused. More than a tick's budget
    /// allows carries on in the next tick; a pause or resume drops the rest.
    step_n: u64,
    set_speed: Speed,
    faster,
    slower,
    reset_speed,
    /// The RetroPad state on one port, applied before each frame from now on.
    set_input: PortInput,
    /// The console's reset button (`retro_reset`). Pause, speed and input
    /// are unchanged.
    reset,
};

pub const PortInput = struct {
    /// 0-based, below `host.max_ports`.
    port: u8,
    buttons: host.Buttons,
};

/// Used when a core reports no usable fps.
const fallback_fps = 60;

/// After this many frames in a row with no samples from the core, the
/// audio buffer can't pace it: the wall clock does until samples come back.
const max_silent_frames = 8;

clock: time.Clock,
pacer: Pacer,
stats_: Stats,
/// Incremented for every frame run; the viewer compares it to what it
/// last presented.
frame_seq: u64 = 0,
/// The last frame run since the game loaded: the first is 1. A `preview`
/// doesn't count, and neither a reset nor loading a state changes it.
frame_number: u64 = 0,
/// No frame past this one runs (`--frames`).
frame_limit: ?u64 = null,
/// The last tick ran every frame that was due (it was not cut short by
/// its time budget). Always true unthrottled or paused.
on_schedule: bool = true,
/// The player's buttons (`set_input`), per port. The core sees them and
/// `socket_input` together: a button is down if it is in either.
input: InputQueue.Ports = @splat(@splat(false)),
/// The control socket's buttons, per port: what `queue` put into effect.
socket_input: InputQueue.Ports = @splat(@splat(false)),
/// The control socket's input for later frames, if there is a socket.
queue: ?*InputQueue = null,
/// The game's audio output, if it has one (`setAudio`).
audio: ?*Output = null,
/// The audio buffer paces emulation (see `audioPaced`), as of the last sync.
audio_paced: bool = false,
/// Audio-paced, and refilling the buffer before fading in.
refilling: bool = false,
/// Frames in a row the core produced no samples for.
silent_frames: u32 = 0,
silent_logged: bool = false,

/// Over the already-loaded `host`.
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

/// Attaches the game's audio output (or detaches it, with null); it is
/// silent until the next tick refills it.
pub fn setAudio(e: *Engine, o: ?*Output, now: i96) void {
    if (e.audio_paced) e.leaveAudio(now);
    e.audio = o;
    e.syncAudio(now);
}

/// Whether the audio buffer should pace emulation now: an output that
/// hasn't failed, running, at exactly 1×, and a core that produces samples.
pub fn audioPaced(e: *Engine) bool {
    const o = e.audio orelse return false;
    if (o.failed()) return false;
    return !e.pacer.paused and e.pacer.speed.eql(.normal) and e.silent_frames < max_silent_frames;
}

/// Switches clocks if `audioPaced` changed.
fn syncAudio(e: *Engine, now: i96) void {
    const want = e.audioPaced();
    if (want == e.audio_paced) return;
    if (want) {
        e.audio_paced = true;
        e.refilling = true;
        // Silent until refilled; drops anything stale.
        e.audio.?.setPlaying(false);
    } else e.leaveAudio(now);
}

fn leaveAudio(e: *Engine, now: i96) void {
    e.audio_paced = false;
    e.refilling = false;
    if (e.audio) |o| o.setPlaying(false);
    e.pacer.rebaseAt(now);
}

/// Counts frames without samples; `n` is the samples one frame produced.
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

/// Runs the frames due at `now`, back to back, and returns how many ran.
/// Stops early once `budget_ns` has passed (always the case unthrottled),
/// leaving the rest for the next tick. Never runs past `frame_limit`
/// (`limitReached`).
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
        e.heard((try e.runOne()).len); // not played: see `audioPaced`
        ran += 1;
        end = e.clock.now();
        if (end - now >= @as(i96, budget_ns)) break;
    }
    e.finish(ran, end);
    e.on_schedule = e.pacer.speed == .max or e.pacer.paused or ran == due;
    return ran;
}

/// Frames until `frame_limit`.
fn framesLeft(e: *const Engine) u64 {
    const limit = e.frame_limit orelse return std.math.maxInt(u64);
    return limit -| e.frame_number;
}

/// `frame_limit` frames have run; no more will.
pub fn limitReached(e: *const Engine) bool {
    return e.framesLeft() == 0;
}

/// Runs the next frame, on the input queued for it, and returns its
/// samples, which the caller plays, counts (`heard`) or drops.
fn runOne(e: *Engine) error{OutOfMemory}![]const i16 {
    if (e.queue) |q| q.take(e.frame_number + 1, &e.socket_input);
    const samples = try e.runCore();
    e.frame_number += 1;
    return samples;
}

/// One `retro_run` on the input in effect.
fn runCore(e: *Engine) error{OutOfMemory}![]const i16 {
    for (e.input, e.socket_input, 0..) |player, socket, port| {
        var b = player;
        for (&b, socket) |*down, s| down.* = down.* or s;
        host.setInput(@intCast(port), b);
    }
    try host.runFrame();
    e.frame_seq += 1;
    return host.drainAudio();
}

/// After a tick: `ran` frames, the last finished at `end`.
fn finish(e: *Engine, ran: u64, end: i96) void {
    e.pacer.ran(ran);
    if (ran > 0) e.stats_.emulated(end, ran);
}

/// Audio-paced: runs frames, pushing their samples, until the buffer holds
/// its target, then fades in if it was refilling.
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

/// Runs one frame only to show the core's current state (after a load
/// while paused): its audio is dropped, and the schedule and stats don't
/// count it, nor does `frame_number`: queued input stays queued. The caller
/// loads the state again afterwards.
pub fn preview(e: *Engine) error{OutOfMemory}!void {
    _ = try e.runCore();
}

/// When the next frame is due: now while a step isn't finished. Null when
/// otherwise paused, unthrottled or at the frame limit.
pub fn nextDeadline(e: *const Engine, now: i96) ?i96 {
    if (e.limitReached()) return null;
    if (e.pacer.step_credit > 0) return now;
    if (e.audio_paced) {
        const o = e.audio.?;
        return pace.deadline(now, o.fillFrames(), pace.target(o.rate), o.rate);
    }
    return e.pacer.nextDeadline();
}

/// The latest frame (0×0 before the first).
pub fn frame(_: *const Engine) host.Frame {
    return host.frame();
}

pub fn frameSeq(e: *const Engine) u64 {
    return e.frame_seq;
}

/// The core's display aspect (width / height), or null when it reports
/// none (then the frame's own shape is used).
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

// ---------------------------------------------------------------- tests

const testing = std.testing;
const logs = @import("../testing/logs.zig");
const ns_per_s = std.time.ns_per_s;

const FakeClock = time.FakeClock;

const testcore = @import("testcore_spec");
const lr = @import("libretro");

fn coreFrames() u32 {
    return testcore.sramFrames(host.memory(lr.RETRO_MEMORY_SAVE_RAM).?);
}

/// The buttons the test core saw on `port` on its last frame.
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

test "reset zeroes the test core's frame counter and keeps the pause" {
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
    e.apply(.reset, fc.t);
    try testing.expect(e.paused());
    // The step that shows the reset state runs the first frame after it.
    e.apply(.step, fc.t);
    try testing.expectEqual(1, try e.tick(fc.t, no_budget));
    try testing.expectEqual(1, coreFrames());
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
    try testing.expectEqual(null, e.aspect()); // the test core reports 0
}

test "unthrottled stops at the budget" {
    try host.loadTestCore(&.{});
    defer host.unload();
    // Each frame costs 1 ms; a 16 ms budget runs 16.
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
    // 90 ms late: 6 frames due; each costs 1 ms, the budget allows 3.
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
    // 200 ms stall: re-base, one frame, counted.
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
    // Held: still there on the next frame without another command.
    e.apply(.step, fc.t);
    _ = try e.tick(fc.t, no_budget);
    try testing.expectEqual(mask, coreButtons(0));

    e.apply(.{ .set_input = .{ .port = 0, .buttons = @splat(false) } }, fc.t);
    e.apply(.step, fc.t);
    _ = try e.tick(fc.t, no_budget);
    try testing.expectEqual(0, coreButtons(0));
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

/// The bitmask `coreButtons` returns with only `id` down.
fn bit(id: u4) u16 {
    return @as(u16, 1) << id;
}

fn pressed(id: u4) host.Buttons {
    var b: host.Buttons = @splat(false);
    b[id] = true;
    return b;
}

/// Runs one frame of a paused engine; the buttons the core saw on port 0.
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
    try testing.expectEqual(seq + 1, e.frameSeq()); // there is a frame to show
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
    // Each frame costs 1 ms.
    var fc: FakeClock = .{ .per_read = ms };
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    try testing.expectEqual(null, e.nextDeadline(fc.t));
    e.apply(.{ .step_n = 10 }, fc.t);
    var ticks: usize = 0;
    while (e.nextDeadline(fc.t)) |at| : (ticks += 1) {
        try testing.expectEqual(fc.t, at);
        try testing.expect(try e.tick(fc.t, 4 * ms) > 0);
    }
    try testing.expectEqual(3, ticks); // 4, 4, 2
    try testing.expectEqual(10, e.frame_number);
    try testing.expect(e.paused());

    // A pause drops what is left.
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

// ---- Audio pacing ----------------------------------------------------------

const ms = std.time.ns_per_ms;
const device_rate = 48000;
/// The fake device's callback: 10 ms at 48 kHz.
const period = 480;

/// An engine over the test core with an `Output` and no device: `run` calls
/// `render` a period at a time, on the fake clock, as a device would.
const Sim = struct {
    fc: FakeClock = .{ .t = 10 * ns_per_s },
    o: Output = undefined,
    e: Engine = undefined,
    /// When the next device callback is due.
    dev_t: i96 = 10 * ns_per_s,
    buf: [2 * period]f32 = undefined,
    /// The fill's range while `checking`, measured after each tick and each
    /// callback.
    checking: bool = false,
    min_fill: usize = std.math.maxInt(usize),
    max_fill: usize = 0,
    /// The most frames one tick ran.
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

    /// Runs the loop until `end`: a tick at each deadline (every 10 ms while
    /// paused), with the device's callbacks in between.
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
    // A steady fill already rules out drift over any length of run; 120 s
    // keeps `zig build test` fast in Debug.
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
    // Over the steady part, after the first second.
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
    // Starting refills 64 ms: 4 test-core frames of 800 samples.
    try testing.expectEqual(4, s.max_ran);

    // Pause: silent, nothing runs, the stale audio is dropped.
    s.e.apply(.pause, s.fc.t);
    try testing.expect(!s.e.audio_paced);
    try testing.expect(!s.o.shared.playing.load(.monotonic));
    try testing.expectEqual(0, s.o.fillFrames());
    const frames = s.e.frameSeq();
    s.max_ran = 0;
    try s.run(s.fc.t + ns_per_s);
    try testing.expectEqual(frames, s.e.frameSeq());
    try testing.expect(!s.o.ring.cutPending());

    // Step while paused: one frame, silent.
    s.e.apply(.step, s.fc.t);
    try testing.expectEqual(1, try s.e.tick(s.fc.t, no_budget));
    try testing.expectEqual(0, s.o.fillFrames());

    // Resume: refill, then play.
    s.e.apply(.@"resume", s.fc.t);
    try testing.expect(try s.e.tick(s.fc.t, no_budget) <= 4);
    try testing.expect(s.o.shared.playing.load(.monotonic));
    try s.run(s.fc.t + ns_per_s);

    // 2x: wall clock from now, one frame due, not a burst.
    s.e.apply(.faster, s.fc.t);
    try testing.expect(!s.e.audio_paced);
    try testing.expect(!s.o.shared.playing.load(.monotonic));
    try testing.expectEqual(1, try s.e.tick(s.fc.t, no_budget));
    const at_2x = s.e.frameSeq();
    s.max_ran = 0;
    try s.run(s.fc.t + ns_per_s);
    try testing.expect(s.max_ran <= 1);
    try testing.expect(s.e.frameSeq() - at_2x >= 119 and s.e.frameSeq() - at_2x <= 121);
    try testing.expectEqual(0, s.o.fillFrames()); // samples discarded at 2x

    // Back to 1x: refill again.
    s.e.apply(.reset_speed, s.fc.t);
    try testing.expect(s.e.audio_paced);
    try testing.expect(try s.e.tick(s.fc.t, no_budget) <= 4);
    try testing.expect(s.o.shared.playing.load(.monotonic));
    const underruns = s.o.shared.underruns.load(.monotonic);
    try s.run(s.fc.t + ns_per_s);
    try testing.expectEqual(underruns, s.o.shared.underruns.load(.monotonic));
    try testing.expectEqual(0, s.e.stats().rebases);
}

/// Frames emulated in `secs` simulated seconds, with mute and volume set.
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
    // `failed` logs a warning on purpose.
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
