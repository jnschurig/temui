const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Backend = @import("../term/caps.zig").Backend;
const Speed = @import("../play/Pacer.zig").Speed;
const pace = @import("../audio/pace.zig");
const statusline = @import("../ui/statusline.zig");
const keyname = @import("keyname.zig");
const map = @import("../controls/map.zig");
const schema = @import("schema.zig");

const Config = @This();

roms: Roms = .{},
input: keyname.Reserved = .{},
audio: Audio = .{},
video: Video = .{},
emulation: Emulation = .{},
status_line: StatusLine = .{},
log: Log = .{},
cores: Cores = .{},
saves: Saves = .{},
controls: Controls = .{},
controls_from: std.EnumArray(map.System, ControlsFrom) = .initFill(.default),
controls_lua: ?OwnControls = null,
requires_controls: bool = false,
source: [schema.keys.len]Source = @splat(.default),
arena: ?*ArenaAllocator = null,

pub const Source = enum { default, config, flag };

pub const Roms = struct {
    dir: ?[]const u8 = null,
    open_last: bool = false,
};

pub const Audio = struct {
    volume: Volume = .last,
    step: u8 = 20,
    buffer_ms: u8 = pace.default_buffer_ms,
    period_ms: u8 = pace.default_period_ms,
};

pub const Volume = union(enum) {
    last,
    pct: u8,
};

pub const Video = struct {
    renderer: Renderer = .{},
    present_fps: PresentFps = .{},
};

pub const PresentFps = struct {
    default: ?f64 = null,
    systems: std.EnumArray(map.System, ?f64) = .initFill(null),

    pub fn of(p: *const PresentFps, s: map.System) ?f64 {
        return p.systems.get(s) orelse p.default;
    }
};

pub const Renderer = struct {
    default: ?Backend = null,
    terminals: []const Terminal = &.{},

    pub const Terminal = struct {
        name: []const u8,
        backend: ?Backend,
    };

    pub const Pick = struct {
        backend: ?Backend,
        why: Why,

        pub const Why = union(enum) {
            terminal: []const u8,
            default,
            auto,
        };
    };

    pub fn pick(r: Renderer, xtversion_name: ?[]const u8, term_program: ?[]const u8) Pick {
        for ([_]?[]const u8{ xtversion_name, term_program }) |name| {
            const n = name orelse continue;
            for (r.terminals) |t| if (std.ascii.eqlIgnoreCase(t.name, n))
                return .{ .backend = t.backend, .why = .{ .terminal = t.name } };
        }
        return if (r.default) |b| .{ .backend = b, .why = .default } else .{ .backend = null, .why = .auto };
    }
};

pub const Emulation = struct {
    speed: Speed = .normal,
};

pub const Icons = enum { auto, ascii, nerdfont };

pub const StatusLine = struct {
    icons: Icons = .auto,
    game: statusline.Layout = statusline.default_layout,
    browser: statusline.Layout = statusline.browser_layout,
};

pub const Log = struct {
    level: std.log.Level = .info,
};

pub const Cores = struct {
    buildbot_url: ?[]const u8 = null,
};

pub const Saves = struct {
    dir: ?[]const u8 = null,
    autosave_interval: u32 = 10,
    @"resume": bool = true,
};

pub const Controls = struct {
    snes: map.Mapping = map.System.snes.defaults(),
    nes: map.Mapping = map.System.nes.defaults(),
    gb: map.Mapping = map.System.gb.defaults(),
    retropad: map.Mapping = map.System.retropad.defaults(),
};

pub fn controlsFor(c: *const Config, s: map.System) *const map.Mapping {
    return switch (s) {
        inline else => |t| &@field(c.controls, @tagName(t)),
    };
}

pub fn controlsForMut(c: *Config, s: map.System) *map.Mapping {
    return switch (s) {
        inline else => |t| &@field(c.controls, @tagName(t)),
    };
}

