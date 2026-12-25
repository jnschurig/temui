const std = @import("std");

const log = std.log.scoped(.audio);

extern fn temui_ma_version() callconv(.c) [*:0]const u8;
extern fn temui_ma_result_description(result: c_int) callconv(.c) [*:0]const u8;

pub fn version() []const u8 {
    return std.mem.span(temui_ma_version());
}

pub const Failure = struct {
    code: c_int,

    pub const invalid_args: c_int = -2;
    pub const no_backend: c_int = -203;
    pub const no_device: c_int = -204;

    pub fn description(f: Failure) []const u8 {
        return std.mem.span(temui_ma_result_description(f.code));
    }
};

pub const RealtimeDataFn = *const fn (user: ?*anyopaque, out: [*]f32, frames: u32) callconv(.c) void;
pub const EventFn = *const fn (user: ?*anyopaque, event: Event) callconv(.c) void;

pub const Event = enum(c_int) {
    stopped = 0,
    rerouted = 1,
    interruption_began = 2,
    interruption_ended = 3,
    _,
};

const LogFn = *const fn (user: ?*anyopaque, level: c_int, msg: [*:0]const u8) callconv(.c) void;

const CConfig = extern struct {
    on_data: RealtimeDataFn,
    on_event: EventFn,
    on_log: LogFn,
    user: ?*anyopaque,
    period_ms: u32,
};

pub const Info = extern struct {
    backend_z: [32]u8,
    device_z: [256]u8,
    sample_rate: u32,
    period_frames: u32,
    periods: u32,

    pub fn backend(i: *const Info) []const u8 {
        return std.mem.sliceTo(&i.backend_z, 0);
    }

    pub fn device(i: *const Info) []const u8 {
        return std.mem.sliceTo(&i.device_z, 0);
    }

    pub fn bufferFrames(i: *const Info) u64 {
        const periods = if (std.mem.eql(u8, i.backend(), "Core Audio")) 1 else @max(i.periods, 1);
        return @as(u64, i.period_frames) * periods;
    }
};

const Handle = opaque {};

extern fn temui_audio_open(config: *const CConfig, info: *Info, out: *?*Handle) callconv(.c) c_int;
extern fn temui_audio_start(h: *Handle) callconv(.c) c_int;
extern fn temui_audio_close(h: *Handle) callconv(.c) void;

pub const Device = struct {
    handle: *Handle,
    info: Info,

    pub const Config = struct {
        on_data: RealtimeDataFn,
        on_event: EventFn,
        user: ?*anyopaque,
        period_ms: u32,
    };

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

    pub fn start(d: *Device, failure: *Failure) error{AudioDevice}!void {
        const r = temui_audio_start(d.handle);
        if (r != 0) {
            failure.* = .{ .code = r };
            return error.AudioDevice;
        }
    }

    pub fn close(d: *Device) void {
        temui_audio_close(d.handle);
        d.* = undefined;
    }
};

fn onLog(_: ?*anyopaque, level: c_int, msg: [*:0]const u8) callconv(.c) void {
    const text = std.mem.trimEnd(u8, std.mem.span(msg), "\r\n");
    switch (level) {
        1 => log.err("miniaudio: {s}", .{text}),
        else => log.warn("miniaudio: {s}", .{text}),
    }
}

const CResampler = opaque {};

extern fn temui_resampler_init(rate_in: u32, rate_out: u32, result: *c_int) callconv(.c) ?*CResampler;
extern fn temui_resampler_process(r: *CResampler, in: [*]const f32, in_frames: *u64, out: [*]f32, out_frames: *u64) callconv(.c) c_int;
extern fn temui_resampler_set_rate_in(r: *CResampler, rate_in: u32) callconv(.c) void;
extern fn temui_resampler_uninit(r: *CResampler) callconv(.c) void;

