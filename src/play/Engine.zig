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
const host = @import("../libretro/host.zig");
const Output = @import("../audio/Output.zig");
const pace = @import("../audio/pace.zig");
const Pacer = @import("Pacer.zig");
const Stats = @import("Stats.zig");

const log = std.log.scoped(.play);

pub const Speed = Pacer.Speed;

const Engine = @This();

/// Monotonic nanoseconds.
pub const Clock = struct {
    ctx: ?*anyopaque = null,
    nowFn: *const fn (?*anyopaque) i96,

    pub fn now(c: Clock) i96 {
        return c.nowFn(c.ctx);
    }
};

pub const Config = struct {
    speed: Speed = .normal,
    paused: bool = false,
};

pub const Command = union(enum) {
    pause,
    @"resume",
    /// One frame; only while paused.
    step,
    set_speed: Speed,
    faster,
    slower,
    reset_speed,
    /// The RetroPad state on one port, applied before each frame from now on.
    set_input: PortInput,
    /// The console's reset button (`retro_reset`). Pause, speed and input
    /// are unchanged.
    reset,
    quit,
};

pub const PortInput = struct {
    /// 0-based, below `host.max_ports`.
    port: u8,
    buttons: host.Buttons,
};

pub const Tick = struct {
    /// Frames run in this tick.
    ran: u64 = 0,
    /// The current frame differs from the one before the tick.
    frame_changed: bool = false,
};

/// Used when a core reports no usable fps.
const fallback_fps = 60;

/// After this many frames in a row with no samples from the core, the
/// audio buffer can't pace it: the wall clock does until samples come back.
pub const max_silent_frames = 8;

