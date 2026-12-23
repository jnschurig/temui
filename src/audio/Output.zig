//! One game's audio output: the device, the resampler, the ring between the
//! play loop and the device callback, the callback's gain, and the state the
//! main thread sets through atomics.
//!
//! The main thread (producer) calls `push`, `setPlaying` and the controls;
//! the device's real-time thread calls `render`; a miniaudio or backend
//! thread may call `onEvent`.

const std = @import("std");
const Value = std.atomic.Value;

const text = @import("../term/text.zig");
const Gain = @import("Gain.zig");
const ma = @import("ma.zig");
const Ring = @import("Ring.zig");

const log = std.log.scoped(.audio);

const Output = @This();

/// The ring holds at least this much audio at the device rate.
const ring_ms = 250;
/// How long `close` waits for the fade-out.
const close_wait_ms = 20;

/// Frames `push` converts and resamples at a time.
const staging_in_frames = 512;
/// Resampled frames per `process` call (`push` loops for higher ratios).
const staging_out_frames = 4096;

/// The device's sample rate.
rate: u32,
/// The core's, as the resampler was set up for it.
core_rate: f64,
ring: Ring,
/// Null in tests, which call `render` themselves.
device: ?ma.Device = null,
events: ?*const Events = null,
main: Main,
callback: Callback,
shared: Shared = .{},

const Main = struct {
    resampler: ma.Resampler,
    staging_in: []f32,
    staging_out: []f32,
    /// Percent per volume key press, 1–100 (`audio.step`).
    volume_step: u8 = 20,
    /// Pushes that didn't fit in the ring.
    overruns: u64 = 0,
    lost_logged: bool = false,
    reroutes_logged: u32 = 0,
};

const Callback = struct {
    gain: Gain,
};

const Shared = struct {
    playing: Value(bool) = .init(false),
    muted: Value(bool) = .init(false),
    /// Percent, 0–100.
    volume_pct: Value(u8) = .init(Gain.max_volume),
    /// Callbacks where the ring ran dry while playing.
    underruns: Value(u64) = .init(0),
};

pub const Events = struct {
    run: Value(Run) = .init(.running),
    /// Times the backend moved the stream to another device.
    reroutes: Value(u32) = .init(0),

    const Run = enum(u8) { running, stopping, lost };

    fn expectStop(ev: *Events) void {
        _ = ev.run.cmpxchgStrong(.running, .stopping, .acq_rel, .acquire);
    }

    fn receive(ev: *Events, event: ma.Event) void {
        switch (event) {
            .stopped => _ = ev.run.cmpxchgStrong(.running, .lost, .acq_rel, .acquire),
            .rerouted => _ = ev.reroutes.fetchAdd(1, .monotonic),
            else => {},
        }
    }
};

const Opened = struct {
    events: Events = .{},
    output: Output,

    fn of(o: *Output) *Opened {
        return @alignCast(@fieldParentPtr("output", o));
    }
};

/// Why there is no output.
pub const Reason = union(enum) {
    /// The core's sample rate: not finite or ≤ 0.
    bad_rate: f64,
    device: ma.Failure,
    resampler: ma.Failure,
    start: ma.Failure,

    pub fn format(r: Reason, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (r) {
            .bad_rate => |hz| try w.print("the core's sample rate ({d}) isn't usable", .{hz}),
            .device => |f| switch (f.code) {
                ma.Failure.no_backend, ma.Failure.no_device => try w.writeAll("no audio device"),
                else => try w.print("can't open the audio device: {s}", .{f.description()}),
            },
            .resampler => |f| try w.print("can't set up the resampler: {s}", .{f.description()}),
            .start => |f| try w.print("can't start the audio device: {s}", .{f.description()}),
        }
    }
};

fn usableRate(hz: f64) bool {
    return std.math.isFinite(hz) and hz > 0;
}

