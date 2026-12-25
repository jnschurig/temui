const std = @import("std");

pub const default_buffer_ms = 64;
pub const default_period_ms = 10;

const min_wait_ns: i96 = std.time.ns_per_ms;

pub fn target(rate: u32, buffer_ms: u32) usize {
    return (@as(usize, rate) * buffer_ms + 999) / 1000;
}

pub fn due(fill: usize, tgt: usize) bool {
    return fill < tgt;
}

pub fn deadline(now: i96, fill: usize, tgt: usize, rate: u32) i96 {
    std.debug.assert(rate > 0);
    if (fill < tgt) return now + min_wait_ns;
    const frames: u64 = fill - tgt + 1;
    const ns: i96 = @intCast((frames * std.time.ns_per_s + rate - 1) / rate);
    return now + @max(ns, min_wait_ns);
}

const testing = std.testing;
const ms = std.time.ns_per_ms;

test "target is the buffer in frames" {
    try testing.expectEqual(3072, target(48000, 64));
    try testing.expectEqual(2823, target(44100, 64));
    try testing.expectEqual(48, target(48000, 1));
}

test "due below the target only" {
    try testing.expect(due(0, 3072));
    try testing.expect(due(3071, 3072));
    try testing.expect(!due(3072, 3072));
    try testing.expect(!due(5000, 3072));
}

test "deadline: when the fill drops below the target, at least 1 ms ahead" {
    try testing.expectEqual(1000 + 10_020_834, deadline(1000, 3072 + 480, 3072, 48000));
    try testing.expectEqual(1000 + ms, deadline(1000, 3072, 3072, 48000));
    try testing.expectEqual(1000 + ms, deadline(1000, 100, 3072, 48000));
}
