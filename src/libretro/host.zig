const std = @import("std");
const c = @import("libretro");
const DynLib = @import("DynLib.zig");
const env = @import("env.zig");
const pixels = @import("pixels.zig");
const core_log = @import("core_log.zig");
const memmap = @import("memmap.zig");
const symbols = @import("symbols.zig");
const Symbols = symbols.Symbols;

const log = std.log.scoped(.libretro);

pub const Config = struct {
    core_path: []const u8,
    rom_path: []const u8,
    system_dir: []const u8,
    save_dir: []const u8,
    options: []const env.Override = &.{},
};

pub const Diagnostic = @import("../term/text.zig").Message(1024);

pub const LoadError = error{
    AlreadyLoaded,
    CoreOpenFailed,
    MissingSymbol,
    ApiVersionMismatch,
    RomReadFailed,
    LoadGameFailed,
    OutOfMemory,
};

pub const max_rom_bytes = 1 << 30;
const max_rom_copy = 64 << 20;

pub const Buttons = [16]bool;

pub const max_ports = 8;

pub const Frame = struct {
    width: usize,
    height: usize,
    rgb: []const u8,
};

pub const SystemInfo = struct {
    name: []const u8,
    version: []const u8,
};

fn lookupLib(lib: *const DynLib, name: [:0]const u8) ?*anyopaque {
    return lib.lookup(name);
}

const State = struct {
    gpa: std.mem.Allocator,
    lib: DynLib,
    sym: Symbols,
    options: env.Options,
    seen: env.SeenSet = .{},
    system_dir: [:0]const u8,
    save_dir: [:0]const u8,
    rom_path: [:0]const u8,
    rom_data: ?[]u8,
    rom_copy: ?[]u8,
    map: ?memmap.Map = null,
    info: c.struct_retro_system_info,
    av: c.struct_retro_system_av_info = .{},
    format: pixels.Format = .rgb1555,
    rgb: std.ArrayList(u8) = .empty,
    frame_w: usize = 0,
    frame_h: usize = 0,
    audio: std.ArrayList(i16) = .empty,
    buttons: [max_ports]Buttons = @splat(@splat(false)),
    oom: bool = false,
    rate_change_logged: bool = false,

    fn deinit(s: *State) void {
        const gpa = s.gpa;
        s.options.deinit();
        gpa.free(s.system_dir);
        gpa.free(s.save_dir);
        gpa.free(s.rom_path);
        if (s.rom_data) |d| gpa.free(d);
        if (s.rom_copy) |d| gpa.free(d);
        if (s.map) |*m| m.deinit();
        s.rgb.deinit(gpa);
        s.audio.deinit(gpa);
    }
};

var state: ?State = null;

pub var core_calls: std.atomic.Value(u32) = .init(0);

fn enterCore() void {
    _ = core_calls.fetchAdd(1, .acq_rel);
}

fn leaveCore() void {
    _ = core_calls.fetchAdd(1, .acq_rel);
}

pub fn load(gpa: std.mem.Allocator, io: std.Io, config: Config, diag: *Diagnostic) LoadError!void {
    if (state != null) {
        diag.set("a core is already loaded", .{});
        return error.AlreadyLoaded;
    }

    const core = try openCore(gpa, io, config.core_path, diag);
    var lib = core.lib;
    errdefer lib.close();
    const sym = core.sym;

    var info: c.struct_retro_system_info = .{};
    sym.retro_get_system_info(&info);

    state = try initState(gpa, io, config, lib, sym, info, diag);
    errdefer {
        state.?.deinit();
        state = null;
    }
    const s = &state.?;
    const rom_path = s.rom_path;
    const rom_data = s.rom_data;

    sym.retro_set_environment(&environment);
    sym.retro_set_video_refresh(&videoRefresh);
    sym.retro_set_audio_sample(&audioSample);
    sym.retro_set_audio_sample_batch(&audioSampleBatch);
    sym.retro_set_input_poll(&inputPoll);
    sym.retro_set_input_state(&inputState);
    enterCore();
    sym.retro_init();
    leaveCore();
    errdefer sym.retro_deinit();

    const game: c.struct_retro_game_info = .{
        .path = rom_path.ptr,
        .data = if (rom_data) |d| d.ptr else null,
        .size = if (rom_data) |d| d.len else 0,
        .meta = null,
    };
    enterCore();
    const took = sym.retro_load_game(&game);
    leaveCore();
    if (!took) {
        diag.set("{s} could not load {s} (see the log)", .{ config.core_path, config.rom_path });
        return error.LoadGameFailed;
    }
    errdefer sym.retro_unload_game();
    try failOnCallbackOom(s);

    sym.retro_get_system_av_info(&s.av);
    try s.options.validate();
    log.info("loaded {s} {s} with {s}: {d}x{d} at {d:.3} fps, {d} Hz, {s}", .{
        cstr(info.library_name),
        cstr(info.library_version),
        config.rom_path,
        s.av.geometry.base_width,
        s.av.geometry.base_height,
        s.av.timing.fps,
        s.av.timing.sample_rate,
        s.format.name(),
    });
}