clock: Clock,
pacer: Pacer,
stats_: Stats,
/// Incremented for every frame run; the viewer compares it to what it
/// last presented.
frame_seq: u64 = 0,
quit_requested: bool = false,
/// The last tick ran every frame that was due (it was not cut short by
/// its time budget). Always true unthrottled or paused.
on_schedule: bool = true,
/// Set by `set_input`, per port; handed to the core right before every frame.
input: [host.max_ports]host.Buttons = @splat(@splat(false)),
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
pub fn init(clock: Clock, config: Config) Engine {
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
        .step => p.step(),
        .set_speed => |s| p.setSpeed(s, now),
        .faster => p.setSpeed(p.speed.faster(), now),
        .slower => p.setSpeed(p.speed.slower(), now),
        .reset_speed => p.setSpeed(.normal, now),
        .set_input => |in| e.input[in.port] = in.buttons,
        .reset => {
            log.info("reset", .{});
            host.reset();
        },
        .quit => e.quit_requested = true,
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

/// Runs the frames due at `now`, back to back. Stops early once `budget_ns`
/// has passed (always the case unthrottled), leaving the rest for the next
/// tick.
pub fn tick(e: *Engine, now: i96, budget_ns: u64) error{OutOfMemory}!Tick {
    e.syncAudio(now);
    if (e.audio_paced) return e.tickAudio(now, budget_ns);
    const rebases = e.pacer.rebases;
    const due = e.pacer.due(now);
    if (e.pacer.rebases != rebases) {
        e.stats_.rebased();
        log.info("fell more than {d} ms behind; schedule re-based ({d} so far)", .{
            @divTrunc(Pacer.max_lag_ns, std.time.ns_per_ms), e.pacer.rebases,
        });
    }
    var t: Tick = .{};
    var end = now;
    while (t.ran < due) {
        e.sendInput();
        try host.runFrame();
        e.heard(host.drainAudio().len); // not played: see `audioPaced`
        t.ran += 1;
        e.frame_seq += 1;
        end = e.clock.now();
        if (end - now >= @as(i96, budget_ns)) break;
    }
    e.pacer.ran(t.ran);
    if (t.ran > 0) e.stats_.emulated(end, t.ran);
    t.frame_changed = t.ran > 0;
    e.on_schedule = e.pacer.speed == .max or e.pacer.paused or t.ran == due;
    return t;
}

fn sendInput(e: *const Engine) void {
    for (e.input, 0..) |b, port| host.setInput(@intCast(port), b);
}

/// Audio-paced: runs frames, pushing their samples, until the buffer holds
/// its target, then fades in if it was refilling.
fn tickAudio(e: *Engine, now: i96, budget_ns: u64) error{OutOfMemory}!Tick {
    const o = e.audio.?;
    const tgt = pace.target(o.rate);
    var t: Tick = .{};
    var end = now;
    var cut_short = false;
    while (pace.due(o.fillFrames(), tgt) and e.silent_frames < max_silent_frames) {
        if (end - now >= @as(i96, budget_ns)) {
            cut_short = true;
            break;
        }
        e.sendInput();
        try host.runFrame();
        const samples = host.drainAudio();
        e.heard(samples.len);
        o.push(samples);
        t.ran += 1;
        e.frame_seq += 1;
        end = e.clock.now();
    }
    e.pacer.ran(t.ran);
    if (t.ran > 0) e.stats_.emulated(end, t.ran);
    t.frame_changed = t.ran > 0;
    e.on_schedule = !cut_short;
    if (e.refilling and !pace.due(o.fillFrames(), tgt)) {
        e.refilling = false;
        o.setPlaying(true);
    }
    return t;
}

/// Runs one frame only to show the core's current state (after a load
/// while paused): its audio is dropped, and the schedule and stats don't
/// count it. The caller loads the state again afterwards.
pub fn preview(e: *Engine) error{OutOfMemory}!void {
    e.sendInput();
    try host.runFrame();
    _ = host.drainAudio();
    e.frame_seq += 1;
}

/// When the next frame is due; null when paused or unthrottled.
pub fn nextDeadline(e: *const Engine, now: i96) ?i96 {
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

pub fn quitRequested(e: *const Engine) bool {
    return e.quit_requested;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const ns_per_s = std.time.ns_per_s;

/// Every read advances it by `per_read`, then returns it: the cost of a
/// frame, as the engine reads the clock once after each frame it runs.
pub const FakeClock = struct {
    t: i96 = 0,
    per_read: i96 = 0,

    fn read(ctx: ?*anyopaque) i96 {
        const f: *FakeClock = @ptrCast(@alignCast(ctx.?));
        f.t += f.per_read;
        return f.t;
    }

    pub fn clock(f: *FakeClock) Clock {
        return .{ .ctx = f, .nowFn = read };
    }
};

pub fn loadTestCore() !void {
    const o = @import("test_options");
    const dir = std.fs.path.dirname(o.testcore_rom) orelse ".";
    var diag: host.Diagnostic = .{};
    host.load(testing.allocator, testing.io, .{
        .core_path = o.test_core_path,
        .rom_path = o.testcore_rom,
        .system_dir = dir,
        .save_dir = dir,
    }, &diag) catch |err| {
        std.debug.print("load failed: {s}\n", .{diag.message()});
        return err;
    };
}

const lr = @import("libretro");

/// The test core's frame counter: u32 LE at SRAM offset 0.
fn coreFrames() u32 {
    const sram = host.memory(lr.RETRO_MEMORY_SAVE_RAM).?;
    return std.mem.readInt(u32, sram[0..4], .little);
}

/// The input bitmask the test core saw on `port` (0 or 1) on its last
/// frame: u16 LE at SRAM offset 4, port 1's at 6.
pub fn coreButtons(port: u1) u16 {
    const sram = host.memory(lr.RETRO_MEMORY_SAVE_RAM).?;
    const at = 4 + @as(usize, port) * 2;
    return std.mem.readInt(u16, sram[at..][0..2], .little);
}

pub const no_budget = std.math.maxInt(u64);

test "N steps while paused advance the core's frame counter by exactly N" {
    try loadTestCore();
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    try testing.expectEqual(0, (try e.tick(fc.t, no_budget)).ran);
    const before = coreFrames();
    for (0..7) |_| {
        e.apply(.step, fc.t);
        const t = try e.tick(fc.t, no_budget);
        try testing.expectEqual(1, t.ran);
        try testing.expect(t.frame_changed);
        try testing.expectEqual(0, (try e.tick(fc.t, no_budget)).ran);
    }
    try testing.expectEqual(before + 7, coreFrames());
    try testing.expectEqual(7, e.frameSeq());
    try testing.expectEqual(null, e.nextDeadline(fc.t));
}

test "reset zeroes the test core's frame counter and keeps the pause" {
    try loadTestCore();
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
    try testing.expectEqual(1, (try e.tick(fc.t, no_budget)).ran);
    try testing.expectEqual(1, coreFrames());
    try testing.expect(e.paused());
}

test "one simulated second at 1x runs 60 frames" {
    try loadTestCore();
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
    try loadTestCore();
    defer host.unload();
    // Each frame costs 1 ms; a 16 ms budget runs 16.
    var fc: FakeClock = .{ .per_read = std.time.ns_per_ms };
    var e: Engine = .init(fc.clock(), .{ .speed = .max });
    try testing.expectEqual(null, e.nextDeadline(fc.t));
    const t = try e.tick(fc.t, 16 * std.time.ns_per_ms);
    try testing.expectEqual(16, t.ran);
    try testing.expect(e.onSchedule());
}

test "a catch-up burst cut by the budget is off schedule until it finishes" {
    try loadTestCore();
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{});
    _ = try e.tick(fc.t, no_budget);
    // 90 ms late: 6 frames due; each costs 1 ms, the budget allows 3.
    fc.per_read = std.time.ns_per_ms;
    const now = e.nextDeadline(fc.t).? + 90 * std.time.ns_per_ms;
    fc.t = now;
    try testing.expectEqual(3, (try e.tick(now, 3 * std.time.ns_per_ms)).ran);
    try testing.expect(!e.onSchedule());
    try testing.expectEqual(3, (try e.tick(fc.t, no_budget)).ran);
    try testing.expect(e.onSchedule());
    try testing.expectEqual(0, e.stats().rebases);
}

test "pause runs nothing; a long stall is counted as a re-base" {
    try loadTestCore();
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{});
    _ = try e.tick(0, no_budget);
    e.apply(.pause, 0);
    try testing.expect(e.paused());
    try testing.expectEqual(0, (try e.tick(5 * ns_per_s, no_budget)).ran);
    e.apply(.@"resume", 5 * ns_per_s);
    try testing.expectEqual(1, (try e.tick(5 * ns_per_s, no_budget)).ran);
    try testing.expectEqual(0, e.stats().rebases);
    // 200 ms stall: re-base, one frame, counted.
    try testing.expectEqual(1, (try e.tick(5 * ns_per_s + 200 * std.time.ns_per_ms, no_budget)).ran);
    try testing.expectEqual(1, e.stats().rebases);
}

test "speed commands walk the ladder; quit is recorded" {
    try loadTestCore();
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
    try testing.expect(!e.quitRequested());
    e.apply(.quit, 0);
    try testing.expect(e.quitRequested());
}

test "set_input reaches the core on the next frame and stays until changed" {
    try loadTestCore();
    defer host.unload();
    var fc: FakeClock = .{};
    var e: Engine = .init(fc.clock(), .{ .paused = true });
    var b: host.Buttons = @splat(false);
    b[lr.RETRO_DEVICE_ID_JOYPAD_A] = true;
    b[lr.RETRO_DEVICE_ID_JOYPAD_UP] = true;
    const mask = (@as(u16, 1) << lr.RETRO_DEVICE_ID_JOYPAD_A) | (@as(u16, 1) << lr.RETRO_DEVICE_ID_JOYPAD_UP);

    e.apply(.{ .set_input = .{ .port = 0, .buttons = b } }, fc.t);
    e.apply(.step, fc.t);
    try testing.expectEqual(1, (try e.tick(fc.t, no_budget)).ran);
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
    try loadTestCore();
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
            const t = try s.e.tick(s.fc.t, no_budget);
            s.max_ran = @max(s.max_ran, t.ran);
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
    try loadTestCore();
    defer host.unload();
    var s: Sim = .{};
    try s.init(.{});
    defer s.deinit();
    const start = s.fc.t;

    try s.run(start + ns_per_s);
    try testing.expect(s.e.audio_paced);
    try testing.expect(s.o.playing.load(.monotonic));
    const underruns = s.o.underruns.load(.monotonic);
    const frames = s.e.frameSeq();
    s.checking = true;
    try s.run(start + secs * ns_per_s);

    try testing.expectEqual(underruns, s.o.underruns.load(.monotonic));
    try testing.expectEqual(0, s.o.overruns.load(.monotonic));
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
    try loadTestCore();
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
    try testing.expect(!s.o.playing.load(.monotonic));
    try testing.expectEqual(0, s.o.fillFrames());
    const frames = s.e.frameSeq();
    s.max_ran = 0;
    try s.run(s.fc.t + ns_per_s);
    try testing.expectEqual(frames, s.e.frameSeq());
    try testing.expect(!s.o.ring.cutPending());

    // Step while paused: one frame, silent.
    s.e.apply(.step, s.fc.t);
    try testing.expectEqual(1, (try s.e.tick(s.fc.t, no_budget)).ran);
    try testing.expectEqual(0, s.o.fillFrames());

    // Resume: refill, then play.
    s.e.apply(.@"resume", s.fc.t);
    const t = try s.e.tick(s.fc.t, no_budget);
    try testing.expect(t.ran <= 4);
    try testing.expect(s.o.playing.load(.monotonic));
    try s.run(s.fc.t + ns_per_s);

    // 2x: wall clock from now, one frame due, not a burst.
    s.e.apply(.faster, s.fc.t);
    try testing.expect(!s.e.audio_paced);
    try testing.expect(!s.o.playing.load(.monotonic));
    try testing.expectEqual(1, (try s.e.tick(s.fc.t, no_budget)).ran);
    const at_2x = s.e.frameSeq();
    s.max_ran = 0;
    try s.run(s.fc.t + ns_per_s);
    try testing.expect(s.max_ran <= 1);
    try testing.expect(s.e.frameSeq() - at_2x >= 119 and s.e.frameSeq() - at_2x <= 121);
    try testing.expectEqual(0, s.o.fillFrames()); // samples discarded at 2x

    // Back to 1x: refill again.
    s.e.apply(.reset_speed, s.fc.t);
    try testing.expect(s.e.audio_paced);
    try testing.expect((try s.e.tick(s.fc.t, no_budget)).ran <= 4);
    try testing.expect(s.o.playing.load(.monotonic));
    const underruns = s.o.underruns.load(.monotonic);
    try s.run(s.fc.t + ns_per_s);
    try testing.expectEqual(underruns, s.o.underruns.load(.monotonic));
    try testing.expectEqual(0, s.e.stats().rebases);
}

/// Frames emulated in `secs` simulated seconds, with mute and volume set.
fn framesIn(secs: i96, muted: bool, volume_pct: u8) !u64 {
    var s: Sim = .{};
    try s.init(.{});
    defer s.deinit();
    s.o.muted.store(muted, .monotonic);
    s.o.setVolume(volume_pct);
    try s.run(s.fc.t + secs * ns_per_s);
    return s.e.frameSeq();
}

test "mute and volume 0 don't change pacing" {
    try loadTestCore();
    defer host.unload();
    const audible = try framesIn(10, false, 100);
    try testing.expectEqual(audible, try framesIn(10, true, 100));
    try testing.expectEqual(audible, try framesIn(10, false, 0));
}

test "a device failure mid-run goes on with the wall clock, no stall or burst" {
    // `failed` logs a warning on purpose.
    const prev = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = prev;
    try loadTestCore();
    defer host.unload();
    var s: Sim = .{};
    try s.init(.{});
    defer s.deinit();
    try s.run(s.fc.t + 5 * ns_per_s);
    try testing.expect(s.e.audio_paced);

    s.o.lost.store(true, .release); // as the stop notification does
    const at = s.e.frameSeq();
    try testing.expectEqual(1, (try s.e.tick(s.fc.t, no_budget)).ran);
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
    try loadTestCore();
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