/// Opens the default output device for a core producing `core_rate` Hz and
/// starts it, silent until `setPlaying(true)`. On `error.NoAudio`, `why`
/// says why; the game should run on silently.
pub fn open(gpa: std.mem.Allocator, core_rate: f64, why: *Reason) error{ NoAudio, OutOfMemory }!*Output {
    if (!usableRate(core_rate)) {
        why.* = .{ .bad_rate = core_rate };
        return error.NoAudio;
    }
    const opened = try gpa.create(Opened);
    errdefer gpa.destroy(opened);
    opened.events = .{};
    const o = &opened.output;

    var failure: ma.Failure = undefined;
    var device = ma.Device.open(.{ .on_data = onData, .on_event = onEvent, .user = opened }, &failure) catch {
        why.* = .{ .device = failure };
        return error.NoAudio;
    };
    {
        errdefer {
            opened.events.expectStop();
            device.close();
        }
        o.* = init(gpa, core_rate, device.info.sample_rate, &failure) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Resampler => {
                why.* = .{ .resampler = failure };
                return error.NoAudio;
            },
        };
    }
    o.device = device;
    o.events = &opened.events;
    errdefer shutdown(opened, gpa);
    o.logOpened();
    o.device.?.start(&failure) catch {
        why.* = .{ .start = failure };
        return error.NoAudio;
    };
    return o;
}

/// Fades out (waiting up to `close_wait_ms`), stops and closes the device,
/// and frees `o`.
pub fn close(o: *Output, gpa: std.mem.Allocator, io: std.Io) void {
    o.setPlaying(false);
    if (o.device != null and !o.deviceLost()) {
        // The callback acknowledges the cut once its fade-out ends.
        var waited: u32 = 0;
        while (o.ring.cutPending() and waited < close_wait_ms) : (waited += 1)
            io.sleep(.fromMilliseconds(1), .awake) catch break;
    }
    const opened: *Opened = .of(o);
    shutdown(opened, gpa);
    gpa.destroy(opened);
}

/// Stops and closes the device and frees what `init` made, but not `opened`.
fn shutdown(opened: *Opened, gpa: std.mem.Allocator) void {
    const o = &opened.output;
    opened.events.expectStop();
    if (o.device) |*d| d.close();
    o.device = null;
    o.deinit(gpa);
}

fn logOpened(o: *const Output) void {
    const info = &o.device.?.info;
    const rate: f64 = @floatFromInt(o.rate);
    const period_ms = @as(f64, @floatFromInt(info.period_frames)) * 1000 / rate;
    const buffer_ms = period_ms * @as(f64, @floatFromInt(info.periods));
    log.info("opened {s} device {f}: {d} Hz, period {d} frames ({d:.1} ms) x {d} (buffer {d:.1} ms)", .{
        info.backend(), text.escaped(info.device()), o.rate, info.period_frames, period_ms, info.periods, buffer_ms,
    });
    log.info("core {d} Hz resampled to {d} Hz; ring {d} frames", .{ o.core_rate, o.rate, o.ring.capacity() });
}

/// An output with no device, for a core at `core_rate` (usable) and a device
/// at `device_rate`; tests call `render` themselves.
pub fn init(gpa: std.mem.Allocator, core_rate: f64, device_rate: u32, failure: *ma.Failure) error{ OutOfMemory, Resampler }!Output {
    std.debug.assert(device_rate > 0 and usableRate(core_rate));
    var ring: Ring = try .init(gpa, (@as(usize, device_rate) * ring_ms + 999) / 1000);
    errdefer ring.deinit(gpa);
    var resampler: ma.Resampler = try .init(core_rate, device_rate, failure);
    errdefer resampler.deinit();
    const staging_in = try gpa.alloc(f32, 2 * staging_in_frames);
    errdefer gpa.free(staging_in);
    const staging_out = try gpa.alloc(f32, 2 * staging_out_frames);
    return .{
        .rate = device_rate,
        .core_rate = core_rate,
        .ring = ring,
        .main = .{ .resampler = resampler, .staging_in = staging_in, .staging_out = staging_out },
        .callback = .{ .gain = .init(device_rate) },
    };
}