pub const ProbeError = error{
    AlreadyLoaded,
    CoreOpenFailed,
    MissingSymbol,
    ApiVersionMismatch,
    OutOfMemory,
};

pub const ProbeInfo = struct {
    library_name: []const u8,
    library_version: []const u8,

    pub fn deinit(p: ProbeInfo, gpa: std.mem.Allocator) void {
        gpa.free(p.library_name);
        gpa.free(p.library_version);
    }
};

pub fn probe(gpa: std.mem.Allocator, io: std.Io, path: []const u8, diag: *Diagnostic) ProbeError!ProbeInfo {
    if (state != null) {
        diag.set("a core is already loaded", .{});
        return error.AlreadyLoaded;
    }

    var core = try openCore(gpa, io, path, diag);
    defer core.lib.close();
    const sym = core.sym;

    var info: c.struct_retro_system_info = .{};
    sym.retro_get_system_info(&info);
    const name = try gpa.dupe(u8, cstr(info.library_name));
    errdefer gpa.free(name);
    const version = try gpa.dupe(u8, cstr(info.library_version));
    return .{ .library_name = name, .library_version = version };
}

const OpenCoreError = error{ CoreOpenFailed, MissingSymbol, ApiVersionMismatch, OutOfMemory };

fn openCore(gpa: std.mem.Allocator, io: std.Io, path: []const u8, diag: *Diagnostic) OpenCoreError!struct { lib: DynLib, sym: Symbols } {
    var reason_buf: [768]u8 = undefined;
    var reason: std.Io.Writer = .fixed(&reason_buf);
    var lib = DynLib.open(gpa, io, path, &reason) catch |err| switch (err) {
        error.OpenFailed => {
            diag.set("cannot load core {s}: {s}", .{ path, reason.buffered() });
            return error.CoreOpenFailed;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    errdefer lib.close();

    var missing: []const u8 = "";
    const sym = symbols.resolve(&lib, lookupLib, &missing) catch {
        diag.set("{s} is not a libretro core: missing symbol {s}", .{ path, missing });
        return error.MissingSymbol;
    };
    const api = sym.retro_api_version();
    if (api != c.RETRO_API_VERSION) {
        diag.set("{s}: libretro API version {d}, expected {d}", .{ path, api, c.RETRO_API_VERSION });
        return error.ApiVersionMismatch;
    }
    return .{ .lib = lib, .sym = sym };
}

fn initState(
    gpa: std.mem.Allocator,
    io: std.Io,
    config: Config,
    lib: DynLib,
    sym: Symbols,
    info: c.struct_retro_system_info,
    diag: *Diagnostic,
) LoadError!State {
    const rom_data: ?[]u8 = if (info.need_fullpath) null else std.Io.Dir.cwd().readFileAlloc(
        io,
        config.rom_path,
        gpa,
        .limited(max_rom_bytes),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diag.set("cannot read {s}: {t}", .{ config.rom_path, err });
            return error.RomReadFailed;
        },
    };
    errdefer if (rom_data) |d| gpa.free(d);
    const rom_copy = if (info.need_fullpath) try copyRom(gpa, io, config.rom_path, max_rom_copy) else null;
    errdefer if (rom_copy) |d| gpa.free(d);
    var options: env.Options = try .init(gpa, config.options);
    errdefer options.deinit();
    const system_dir = try gpa.dupeSentinel(u8, config.system_dir, 0);
    errdefer gpa.free(system_dir);
    const save_dir = try gpa.dupeSentinel(u8, config.save_dir, 0);
    errdefer gpa.free(save_dir);
    const rom_path = try gpa.dupeSentinel(u8, config.rom_path, 0);
    return .{
        .gpa = gpa,
        .lib = lib,
        .sym = sym,
        .options = options,
        .system_dir = system_dir,
        .save_dir = save_dir,
        .rom_path = rom_path,
        .rom_data = rom_data,
        .rom_copy = rom_copy,
        .info = info,
    };
}

fn copyRom(gpa: std.mem.Allocator, io: std.Io, path: []const u8, max: usize) error{OutOfMemory}!?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max + 1)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => {
            log.info("{s} is larger than {d} bytes; its ROM can't be read as memory", .{ path, max });
            return null;
        },
        else => {
            log.info("cannot read {s}: {t}; its ROM can't be read as memory", .{ path, err });
            return null;
        },
    };
}

pub fn unload() void {
    const s = &(state orelse return);
    enterCore();
    s.sym.retro_unload_game();
    s.sym.retro_deinit();
    leaveCore();
    s.lib.close();
    s.deinit();
    state = null;
}

