//! Bindings to `ma_shim.c`, the narrow C ABI over miniaudio (vendor/miniaudio).
//! The shim is declared here with `extern fn` rather than translating the
//! ~97k-line header.

const std = @import("std");

const log = std.log.scoped(.audio);

extern fn temui_ma_version() callconv(.c) [*:0]const u8;
extern fn temui_ma_result_description(result: c_int) callconv(.c) [*:0]const u8;

/// miniaudio's version, e.g. "0.11.26".
pub fn version() []const u8 {
    return std.mem.span(temui_ma_version());
}

/// A miniaudio result code other than success.
pub const Failure = struct {
    code: c_int,

    pub fn description(f: Failure) []const u8 {
        return std.mem.span(temui_ma_result_description(f.code));
    }
};

// ---- Playback device -------------------------------------------------------

/// Fills all `frames` interleaved stereo frames of `out`. Runs on the device's
/// real-time thread: it must not allocate, lock or log.
pub const DataFn = *const fn (user: ?*anyopaque, out: [*]f32, frames: u32) callconv(.c) void;
/// Runs on a miniaudio or backend thread.
pub const EventFn = *const fn (user: ?*anyopaque, event: Event) callconv(.c) void;

pub const Event = enum(c_int) {
    /// The device stopped: asked for (`stop`, `close`) or not (unplugged,
    /// backend error). Not sent when the device is rerouted.
    stopped = 0,
    /// The backend moved the stream to another device (e.g. a new default).
    rerouted = 1,
    interruption_began = 2,
    interruption_ended = 3,
    _,
};

const LogFn = *const fn (user: ?*anyopaque, level: c_int, msg: [*:0]const u8) callconv(.c) void;

const CConfig = extern struct {
    on_data: DataFn,
    on_event: EventFn,
    on_log: LogFn,
    user: ?*anyopaque,
    period_ms: u32,
};

/// What the backend granted.
pub const Info = extern struct {
    backend_z: [32]u8,
    device_z: [256]u8,
    sample_rate: u32,
    /// Frames per period at `sample_rate`; may exceed the period asked for.
    period_frames: u32,
    periods: u32,

    pub fn backend(i: *const Info) []const u8 {
        return std.mem.sliceTo(&i.backend_z, 0);
    }

    pub fn device(i: *const Info) []const u8 {
        return std.mem.sliceTo(&i.device_z, 0);
    }
};

const Handle = opaque {};

extern fn temui_audio_open(config: *const CConfig, info: *Info, out: *?*Handle) callconv(.c) c_int;
extern fn temui_audio_start(h: *Handle) callconv(.c) c_int;
extern fn temui_audio_stop(h: *Handle) callconv(.c) c_int;
extern fn temui_audio_close(h: *Handle) callconv(.c) void;

/// The system's default playback device: interleaved stereo `f32` at its
/// native rate. miniaudio's warnings and errors go to the `audio` log scope.
pub const Device = struct {
    handle: *Handle,
    info: Info,

    pub const Config = struct {
        on_data: DataFn,
        on_event: EventFn,
        user: ?*anyopaque,
        /// A hint; backends may grant more (see `Info.period_frames`).
        period_ms: u32 = 10,
    };

    /// Opens the device, stopped. On failure `failure` holds the reason.
    pub fn open(config: Config, failure: *Failure) error{AudioDevice}!Device {
        const c: CConfig = .{
            .on_data = config.on_data,
            .on_event = config.on_event,
            .on_log = onLog,
            .user = config.user,
            .period_ms = config.period_ms,
        };
        var info: Info = undefined;
        var handle: ?*Handle = null;
        const r = temui_audio_open(&c, &info, &handle);
        if (r != 0) {
            failure.* = .{ .code = r };
            return error.AudioDevice;
        }
        return .{ .handle = handle.?, .info = info };
    }

    /// Starts the callbacks. On failure `failure` holds the reason.
    pub fn start(d: *Device, failure: *Failure) error{AudioDevice}!void {
        const r = temui_audio_start(d.handle);
        if (r != 0) {
            failure.* = .{ .code = r };
            return error.AudioDevice;
        }
    }

    pub fn stop(d: *Device) error{AudioDevice}!void {
        try check(temui_audio_stop(d.handle));
    }

    /// Stops the device if it's running and frees it.
    pub fn close(d: *Device) void {
        temui_audio_close(d.handle);
        d.* = undefined;
    }

    fn check(r: c_int) error{AudioDevice}!void {
        if (r != 0) {
            log.err("device: {s}", .{(Failure{ .code = r }).description()});
            return error.AudioDevice;
        }
    }
};

