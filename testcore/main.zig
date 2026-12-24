//! temui's test core (D14): a tiny, deterministic libretro core used by every
//! test that needs a core, so CI never downloads one. MIT, like temui.
//! The sizes, option keys and SRAM layout below are declared in `spec.zig`,
//! which tests import as `testcore_spec`.
//!
//! - Video: 256×224 at 60 fps in the pixel format chosen by the core option
//!   `temui_test_pixel_format` (xrgb8888 | rgb565 | 0rgb1555). Integer math
//!   only, so frames are byte-identical on every target.
//! - Audio: a 440 Hz sine, 48 kHz stereo, 800 frames per video frame. With
//!   the core option `temui_test_tone=off` (default on) the samples are
//!   zero: the same rate and count, but inaudible, for tests that open a
//!   real audio device.
//! - Input: reads RetroPad ports 0 and 1; one indicator box per button of
//!   port 0. When a port's buttons change it logs "temui test core: port N
//!   buttons 0xMMMM" at debug level, so tests can wait for a press.
//! - SRAM: 8 KiB; the frame counter (u32 LE) at 0, the input bitmasks (u16
//!   LE) of port 0 at 4 and port 1 at 6. On the first frame after a load the
//!   counter carries on from SRAM's (as a game reads its save), so a test can
//!   see SRAM persist; with zeroed SRAM nothing changes. With the core option
//!   `temui_test_sram=off` (default on) the core has no SRAM (size 0).
//! - System RAM: 2 KiB, zero at load, which only the frontend writes. Byte 0
//!   is XORed into one otherwise black pixel row (`spec.ram_row`), so a write
//!   shows in the next frame.
//! - Save states: `retro_serialize` holds the frame counter, seed, tone phase,
//!   SRAM and system RAM. With the core option `temui_test_serialize=off` (default on)
//!   `retro_serialize_size` is 0 and serializing and unserializing fail, as
//!   in a core without save states.
//! - Stdout: with the core option `temui_test_stdout_marker=on` (default off),
//!   prints `spec.stdout_marker` with C stdio on load, as real cores do (D13). Off
//!   by default: in-process tests share the test runner's stdout, its IPC.
//! - Hang: with the core option `temui_test_hang_after=<frames>` (default 0,
//!   off), `retro_run` sleeps forever once that many frames have run, so the
//!   watchdog can be tested against a stuck core. It logs "temui test core:
//!   hanging after N frames" first.
//! - Stall: with the core option `temui_test_stall_after=<frames>` (default 0,
//!   off), the `retro_run` after that many frames takes half a second, once,
//!   so a test can act while the frontend is inside a frame. It logs "temui
//!   test core: stalling after N frames" first.
//! - Content: required; its CRC32 selects the colour-bar rotation and is shown
//!   as a 32-bit strip.
//!
//! All game state is reset in `retro_init` and `retro_load_game`, never by
//! static initialisers: `dlclose` may not unload the library (macOS), and
//! tests load the core several times in one process.

const std = @import("std");
const c = @import("libretro");
const spec = @import("spec.zig");

const width = spec.width;
const height = spec.height;
const sample_rate = spec.sample_rate;
const audio_frames = spec.audio_frames;
const sram_size = spec.sram_size;
const ram_size = spec.ram_size;
const pixel_format_key = spec.pixel_format_key;
const marker_key = spec.marker_key;
const hang_key = spec.hang_key;
const stall_key = spec.stall_key;
const tone_key = spec.tone_key;
const sram_key = spec.sram_key;
const serialize_key = spec.serialize_key;

extern "c" fn puts(s: [*:0]const u8) c_int;
extern "c" fn usleep(us: c_uint) c_int;
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

fn sleepMs(ms: u32) void {
    if (@import("builtin").os.tag == .windows) Sleep(ms) else _ = usleep(ms * 1000);
}

fn sleepForever() noreturn {
    while (true) sleepMs(100);
}

/// Phase step per sample in 2^32 units per cycle.
const phase_step: u32 = @intCast((@as(u64, spec.tone_hz) << 32) / sample_rate);
const sine_table: [spec.tone_table_len]i16 = blk: {
    var t: [spec.tone_table_len]i16 = undefined;
    for (&t, 0..) |*s, i| {
        const x = @as(f64, @floatFromInt(i)) * 2.0 * std.math.pi / spec.tone_table_len;
        s.* = @intFromFloat(@round(@sin(x) * spec.tone_amplitude));
    }
    break :blk t;
};