pub fn isLoaded() bool {
    return state != null;
}

pub fn reset() void {
    enterCore();
    defer leaveCore();
    loaded().sym.retro_reset();
}

pub fn runFrame() error{OutOfMemory}!void {
    const s = loaded();
    enterCore();
    s.sym.retro_run();
    leaveCore();
    try failOnCallbackOom(s);
}

fn failOnCallbackOom(s: *State) error{OutOfMemory}!void {
    defer s.oom = false;
    if (s.oom) return error.OutOfMemory;
}

pub fn frame() Frame {
    const s = loaded();
    return .{ .width = s.frame_w, .height = s.frame_h, .rgb = s.rgb.items };
}

pub fn drainAudio() []const i16 {
    const s = loaded();
    const out = s.audio.items;
    s.audio.items.len = 0;
    return out;
}

pub fn setInput(port: u8, buttons: Buttons) void {
    loaded().buttons[port] = buttons;
}

pub fn memory(id: c_uint) ?[]u8 {
    const s = loaded();
    const size = s.sym.retro_get_memory_size(id);
    const ptr = s.sym.retro_get_memory_data(id) orelse return null;
    if (size == 0) return null;
    return @as([*]u8, @ptrCast(ptr))[0..size];
}

pub fn serializeSize() usize {
    enterCore();
    defer leaveCore();
    return loaded().sym.retro_serialize_size();
}

pub fn serialize(buf: []u8) error{SerializeFailed}!void {
    enterCore();
    defer leaveCore();
    if (!loaded().sym.retro_serialize(buf.ptr, buf.len)) return error.SerializeFailed;
}

pub fn unserialize(buf: []const u8) error{UnserializeFailed}!void {
    enterCore();
    defer leaveCore();
    if (!loaded().sym.retro_unserialize(buf.ptr, buf.len)) return error.UnserializeFailed;
}

pub fn romData() ?[]const u8 {
    return loaded().rom_data;
}

pub fn rom() ?[]const u8 {
    const s = loaded();
    return s.rom_data orelse s.rom_copy;
}

pub fn memoryMap() ?*const memmap.Map {
    return if (loaded().map) |*m| m else null;
}

pub fn romPath() []const u8 {
    return loaded().rom_path;
}

pub fn systemInfo() SystemInfo {
    const s = loaded();
    return .{ .name = cstr(s.info.library_name), .version = cstr(s.info.library_version) };
}

pub fn avInfo() c.struct_retro_system_av_info {
    return loaded().av;
}

pub fn pixelFormat() pixels.Format {
    return loaded().format;
}

pub fn optionWarnings() []const []const u8 {
    return loaded().options.warnings.items;
}

fn loaded() *State {
    return &state.?;
}

fn cstr(p: [*c]const u8) []const u8 {
    return if (p == null) "" else std.mem.span(p);
}

const CmdName = struct {
    cmd: c_uint,
    pub fn format(self: CmdName, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (env.name(self.cmd)) |n| try w.print("{s} ({d})", .{ n, self.cmd }) else try w.print("{d}", .{self.cmd});
    }
};

fn environment(cmd: c_uint, data: ?*anyopaque) callconv(.c) bool {
    const s = &(state orelse return false);
    log.debug("environment {f}", .{CmdName{ .cmd = cmd }});
    return handleEnvironment(s, cmd, data) catch |err| switch (err) {
        error.OutOfMemory => {
            s.oom = true;
            return false;
        },
    };
}

