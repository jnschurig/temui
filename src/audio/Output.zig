//! One game's audio output: the ring between the play loop and the device
//! callback, the callback's gain, and the state the main thread sets through
//! atomics. `render` is the device callback's body.

const std = @import("std");
const Value = std.atomic.Value;

const Gain = @import("Gain.zig");
const Ring = @import("Ring.zig");

const Output = @This();

/// The ring holds at least this much audio at the device rate.
pub const ring_ms = 250;

rate: u32,
ring: Ring,
/// Callback-owned.
gain: Gain,

// Set by the main thread, read once per callback.
playing: Value(bool) = .init(false),
muted: Value(bool) = .init(false),
volume_step: Value(u8) = .init(Gain.max_volume_step),

/// Callbacks where the ring ran dry while playing.
underruns: Value(u64) = .init(0),
/// Pushes that didn't fit in the ring.
overruns: Value(u64) = .init(0),

/// `rate` is the device's sample rate.
pub fn init(gpa: std.mem.Allocator, rate: u32) error{OutOfMemory}!Output {
    std.debug.assert(rate > 0);
    return .{
        .rate = rate,
        .ring = try .init(gpa, (@as(usize, rate) * ring_ms + 999) / 1000),
        .gain = .init(rate),
    };
}

pub fn deinit(o: *Output, gpa: std.mem.Allocator) void {
    o.ring.deinit(gpa);
    o.* = undefined;
}

/// The device callback: fills all of `out` (interleaved stereo). Never
/// allocates, locks or logs.
pub fn render(o: *Output, out: []f32) void {
    std.debug.assert(out.len % 2 == 0);
    const playing = o.playing.load(.acquire);
    const muted = o.muted.load(.monotonic);
    const volume = o.volume_step.load(.monotonic);

    var dry = false;
    var i: usize = 0;
    while (i < out.len) {
        // A pending cut holds the target at silent until the fade-out ends,
        // then skips the stale frames.
        var cut = o.ring.cutPending();
        if (cut and o.gain.silent()) {
            o.ring.applyCut();
            cut = false;
        }
        o.gain.setTargets(playing and !cut, muted, volume);

        const rest = out[i..];
        if (o.gain.idle()) {
            // Not reading the ring keeps a refill for when play resumes.
            @memset(rest, 0);
            o.gain.skip(rest.len / 2);
            break;
        }
        // Stop at the end of a fade-out, to apply a cut there.
        const fade = o.gain.fadeOutFrames();
        const n = @min(rest.len / 2, fade orelse rest.len / 2);
        const chunk = rest[0 .. 2 * n];
        const got = o.ring.read(chunk);
        if (got < n) {
            @memset(chunk[2 * got ..], 0);
            // A fade-out tail that runs out isn't an underrun.
            if (fade == null) dry = true;
        }
        o.gain.apply(chunk);
        i += chunk.len;
    }
    if (dry) _ = o.underruns.fetchAdd(1, .monotonic);
}

// ---- Tests -----------------------------------------------------------------

const testing = std.testing;
const rate_48k = 48000;

/// Writes `n` frames of DC `level` (left) and `-level` (right).
fn push(o: *Output, n: usize, level: f32) !void {
    var buf: [2 * 512]f32 = undefined;
    var left = n;
    while (left > 0) {
        const k: usize = @min(left, 512);
        for (0..k) |i| {
            buf[2 * i] = level;
            buf[2 * i + 1] = -level;
        }
        try testing.expectEqual(k, o.ring.write(buf[0 .. 2 * k]));
        left -= k;
    }
}

/// Renders `frames` frames in 10 ms callbacks and returns the left channel.
fn renderFor(o: *Output, frames: usize) ![]f32 {
    const out = try testing.allocator.alloc(f32, frames);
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
    var o: Output = try .init(testing.allocator, rate_48k);
    defer o.deinit(testing.allocator);
    try push(&o, 4800, 0.5);
    const out = try renderFor(&o, 4800);
    defer testing.allocator.free(out);
    try expectAll(out, 0);
    try testing.expectEqual(4800, o.ring.fill());
    try testing.expectEqual(0, o.underruns.load(.monotonic));
}