const Format = enum { xrgb8888, rgb565, rgb1555 };

// Layout (rows).
const bars_end = 160;
const seed_strip = .{ spec.content_crc_row, spec.content_crc_row + 16 };
const gradient = .{ 176, 192 };
const boxes = .{ 200, 216 };

/// Callbacks are set by the host through `retro_set_*` before they're used, on
/// every load, so they live outside `Game`.
var cb: struct {
    env: c.retro_environment_t = null,
    video: c.retro_video_refresh_t = null,
    audio_sample: c.retro_audio_sample_t = null,
    audio_batch: c.retro_audio_sample_batch_t = null,
    input_poll: c.retro_input_poll_t = null,
    input_state: c.retro_input_state_t = null,
    log: c.retro_log_printf_t = null,
} = .{};

const Game = struct {
    loaded: bool = false,
    format: Format = .xrgb8888,
    seed: u32 = 0,
    content: []const u8 = &.{},
    frame: u32 = 0,
    /// 0: never hang.
    hang_after: u32 = 0,
    /// 0: never stall.
    stall_after: u32 = 0,
    /// `temui_test_tone=off`: zero samples.
    silent: bool = false,
    /// `temui_test_sram=off`: no SRAM.
    no_sram: bool = false,
    /// `temui_test_serialize=off`: no save states.
    no_serialize: bool = false,
    sigterm_in_next_serialize: bool = false,
    /// No frame has run since the load: the next one reads SRAM's counter.
    fresh: bool = false,
    phase: u32 = 0,
    /// Each port's buttons on the last frame, to log changes.
    ports: [2]u16 = @splat(0),
    sram: [sram_size]u8 = @splat(0),
    ram: [ram_size]u8 = @splat(0),
};

var game: Game = undefined;
var video_buf: [width * height * 4]u8 = undefined;
var audio_buf: [audio_frames * 2]i16 = undefined;

const save_version: u8 = 2;
const save_size = 1 + 4 + 4 + 4 + sram_size + ram_size;

fn env(cmd: c_int, data: ?*anyopaque) bool {
    const f = cb.env orelse return false;
    return f(@intCast(cmd), data);
}

fn log(level: c_int, comptime fmt: [*:0]const u8, args: anytype) void {
    const f = cb.log orelse return;
    @call(.auto, f, .{ @as(c.enum_retro_log_level, @intCast(level)), fmt } ++ args);
}

// ---- libretro API -----------------------------------------------------------

export fn retro_api_version() c_uint {
    return c.RETRO_API_VERSION;
}

export fn retro_set_environment(f: c.retro_environment_t) void {
    cb.env = f;
    cb.log = null;
    const vars = [_]c.struct_retro_variable{
        .{ .key = pixel_format_key, .value = "Pixel format; xrgb8888|rgb565|0rgb1555" },
        .{ .key = marker_key, .value = "Print a marker on stdout at load; off|on" },
        .{ .key = hang_key, .value = "Hang forever after N frames (0 = never); 0|1|30|60|300" },
        .{ .key = stall_key, .value = "Take half a second over the frame after N frames (0 = never); 0|1|30|60|300" },
        .{ .key = tone_key, .value = "Play the 440 Hz tone (off: silent samples); on|off" },
        .{ .key = sram_key, .value = "Have SRAM (off: none); on|off" },
        .{ .key = serialize_key, .value = "Support save states (off: none, sigterm: yes, but the first save is sent a SIGTERM); on|off|sigterm" },
        .{ .key = null, .value = null },
    };
    _ = env(c.RETRO_ENVIRONMENT_SET_VARIABLES, @ptrCast(@constCast(&vars)));
    var log_cb: c.struct_retro_log_callback = .{};
    if (env(c.RETRO_ENVIRONMENT_GET_LOG_INTERFACE, &log_cb)) cb.log = log_cb.log;
}

export fn retro_set_video_refresh(f: c.retro_video_refresh_t) void {
    cb.video = f;
}
export fn retro_set_audio_sample(f: c.retro_audio_sample_t) void {
    cb.audio_sample = f;
}
export fn retro_set_audio_sample_batch(f: c.retro_audio_sample_batch_t) void {
    cb.audio_batch = f;
}
export fn retro_set_input_poll(f: c.retro_input_poll_t) void {
    cb.input_poll = f;
}
export fn retro_set_input_state(f: c.retro_input_state_t) void {
    cb.input_state = f;
}