fn handleEnvironment(s: *State, cmd: c_uint, data: ?*anyopaque) error{OutOfMemory}!bool {
    switch (cmd) {
        c.RETRO_ENVIRONMENT_SET_PIXEL_FORMAT => {
            const p: *const c.enum_retro_pixel_format = @ptrCast(@alignCast(data orelse return false));
            const f = pixels.Format.fromRetro(p.*) orelse {
                log.warn("core asked for unsupported pixel format {d}", .{p.*});
                return false;
            };
            s.format = f;
            return true;
        },
        c.RETRO_ENVIRONMENT_GET_LOG_INTERFACE => {
            const cb: *c.struct_retro_log_callback = @ptrCast(@alignCast(data orelse return false));
            cb.log = @ptrCast(&core_log.temui_core_log);
            return true;
        },
        c.RETRO_ENVIRONMENT_GET_SYSTEM_DIRECTORY => {
            const out: *[*c]const u8 = @ptrCast(@alignCast(data orelse return false));
            out.* = s.system_dir.ptr;
            return true;
        },
        c.RETRO_ENVIRONMENT_GET_SAVE_DIRECTORY => {
            const out: *[*c]const u8 = @ptrCast(@alignCast(data orelse return false));
            out.* = s.save_dir.ptr;
            return true;
        },
        c.RETRO_ENVIRONMENT_GET_CORE_OPTIONS_VERSION => {
            const out: *c_uint = @ptrCast(@alignCast(data orelse return false));
            out.* = 0;
            return true;
        },
        c.RETRO_ENVIRONMENT_SET_VARIABLES => {
            const list: [*c]const c.struct_retro_variable = @ptrCast(@alignCast(data));
            try s.options.setVariables(list);
            return true;
        },
        c.RETRO_ENVIRONMENT_GET_VARIABLE => {
            const v: *c.struct_retro_variable = @ptrCast(@alignCast(data orelse return false));
            if (v.key == null) return false;
            v.value = s.options.get(std.mem.span(v.key)) orelse {
                v.value = null;
                return false;
            };
            return true;
        },
        c.RETRO_ENVIRONMENT_GET_VARIABLE_UPDATE => {
            const out: *bool = @ptrCast(@alignCast(data orelse return false));
            out.* = false;
            return true;
        },
        c.RETRO_ENVIRONMENT_SET_INPUT_DESCRIPTORS => return true,
        c.RETRO_ENVIRONMENT_GET_CAN_DUPE => {
            const out: *bool = @ptrCast(@alignCast(data orelse return false));
            out.* = true;
            return true;
        },
        c.RETRO_ENVIRONMENT_SET_GEOMETRY => {
            const g: *const c.struct_retro_game_geometry = @ptrCast(@alignCast(data orelse return false));
            s.av.geometry.base_width = g.base_width;
            s.av.geometry.base_height = g.base_height;
            s.av.geometry.aspect_ratio = g.aspect_ratio;
            return true;
        },
        c.RETRO_ENVIRONMENT_SET_SYSTEM_AV_INFO => {
            const av: *const c.struct_retro_system_av_info = @ptrCast(@alignCast(data orelse return false));
            if (av.timing.sample_rate != s.av.timing.sample_rate and !s.rate_change_logged) {
                log.warn("core changed its sample rate from {d} to {d} Hz; audio keeps the rate it started with", .{
                    s.av.timing.sample_rate, av.timing.sample_rate,
                });
                s.rate_change_logged = true;
            }
            s.av = av.*;
            log.info("core changed AV info: {d}x{d} at {d:.3} fps, {d} Hz", .{
                av.geometry.base_width, av.geometry.base_height, av.timing.fps, av.timing.sample_rate,
            });
            return true;
        },
        c.RETRO_ENVIRONMENT_SET_MEMORY_MAPS => {
            const sent: *const c.struct_retro_memory_map = @ptrCast(@alignCast(data orelse return false));
            const empty = sent.num_descriptors == 0 or sent.descriptors == null;
            const map: ?memmap.Map = if (empty) null else try .init(s.gpa, sent);
            if (s.map) |*old| old.deinit();
            s.map = map;
            return true;
        },
        c.RETRO_ENVIRONMENT_SET_HW_RENDER => {
            log.warn("core asked for hardware rendering, which temui does not support (D3)", .{});
            return false;
        },
        c.RETRO_ENVIRONMENT_SET_SUPPORT_NO_GAME => {
            _ = data orelse return false;
            return true;
        },
        else => {
            if (s.seen.firstTime(cmd)) log.warn("unsupported environment command {f}", .{CmdName{ .cmd = cmd }});
            return false;
        },
    }
}

fn videoRefresh(data: ?*const anyopaque, width: c_uint, height: c_uint, pitch: usize) callconv(.c) void {
    const s = &(state orelse return);
    const src_ptr = data orelse return;
    const w: usize = width;
    const h: usize = height;
    const bpp = s.format.bytesPerPixel();
    if (pitch < w * bpp) {
        if (s.seen.firstTime(bad_pitch_key)) log.err("core sent a frame with pitch {d} < {d}×{d}; dropped", .{ pitch, w, bpp });
        return;
    }
    s.rgb.resize(s.gpa, w * h * pixels.rgb_bytes) catch {
        s.oom = true;
        return;
    };
    const src_len = if (h == 0) 0 else (h - 1) * pitch + w * bpp;
    pixels.convert(s.format, @as([*]const u8, @ptrCast(src_ptr))[0..src_len], w, h, pitch, s.rgb.items);
    s.frame_w = w;
    s.frame_h = h;
}

const bad_pitch_key: c_uint = 0xffff_ffff;

fn audioSample(left: i16, right: i16) callconv(.c) void {
    const s = &(state orelse return);
    s.audio.appendSlice(s.gpa, &.{ left, right }) catch {
        s.oom = true;
    };
}

fn audioSampleBatch(data: [*c]const i16, frames: usize) callconv(.c) usize {
    const s = &(state orelse return 0);
    if (data == null) return 0;
    s.audio.appendSlice(s.gpa, data[0 .. frames * 2]) catch {
        s.oom = true;
        return 0;
    };
    return frames;
}

fn inputPoll() callconv(.c) void {}

