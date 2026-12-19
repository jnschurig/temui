//! Test-only: the test core's tone (`testcore/main.zig`), made here as
//! samples, and a pitch measurement for it. The audio tests use both; they
//! only compute samples, never play them.

const std = @import("std");
const spec = @import("testcore_spec");

/// What the right channel holds.
pub const Right = enum { same, inverted };

/// Fills `out`, interleaved stereo `i16` or `f32` (full scale ±1), with the
/// tone at `rate`, continuing from `phase`.
pub fn fill(comptime T: type, out: []T, phase: *u32, rate: f64, right: Right) void {
    const step: u32 = @intFromFloat(@round(spec.tone_hz * 4294967296.0 / rate));
    var i: usize = 0;
    while (i < out.len) : (i += 2) {
        const x = @as(f64, @floatFromInt(phase.* >> 24)) * 2.0 * std.math.pi / spec.tone_table_len;
        const level = @round(@sin(x) * spec.tone_amplitude);
        const s: T = switch (T) {
            i16 => @intFromFloat(level),
            f32 => @floatCast(level / 32768.0),
            else => @compileError("i16 or f32 samples"),
        };
        out[i] = s;
        out[i + 1] = switch (right) {
            .same => s,
            .inverted => -s,
        };
        phase.* +%= step;
    }
}

/// The tone's frequency from rising zero crossings, interpolated between
/// samples. `samples` holds a frame every `stride` values (the first is the
/// one measured); the first `skip` frames are left out (a fade or a filter's
/// warm-up).
pub fn measureHz(samples: []const f32, stride: usize, rate: f64, skip: usize) f64 {
    const frames = samples.len / stride;
    var first: ?f64 = null;
    var last: f64 = 0;
    var n: usize = 0;
    for (skip + 1..frames) |i| {
        const a = samples[stride * (i - 1)];
        const b = samples[stride * i];
        if (a < 0 and b >= 0) {
            const t = @as(f64, @floatFromInt(i - 1)) + a / (a - b);
            if (first == null) first = t;
            last = t;
            n += 1;
        }
    }
    return @as(f64, @floatFromInt(n - 1)) * rate / (last - first.?);
}

test "the tone measures at its pitch" {
    const gpa = std.testing.allocator;
    const t = try gpa.alloc(f32, 2 * 48000);
    defer gpa.free(t);
    var phase: u32 = 0;
    fill(f32, t, &phase, 48000, .same);
    try std.testing.expectApproxEqAbs(spec.tone_hz, measureHz(t, 2, 48000, 0), 0.5);
}