fn onLog(_: ?*anyopaque, level: c_int, msg: [*:0]const u8) callconv(.c) void {
    const text = std.mem.trimEnd(u8, std.mem.span(msg), "\r\n");
    switch (level) {
        1 => log.err("miniaudio: {s}", .{text}),
        else => log.warn("miniaudio: {s}", .{text}),
    }
}

// ---- Resampler -------------------------------------------------------------

const CResampler = opaque {};

extern fn temui_resampler_init(rate_in: u32, rate_out: u32, result: *c_int) callconv(.c) ?*CResampler;
extern fn temui_resampler_process(r: *CResampler, in: [*]const f32, in_frames: *u64, out: [*]f32, out_frames: *u64) callconv(.c) c_int;
extern fn temui_resampler_expected_output(r: *const CResampler, in_frames: u64) callconv(.c) u64;
extern fn temui_resampler_uninit(r: *CResampler) callconv(.c) void;

/// miniaudio's linear resampler with its low-pass filter, interleaved stereo
/// `f32`.
pub const Resampler = struct {
    r: *CResampler,

    /// Fractional input rates (SNES: 32040.5 Hz) are kept to 1/1000 Hz.
    const scale = 1000;

    /// `rate_in` is the core's rate (finite, > 0), `rate_out` the device's.
    pub fn init(rate_in: f64, rate_out: u32, failure: *Failure) error{Resampler}!Resampler {
        std.debug.assert(std.math.isFinite(rate_in) and rate_in > 0 and rate_out > 0);
        const in_scaled = @round(rate_in * scale);
        const max: f64 = std.math.maxInt(u32);
        // Too fast to scale (MHz rates no core uses): drop the fraction.
        const in: u32, const out: u32 = if (in_scaled <= max and @as(u64, rate_out) * scale <= max)
            .{ @intFromFloat(in_scaled), rate_out * scale }
        else
            .{ @intFromFloat(@min(@round(rate_in), max)), rate_out };
        var r: c_int = 0;
        const c = temui_resampler_init(in, out, &r) orelse {
            failure.* = .{ .code = r };
            return error.Resampler;
        };
        return .{ .r = c };
    }

    pub fn deinit(rs: *Resampler) void {
        temui_resampler_uninit(rs.r);
        rs.* = undefined;
    }

    pub const Processed = struct { in: usize, out: usize };

    /// Resamples interleaved stereo frames from `in` into `out` until either
    /// runs out. Returns the frames consumed and written.
    pub fn process(rs: *Resampler, in: []const f32, out: []f32) Processed {
        var in_frames: u64 = in.len / 2;
        var out_frames: u64 = out.len / 2;
        // Only fails on invalid arguments, which the slices rule out.
        const r = temui_resampler_process(rs.r, in.ptr, &in_frames, out.ptr, &out_frames);
        std.debug.assert(r == 0);
        return .{ .in = @intCast(in_frames), .out = @intCast(out_frames) };
    }

    /// Output frames that `in_frames` more input frames will produce.
    pub fn expectedOutput(rs: *const Resampler, in_frames: usize) usize {
        return @intCast(temui_resampler_expected_output(rs.r, in_frames));
    }
};

// ---- Tests -----------------------------------------------------------------

test version {
    try std.testing.expectEqualStrings("0.11.26", version());
}