fn inputState(port: c_uint, device: c_uint, index: c_uint, id: c_uint) callconv(.c) i16 {
    _ = index;
    const s = &(state orelse return 0);
    if (port >= max_ports or (device & c.RETRO_DEVICE_MASK) != c.RETRO_DEVICE_JOYPAD or id >= @typeInfo(Buttons).array.len) return 0;
    return @intFromBool(s.buttons[port][id]);
}

const testing = std.testing;
const logs = @import("../testing/logs.zig");
const testcore = @import("testcore_spec");

fn testConfig(options: []const env.Override) Config {
    const opts = @import("test_options");
    const dir = std.Io.Dir.path.dirname(opts.testcore_rom) orelse ".";
    return .{
        .core_path = opts.test_core_path,
        .rom_path = opts.testcore_rom,
        .system_dir = dir,
        .save_dir = dir,
        .options = options,
    };
}

pub fn sendTestMap(descriptors: []const memmap.Descriptor) !void {
    var sent: c.struct_retro_memory_map = .{ .descriptors = descriptors.ptr, .num_descriptors = @intCast(descriptors.len) };
    try testing.expect(environment(c.RETRO_ENVIRONMENT_SET_MEMORY_MAPS, &sent));
}

pub fn loadTestCore(options: []const env.Override) !void {
    var diag: Diagnostic = .{};
    load(testing.allocator, testing.io, testConfig(options), &diag) catch |err| {
        std.debug.print("load failed: {s}\n", .{diag.message()});
        return err;
    };
}

const Trace = struct {
    video: [60]u64,
    audio: [60]u64,
};

fn runAndHash(t: *Trace, from: usize, to: usize) !void {
    for (from..to + 1) |i| {
        try runFrame();
        const f = frame();
        try testing.expectEqual(testcore.width, f.width);
        try testing.expectEqual(testcore.height, f.height);
        t.video[i - 1] = std.hash.Wyhash.hash(0, f.rgb);
        const a = drainAudio();
        try testing.expectEqual(testcore.audio_frames * 2, a.len);
        t.audio[i - 1] = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(a));
    }
}

fn pixel(f: Frame, x: usize, y: usize) [3]u8 {
    return f.rgb[(y * f.width + x) * 3 ..][0..3].*;
}

test "load errors: missing file, not a library" {
    var diag: Diagnostic = .{};
    var cfg = testConfig(&.{});

    cfg.core_path = "does-not-exist/temui_nope_libretro.so";
    try testing.expectError(error.CoreOpenFailed, load(testing.allocator, testing.io, cfg, &diag));
    try testing.expect(std.mem.startsWith(u8, diag.message(), "cannot load core does-not-exist/"));
    try testing.expect(std.mem.findScalar(u8, diag.message(), '\n') == null);
    try testing.expect(!isLoaded());

    cfg.core_path = cfg.rom_path;
    try testing.expectError(error.CoreOpenFailed, load(testing.allocator, testing.io, cfg, &diag));
    try testing.expect(!isLoaded());
}

test "the test core resolves and loads; system info" {
    try loadTestCore(&.{});
    defer unload();
    try testing.expectEqualStrings("temui test core", systemInfo().name);
    try testing.expectEqual(pixels.Format.xrgb8888, pixelFormat());
    try testing.expectEqual(0, optionWarnings().len);
    try testing.expectEqual(@as(f64, 60), avInfo().timing.fps);
    var diag: Diagnostic = .{};
    try testing.expectError(error.AlreadyLoaded, load(testing.allocator, testing.io, testConfig(&.{}), &diag));
}

test "probe: the test core's info, a non-library, and load afterwards" {
    var diag: Diagnostic = .{};
    const cfg = testConfig(&.{});
    const info = try probe(testing.allocator, testing.io, cfg.core_path, &diag);
    defer info.deinit(testing.allocator);
    try testing.expectEqualStrings("temui test core", info.library_name);
    try testing.expectEqualStrings("1", info.library_version);
    try testing.expect(!isLoaded());

    try testing.expectError(error.CoreOpenFailed, probe(testing.allocator, testing.io, cfg.rom_path, &diag));
    try testing.expect(std.mem.startsWith(u8, diag.message(), "cannot load core "));

    try loadTestCore(&.{});
    defer unload();
    try runFrame();
    try testing.expectEqualStrings("temui test core", systemInfo().name);
    try testing.expectError(error.AlreadyLoaded, probe(testing.allocator, testing.io, cfg.core_path, &diag));
}

test "load: any failed allocation is reported and undone" {
    const loadAndUnload = struct {
        fn run(gpa: std.mem.Allocator, options: []const env.Override) !void {
            var diag: Diagnostic = .{};
            try load(gpa, testing.io, testConfig(options), &diag);
            unload();
        }
    }.run;
    const lv = logs.quiet();
    defer logs.restore(lv);
    const warned_about: []const env.Override = &.{.{ .key = testcore.pixel_format_key, .value = "cmyk" }};
    for ([_][]const env.Override{ &.{}, warned_about, with_map }) |options| {
        try testing.checkAllAllocationFailures(testing.allocator, loadAndUnload, .{options});
    }
    try testing.expect(!isLoaded());
}