/// Frees what `init` made (not the device: see `close`).
pub fn deinit(o: *Output, gpa: std.mem.Allocator) void {
    std.debug.assert(o.device == null);
    gpa.free(o.main.staging_out);
    gpa.free(o.main.staging_in);
    o.main.resampler.deinit();
    o.ring.deinit(gpa);
    o.* = undefined;
}

// ---- Main thread -----------------------------------------------------------

/// Resamples a frame's worth of the core's interleaved stereo samples into
/// the ring. What doesn't fit is dropped and counted as an overrun.
pub fn push(o: *Output, samples: []const i16) void {
    std.debug.assert(samples.len % 2 == 0);
    var short = false;
    var i: usize = 0;
    while (i < samples.len) {
        const n = @min(samples.len - i, o.main.staging_in.len);
        for (samples[i..][0..n], o.main.staging_in[0..n]) |s, *f| f.* = @as(f32, @floatFromInt(s)) / 32768.0;
        var in = o.main.staging_in[0..n];
        while (in.len > 0) {
            const p = o.main.resampler.process(in, o.main.staging_out);
            if (o.ring.producer.write(o.main.staging_out[0 .. 2 * p.out]) < p.out) short = true;
            in = in[2 * p.in ..];
        }
        i += n;
    }
    if (short) o.main.overruns += 1;
}

/// Fades audio in, or out. Fading out also drops everything pushed so far,
/// once the fade ends, a refill that never played included, so stale audio
/// never plays later; what is pushed afterwards is kept.
pub fn setPlaying(o: *Output, on: bool) void {
    const was = o.shared.playing.load(.monotonic);
    if (!on and (was or o.ring.producer.fillSinceCut() > 0)) o.ring.producer.cut();
    if (on != was) o.shared.playing.store(on, .release);
}

pub fn isMuted(o: *const Output) bool {
    return o.shared.muted.load(.monotonic);
}

/// Returns whether it's now muted.
pub fn toggleMute(o: *Output) bool {
    const m = !o.isMuted();
    o.shared.muted.store(m, .monotonic);
    return m;
}

/// The volume in percent, 0–100.
pub fn volumePercent(o: *const Output) u8 {
    return o.shared.volume_pct.load(.monotonic);
}

/// Sets the volume to `pct` percent (clamped to 100); mute is unchanged.
pub fn setVolume(o: *Output, pct: u8) void {
    o.shared.volume_pct.store(@min(pct, Gain.max_volume), .monotonic);
}

/// Steps the volume up and unmutes: muted at 60 %, it plays at 80 % (with
/// the default step of 20).
/// Returns whether it unmuted.
pub fn volumeUp(o: *Output) bool {
    return o.stepVolume(true);
}

/// Steps the volume down and unmutes: muted at 60 %, it plays at 40 % (with
/// the default step of 20).
/// Returns whether it unmuted.
pub fn volumeDown(o: *Output) bool {
    return o.stepVolume(false);
}

fn stepVolume(o: *Output, up: bool) bool {
    // The volume first, so the audio thread never ramps toward the old one.
    o.shared.volume_pct.store(Gain.volumeAfter(o.shared.volume_pct.load(.monotonic), o.main.volume_step, up), .monotonic);
    return o.shared.muted.swap(false, .monotonic);
}

/// Frames that will still play, at the device rate: stale frames waiting for
/// a cut don't count.
pub fn fillFrames(o: *const Output) usize {
    return o.ring.producer.fillSinceCut();
}

pub fn fillNs(o: *const Output) u64 {
    return @as(u64, o.fillFrames()) * std.time.ns_per_s / o.rate;
}

pub fn deviceLost(o: *const Output) bool {
    const events = o.events orelse return false;
    return events.run.load(.acquire) == .lost;
}

/// Whether the device stopped without temui asking; the game should go on
/// with wall-clock pacing. Logs that, and reroutes, once each.
pub fn failed(o: *Output) bool {
    const events = o.events orelse return false;
    const reroutes = events.reroutes.load(.monotonic);
    if (reroutes != o.main.reroutes_logged) {
        log.info("the backend moved the stream to another device", .{});
        o.main.reroutes_logged = reroutes;
    }
    if (!o.deviceLost()) return false;
    if (!o.main.lost_logged) {
        log.warn("the audio device stopped; going on silently with wall-clock pacing", .{});
        o.main.lost_logged = true;
    }
    return true;
}