test "Failure.description" {
    // MA_INVALID_ARGS
    try std.testing.expectEqualStrings("Invalid argument", (Failure{ .code = -2 }).description());
}

/// The test core's tone (testcore/main.zig): a 440 Hz sine from a 256-entry
/// table, amplitude 8192, as stereo `f32` at `rate`.
fn tone(gpa: std.mem.Allocator, rate: f64, frames: usize) ![]f32 {
    const step: u32 = @intFromFloat(@round(440.0 * 4294967296.0 / rate));
    var phase: u32 = 0;
    const out = try gpa.alloc(f32, frames * 2);
    for (0..frames) |i| {
        const x = @as(f64, @floatFromInt(phase >> 24)) * 2.0 * std.math.pi / 256.0;
        const s: f32 = @floatCast(@round(@sin(x) * 8192.0) / 32768.0);
        out[2 * i] = s;
        out[2 * i + 1] = s;
        phase +%= step;
    }
    return out;
}

/// The tone's frequency from rising zero crossings of the left channel,
/// interpolated between samples, skipping the first 10 ms (filter warm-up).
fn measureHz(samples: []const f32, rate: f64) f64 {
    const frames = samples.len / 2;
    const skip: usize = @intFromFloat(rate / 100.0);
    var first: ?f64 = null;
    var last: f64 = 0;
    var n: usize = 0;
    for (skip + 1..frames) |i| {
        const a = samples[2 * (i - 1)];
        const b = samples[2 * i];
        if (a < 0 and b >= 0) {
            const t = @as(f64, @floatFromInt(i - 1)) + a / (a - b);
            if (first == null) first = t;
            last = t;
            n += 1;
        }
    }
    return @as(f64, @floatFromInt(n - 1)) * rate / (last - first.?);
}

fn expectResampled(rate_in: f64, rate_out: u32) !void {
    const gpa = std.testing.allocator;
    const in_frames: usize = @intFromFloat(@floor(rate_in)); // 1 s
    const in = try tone(gpa, rate_in, in_frames);
    defer gpa.free(in);
    const out = try gpa.alloc(f32, (rate_out + 16) * 2);
    defer gpa.free(out);

    var failure: Failure = undefined;
    var rs = try Resampler.init(rate_in, rate_out, &failure);
    defer rs.deinit();
    // In 10 ms pieces, as the play loop pushes a frame's worth at a time.
    var in_pos: usize = 0;
    var out_pos: usize = 0;
    const piece: usize = @intFromFloat(rate_in / 100.0);
    while (in_pos < in_frames) {
        const end = @min(in_frames, in_pos + piece);
        const p = rs.process(in[2 * in_pos .. 2 * end], out[2 * out_pos ..]);
        try std.testing.expectEqual(end - in_pos, p.in);
        in_pos = end;
        out_pos += p.out;
    }

    const want = @as(f64, @floatFromInt(in_frames)) * @as(f64, @floatFromInt(rate_out)) / rate_in;
    if (@abs(@as(f64, @floatFromInt(out_pos)) - want) > 1.0) {
        std.debug.print("{d} → {d}: {d} frames out, want {d:.2}\n", .{ rate_in, rate_out, out_pos, want });
        return error.TestUnexpectedResult;
    }
    const hz = measureHz(out[0 .. 2 * out_pos], @floatFromInt(rate_out));
    if (@abs(hz - 440.0) > 0.5) {
        std.debug.print("{d} → {d}: {d:.3} Hz\n", .{ rate_in, rate_out, hz });
        return error.TestUnexpectedResult;
    }
}

test "Resampler: the test core's tone keeps its length and pitch" {
    // The test core on a 44.1 kHz device, and a SNES core on a 48 kHz one.
    try expectResampled(48000, 44100);
    try expectResampled(32040.5, 48000);
}

test "Resampler: the tone's own measurement" {
    const gpa = std.testing.allocator;
    const t = try tone(gpa, 48000, 48000);
    defer gpa.free(t);
    try std.testing.expectApproxEqAbs(440.0, measureHz(t, 48000), 0.5);
}