const with_map: []const env.Override = &.{.{ .key = testcore.memory_map_key, .value = "on" }};

test "the core's memory map: kept as sent, replaced by a later one, gone after unload" {
    const bus = testcore.bus;
    try loadTestCore(with_map);
    {
        defer unload();
        const ram = memory(c.RETRO_MEMORY_SYSTEM_RAM).?;
        const sram = memory(c.RETRO_MEMORY_SAVE_RAM).?;
        const m = memoryMap().?;
        try testing.expectEqual(7, m.descriptors.len);
        try testing.expectEqualStrings(bus.named.name, std.mem.span(m.descriptors[0].@"addrspace"));

        const v: memmap.View = .{ .regions = m.regions };
        ram[3] = 0xA5;
        ram[bus.ram_page.offset] = 2;
        sram[0x105] = 0x5A;
        sram[bus.sram_page.offset + bus.sram_page.len - 1] = 1;
        try testing.expect(v.equal(bus.mirror.start + 3, &.{0xA5}));
        try testing.expect(v.equal(bus.mirror.start + 3 * bus.mirror.len + 3, &.{0xA5}));
        try testing.expect(v.equal(bus.split.start + 0x205, &.{0x5A}));
        try testing.expect(v.equal(bus.split.start + 0x305, &.{0x5A}));
        try testing.expect(v.equal(bus.ram_page.start - 1, &.{ 1, 2 }));
        try testing.expect(v.equal(bus.fixed.start, &testcore.fixed_bytes));
        try testing.expectEqualDeep(@as(?memmap.Problem, .{ .unmapped = bus.hole.start }), v.check(bus.hole.start - 1, 2, .read));
        try testing.expectEqualDeep(@as(?memmap.Problem, .{ .read_only = bus.fixed.start }), v.check(bus.fixed.start - 1, 2, .write));

        var one = [_]memmap.Descriptor{.{ .ptr = ram.ptr, .start = 0x9000, .len = 0x10 }};
        var sent: c.struct_retro_memory_map = .{ .descriptors = &one, .num_descriptors = one.len };
        try testing.expect(environment(c.RETRO_ENVIRONMENT_SET_MEMORY_MAPS, &sent));
        one[0].start = 0;
        try testing.expectEqual(1, memoryMap().?.descriptors.len);
        try testing.expectEqual(0x9000, memoryMap().?.regions[0].start);

        sent.num_descriptors = 0;
        try testing.expect(environment(c.RETRO_ENVIRONMENT_SET_MEMORY_MAPS, &sent));
        try testing.expectEqual(null, memoryMap());
        try testing.expect(environment(c.RETRO_ENVIRONMENT_SET_MEMORY_MAPS, @constCast(&c.struct_retro_memory_map{ .descriptors = &one, .num_descriptors = 1 })));
    }
    try loadTestCore(&.{});
    defer unload();
    try testing.expectEqual(null, memoryMap());
}

test "the ROM's copy: up to the limit, none beyond it or without a file" {
    const path = testConfig(&.{}).rom_path;
    try loadTestCore(&.{});
    defer unload();
    const want = rom().?;
    try testing.expectEqual(romData().?.ptr, want.ptr);

    const copy = (try copyRom(testing.allocator, testing.io, path, want.len)).?;
    defer testing.allocator.free(copy);
    try testing.expectEqualSlices(u8, want, copy);
    try testing.expectEqual(null, try copyRom(testing.allocator, testing.io, path, want.len - 1));
    try testing.expectEqual(null, try copyRom(testing.allocator, testing.io, "does-not-exist/rom", want.len));
}

test "a core can read the ROM's bytes after load" {
    try loadTestCore(&.{});
    defer unload();
    try runFrame();
    const rom_crc = std.hash.Crc32.hash(romData().?);
    const f = frame();
    for (0..32) |bit| {
        const lit = pixel(f, bit * 8, testcore.content_crc_row)[0] == 255;
        try testing.expectEqual(rom_crc >> @intCast(31 - bit) & 1 == 1, lit);
    }
}

test "60 frames twice from a fresh load are identical" {
    var a: Trace = undefined;
    var b: Trace = undefined;
    try loadTestCore(&.{});
    try runAndHash(&a, 1, 60);
    unload();
    try loadTestCore(&.{});
    try runAndHash(&b, 1, 60);
    unload();
    try testing.expectEqualSlices(u64, &a.video, &b.video);
    try testing.expectEqualSlices(u64, &a.audio, &b.audio);
    try testing.expect(a.video[0] != a.video[1]);
}

