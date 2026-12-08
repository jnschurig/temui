//! The device callback's gain: three linear ramps multiplied per frame.
//!
//! - `play`: 0 ↔ 1 over 5 ms, for pausing and resuming;
//! - `mute`: 0 ↔ 1 over 10 ms;
//! - `volume`: to the new level over 10 ms.
//!
//! Each ramp reaches its target in exactly its duration, whatever the distance,
//! so the per-sample change of any one is at most `1 / duration_frames`.
//! Pure: no atomics; `Output.render` sets the targets once per callback.

const std = @import("std");

const Gain = @This();

/// The volume is a percent, 0 to 100.
pub const max_volume = 100;

pub const play_ms = 5;
pub const level_ms = 10;

play: Ramp,
mute: Ramp,
volume: Ramp,

/// Silent and not playing, unmuted, at full volume.
pub fn init(rate: u32) Gain {
    return .{
        .play = .init(0, framesFor(rate, play_ms)),
        .mute = .init(1, framesFor(rate, level_ms)),
        .volume = .init(1, framesFor(rate, level_ms)),
    };
}

fn framesFor(rate: u32, ms: u32) u32 {
    return @max(1, rate * ms / 1000);
}

/// The gain for `pct` percent (above 100 counts as 100).
pub fn volumeLevel(pct: u8) f32 {
    return @as(f32, @floatFromInt(@min(pct, max_volume))) / max_volume;
}

/// The percent after one press of volume up (`up`) or down, `step` points
/// from `pct`, clamped to 0..100. An off-grid `pct` stays off the grid:
/// 50 steps to 70 or 30 by 20.
pub fn volumeAfter(pct: u8, step: u8, up: bool) u8 {
    const p = @min(pct, max_volume);
    return if (up) @min(@as(u16, p) + step, max_volume) else p -| step;
}

pub fn setTargets(g: *Gain, playing: bool, muted: bool, volume_pct: u8) void {
    g.play.setTarget(if (playing) 1 else 0);
    g.mute.setTarget(if (muted) 0 else 1);
    g.volume.setTarget(volumeLevel(volume_pct));
}

/// Fully faded out (playing or not, mute and volume aside).
pub fn silent(g: *const Gain) bool {
    return g.play.value == 0;
}

/// Faded out and staying so: nothing to read from the ring.
pub fn idle(g: *const Gain) bool {
    return g.play.value == 0 and g.play.target == 0;
}

/// Frames until a fade-out in progress ends; `null` if not fading out.
pub fn fadeOutFrames(g: *const Gain) ?usize {
    if (g.play.target >= g.play.value) return null;
    return g.play.framesLeft();
}

/// Multiplies interleaved stereo `samples` by the ramped gain, advancing the
/// ramps one step per frame.
pub fn apply(g: *Gain, samples: []f32) void {
    std.debug.assert(samples.len % 2 == 0);
    var i: usize = 0;
    while (i < samples.len) : (i += 2) {
        const k = g.play.next() * g.mute.next() * g.volume.next();
        samples[i] *= k;
        samples[i + 1] *= k;
    }
}

/// Advances the ramps by `frames` without output (silence).
pub fn skip(g: *Gain, frames: usize) void {
    g.play.advance(frames);
    g.mute.advance(frames);
    g.volume.advance(frames);
}

pub const Ramp = struct {
    value: f32,
    target: f32,
    step: f32 = 0,
    /// Frames a ramp takes, whatever its distance.
    frames: u32,

    pub fn init(value: f32, frames: u32) Ramp {
        return .{ .value = value, .target = value, .frames = frames };
    }

    pub fn setTarget(r: *Ramp, target: f32) void {
        if (target == r.target) return;
        r.target = target;
        r.step = @abs(target - r.value) / @as(f32, @floatFromInt(r.frames));
    }

    /// The value to use for this frame, then one step toward the target.
    pub fn next(r: *Ramp) f32 {
        const v = r.value;
        r.advance(1);
        return v;
    }

    pub fn advance(r: *Ramp, n: usize) void {
        if (r.value == r.target) return;
        const d = r.step * @as(f32, @floatFromInt(n));
        r.value = if (r.target > r.value) @min(r.target, r.value + d) else @max(r.target, r.value - d);
        // Land exactly despite rounding.
        if (@abs(r.target - r.value) < r.step * 0.5) r.value = r.target;
    }

    pub fn framesLeft(r: *const Ramp) usize {
        if (r.value == r.target) return 0;
        return @intFromFloat(@ceil(@abs(r.target - r.value) / r.step - 0.5));
    }
};

// ---- Tests -----------------------------------------------------------------

const testing = std.testing;

test volumeAfter {
    // Step 20: today's levels, 0, 20, … 100.
    try testing.expectEqual(100, volumeAfter(100, 20, true));
    try testing.expectEqual(80, volumeAfter(100, 20, false));
    try testing.expectEqual(0, volumeAfter(0, 20, false));
    try testing.expectEqual(20, volumeAfter(0, 20, true));
    var p: u8 = 100;
    for (0..9) |_| p = volumeAfter(p, 20, false);
    try testing.expectEqual(0, p);
    for (0..9) |_| p = volumeAfter(p, 20, true);
    try testing.expectEqual(100, p);
    // Step 30 clamps at both ends.
    try testing.expectEqual(100, volumeAfter(90, 30, true));
    try testing.expectEqual(0, volumeAfter(20, 30, false));
    p = 0;
    for ([_]u8{ 30, 60, 90, 100 }) |want| {
        p = volumeAfter(p, 30, true);
        try testing.expectEqual(want, p);
    }
    // Off the grid: one step either way, never snapped.
    try testing.expectEqual(70, volumeAfter(50, 20, true));
    try testing.expectEqual(30, volumeAfter(50, 20, false));
    try testing.expectEqual(48, volumeAfter(47, 1, true));
    // Step 100: all or nothing.
    try testing.expectEqual(100, volumeAfter(1, 100, true));
    try testing.expectEqual(0, volumeAfter(99, 100, false));
    // Above 100 counts as 100.
    try testing.expectEqual(80, volumeAfter(200, 20, false));
}

