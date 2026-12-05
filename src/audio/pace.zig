//! Audio pacing (D8): at 1×, with a device playing, a frame runs whenever
//! less than `target_ms` of audio is buffered. Pure arithmetic over the
//! buffer's fill (`Output.fillFrames`, measured from the cut point), so the
//! device's clock sets the pace and nothing drifts against it.

const std = @import("std");

/// Buffered audio the play loop keeps ahead of the device.
pub const target_ms = 64;

/// Never wake sooner than this when waiting for the buffer to drain: the
/// device drains it a period at a time, so an estimate that has passed means
/// the next callback hasn't come yet.
pub const min_wait_ns: i96 = std.time.ns_per_ms;

/// `target_ms` in frames at `rate` Hz.
pub fn target(rate: u32) usize {
    return (@as(usize, rate) * target_ms + 999) / 1000;
}

/// Whether a frame should run now.
pub fn due(fill: usize, tgt: usize) bool {
    return fill < tgt;
}

/// When the fill will have dropped below `tgt`, draining at `rate` Hz: at
/// least `min_wait_ns` after `now`.
pub fn deadline(now: i96, fill: usize, tgt: usize, rate: u32) i96 {
    std.debug.assert(rate > 0);
    if (fill < tgt) return now + min_wait_ns;
    const frames: u64 = fill - tgt + 1;
    const ns: i96 = @intCast((frames * std.time.ns_per_s + rate - 1) / rate);
    return now + @max(ns, min_wait_ns);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const ms = std.time.ns_per_ms;

test "target is 64 ms of frames" {
    try testing.expectEqual(3072, target(48000));
    try testing.expectEqual(2823, target(44100)); // 2822.4, rounded up
}

test "due below the target only" {
    try testing.expect(due(0, 3072));
    try testing.expect(due(3071, 3072));
    try testing.expect(!due(3072, 3072));
    try testing.expect(!due(5000, 3072));
}

test "deadline: when the fill drops below the target, at least 1 ms ahead" {
    // 480 frames above the target at 48 kHz: 481 frames to drain, ~10.02 ms.
    try testing.expectEqual(1000 + 10_020_834, deadline(1000, 3072 + 480, 3072, 48000));
    // Just at the target: one frame (21 µs) would do, but 1 ms is the floor.
    try testing.expectEqual(1000 + ms, deadline(1000, 3072, 3072, 48000));
    // Below it (a refill cut short by the budget): soon.
    try testing.expectEqual(1000 + ms, deadline(1000, 100, 3072, 48000));
}