test "save at 30, restore: frames 31-60 match" {
    try loadTestCore(&.{});
    defer unload();
    var first: Trace = undefined;
    var second: Trace = undefined;
    try runAndHash(&first, 1, 30);
    const buf = try testing.allocator.alloc(u8, serializeSize());
    defer testing.allocator.free(buf);
    try serialize(buf);
    try runAndHash(&first, 31, 60);
    try unserialize(buf);
    try runAndHash(&second, 31, 60);
    try testing.expectEqualSlices(u64, first.video[30..], second.video[30..]);
    try testing.expectEqualSlices(u64, first.audio[30..], second.audio[30..]);
    try testing.expectError(error.UnserializeFailed, unserialize(buf[1..]));
}

test "the test core's tone: a sine by default, silent samples with temui_test_tone=off" {
    for ([_]bool{ false, true }) |silent| {
        try loadTestCore(if (silent) &.{.{ .key = testcore.tone_key, .value = "off" }} else &.{});
        defer unload();
        try runFrame();
        const a = drainAudio();
        try testing.expectEqual(testcore.audio_frames * 2, a.len);
        var peak: i16 = 0;
        for (a) |s| peak = @max(peak, s);
        if (silent) try testing.expectEqual(0, peak) else try testing.expect(peak > 4000);
    }
}

test "temui_test_flash=on: one color while A is held, the usual picture otherwise" {
    var buttons: Buttons = @splat(false);
    buttons[c.RETRO_DEVICE_ID_JOYPAD_A] = true;
    for ([_]bool{ false, true }) |on| {
        try loadTestCore(if (on) &.{.{ .key = testcore.flash_key, .value = "on" }} else &.{});
        defer unload();
        setInput(0, buttons);
        try runFrame();
        try testing.expectEqual(on, allOf(frame().rgb, testcore.flash_rgb));
        setInput(0, @splat(false));
        try runFrame();
        try testing.expect(!allOf(frame().rgb, testcore.flash_rgb));
    }
}

fn allOf(rgb: []const u8, color: [3]u8) bool {
    var i: usize = 0;
    while (i < rgb.len) : (i += 3) if (!std.mem.eql(u8, rgb[i..][0..3], &color)) return false;
    return true;
}

test "held button lights its box and appears in SRAM" {
    try loadTestCore(&.{});
    defer unload();
    var buttons: Buttons = @splat(false);
    buttons[c.RETRO_DEVICE_ID_JOYPAD_A] = true;
    setInput(0, buttons);
    try runFrame();
    _ = drainAudio();

    const f = frame();
    const box_y = 208;
    const a: usize = c.RETRO_DEVICE_ID_JOYPAD_A;
    try testing.expectEqual([3]u8{ 255, 255, 255 }, pixel(f, a * 16 + 5, box_y));
    try testing.expectEqual([3]u8{ 48, 48, 48 }, pixel(f, (a + 1) * 16 + 5, box_y));

    const sram = memory(c.RETRO_MEMORY_SAVE_RAM).?;
    try testing.expectEqual(testcore.sram_size, sram.len);
    try testing.expectEqual(1, testcore.sramFrames(sram));
    try testing.expectEqual(@as(u16, 1) << @intCast(a), testcore.sramButtons(sram, 0));
    try testing.expectEqual(null, memory(c.RETRO_MEMORY_VIDEO_RAM));

    setInput(0, @splat(false));
    try runFrame();
    try testing.expectEqual([3]u8{ 48, 48, 48 }, pixel(frame(), a * 16 + 5, box_y));
    try testing.expectEqual(0, testcore.sramButtons(sram, 0));
}

test "system RAM: a write shows in the next frame, and a state holds it" {
    try loadTestCore(&.{});
    defer unload();
    const ram = memory(c.RETRO_MEMORY_SYSTEM_RAM).?;
    try testing.expectEqual(testcore.ram_size, ram.len);
    try testing.expect(std.mem.allEqual(u8, ram, 0));
    try runFrame();
    try testing.expectEqual([3]u8{ 0, 0, 0 }, pixel(frame(), 100, testcore.ram_row));

    ram[0] = 0xA5;
    ram[testcore.ram_size - 1] = 7;
    const buf = try testing.allocator.alloc(u8, serializeSize());
    defer testing.allocator.free(buf);
    try serialize(buf);
    try runFrame();
    try testing.expectEqual([3]u8{ 0xA5, 0xA5, 0xA5 }, pixel(frame(), 100, testcore.ram_row));

    @memset(ram, 0);
    try unserialize(buf);
    try testing.expectEqual(0xA5, ram[0]);
    try testing.expectEqual(7, ram[testcore.ram_size - 1]);
}