test "play fades in, plays, and counts an underrun when the ring runs dry" {
    var o: Output = try .init(testing.allocator, rate_48k);
    defer o.deinit(testing.allocator);
    try push(&o, 960, 0.5);
    o.playing.store(true, .release);
    const out = try renderFor(&o, 960);
    defer testing.allocator.free(out);
    try testing.expectEqual(0.0, out[0]);
    for (1..240) |i| try testing.expect(out[i] > out[i - 1]);
    try expectAll(out[240..], 0.5);
    try testing.expectEqual(0, o.underruns.load(.monotonic));

    try push(&o, 100, 0.5);
    const dry = try renderFor(&o, 480);
    defer testing.allocator.free(dry);
    try expectAll(dry[0..100], 0.5);
    try expectAll(dry[100..], 0); // silence, not a repeated buffer
    try testing.expectEqual(1, o.underruns.load(.monotonic));
}

test "stop fades out over the stale frames, then skips them" {
    var o: Output = try .init(testing.allocator, rate_48k);
    defer o.deinit(testing.allocator);
    try push(&o, 4800, 0.5);
    o.playing.store(true, .release);
    const a = try renderFor(&o, 480);
    defer testing.allocator.free(a);

    o.playing.store(false, .release);
    o.ring.cut();
    const b = try renderFor(&o, 960);
    defer testing.allocator.free(b);
    try testing.expectEqual(0.5, b[0]);
    for (1..240) |i| try testing.expect(b[i] < b[i - 1]);
    try expectAll(b[240..], 0);
    try testing.expectEqual(0, o.ring.fill());
    try testing.expect(!o.ring.cutPending());
    try testing.expectEqual(0, o.underruns.load(.monotonic));
}

test "a fade-out tail that runs dry isn't an underrun" {
    var o: Output = try .init(testing.allocator, rate_48k);
    defer o.deinit(testing.allocator);
    try push(&o, 600, 0.5);
    o.playing.store(true, .release);
    const a = try renderFor(&o, 500);
    defer testing.allocator.free(a);
    o.playing.store(false, .release);
    o.ring.cut();
    const b = try renderFor(&o, 480); // 100 frames left for a 240-frame fade
    defer testing.allocator.free(b);
    try expectAll(b[100..], 0);
    try testing.expectEqual(0, o.underruns.load(.monotonic));
    try testing.expect(o.gain.idle());
}

test "re-entry during the fade-out: no stale frame plays, the refill is kept" {
    var o: Output = try .init(testing.allocator, rate_48k);
    defer o.deinit(testing.allocator);
    try push(&o, 4800, 0.5); // stale after the cut
    o.playing.store(true, .release);
    const a = try renderFor(&o, 480);
    defer testing.allocator.free(a);

    // Stop, and mid-fade the play loop refills and resumes.
    o.playing.store(false, .release);
    o.ring.cut();
    const b = try renderFor(&o, 100);
    defer testing.allocator.free(b);
    try push(&o, 3072, 0.25); // the refill
    try testing.expectEqual(3072, o.ring.producerFill());
    o.playing.store(true, .release);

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
    try testing.expectEqual(140, o.ring.producerFill());
    try testing.expectEqual(0, o.underruns.load(.monotonic));
}

test "mute and volume change the gain, not how fast the ring drains" {
    var o: Output = try .init(testing.allocator, rate_48k);
    defer o.deinit(testing.allocator);
    try push(&o, 9600, 1);
    // Muted while paused (the device runs on), then resumed: never audible.
    o.muted.store(true, .monotonic);
    const idle = try renderFor(&o, 480);
    defer testing.allocator.free(idle);
    o.playing.store(true, .release);
    const a = try renderFor(&o, 4800);
    defer testing.allocator.free(a);
    try expectAll(a, 0);
    try testing.expectEqual(4800, o.ring.fill());

    // Volume to 0 while muted, then unmuted: still silent.
    o.volume_step.store(0, .monotonic);
    const a2 = try renderFor(&o, 480);
    defer testing.allocator.free(a2);
    try expectAll(a2, 0);
    o.muted.store(false, .monotonic);
    const b = try renderFor(&o, 1920);
    defer testing.allocator.free(b);
    try testing.expectEqual(2400, o.ring.fill());
    try expectAll(b, 0);

    o.volume_step.store(3, .monotonic);
    const c = try renderFor(&o, 2400);
    defer testing.allocator.free(c);
    try testing.expectApproxEqAbs(0.6, c[c.len - 1], 1e-6);
    try testing.expectEqual(0, o.ring.fill());
    try testing.expectEqual(0, o.underruns.load(.monotonic));
}