pub fn mappings(c: *const Config) map.Mappings {
    var all: map.Mappings = undefined;
    for (std.enums.values(map.System)) |s| all.set(s, c.controlsFor(s).*);
    return all;
}

pub const ControlsFrom = enum {
    default,
    config,
    @"controls.lua",
};

pub const OwnControls = std.EnumArray(map.System, ?map.Mapping);

pub fn inControlsLua(c: *const Config, s: map.System) bool {
    const own = c.controls_lua orelse return false;
    return own.get(s) != null;
}

pub fn overridesControlsLua(c: *const Config, s: map.System) bool {
    if (!c.requires_controls) return false;
    const own = c.controls_lua orelse return false;
    const m = own.get(s) orelse return false;
    return !c.controlsFor(s).eql(&m);
}

pub fn init(gpa: Allocator) Allocator.Error!Config {
    const arena = try gpa.create(ArenaAllocator);
    arena.* = .init(gpa);
    return .{ .arena = arena };
}

pub fn deinit(c: *Config) void {
    const arena = c.arena orelse return;
    const gpa = arena.child_allocator;
    arena.deinit();
    gpa.destroy(arena);
    c.* = undefined;
}

pub fn allocator(c: *const Config) Allocator {
    return c.arena.?.allocator();
}

test "the defaults are today's behavior" {
    var c: Config = try .init(std.testing.allocator);
    defer c.deinit();
    try std.testing.expect(c.input.leader.eql(.space));
    try std.testing.expect(c.input.mode_key.eql(.{ .ctrl = ']' }));
    try std.testing.expect(c.input.quick_save.eql(.{ .ctrl = 's' }));
    try std.testing.expect(c.input.quick_load.eql(.{ .ctrl = 'l' }));
    try std.testing.expectEqual(null, c.saves.dir);
    try std.testing.expectEqual(@as(u32, 10), c.saves.autosave_interval);
    try std.testing.expect(c.saves.@"resume");
    try std.testing.expect(c.emulation.speed.eql(.normal));
    for (std.enums.values(map.System)) |s| try std.testing.expectEqual(null, c.video.present_fps.of(s));
    try std.testing.expectEqual(null, c.video.renderer.default);
    try std.testing.expectEqual(std.log.Level.info, c.log.level);
    try std.testing.expectEqual(@as(u8, 20), c.audio.step);
    try std.testing.expectEqual(Volume.last, c.audio.volume);
    try std.testing.expectEqual(statusline.default_layout.right.ptr, c.status_line.game.right.ptr);
    for (std.enums.values(map.System)) |s| {
        const want = s.defaults();
        try std.testing.expect(c.controlsFor(s).eql(&want));
    }
    for (c.source) |s| try std.testing.expectEqual(Source.default, s);
}

test "renderer: the terminal table, then default, then auto" {
    const r: Renderer = .{ .default = .ascii, .terminals = &.{
        .{ .name = "ghostty", .backend = .kitty },
        .{ .name = "wezterm", .backend = .halfblock },
        .{ .name = "xterm", .backend = null },
    } };
    var p = r.pick("WezTerm", null);
    try std.testing.expectEqual(@as(?Backend, .halfblock), p.backend);
    try std.testing.expectEqualStrings("wezterm", p.why.terminal);
    p = r.pick("ghostty", "WezTerm");
    try std.testing.expectEqual(@as(?Backend, .kitty), p.backend);
    p = r.pick("tmux", "WezTerm");
    try std.testing.expectEqual(@as(?Backend, .halfblock), p.backend);
    p = r.pick("xterm", null);
    try std.testing.expectEqual(null, p.backend);
    try std.testing.expectEqualStrings("xterm", p.why.terminal);
    p = r.pick(null, "Apple_Terminal");
    try std.testing.expectEqual(@as(?Backend, .ascii), p.backend);
    try std.testing.expect(p.why == .default);
    const none: Renderer = .{};
    p = none.pick("kitty", "kitty");
    try std.testing.expectEqual(null, p.backend);
    try std.testing.expect(p.why == .auto);
}