test "input: each port answers from its own state; past max_ports, nothing" {
    try loadTestCore(&.{});
    defer unload();
    const a: c_uint = c.RETRO_DEVICE_ID_JOYPAD_A;
    var buttons: Buttons = @splat(false);
    buttons[a] = true;
    setInput(max_ports - 1, buttons);
    try testing.expectEqual(1, inputState(max_ports - 1, c.RETRO_DEVICE_JOYPAD, 0, a));
    try testing.expectEqual(0, inputState(0, c.RETRO_DEVICE_JOYPAD, 0, a));
    try testing.expectEqual(0, inputState(max_ports, c.RETRO_DEVICE_JOYPAD, 0, a));
    try testing.expectEqual(0, inputState(max_ports - 1, c.RETRO_DEVICE_ANALOG, 0, a));
    try testing.expectEqual(0, inputState(max_ports - 1, c.RETRO_DEVICE_JOYPAD, 0, 16));
}

test "pixel formats via the option, including the 0RGB1555 default" {
    const cases = [_]struct { value: []const u8, format: pixels.Format, grey128: [3]u8 }{
        .{ .value = "xrgb8888", .format = .xrgb8888, .grey128 = .{ 128, 128, 128 } },
        .{ .value = "rgb565", .format = .rgb565, .grey128 = .{ 132, 130, 132 } },
        .{ .value = "0rgb1555", .format = .rgb1555, .grey128 = .{ 132, 132, 132 } },
    };
    for (cases) |case| {
        try loadTestCore(&.{.{ .key = testcore.pixel_format_key, .value = case.value }});
        defer unload();
        try testing.expectEqual(case.format, pixelFormat());
        try runFrame();
        _ = drainAudio();
        try testing.expectEqual(case.grey128, pixel(frame(), 128, 180));
        try testing.expectEqual([3]u8{ 255, 255, 255 }, pixel(frame(), 255, 180));
    }
}

test "option warnings are collected at load" {
    try loadTestCore(&.{
        .{ .key = testcore.pixel_format_key, .value = "cmyk" },
        .{ .key = "temui_test_nope", .value = "1" },
    });
    defer unload();
    try testing.expectEqual(pixels.Format.xrgb8888, pixelFormat());
    try testing.expectEqual(2, optionWarnings().len);
}

test "core log lines reach the sink with their level" {
    const Capture = struct {
        var line: [256]u8 = undefined;
        var len: usize = 0;
        var level: std.log.Level = .debug;
        fn record(l: std.log.Level, msg: []const u8) void {
            const n = @min(msg.len, line.len);
            @memcpy(line[0..n], msg[0..n]);
            len = n;
            level = l;
        }
    };
    const prev = core_log.sink;
    core_log.sink = &Capture.record;
    defer core_log.sink = prev;
    try loadTestCore(&.{});
    defer unload();
    const text = Capture.line[0..Capture.len];
    try testing.expect(std.mem.startsWith(u8, text, "temui test core: loaded "));
    try testing.expect(std.mem.endsWith(u8, text, ", format xrgb8888"));
    try testing.expectEqual(std.log.Level.info, Capture.level);
}

test "unknown environment command: false, logged once; SET_HW_RENDER refused" {
    try loadTestCore(&.{});
    defer unload();
    const lv = logs.quiet();
    defer logs.restore(lv);

    const s = &state.?;
    const before = s.seen.len;
    try testing.expect(!environment(9999, null));
    try testing.expectEqual(before + 1, s.seen.len);
    try testing.expect(!environment(9999, null));
    try testing.expectEqual(before + 1, s.seen.len);

    var hw: c.struct_retro_hw_render_callback = std.mem.zeroes(c.struct_retro_hw_render_callback);
    try testing.expect(!environment(c.RETRO_ENVIRONMENT_SET_HW_RENDER, &hw));

    var dupe = false;
    try testing.expect(environment(c.RETRO_ENVIRONMENT_GET_CAN_DUPE, &dupe));
    try testing.expect(dupe);
    var dir: [*c]const u8 = null;
    try testing.expect(environment(c.RETRO_ENVIRONMENT_GET_SAVE_DIRECTORY, @ptrCast(&dir)));
    try testing.expectEqualStrings(testConfig(&.{}).save_dir, std.mem.span(dir));
    var version: c_uint = 99;
    try testing.expect(environment(c.RETRO_ENVIRONMENT_GET_CORE_OPTIONS_VERSION, &version));
    try testing.expectEqual(0, version);
    var bad_format: c.enum_retro_pixel_format = 7;
    try testing.expect(!environment(c.RETRO_ENVIRONMENT_SET_PIXEL_FORMAT, &bad_format));
}

test "a NULL frame keeps the previous one" {
    try loadTestCore(&.{});
    defer unload();
    try runFrame();
    _ = drainAudio();
    const before = std.hash.Wyhash.hash(0, frame().rgb);
    videoRefresh(null, testcore.width, testcore.height, 0);
    try testing.expectEqual(before, std.hash.Wyhash.hash(0, frame().rgb));
}