pub const Resampler = struct {
    r: *CResampler,
    rate_in: u32,

    const scale = 1000;

    pub fn init(rate_in: f64, rate_out: u32, failure: *Failure) error{Resampler}!Resampler {
        std.debug.assert(std.math.isFinite(rate_in) and rate_in > 0 and rate_out > 0);
        const in_scaled = @round(rate_in * scale);
        const max: f64 = std.math.maxInt(u32);
        const in: u32, const out: u32 = if (in_scaled <= max and @as(u64, rate_out) * scale <= max)
            .{ @intFromFloat(in_scaled), rate_out * scale }
        else
            .{ @intFromFloat(@min(@round(rate_in), max)), rate_out };
        var r: c_int = 0;
        const c = temui_resampler_init(in, out, &r) orelse {
            failure.* = .{ .code = r };
            return error.Resampler;
        };
        return .{ .r = c, .rate_in = in };
    }

    pub fn setCorrection(rs: *Resampler, factor: f64) void {
        std.debug.assert(factor > 0.5 and factor < 2);
        const in = @round(@as(f64, @floatFromInt(rs.rate_in)) * factor);
        temui_resampler_set_rate_in(rs.r, @intFromFloat(@min(in, std.math.maxInt(u32))));
    }

    pub fn deinit(rs: *Resampler) void {
        temui_resampler_uninit(rs.r);
        rs.* = undefined;
    }

    pub const Processed = struct { in: usize, out: usize };

    pub fn process(rs: *Resampler, in: []const f32, out: []f32) Processed {
        var in_frames: u64 = in.len / 2;
        var out_frames: u64 = out.len / 2;
        const r = temui_resampler_process(rs.r, in.ptr, &in_frames, out.ptr, &out_frames);
        std.debug.assert(r == 0);
        return .{ .in = @intCast(in_frames), .out = @intCast(out_frames) };
    }
};

test version {
    try std.testing.expectEqualStrings("0.11.26", version());
}

test "Failure.description" {
    for ([_]struct { c_int, []const u8 }{
        .{ Failure.invalid_args, "Invalid argument" },
        .{ Failure.no_backend, "No backend" },
        .{ Failure.no_device, "No device" },
    }) |case| {
        const code, const description = case;
        try std.testing.expectEqualStrings(description, (Failure{ .code = code }).description());
    }
}

const test_tone = @import("test_tone.zig");
const spec = @import("testcore_spec");

fn expectResampled(rate_in: f64, rate_out: u32) !void {
    const gpa = std.testing.allocator;
    const in_frames: usize = @intFromFloat(@floor(rate_in));
    const in = try gpa.alloc(f32, in_frames * 2);
    defer gpa.free(in);
    var phase: u32 = 0;
    test_tone.fill(f32, in, &phase, rate_in, .same);
    const out = try gpa.alloc(f32, (rate_out + 16) * 2);
    defer gpa.free(out);

    var failure: Failure = undefined;
    var rs = try Resampler.init(rate_in, rate_out, &failure);
    defer rs.deinit();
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
    const hz = test_tone.measureHz(out[0 .. 2 * out_pos], 2, @floatFromInt(rate_out), rate_out / 100);
    if (@abs(hz - 440.0) > 0.5) {
        std.debug.print("{d} → {d}: {d:.3} Hz\n", .{ rate_in, rate_out, hz });
        return error.TestUnexpectedResult;
    }
}

test "Resampler: a correction changes the length by that much, without a step in the sound" {
    const gpa = std.testing.allocator;
    for ([_]struct { f64, u32 }{ .{ 48000, 48000 }, .{ 32040.5, 48000 }, .{ 48000, 44100 } }) |rates| {
        const rate_in, const rate_out = rates;
        const piece = 480;
        const pieces = 100;
        const in = try gpa.alloc(f32, 2 * piece);
        defer gpa.free(in);
        const out = try gpa.alloc(f32, 2 * 2 * piece * pieces);
        defer gpa.free(out);
        var failure: Failure = undefined;
        var rs = try Resampler.init(rate_in, rate_out, &failure);
        defer rs.deinit();
        var phase: u32 = 0;
        var n: usize = 0;
        var want: f64 = 0;
        for (0..pieces) |k| {
            const factor: f64 = if (k % 2 == 0) 1.005 else 0.998;
            rs.setCorrection(factor);
            test_tone.fill(f32, in, &phase, rate_in, .same);
            const p = rs.process(in, out[2 * n ..]);
            try std.testing.expectEqual(piece, p.in);
            n += p.out;
            want += piece * @as(f64, @floatFromInt(rate_out)) / (rate_in * factor);
        }
        try std.testing.expectApproxEqAbs(want, @as(f64, @floatFromInt(n)), 2);
        var max_step: f32 = 0;
        for (rate_out / 100..n) |i| max_step = @max(max_step, @abs(out[2 * i] - out[2 * (i - 1)]));
        const level: f32 = @as(f32, spec.tone_amplitude) / 32768;
        const steepest = level * 2 * std.math.pi * spec.tone_hz / @as(f32, @floatFromInt(rate_out));
        try std.testing.expect(max_step < 2 * steepest);
    }
}

test "Resampler: the test core's tone keeps its length and pitch" {
    try expectResampled(48000, 44100);
    try expectResampled(32040.5, 48000);
}