export fn retro_init() void {
    game = .{};
}

export fn retro_deinit() void {
    game = .{};
}

export fn retro_get_system_info(info: ?*c.struct_retro_system_info) void {
    const i = info orelse return;
    i.* = .{
        .library_name = "temui test core",
        .library_version = "1",
        .valid_extensions = null,
        .need_fullpath = false,
        .block_extract = false,
    };
}

export fn retro_get_system_av_info(info: ?*c.struct_retro_system_av_info) void {
    const i = info orelse return;
    i.* = .{
        .geometry = .{
            .base_width = width,
            .base_height = height,
            .max_width = width,
            .max_height = height,
            .aspect_ratio = 0,
        },
        .timing = .{ .fps = spec.fps, .sample_rate = sample_rate },
    };
}

export fn retro_set_controller_port_device(port: c_uint, device: c_uint) void {
    _ = port;
    _ = device;
}

export fn retro_reset() void {
    game.frame = 0;
    game.phase = 0;
}

export fn retro_load_game(info: ?*const c.struct_retro_game_info) bool {
    game = .{};
    const gi = info orelse {
        log(c.RETRO_LOG_ERROR, "temui test core: content is required\n", .{});
        return false;
    };
    const data_ptr = gi.data orelse {
        log(c.RETRO_LOG_ERROR, "temui test core: content data is required (need_fullpath is false)\n", .{});
        return false;
    };
    const data = @as([*]const u8, @ptrCast(data_ptr))[0..gi.size];
    game.seed = std.hash.Crc32.hash(data);
    game.content = data;

    if (optionValue(pixel_format_key)) |value| {
        game.format = if (std.mem.eql(u8, value, "rgb565"))
            .rgb565
        else if (std.mem.eql(u8, value, "0rgb1555"))
            .rgb1555
        else
            .xrgb8888;
    }
    // 0RGB1555 is the libretro default, so it is used without asking.
    switch (game.format) {
        .rgb1555 => {},
        .rgb565, .xrgb8888 => {
            var pf: c.enum_retro_pixel_format = if (game.format == .rgb565) c.RETRO_PIXEL_FORMAT_RGB565 else c.RETRO_PIXEL_FORMAT_XRGB8888;
            if (!env(c.RETRO_ENVIRONMENT_SET_PIXEL_FORMAT, &pf)) {
                log(c.RETRO_LOG_ERROR, "temui test core: pixel format refused\n", .{});
                return false;
            }
        },
    }
    if (optionIs(marker_key, "on")) _ = puts(spec.stdout_marker);
    if (optionValue(hang_key)) |v| game.hang_after = std.fmt.parseInt(u32, v, 10) catch 0;
    if (optionValue(stall_key)) |v| game.stall_after = std.fmt.parseInt(u32, v, 10) catch 0;
    if (std.c.getenv(stall_key)) |v| game.stall_after = std.fmt.parseInt(u32, std.mem.span(v), 10) catch 0;
    game.silent = optionIs(tone_key, "off");
    game.no_sram = optionIs(sram_key, "off");
    game.no_serialize = optionIs(serialize_key, "off");
    game.sigterm_in_next_serialize = optionIs(serialize_key, "sigterm");
    game.fresh = true;
    game.loaded = true;
    log(c.RETRO_LOG_INFO, "temui test core: loaded %u bytes, crc32 %08x, format %s\n", .{
        @as(c_uint, @intCast(data.len)),
        @as(c_uint, game.seed),
        @as([*:0]const u8, @tagName(game.format)),
    });
    return true;
}

/// The frontend's value for option `key`, or null when it has none.
fn optionValue(key: [*:0]const u8) ?[]const u8 {
    var v: c.struct_retro_variable = .{ .key = key, .value = null };
    if (!env(c.RETRO_ENVIRONMENT_GET_VARIABLE, &v)) return null;
    return std.mem.span(v.value orelse return null);
}

fn optionIs(key: [*:0]const u8, value: []const u8) bool {
    const v = optionValue(key) orelse return false;
    return std.mem.eql(u8, v, value);
}