test volumeLevel {
    try testing.expectEqual(1.0, volumeLevel(100));
    try testing.expectApproxEqAbs(0.2, volumeLevel(20), 1e-6);
    try testing.expectApproxEqAbs(0.47, volumeLevel(47), 1e-6);
    try testing.expectEqual(0.0, volumeLevel(0));
    try testing.expectEqual(1.0, volumeLevel(255));
}

test "a ramp lands on its target in its duration" {
    var r: Ramp = .init(0, 240);
    r.setTarget(1);
    try testing.expectEqual(240, r.framesLeft());
    for (0..239) |_| _ = r.next();
    try testing.expect(r.value < 1);
    try testing.expectEqual(1, r.framesLeft());
    _ = r.next();
    try testing.expectEqual(1.0, r.value);
    try testing.expectEqual(0, r.framesLeft());

    // Reversing mid-way takes the full duration again from where it is.
    r.setTarget(0);
    r.advance(120);
    r.setTarget(1);
    try testing.expectEqual(240, r.framesLeft());
}

/// Runs `frames` frames of DC 1.0 through `g`, appending the left channel to
/// `out`, and returns the largest sample-to-sample step (from `prev`).
fn run(g: *Gain, frames: usize, prev: *f32, out: ?*std.ArrayList(f32)) !f32 {
    var buf: [2 * 64]f32 = undefined;
    var left = frames;
    var max_step: f32 = 0;
    while (left > 0) {
        const n: usize = @min(left, 64);
        @memset(buf[0 .. 2 * n], 1);
        g.apply(buf[0 .. 2 * n]);
        for (0..n) |i| {
            try testing.expectEqual(buf[2 * i], buf[2 * i + 1]);
            max_step = @max(max_step, @abs(buf[2 * i] - prev.*));
            prev.* = buf[2 * i];
            if (out) |o| try o.append(testing.allocator, buf[2 * i]);
        }
        left -= n;
    }
    return max_step;
}

test "fades are monotonic and click-free" {
    const rate = 48000;
    var g: Gain = .init(rate);
    var prev: f32 = 0;
    // The worst case: all three ramps moving at once.
    const bound: f32 = 1.0 / 240.0 + 1.0 / 480.0 + 1.0 / 480.0 + 1e-6;
    var trace: std.ArrayList(f32) = .empty;
    defer trace.deinit(testing.allocator);

    g.setTargets(true, false, 100);
    try testing.expect(try run(&g, 240, &prev, &trace) <= 1.0 / 240.0 + 1e-6);
    for (1..trace.items.len) |i| try testing.expect(trace.items[i] >= trace.items[i - 1]);
    _ = try run(&g, 10, &prev, null);
    try testing.expectEqual(1.0, prev);

    // Play → stop: falls monotonically to exactly 0 in 5 ms.
    trace.clearRetainingCapacity();
    g.setTargets(false, false, 100);
    try testing.expectEqual(240, g.fadeOutFrames());
    try testing.expect(try run(&g, 240, &prev, &trace) <= 1.0 / 240.0 + 1e-6);
    for (1..trace.items.len) |i| try testing.expect(trace.items[i] <= trace.items[i - 1]);
    try testing.expect(g.silent() and g.idle());
    try testing.expectEqual(null, g.fadeOutFrames());

    // Resume, mute and drop the volume at the same time, then undo it all.
    g.setTargets(true, true, 40);
    try testing.expect(try run(&g, 960, &prev, null) <= bound);
    try testing.expectEqual(0.0, prev);
    g.setTargets(true, false, 40);
    try testing.expect(try run(&g, 960, &prev, null) <= bound);
    try testing.expectApproxEqAbs(0.4, prev, 1e-6);
    g.setTargets(true, false, 100);
    try testing.expect(try run(&g, 960, &prev, null) <= bound);
    try testing.expectEqual(1.0, prev);

    // Volume 0 is silence; changes reverse mid-ramp without a jump.
    g.setTargets(true, false, 0);
    _ = try run(&g, 200, &prev, null);
    g.setTargets(true, false, 100);
    try testing.expect(try run(&g, 960, &prev, null) <= bound);
    try testing.expectEqual(1.0, prev);
    g.setTargets(true, false, 0);
    try testing.expect(try run(&g, 960, &prev, null) <= bound);
    try testing.expectEqual(0.0, prev);
}

test "skip advances the ramps like silence" {
    var a: Gain = .init(48000);
    var b: Gain = .init(48000);
    a.setTargets(true, true, 60);
    b.setTargets(true, true, 60);
    a.skip(100);
    var buf: [200]f32 = @splat(1);
    b.apply(&buf);
    try testing.expectApproxEqAbs(b.play.value, a.play.value, 1e-5);
    try testing.expectApproxEqAbs(b.mute.value, a.mute.value, 1e-5);
    try testing.expectApproxEqAbs(b.volume.value, a.volume.value, 1e-5);
}