// ---- Device threads --------------------------------------------------------

fn onData(user: ?*anyopaque, out: [*]f32, frames: u32) callconv(.c) void {
    const opened: *Opened = @ptrCast(@alignCast(user.?));
    opened.output.render(out[0 .. 2 * @as(usize, frames)]);
}

fn onEvent(user: ?*anyopaque, event: ma.Event) callconv(.c) void {
    const opened: *Opened = @ptrCast(@alignCast(user.?));
    opened.events.receive(event);
}

/// The device callback: fills all of `out` (interleaved stereo). Never
/// allocates, locks or logs.
pub fn render(o: *Output, out: []f32) void {
    std.debug.assert(out.len % 2 == 0);
    const playing = o.shared.playing.load(.acquire);
    const muted = o.shared.muted.load(.monotonic);
    const volume = o.shared.volume_pct.load(.monotonic);

    var dry = false;
    var i: usize = 0;
    while (i < out.len) {
        // A pending cut holds the target at silent until the fade-out ends,
        // then skips the stale frames.
        var cut = o.ring.cutPending();
        if (cut and o.callback.gain.silent()) {
            o.ring.consumer.applyCut();
            cut = false;
        }
        o.callback.gain.setTargets(playing and !cut, muted, volume);

        const rest = out[i..];
        if (o.callback.gain.idle()) {
            // Not reading the ring keeps a refill for when play resumes.
            @memset(rest, 0);
            o.callback.gain.skip(rest.len / 2);
            break;
        }
        // Stop at the end of a fade-out, to apply a cut there.
        const fade = o.callback.gain.fadeOutFrames();
        const n = @min(rest.len / 2, fade orelse rest.len / 2);
        const chunk = rest[0 .. 2 * n];
        const got = o.ring.consumer.read(chunk);
        if (got < n) {
            @memset(chunk[2 * got ..], 0);
            // A fade-out tail that runs out isn't an underrun.
            if (fade == null) dry = true;
        }
        o.callback.gain.apply(chunk);
        i += chunk.len;
    }
    if (dry) _ = o.shared.underruns.fetchAdd(1, .monotonic);
}

// ---- Tests -----------------------------------------------------------------

const testing = std.testing;
const logs = @import("../testing/logs.zig");
const rate_48k = 48000;

/// No device, at 48 kHz, for a core at `core_rate`.
fn testOutput(core_rate: f64) !Output {
    var failure: ma.Failure = undefined;
    return init(testing.allocator, core_rate, rate_48k, &failure);
}

/// Writes `n` frames of DC `level` (left) and `-level` (right).
fn pushDc(o: *Output, n: usize, level: f32) !void {
    var buf: [2 * 512]f32 = undefined;
    var left = n;
    while (left > 0) {
        const k: usize = @min(left, 512);
        for (0..k) |i| {
            buf[2 * i] = level;
            buf[2 * i + 1] = -level;
        }
        try testing.expectEqual(k, o.ring.producer.write(buf[0 .. 2 * k]));
        left -= k;
    }
}

/// Renders `frames` frames in 10 ms callbacks and returns the left channel.
fn renderFor(o: *Output, frames: usize) ![]f32 {
    const out = try testing.allocator.alloc(f32, frames);
    errdefer testing.allocator.free(out);
    var buf: [2 * 480]f32 = undefined;
    var done: usize = 0;
    while (done < frames) {
        const n: usize = @min(480, frames - done);
        o.render(buf[0 .. 2 * n]);
        for (0..n) |i| {
            try testing.expectEqual(buf[2 * i], -buf[2 * i + 1]);
            out[done + i] = buf[2 * i];
        }
        done += n;
    }
    return out;
}

fn expectAll(samples: []const f32, v: f32) !void {
    for (samples) |s| try testing.expectEqual(v, s);
}

