//! The settings, resolved: built-in defaults, then `config.lua`, then
//! dotted-key flags (`schema.zig` fills it in). Built once at startup and
//! read-only after: config is read only when temui starts.
//!
//! With no file and no flags every field is its default, which is temui's
//! behavior before config existed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Backend = @import("../term/caps.zig").Backend;
const Speed = @import("../play/Pacer.zig").Speed;
const statusline = @import("../play/statusline.zig");
const keyname = @import("keyname.zig");
const map = @import("../controls/map.zig");
const schema = @import("schema.zig");

const Config = @This();

roms: Roms = .{},
input: Input = .{},
audio: Audio = .{},
video: Video = .{},
emulation: Emulation = .{},
status_line: StatusLine = .{},
log: Log = .{},
cores: Cores = .{},
saves: Saves = .{},
controls: Controls = .{},
/// Per system, where `controls` came from.
controls_from: std.EnumArray(map.System, ControlsFrom) = .initFill(.default),
/// `controls.lua`'s own value, run and validated alone: per system, the
/// mapping it saves. Null when there is no file (or it wasn't read).
controls_lua: ?OwnControls = null,
/// The config asked for module `controls` (the built-in config does).
requires_controls: bool = false,
/// Where each key's value came from, by index in `schema.keys`.
source: [schema.keys.len]Source = @splat(.default),
/// Owns every string and slice above that isn't a built-in default; null
/// until `init`.
arena: ?*ArenaAllocator = null,

pub const Source = enum { default, config, flag };

pub const Roms = struct {
    /// The browser's home, `~` expanded; null: none set.
    dir: ?[]const u8 = null,
    /// Bare `temui` opens the last ROM played.
    open_last: bool = false,
};

pub const Input = struct {
    leader: keyname.Key = .space,
    /// Always a `.ctrl` chord.
    mode_key: keyname.Key = .ctrl_bracket,
    /// A Ctrl chord or a function key: writes the quick save state.
    quick_save: keyname.Key = .{ .ctrl = 's' },
    /// A Ctrl chord or a function key: loads the quick save state.
    quick_load: keyname.Key = .{ .ctrl = 'l' },

    /// The keys a game binding can't take.
    pub fn reserved(i: Input) keyname.Reserved {
        return .{ .leader = i.leader, .mode_key = i.mode_key, .quick_save = i.quick_save, .quick_load = i.quick_load };
    }
};

pub const Audio = struct {
    volume: Volume = .last,
    /// Percent per volume up/down press, 1–100.
    step: u8 = 20,
};

pub const Volume = union(enum) {
    /// The remembered level and mute.
    last,
    /// This percent (0–100), unmuted.
    pct: u8,
};

pub const Video = struct {
    renderer: Renderer = .{},
    /// Null: the core's fps.
    present_fps: ?f64 = null,
};

/// `video.renderer`: a name, or a table of terminal → name.
pub const Renderer = struct {
    /// Null: auto.
    default: ?Backend = null,
    /// Per terminal, in name order; `name` lowercase, matched without case
    /// on XTVERSION's first word, then `TERM_PROGRAM`.
    terminals: []const Terminal = &.{},

    pub const Terminal = struct {
        name: []const u8,
        /// Null: auto.
        backend: ?Backend,
    };

    pub const Pick = struct {
        /// Null: auto.
        backend: ?Backend,
        why: Why,

        pub const Why = union(enum) {
            /// The table's entry for this terminal (its name).
            terminal: []const u8,
            /// The name, or the table's `default`.
            default,
            /// Nothing set.
            auto,
        };
    };

    /// The backend for a terminal: the table entry matching XTVERSION's
    /// first word, else `TERM_PROGRAM` (both without case), else `default`,
    /// else auto.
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
    /// With trailing slashes dropped; null: the default buildbot.
    /// `TEMUI_BUILDBOT_URL` wins over it.
    buildbot_url: ?[]const u8 = null,
};

pub const Saves = struct {
    /// The root of `saves/` and `states/`, `~` expanded and absolute; null:
    /// the data directory (`paths.dataDir`).
    dir: ?[]const u8 = null,
    /// Seconds between SRAM checks; 0: write only on unload and exit.
    autosave_interval: u32 = 10,
    /// Write a resume state on quit and load it at the next launch.
    @"resume": bool = true,
};

/// Game controls per system (item 11): a system's mapping is its built-in
/// default until `config.lua` replaces it wholesale (`source` says which).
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

/// Every system's resolved mapping.
pub fn mappings(c: *const Config) map.Mappings {
    var all: map.Mappings = undefined;
    for (std.enums.values(map.System)) |s| all.set(s, c.controlsFor(s).*);
    return all;
}

pub const ControlsFrom = enum {
    /// The built-in default.
    default,
    /// Written in the config.
    config,
    /// `controls.lua`'s value, as the config's `require` returned it.
    @"controls.lua",
};

pub const OwnControls = std.EnumArray(map.System, ?map.Mapping);

/// Whether `controls.lua` saves a mapping for `s`.
pub fn inControlsLua(c: *const Config, s: map.System) bool {
    const own = c.controls_lua orelse return false;
    return own.get(s) != null;
}

/// The config requires `controls` but resolves `s` to something other than
/// what `controls.lua` saves for it, so a remap of `s` won't apply at the
/// next start.
pub fn overridesControlsLua(c: *const Config, s: map.System) bool {
    if (!c.requires_controls) return false;
    const own = c.controls_lua orelse return false;
    const m = own.get(s) orelse return false;
    return !c.controlsFor(s).eql(&m);
}

/// The defaults, with an arena for what config and flags set. Call `deinit`.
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

/// The allocator for values the config keeps. Needs `init`.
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
    try std.testing.expectEqual(null, c.video.present_fps);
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
    // XTVERSION's first word, without case.
    var p = r.pick("WezTerm", null);
    try std.testing.expectEqual(@as(?Backend, .halfblock), p.backend);
    try std.testing.expectEqualStrings("wezterm", p.why.terminal);
    // XTVERSION beats TERM_PROGRAM.
    p = r.pick("ghostty", "WezTerm");
    try std.testing.expectEqual(@as(?Backend, .kitty), p.backend);
    // No XTVERSION match: TERM_PROGRAM.
    p = r.pick("tmux", "WezTerm");
    try std.testing.expectEqual(@as(?Backend, .halfblock), p.backend);
    // An entry may say auto.
    p = r.pick("xterm", null);
    try std.testing.expectEqual(null, p.backend);
    try std.testing.expectEqualStrings("xterm", p.why.terminal);
    // No match: default; with none, auto.
    p = r.pick(null, "Apple_Terminal");
    try std.testing.expectEqual(@as(?Backend, .ascii), p.backend);
    try std.testing.expect(p.why == .default);
    const none: Renderer = .{};
    p = none.pick("kitty", "kitty");
    try std.testing.expectEqual(null, p.backend);
    try std.testing.expect(p.why == .auto);
}