export fn retro_load_game_special(game_type: c_uint, info: ?*const c.struct_retro_game_info, num_info: usize) bool {
    _ = game_type;
    _ = info;
    _ = num_info;
    return false;
}

export fn retro_unload_game() void {
    game.loaded = false;
}

export fn retro_get_region() c_uint {
    return c.RETRO_REGION_NTSC;
}

extern "c" fn atexit(hook: *const fn () callconv(.c) void) c_int;

fn neverReturns() callconv(.c) void {
    sleepForever();
}

export fn retro_run() void {
    if (!game.loaded) return;
    if (game.hang_after != 0 and game.frame >= game.hang_after) {
        // Tests wait for this line before acting on the hang.
        log(c.RETRO_LOG_INFO, "temui test core: hanging after %u frames\n", .{game.frame});
        if (@import("builtin").os.tag != .windows) _ = atexit(neverReturns);
        sleepForever();
    }
    if (game.stall_after != 0 and game.frame == game.stall_after) {
        // As above. Under the second after which the watchdog steps in.
        log(c.RETRO_LOG_INFO, "temui test core: stalling after %u frames\n", .{game.frame});
        sleepMs(500);
    }
    if (cb.input_poll) |f| f();
    var ports: [2]u16 = @splat(0);
    if (cb.input_state) |f| {
        for (&ports, 0..) |*mask, port| {
            for (0..16) |id| {
                if (f(@intCast(port), c.RETRO_DEVICE_JOYPAD, 0, @intCast(id)) != 0) mask.* |= @as(u16, 1) << @intCast(id);
            }
        }
    }
    for (ports, &game.ports, 0..) |now, *was, port| {
        if (now != was.*) log(c.RETRO_LOG_DEBUG, "temui test core: port %u buttons 0x%04x\n", .{ @as(c_uint, @intCast(port)), @as(c_uint, now) });
        was.* = now;
    }
    const buttons = ports[0];

    // The host loads SRAM (or a state) between the load and the first frame.
    if (game.fresh) {
        game.fresh = false;
        game.seed = std.hash.Crc32.hash(game.content);
        if (game.frame == 0) game.frame = spec.sramFrames(&game.sram);
    }
    game.frame +%= 1;
    spec.setSramFrames(&game.sram, game.frame);
    spec.setSramButtons(&game.sram, 0, ports[0]);
    spec.setSramButtons(&game.sram, 1, ports[1]);

    const pitch = drawFrame(buttons);
    if (cb.video) |f| f(&video_buf, width, height, pitch);

    for (0..audio_frames) |i| {
        const s = if (game.silent) 0 else sine_table[game.phase >> 24];
        audio_buf[i * 2] = s;
        audio_buf[i * 2 + 1] = s;
        game.phase +%= phase_step;
    }
    if (cb.audio_batch) |f| _ = f(&audio_buf, audio_frames);
}

export fn retro_serialize_size() usize {
    return if (game.no_serialize) 0 else save_size;
}

export fn retro_serialize(data: ?*anyopaque, size: usize) bool {
    if (game.no_serialize) return false;
    if (size < save_size) return false;
    if (game.sigterm_in_next_serialize) {
        game.sigterm_in_next_serialize = false;
        if (@import("builtin").os.tag != .windows) _ = std.c.raise(.TERM);
    }
    const out = @as([*]u8, @ptrCast(data orelse return false))[0..save_size];
    out[0] = save_version;
    std.mem.writeInt(u32, out[1..5], game.frame, .little);
    std.mem.writeInt(u32, out[5..9], game.seed, .little);
    std.mem.writeInt(u32, out[9..13], game.phase, .little);
    @memcpy(out[13..][0..sram_size], &game.sram);
    @memcpy(out[13 + sram_size ..], &game.ram);
    return true;
}

export fn retro_unserialize(data: ?*const anyopaque, size: usize) bool {
    if (game.no_serialize) return false;
    if (size != save_size) return false;
    const in = @as([*]const u8, @ptrCast(data orelse return false))[0..save_size];
    if (in[0] != save_version) return false;
    game.frame = std.mem.readInt(u32, in[1..5], .little);
    game.seed = std.mem.readInt(u32, in[5..9], .little);
    game.phase = std.mem.readInt(u32, in[9..13], .little);
    @memcpy(&game.sram, in[13..][0..sram_size]);
    @memcpy(&game.ram, in[13 + sram_size ..]);
    game.fresh = false;
    return true;
}