test "silent until playing, without reading the ring" {
    var o = try testOutput(48000);
    defer o.deinit(testing.allocator);
    try pushDc(&o, 4800, 0.5);
    const out = try renderFor(&o, 4800);
    defer testing.allocator.free(out);
    try expectAll(out, 0);
    try testing.expectEqual(4800, o.ring.fill());
    try testing.expectEqual(0, o.shared.underruns.load(.monotonic));
}

test "play fades in, plays, and counts an underrun when the ring runs dry" {
    var o = try testOutput(48000);
    defer o.deinit(testing.allocator);
    try pushDc(&o, 960, 0.5);
    o.shared.playing.store(true, .release);
    const out = try renderFor(&o, 960);
    defer testing.allocator.free(out);
    try testing.expectEqual(0.0, out[0]);
    for (1..240) |i| try testing.expect(out[i] > out[i - 1]);
    try expectAll(out[240..], 0.5);
    try testing.expectEqual(0, o.shared.underruns.load(.monotonic));

    try pushDc(&o, 100, 0.5);
    const dry = try renderFor(&o, 480);
    defer testing.allocator.free(dry);
    try expectAll(dry[0..100], 0.5);
    try expectAll(dry[100..], 0); // silence, not a repeated buffer
    try testing.expectEqual(1, o.shared.underruns.load(.monotonic));
}

test "stop fades out over the stale frames, then skips them" {
    var o = try testOutput(48000);
    defer o.deinit(testing.allocator);
    try pushDc(&o, 4800, 0.5);
    o.shared.playing.store(true, .release);
    const a = try renderFor(&o, 480);
    defer testing.allocator.free(a);

    o.shared.playing.store(false, .release);
    o.ring.producer.cut();
    const b = try renderFor(&o, 960);
    defer testing.allocator.free(b);
    try testing.expectEqual(0.5, b[0]);
    for (1..240) |i| try testing.expect(b[i] < b[i - 1]);
    try expectAll(b[240..], 0);
    try testing.expectEqual(0, o.ring.fill());
    try testing.expect(!o.ring.cutPending());
    try testing.expectEqual(0, o.shared.underruns.load(.monotonic));
}

test "a fade-out tail that runs dry isn't an underrun" {
    var o = try testOutput(48000);
    defer o.deinit(testing.allocator);
    try pushDc(&o, 600, 0.5);
    o.shared.playing.store(true, .release);
    const a = try renderFor(&o, 500);
    defer testing.allocator.free(a);
    o.shared.playing.store(false, .release);
    o.ring.producer.cut();
    const b = try renderFor(&o, 480); // 100 frames left for a 240-frame fade
    defer testing.allocator.free(b);
    try expectAll(b[100..], 0);
    try testing.expectEqual(0, o.shared.underruns.load(.monotonic));
    try testing.expect(o.callback.gain.idle());
}

test "re-entry during the fade-out: no stale frame plays, the refill is kept" {
    var o = try testOutput(48000);
    defer o.deinit(testing.allocator);
    try pushDc(&o, 4800, 0.5); // stale after the cut
    o.shared.playing.store(true, .release);
    const a = try renderFor(&o, 480);
    defer testing.allocator.free(a);

    // Stop, and mid-fade the play loop refills and resumes.
    o.shared.playing.store(false, .release);
    o.ring.producer.cut();
    const b = try renderFor(&o, 100);
    defer testing.allocator.free(b);
    try pushDc(&o, 3072, 0.25); // the refill
    try testing.expectEqual(3072, o.ring.producer.fillSinceCut());
    o.shared.playing.store(true, .release);

    const c = try renderFor(&o, 3072);
    defer testing.allocator.free(c);
    // The fade-out finishes on stale frames (140 left of 240)...
    try testing.expect(c[0] > 0 and c[0] < 0.5);
    for (1..140) |i| try testing.expect(c[i] < c[i - 1]);
    // ...then the refill fades in from silence and plays in full.
    try testing.expectEqual(0.0, c[140]);
    for (141..380) |i| {
        try testing.expect(c[i] > c[i - 1]);
        try testing.expect(c[i] <= 0.25);
    }
    try expectAll(c[380..], 0.25);
    // 140 frames of tail + 2932 of refill read: 140 refill frames left.
    try testing.expectEqual(140, o.ring.producer.fillSinceCut());
    try testing.expectEqual(0, o.shared.underruns.load(.monotonic));
}

