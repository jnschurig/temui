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
    try std.testing.expect(c.emulation.speed.eql(.normal));
    try std.testing.expectEqual(null, c.video.present_fps);
    try std.testing.expectEqual(null, c.video.renderer.default);
    try std.testing.expectEqual(std.log.Level.info, c.log.level);
    try std.testing.expectEqual(@as(u8, 20), c.audio.step);
    try std.testing.expectEqual(Volume.last, c.audio.volume);
    try std.testing.expectEqual(statusline.default_layout.right.ptr, c.status_line.game.right.ptr);
    for (c.source) |s| try std.testing.expectEqual(Source.default, s);
}