export fn retro_cheat_reset() void {}

export fn retro_cheat_set(index: c_uint, enabled: bool, code: [*c]const u8) void {
    _ = index;
    _ = enabled;
    _ = code;
}

export fn retro_get_memory_data(id: c_uint) ?*anyopaque {
    return switch (id) {
        c.RETRO_MEMORY_SAVE_RAM => if (game.no_sram) null else &game.sram,
        c.RETRO_MEMORY_SYSTEM_RAM => &game.ram,
        else => null,
    };
}

export fn retro_get_memory_size(id: c_uint) usize {
    return switch (id) {
        c.RETRO_MEMORY_SAVE_RAM => if (game.no_sram) 0 else sram_size,
        c.RETRO_MEMORY_SYSTEM_RAM => ram_size,
        else => 0,
    };
}

// ---- drawing ----------------------------------------------------------------

const Rgb = struct { r: u8, g: u8, b: u8 };

/// SMPTE-like bars: white, yellow, cyan, green, magenta, red, blue, black.
const bar_colors = [8]Rgb{
    .{ .r = 255, .g = 255, .b = 255 }, .{ .r = 255, .g = 255, .b = 0 },
    .{ .r = 0, .g = 255, .b = 255 },   .{ .r = 0, .g = 255, .b = 0 },
    .{ .r = 255, .g = 0, .b = 255 },   .{ .r = 255, .g = 0, .b = 0 },
    .{ .r = 0, .g = 0, .b = 255 },     .{ .r = 0, .g = 0, .b = 0 },
};

fn pixelAt(x: u32, y: u32, buttons: u16) Rgb {
    if (y < bars_end) {
        // The moving bar: column (frame - 1) mod 256, inverted.
        const bar = bar_colors[((x / 32) + game.seed % 8) % 8];
        if (x == (game.frame -% 1) % width) return .{ .r = 255 - bar.r, .g = 255 - bar.g, .b = 255 - bar.b };
        return bar;
    }
    if (y >= seed_strip[0] and y < seed_strip[1]) {
        // 32 cells of 8 px, most significant bit first: white = 1.
        const bit = (game.seed >> @intCast(31 - x / 8)) & 1;
        return if (bit == 1) .{ .r = 255, .g = 255, .b = 255 } else .{ .r = 0, .g = 0, .b = 0 };
    }
    if (y >= gradient[0] and y < gradient[1]) {
        const v: u8 = @intCast(x);
        return .{ .r = v, .g = v, .b = v };
    }
    if (y >= boxes[0] and y < boxes[1]) {
        // 16 boxes, 14 px wide with a 2 px gap.
        if (x % 16 >= 14) return .{ .r = 0, .g = 0, .b = 0 };
        const held = (buttons >> @intCast(x / 16)) & 1 == 1;
        return if (held) .{ .r = 255, .g = 255, .b = 255 } else .{ .r = 48, .g = 48, .b = 48 };
    }
    if (y == spec.ram_row) return .{ .r = game.ram[0], .g = game.ram[0], .b = game.ram[0] };
    return .{ .r = 0, .g = 0, .b = 0 };
}

/// Draws the frame into `video_buf` in the current format; returns the pitch.
fn drawFrame(buttons: u16) usize {
    const bpp: usize = if (game.format == .xrgb8888) 4 else 2;
    const pitch = width * bpp;
    for (0..height) |y| {
        for (0..width) |x| {
            const p = pixelAt(@intCast(x), @intCast(y), buttons);
            const off = y * pitch + x * bpp;
            switch (game.format) {
                .xrgb8888 => std.mem.writeInt(u32, video_buf[off..][0..4], (@as(u32, p.r) << 16) | (@as(u32, p.g) << 8) | p.b, .little),
                .rgb565 => std.mem.writeInt(u16, video_buf[off..][0..2], (@as(u16, p.r >> 3) << 11) | (@as(u16, p.g >> 2) << 5) | (p.b >> 3), .little),
                .rgb1555 => std.mem.writeInt(u16, video_buf[off..][0..2], (@as(u16, p.r >> 3) << 10) | (@as(u16, p.g >> 3) << 5) | (p.b >> 3), .little),
            }
        }
    }
    return pitch;
}