test "mute and volume change the gain, not how fast the ring drains" {
    var o = try testOutput(48000);
    defer o.deinit(testing.allocator);
    try pushDc(&o, 9600, 1);
    // Muted while paused (the device runs on), then resumed: never audible.
    o.shared.muted.store(true, .monotonic);
    const idle = try renderFor(&o, 480);
    defer testing.allocator.free(idle);
    o.shared.playing.store(true, .release);
    const a = try renderFor(&o, 4800);
    defer testing.allocator.free(a);
    try expectAll(a, 0);
    try testing.expectEqual(4800, o.ring.fill());

    // Volume to 0 while muted, then unmuted: still silent.
    o.setVolume(0);
    const a2 = try renderFor(&o, 480);
    defer testing.allocator.free(a2);
    try expectAll(a2, 0);
    o.shared.muted.store(false, .monotonic);
    const b = try renderFor(&o, 1920);
    defer testing.allocator.free(b);
    try testing.expectEqual(2400, o.ring.fill());
    try expectAll(b, 0);

    o.setVolume(60);
    const c = try renderFor(&o, 2400);
    defer testing.allocator.free(c);
    try testing.expectApproxEqAbs(0.6, c[c.len - 1], 1e-6);
    try testing.expectEqual(0, o.ring.fill());
    try testing.expectEqual(0, o.shared.underruns.load(.monotonic));
}

// The step's arithmetic (clamping, off-grid levels) is `Gain.volumeAfter`'s
// test; this is what `Output` adds to it.
test "the volume keys step by volume_step and unmute; mute toggles; setVolume clamps" {
    var o = try testOutput(48000);
    defer o.deinit(testing.allocator);
    try testing.expectEqual(100, o.volumePercent());
    try testing.expect(o.toggleMute());
    try testing.expect(o.isMuted());
    try testing.expect(!o.toggleMute());
    try testing.expect(!o.isMuted());

    // Muted, a step unmutes, stepping from the volume kept while muted.
    o.setVolume(60);
    _ = o.toggleMute();
    try testing.expect(o.volumeUp());
    try testing.expect(!o.isMuted());
    try testing.expectEqual(80, o.volumePercent());
    _ = o.toggleMute();
    try testing.expect(o.volumeDown());
    try testing.expect(!o.isMuted());
    try testing.expectEqual(60, o.volumePercent());

    // Unmuted, a step only changes the volume, by `volume_step`.
    o.main.volume_step = 30;
    try testing.expect(!o.volumeDown());
    try testing.expect(!o.isMuted());
    try testing.expectEqual(30, o.volumePercent());

    o.setVolume(250);
    try testing.expectEqual(100, o.volumePercent());
}

test "open rejects an unusable sample rate before touching the device" {
    for ([_]f64{ 0, -48000, std.math.nan(f64), std.math.inf(f64) }) |hz| {
        var why: Reason = undefined;
        try testing.expectError(error.NoAudio, open(testing.allocator, hz, &why));
        try testing.expect(why == .bad_rate);
    }
    var buf: [64]u8 = undefined;
    const r: Reason = .{ .bad_rate = 0 };
    try testing.expectEqualStrings("the core's sample rate (0) isn't usable", try std.mem.print(&buf, "{f}", .{r}));
    const none: Reason = .{ .device = .{ .code = ma.Failure.no_device } };
    try testing.expectEqualStrings("no audio device", try std.mem.print(&buf, "{f}", .{none}));
}

const test_tone = @import("test_tone.zig");

test "push: a SNES-rate tone plays continuously, at its pitch, and fades out" {
    const core_rate = 32040.5;
    var o = try testOutput(core_rate);
    defer o.deinit(testing.allocator);
    var phase: u32 = 0;
    var frame: [2 * 534]i16 = undefined; // one frame at 60 fps

    // Prefill about 64 ms, then play a second: a frame pushed per 800
    // device frames (16.7 ms) rendered in two callbacks.
    for (0..4) |_| {
        test_tone.fill(i16, &frame, &phase, core_rate, .inverted);
        o.push(&frame);
    }
    try testing.expect(o.fillNs() > 60 * std.time.ns_per_ms);
    o.setPlaying(true);
    const out = try testing.allocator.alloc(f32, 60 * 800);
    defer testing.allocator.free(out);
    for (0..60) |k| {
        test_tone.fill(i16, &frame, &phase, core_rate, .inverted);
        o.push(&frame);
        const a = try renderFor(&o, 400);
        defer testing.allocator.free(a);
        const b = try renderFor(&o, 400);
        defer testing.allocator.free(b);
        @memcpy(out[k * 800 ..][0..400], a);
        @memcpy(out[k * 800 + 400 ..][0..400], b);
    }
    try testing.expectEqual(0, o.shared.underruns.load(.monotonic));
    try testing.expectEqual(0, o.main.overruns);

    // After the 5 ms fade-in no step comes near a click: the tone's slope is
    // 2π · 440 Hz · 0.25 / 48 kHz ≈ 0.0144 per frame (≈ 0.018 measured, the
    // core's 256-entry table being a staircase), while a gap or a seam
    // between pushes jumps by up to 0.25.
    var max_step: f32 = 0;
    for (241..out.len) |i| max_step = @max(max_step, @abs(out[i] - out[i - 1]));
    try testing.expect(max_step < 0.025);
    // The pitch over the second after the fade-in.
    try testing.expectApproxEqAbs(440.0, test_tone.measureHz(out, 1, rate_48k, 240), 0.5);

    // Stop: fades to silence within 5 ms and drops the rest.
    o.setPlaying(false);
    const tail = try renderFor(&o, 480);
    defer testing.allocator.free(tail);
    try expectAll(tail[240..], 0);
    try testing.expectEqual(0, o.fillFrames());
    try testing.expect(!o.ring.cutPending());
}

test "setPlaying(false) drops a refill that never played" {
    var o = try testOutput(48000);
    defer o.deinit(testing.allocator);
    var frame: [2 * 800]i16 = @splat(1000);
    o.push(&frame);
    try testing.expectEqual(800, o.fillFrames());
    o.setPlaying(false);
    try testing.expectEqual(0, o.fillFrames());
    const out = try renderFor(&o, 480);
    defer testing.allocator.free(out);
    try expectAll(out, 0);
    try testing.expect(!o.ring.cutPending());
    // Nothing to drop: no cut.
    o.setPlaying(false);
    try testing.expect(!o.ring.cutPending());
}

test "push counts an overrun when the ring is full" {
    var o = try testOutput(48000);
    defer o.deinit(testing.allocator);
    var frame: [2 * 800]i16 = @splat(0);
    while (o.fillFrames() + 800 <= o.ring.capacity()) o.push(&frame);
    try testing.expectEqual(0, o.main.overruns);
    o.push(&frame);
    try testing.expectEqual(1, o.main.overruns);
    try testing.expectEqual(o.ring.capacity(), o.ring.fill());
}

test "a stop temui asked for isn't a failure; one it didn't is" {
    // `failed` logs a warning on purpose.
    const lv = logs.quiet();
    defer logs.restore(lv);
    var o = try testOutput(48000);
    defer o.deinit(testing.allocator);
    var events: Events = .{};
    o.events = &events;
    events.receive(.rerouted);
    try testing.expect(!o.failed());
    try testing.expectEqual(1, o.main.reroutes_logged);

    events.expectStop();
    events.receive(.stopped);
    try testing.expect(!o.failed());

    events = .{};
    events.receive(.stopped);
    try testing.expect(o.failed());
    events.expectStop();
    try testing.expect(o.failed()); // still failed
}
