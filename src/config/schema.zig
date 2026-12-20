//! The config's keys, declared once: each key's path, doc line, what it
//! accepts and how to read it (from `config.lua`'s value tree or from a
//! dotted-key flag's text); `show` writes any key's value as Lua, by its
//! type. Validation, the `--a.b` flags, the startup log of resolved values
//! and the `config init` template all come from this table, so they can't
//! drift apart.
//!
//! Validation is strict about types and values (all errors are collected,
//! not only the first) and lenient about unknown keys, which are warnings
//! with the nearest known key suggested, so a config written for a newer
//! temui still loads.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Os = std.Target.Os.Tag;
const Backend = @import("../term/caps.zig").Backend;
const statusline = @import("../ui/statusline.zig");
const path_mod = @import("../fs/path.zig");
const cores_context = @import("../cores/Context.zig");
const Fetcher = @import("../cores/Fetcher.zig");
const Config = @import("Config.zig");
const keyname = @import("keyname.zig");
const map = @import("../controls/map.zig");
const term_keys = @import("../term/keys.zig");
const term_text = @import("../term/text.zig");
const suggest = @import("suggest.zig");
const lua = @import("lua.zig");
const Value = lua.Value;
const described = lua.described;

/// How a flag's text becomes a value for `Key.apply`.
pub const Text = enum {
    /// Always a string.
    string,
    /// `true` and `false` are booleans; anything else stays a string.
    boolean,
    /// A decimal number (`2`, `-1`, `0.5`) is a number; anything else stays
    /// a string, so `max` and `last` still reach the key.
    number,
};

pub const Key = struct {
    /// `section.name`.
    path: []const u8,
    /// One line, for the template and `--help`.
    doc: []const u8,
    /// More for the template only: lines printed as comments after `doc`.
    note: ?[]const u8 = null,
    /// What the key accepts, for messages: `expected <this>, got …`.
    expected: []const u8,
    /// Settable as `--<path>`: false for keys whose value is a table.
    flag: bool = true,
    text: Text = .string,
    /// Used by `run`, `saves` and `core` too; else only by `play` and bare
    /// `temui`.
    all_commands: bool = false,
    /// Used by `run` and `saves` too (not `core`): `saves.dir`, to find a
    /// state by name.
    run_too: bool = false,
    /// Sets the key in `ctx.cfg` from `v`, or returns `error.Invalid`
    /// (with `ctx.detail` set for a problem inside a table).
    apply: *const fn (ctx: *Ctx, v: Value) Fail!void,

    pub fn section(k: Key) []const u8 {
        return k.path[0..std.mem.indexOfScalar(u8, k.path, '.').?];
    }

    pub fn name(k: Key) []const u8 {
        return k.path[std.mem.indexOfScalar(u8, k.path, '.').? + 1 ..];
    }
};

pub const Fail = error{ Invalid, OutOfMemory };

pub const Options = struct {
    /// For a leading `~` in paths.
    home: ?[]const u8 = null,
    os: Os = builtin.os.tag,
    /// `validate` ends with `crossCheck`. Startup turns it off and checks
    /// once flags are applied, so a flag can undo a clash in the file.
    cross_check: bool = true,
    /// `controls.lua`'s own value, validated on its own (`validateControlsLua`):
    /// an entry of the config's `controls` equal to its entry here came
    /// through `require "controls"` and is skipped, so its problems are
    /// reported once, against `controls.lua`.
    controls_lua: ?Value = null,
};

/// What an `apply` works with.
pub const Ctx = struct {
    cfg: *Config,
    /// Messages and other short-lived allocations.
    scratch: Allocator,
    opts: Options,
    /// The key being applied.
    path: []const u8,
    /// Before `path` in messages: the file, for a value from one other
    /// than `config.lua` (`controls.lua: `, with `path` `snes`).
    label: []const u8 = "",
    warnings: *std.ArrayList([]const u8),
    /// A problem inside the value, at `path ++ at`.
    detail: ?Detail = null,
    /// Whole messages (`path ++ at: …`), for a key that reports several
    /// problems at once; `apply` returns `error.Invalid` after adding any.
    /// Only table keys use it (they are never flags, so `path` is the
    /// prefix).
    errors: std.ArrayList([]const u8) = .empty,

    /// `why`: a reason added after the value, in parentheses.
    pub const Detail = struct { at: []const u8, expected: []const u8, got: Value, why: ?[]const u8 = null };

    /// Records a problem at `path ++ at` and returns `error.Invalid`.
    fn invalid(ctx: *Ctx, at: []const u8, expected: []const u8, got: Value) Fail {
        ctx.detail = .{ .at = at, .expected = expected, .got = got };
        return error.Invalid;
    }

    fn warn(ctx: *Ctx, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try ctx.warnings.append(ctx.scratch, try std.fmt.allocPrint(ctx.scratch, fmt, args));
    }

    /// Adds `path ++ at: <message>` to `errors`.
    fn fail(ctx: *Ctx, at: []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        const m = try std.fmt.allocPrint(ctx.scratch, fmt, args);
        try ctx.errors.append(ctx.scratch, try std.fmt.allocPrint(ctx.scratch, "{s}{s}{s}: {s}", .{ ctx.label, ctx.path, at, m }));
    }
};

pub const keys = [_]Key{
    .{
        .path = "roms.dir",
        .doc = "The browser's home directory (~ jumps there); nil: none",
        .expected = "a path",
        .apply = applyRomsDir,
    },
    boolKey("roms.open_last", "Bare temui opens the last ROM played"),
    .{
        .path = "input.leader",
        .doc = "Opens the menu; always wins over other bindings",
        .expected = keyname.expected,
        .apply = applyLeader,
    },
    .{
        .path = "input.mode_key",
        .doc = "Ctrl chord that switches between TUI mode and game mode; Esc also does, in terminals with the kitty keyboard protocol",
        .note =
        \\Warning: a chord with i, h, j, m, [, tab, enter, backspace or esc may
        \\already be a hotkey of your terminal or OS, or arrive as plain Tab,
        \\Backspace, Enter or Esc in terminals without the kitty keyboard protocol
        ,
        .expected = mode_key_expected,
        .apply = applyModeKey,
    },
    quickKeyFor("input.quick_save", "Writes the quick save state, in game and TUI mode"),
    quickKeyFor("input.quick_load", "Loads the quick save state, in game and TUI mode"),
    .{
        .path = "audio.volume",
        .doc = "\"last\": the remembered volume and mute; a number 0-100: start there, unmuted",
        .expected = "\"last\" or an integer from 0 to 100",
        .text = .number,
        .apply = applyVolume,
    },
    .{
        .path = "audio.step",
        .doc = "Percent per volume up/down press",
        .expected = "an integer from 1 to 100",
        .text = .number,
        .apply = applyStep,
    },
    .{
        .path = "video.renderer",
        .doc = "A renderer, or a table of terminal = renderer with an optional default",
        .expected = renderer_names ++ ", or a table of terminal = renderer",
        .apply = applyRenderer,
    },
    .{
        .path = "video.present_fps",
        .doc = "Draw at most this many frames per second; nil: the core's fps",
        .expected = std.fmt.comptimePrint("a number from {d} to {d}", .{ min_number, max_number }),
        .text = .number,
        .apply = applyPresentFps,
    },
    .{
        .path = "emulation.speed",
        .doc = "Starting speed: a multiple such as 0.25 or 4, or \"max\"",
        .expected = std.fmt.comptimePrint("a number from {d} to {d}, or \"max\"", .{ min_number, max_number }),
        .text = .number,
        .apply = applySpeed,
    },
    enumKey("status_line.icons", Config.Icons, "\"nerdfont\": Nerd Font symbols; \"auto\": where the terminal ships them", false),
    layoutKey("status_line.game", "The status line while playing"),
    layoutKey("status_line.browser", "The status line in the browser"),
    enumKey("log.level", std.log.Level, "The log file's level", true),
    .{
        .path = "cores.buildbot_url",
        .doc = "Where cores are downloaded from; nil: the libretro nightly buildbot. TEMUI_BUILDBOT_URL wins",
        .expected = "a URL (" ++ Fetcher.url_rule ++ ")",
        .all_commands = true,
        .apply = applyBuildbotUrl,
    },
    .{
        .path = "saves.dir",
        .doc = "Where saves and save states live; nil: the data directory",
        .expected = "an absolute path (~ expands)",
        .run_too = true,
        .apply = applySavesDir,
    },
    .{
        .path = "saves.autosave_interval",
        .doc = "Seconds between checks that write changed game saves (SRAM); 0: only on unload and quit",
        .expected = std.fmt.comptimePrint("an integer from 0 to {d}", .{max_autosave_interval}),
        .text = .number,
        .apply = applyAutosaveInterval,
    },
    boolKey("saves.resume", "Quitting a game saves its state; its next launch resumes there"),
    controlsKey(.snes),
    controlsKey(.nes),
    controlsKey(.gb),
    controlsKey(.retropad),
};

/// The top-level tables, in `keys` order.
pub const sections = blk: {
    var out: []const []const u8 = &.{};
    for (keys) |k| {
        const s = k.section();
        for (out) |o| {
            if (std.mem.eql(u8, o, s)) break;
        } else out = out ++ &[_][]const u8{s};
    }
    break :blk out;
};

/// The index of the key at `path` in `keys`.
pub fn find(path: []const u8) ?usize {
    for (keys, 0..) |k, i| if (std.mem.eql(u8, k.path, path)) return i;
    return null;
}

pub const Report = struct {
    /// `key.path: expected …, got …`, in key order.
    errors: []const []const u8,
    /// Unknown keys, each with the nearest known key when there is one.
    warnings: []const []const u8,
    /// The systems in the config's `controls` skipped as equal to
    /// `Options.controls_lua`'s.
    via_controls_lua: std.EnumSet(map.System) = .empty,
};

/// Applies `root`, the value `config.lua` returned, to `cfg`, marking each
/// key it sets as `.config`. Messages are allocated in `scratch`. With
/// errors, `cfg` is partly applied and should not be used.
pub fn validate(cfg: *Config, scratch: Allocator, root: Value, opts: Options) Allocator.Error!Report {
    var errors: std.ArrayList([]const u8) = .empty;
    var warnings: std.ArrayList([]const u8) = .empty;
    var via: std.EnumSet(map.System) = .empty;
    switch (root) {
        .table => {},
        .nil => {
            try errors.append(scratch, "the config returned nothing: end it with `return { ... }`");
            return .{ .errors = errors.items, .warnings = warnings.items };
        },
        else => {
            try errors.append(scratch, try std.fmt.allocPrint(scratch, "expected the config to return a table, got {f}", .{described(root)}));
            return .{ .errors = errors.items, .warnings = warnings.items };
        },
    }
    for (root.table) |e| {
        if (e.key != .string) {
            try warnings.append(scratch, try std.fmt.allocPrint(scratch, "[{f}]: unknown key, ignored", .{described(e.key)}));
            continue;
        }
        const sec = e.key.string;
        if (!isSection(sec)) {
            try warnings.append(scratch, try unknownKey(scratch, sec, sec, sections));
            continue;
        }
        const own: ?Value = if (std.mem.eql(u8, sec, "controls")) opts.controls_lua else null;
        // `controls = require "controls"` with a module that returned no
        // table: `controls.lua`'s own message covers it.
        if (own != null and own.?.eql(e.value) and e.value != .table) continue;
        if (e.value != .table) {
            try errors.append(scratch, try std.fmt.allocPrint(scratch, "{s}: expected a table, got {f}", .{ sec, described(e.value) }));
            continue;
        }
        for (e.value.table) |f| {
            if (own) |o| if (f.key == .string) if (o.get(f.key.string)) |ov| if (ov.eql(f.value)) {
                if (std.meta.stringToEnum(map.System, f.key.string)) |sys| via.insert(sys);
                continue;
            };
            if (f.key != .string) {
                try warnings.append(scratch, try std.fmt.allocPrint(scratch, "{s}[{f}]: unknown key, ignored", .{ sec, described(f.key) }));
                continue;
            }
            const full = try std.fmt.allocPrint(scratch, "{s}.{s}", .{ sec, f.key.string });
            const i = find(full) orelse {
                try warnings.append(scratch, try unknownKey(scratch, full, full, &key_paths));
                continue;
            };
            if (!try applyOne(cfg, scratch, i, f.value, opts, &warnings, &errors, .{ .prefix = keys[i].path })) continue;
            cfg.source[i] = .config;
        }
    }
    for (std.enums.values(map.System)) |sys| {
        if (cfg.source[controlsIndex(sys)] == .config) cfg.controls_from.set(sys, .config);
    }
    if (opts.cross_check and errors.items.len == 0) try errors.appendSlice(scratch, try crossCheck(cfg, scratch));
    return .{ .errors = errors.items, .warnings = warnings.items, .via_controls_lua = via };
}

/// Validates `root`, the value `controls.lua` returns run alone, into
/// `cfg.controls_lua`. Messages read `controls.lua: snes[2].keys.a: …`.
/// Reserved keys are left to `crossCheck`.
pub fn validateControlsLua(cfg: *Config, scratch: Allocator, root: Value, opts: Options) Allocator.Error!Report {
    var errors: std.ArrayList([]const u8) = .empty;
    var warnings: std.ArrayList([]const u8) = .empty;
    var own: Config.OwnControls = .initFill(null);
    defer cfg.controls_lua = own;
    if (root != .table) {
        try errors.append(scratch, try std.fmt.allocPrint(scratch, controls_label ++ "expected the module to return a table of systems, such as {{ snes = {{ {s} }} }}, got {f}", .{ controller_example, described(root) }));
        return .{ .errors = errors.items, .warnings = warnings.items };
    }
    for (root.table) |e| {
        if (e.key != .string) {
            try warnings.append(scratch, try std.fmt.allocPrint(scratch, controls_label ++ "[{f}]: unknown key, ignored", .{described(e.key)}));
            continue;
        }
        const sys = std.meta.stringToEnum(map.System, e.key.string) orelse {
            try warnings.append(scratch, try unknownKey(scratch, try std.fmt.allocPrint(scratch, controls_label ++ "{s}", .{e.key.string}), e.key.string, &system_names));
            continue;
        };
        // Into a scratch config: only the mapping is kept.
        var tmp: Config = .{};
        if (try applyOne(&tmp, scratch, controlsIndex(sys), e.value, opts, &warnings, &errors, .{ .prefix = controls_label ++ "", .label = controls_label, .path = e.key.string }))
            own.set(sys, tmp.controlsFor(sys).*);
    }
    return .{ .errors = errors.items, .warnings = warnings.items };
}

/// Before a message about `controls.lua`'s value.
pub const controls_label = @import("../controls/file.zig").name ++ ": ";

const system_names = blk: {
    const vs = std.enums.values(map.System);
    var out: [vs.len][]const u8 = undefined;
    for (vs, 0..) |v, i| out[i] = @tagName(v);
    break :blk out;
};

/// `config.lua`'s value layered over `controls.lua`'s (null: no such file):
/// `controls.lua` is validated alone first, then the config, skipping what
/// came through `require "controls"` unchanged, which takes `controls.lua`'s
/// mapping. `requires` says whether the config asked for the module.
pub fn validateLayered(cfg: *Config, scratch: Allocator, root: Value, controls_lua: ?Value, requires: bool, opts: Options) Allocator.Error!Report {
    cfg.requires_controls = requires;
    var own_report: Report = .{ .errors = &.{}, .warnings = &.{} };
    if (controls_lua) |v| own_report = try validateControlsLua(cfg, scratch, v, opts);
    var o = opts;
    o.controls_lua = controls_lua;
    // Cross-checked once both are in.
    o.cross_check = false;
    const report = try validate(cfg, scratch, root, o);
    var it = report.via_controls_lua.iterator();
    while (it.next()) |sys| {
        const own = cfg.controls_lua orelse break;
        // Invalid in controls.lua: its errors are already reported.
        const m = own.get(sys) orelse continue;
        cfg.controlsForMut(sys).* = m;
        cfg.source[controlsIndex(sys)] = .config;
        cfg.controls_from.set(sys, .@"controls.lua");
    }
    var errors: std.ArrayList([]const u8) = .empty;
    try errors.appendSlice(scratch, own_report.errors);
    try errors.appendSlice(scratch, report.errors);
    if (opts.cross_check and errors.items.len == 0) try errors.appendSlice(scratch, try crossCheck(cfg, scratch));
    var warnings: std.ArrayList([]const u8) = .empty;
    try warnings.appendSlice(scratch, own_report.warnings);
    try warnings.appendSlice(scratch, report.warnings);
    if (opts.cross_check) try warnings.appendSlice(scratch, try shadowedInControlsLua(cfg, scratch));
    return .{ .errors = errors.items, .warnings = warnings.items, .via_controls_lua = report.via_controls_lua };
}

/// Applies `<flag> text` to `keys[i]`, marking the key as `.flag`. `flag`
/// is the option as typed: `--emulation.speed` or an alias such as
/// `--speed`. Returns null, or the message: `--speed: expected …, got
/// "fast"`. Call `crossCheck` once every flag is applied.
pub fn applyText(cfg: *Config, scratch: Allocator, i: usize, text: []const u8, flag: []const u8, opts: Options) Allocator.Error!?[]const u8 {
    std.debug.assert(keys[i].flag);
    var warnings: std.ArrayList([]const u8) = .empty;
    var errors: std.ArrayList([]const u8) = .empty;
    if (!try applyOne(cfg, scratch, i, fromText(keys[i].text, text), opts, &warnings, &errors, .{ .prefix = flag })) return errors.items[0];
    cfg.source[i] = .flag;
    return null;
}

/// Resets every key that isn't `all_commands` or `run_too` to its
/// default: what `run` and `saves` keep of a config file.
pub fn keepRunKeys(cfg: *Config) void {
    const defaults: Config = .{};
    inline for (keys, 0..) |k, i| if (!k.all_commands and !k.run_too) {
        field(k.path, cfg).* = get(k.path, &defaults);
        cfg.source[i] = .default;
    };
    cfg.controls_from = defaults.controls_from;
}

/// Checks across keys, once every key is applied: the messages, empty when
/// there are none. The leader, the mode key and the quick save and load
/// keys must all differ, and no game binding the config wrote may be a
/// reserved key (one of those, a speed key, Esc). The built-in bindings a
/// leader shadows are only a notice (`conflicts.find`), and controls.lua's
/// are warnings (`shadowedInControlsLua`).
pub fn crossCheck(cfg: *const Config, scratch: Allocator) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    // The first is named first in the message.
    const pairs = [_][2]keyname.Reserved.Which{
        .{ .leader, .mode_key },
        .{ .quick_save, .leader },
        .{ .quick_save, .mode_key },
        .{ .quick_load, .leader },
        .{ .quick_load, .mode_key },
        .{ .quick_load, .quick_save },
    };
    for (pairs) |p| if (cfg.input.get(p[0]).eql(cfg.input.get(p[1])))
        try out.append(scratch, try std.fmt.allocPrint(scratch, "input.{t}: the same key as input.{t} ({f}); they must differ", .{ p[0], p[1], cfg.input.get(p[0]) }));
    for (std.enums.values(map.System)) |sys| {
        if (cfg.controls_from.get(sys) == .config)
            try reservedIn(cfg, scratch, &out, "controls.", @tagName(sys), cfg.controlsFor(sys), "");
    }
    return out.items;
}

/// controls.lua's bindings on reserved keys, once every key is applied,
/// whether or not the config uses it: warnings, never errors. temui writes
/// the file and its screen refuses reserved keys, so such a binding comes
/// from elsewhere: a default kept where the leader covers it, or a leader
/// changed since (`--input.leader` for one session, or `run`, which keeps
/// the default leader). The reserved key acts first in game mode, so the
/// binding only does nothing; an error would stop temui over a file its own
/// screen wrote.
pub fn shadowedInControlsLua(cfg: *const Config, scratch: Allocator) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const own = cfg.controls_lua orelse return out.items;
    for (std.enums.values(map.System)) |sys| {
        const m = own.get(sys) orelse continue;
        try reservedIn(cfg, scratch, &out, controls_label, @tagName(sys), &m, ", so it does nothing");
    }
    return out.items;
}

fn reservedIn(cfg: *const Config, scratch: Allocator, out: *std.ArrayList([]const u8), label: []const u8, sys_name: []const u8, m: *const map.Mapping, suffix: []const u8) Allocator.Error!void {
    for (m.slice(), 1..) |*c, n| for (m.system.buttons()) |b| {
        const k = c.keys.get(b) orelse continue;
        const why = keyname.reservedReason(k, cfg.input) orelse continue;
        // A reserved key set by a flag is named, as the clash may be the flag's.
        var flag: []const u8 = "";
        if (why.by) |w| if (cfg.source[reservedIndex(w)] == .flag) {
            flag = try std.fmt.allocPrint(scratch, " (--input.{t})", .{w});
        };
        try out.append(scratch, try std.fmt.allocPrint(scratch, "{s}{s}[{d}].keys.{t}: {f} is {s}{s}{s}", .{ label, sys_name, n, b, gameName(k), why.text, flag, suffix }));
    };
}

/// The index in `keys` of `input.<w>`.
pub fn reservedIndex(w: keyname.Reserved.Which) usize {
    return switch (w) {
        inline else => |t| comptime find("input." ++ @tagName(t)).?,
    };
}

/// The index in `keys` of `controls.<sys>`.
pub fn controlsIndex(sys: map.System) usize {
    return switch (sys) {
        inline else => |t| comptime find("controls." ++ @tagName(t)).?,
    };
}

/// Writes `keys[i]`'s value in `cfg` as Lua.
pub fn show(cfg: *const Config, i: usize, w: *Writer) Writer.Error!void {
    inline for (keys, 0..) |k, j| if (i == j) return writeValue(w, get(k.path, cfg));
    unreachable;
}

/// The key path nearest `name` among the flag keys, for an unknown
/// `--name` (without the dashes).
pub fn suggestFlag(name: []const u8) ?[]const u8 {
    return suggest.nearest(name, &flag_paths);
}

/// A flag's text as the value `Key.apply` takes, so a flag goes through the
/// same parser as the key in `config.lua`.
pub fn fromText(t: Text, s: []const u8) Value {
    return switch (t) {
        .string => .{ .string = s },
        .boolean => if (std.mem.eql(u8, s, "true")) .{ .boolean = true } else if (std.mem.eql(u8, s, "false")) .{ .boolean = false } else .{ .string = s },
        .number => numeric(s) orelse .{ .string = s },
    };
}

// ---- Applying one key ------------------------------------------------------

/// Where a value being applied is, for messages.
const At = struct {
    /// Before a message about the whole value: the key path, or the flag
    /// as typed.
    prefix: []const u8,
    /// `Ctx.label` and `Ctx.path`; null: the key's path.
    label: []const u8 = "",
    path: ?[]const u8 = null,
};

/// Applies `keys[i]`: true, or false with its messages added to `errors`.
fn applyOne(
    cfg: *Config,
    scratch: Allocator,
    i: usize,
    v: Value,
    opts: Options,
    warnings: *std.ArrayList([]const u8),
    errors: *std.ArrayList([]const u8),
    at: At,
) Allocator.Error!bool {
    const prefix = if (at.path) |p| try std.fmt.allocPrint(scratch, "{s}{s}", .{ at.label, p }) else at.prefix;
    var ctx: Ctx = .{ .cfg = cfg, .scratch = scratch, .opts = opts, .path = at.path orelse keys[i].path, .label = at.label, .warnings = warnings };
    keys[i].apply(&ctx, v) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {
            if (ctx.errors.items.len > 0) {
                std.debug.assert(!keys[i].flag);
                try errors.appendSlice(scratch, ctx.errors.items);
                return false;
            }
            const d = ctx.detail orelse Ctx.Detail{ .at = "", .expected = keys[i].expected, .got = v };
            try errors.append(scratch, if (d.why) |why|
                try std.fmt.allocPrint(scratch, "{s}{s}: expected {s}, got {f} ({s})", .{ prefix, d.at, d.expected, described(d.got), why })
            else
                try std.fmt.allocPrint(scratch, "{s}{s}: expected {s}, got {f}", .{ prefix, d.at, d.expected, described(d.got) }));
            return false;
        },
    };
    return true;
}

fn isSection(s: []const u8) bool {
    for (sections) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

const key_paths = blk: {
    var out: [keys.len][]const u8 = undefined;
    for (keys, 0..) |k, i| out[i] = k.path;
    break :blk out;
};

const flag_paths = blk: {
    var out: []const []const u8 = &.{};
    for (keys) |k| if (k.flag) {
        out = out ++ &[_][]const u8{k.path};
    };
    break :blk out[0..].*;
};

fn unknownKey(scratch: Allocator, shown: []const u8, name: []const u8, candidates: []const []const u8) Allocator.Error![]const u8 {
    if (suggest.nearest(name, candidates)) |s| return std.fmt.allocPrint(scratch, "{s}: unknown key, ignored (did you mean {s}?)", .{ shown, s });
    return std.fmt.allocPrint(scratch, "{s}: unknown key, ignored", .{shown});
}

// ---- Field access by path ------------------------------------------------------

fn sectionOf(comptime p: []const u8) []const u8 {
    return p[0..comptime std.mem.indexOfScalar(u8, p, '.').?];
}

fn nameOf(comptime p: []const u8) []const u8 {
    return p[comptime std.mem.indexOfScalar(u8, p, '.').? + 1..];
}

fn FieldType(comptime p: []const u8) type {
    return @FieldType(@FieldType(Config, sectionOf(p)), nameOf(p));
}

fn field(comptime p: []const u8, c: *Config) *FieldType(p) {
    return &@field(@field(c, sectionOf(p)), nameOf(p));
}

fn get(comptime p: []const u8, c: *const Config) FieldType(p) {
    return @field(@field(c, sectionOf(p)), nameOf(p));
}

// ---- Value parsers ------------------------------------------------------------

/// `-?digits(.digits?)?` or `-?.digits`: an integer when it has no '.' and
/// fits, else a float. No signs other than '-', no exponents, `inf` or
/// `nan` (as a flag's number: `positiveText`).
fn numeric(s: []const u8) ?Value {
    const body = if (s.len > 0 and s[0] == '-') s[1..] else s;
    var dots: usize = 0;
    var digits: usize = 0;
    for (body) |c| {
        if (c == '.') dots += 1 else if (std.ascii.isDigit(c)) digits += 1 else return null;
    }
    if (dots > 1 or digits == 0) return null;
    if (dots == 0) if (std.fmt.parseInt(i64, s, 10)) |n| return .{ .integer = n } else |_| {};
    return .{ .float = std.fmt.parseFloat(f64, s) catch return null };
}

fn number(v: Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

/// An integer in `lo..hi`; a float with an integral value counts (Lua's
/// `100 / 2` is `50.0`).
fn integer(v: Value, lo: i64, hi: i64) ?i64 {
    const n: i64 = switch (v) {
        .integer => |i| i,
        .float => |f| if (@floor(f) == f and f >= @as(f64, @floatFromInt(lo)) and f <= @as(f64, @floatFromInt(hi))) @intFromFloat(f) else return null,
        else => return null,
    };
    return if (n >= lo and n <= hi) n else null;
}

/// The range `--speed`, `--present-fps`, `--duration` and their config
/// keys take. Both ends keep later conversions to nanoseconds far from
/// overflow: a frame period at the smallest speed or present rate is still
/// well inside an i96.
pub const min_number: f64 = 0.001;
pub const max_number: f64 = 1_000_000;

/// A flag's text as a number from `min_number` to `max_number`: digits with
/// at most one '.', so no signs, exponents, `inf` or `nan`.
pub fn positiveText(s: []const u8) ?f64 {
    return positive(numeric(s) orelse return null);
}

/// A number from `min_number` to `max_number`.
fn positive(v: Value) ?f64 {
    const x = number(v) orelse return null;
    return if (x >= min_number and x <= max_number) x else null;
}

const renderer_names = term_text.joinList(term_text.quoted(&[_][]const u8{"auto"} ++ std.meta.fieldNames(Backend)), " or ");

/// A renderer name; null is `auto`.
fn renderer(v: Value) error{Invalid}!?Backend {
    if (v != .string) return error.Invalid;
    if (std.mem.eql(u8, v.string, "auto")) return null;
    return std.meta.stringToEnum(Backend, v.string) orelse error.Invalid;
}

const mode_key_expected = "a Ctrl chord: \"ctrl-a\" to \"ctrl-z\" (not \"ctrl-c\"), \"ctrl-[\", \"ctrl-]\", \"ctrl-\\\\\", \"ctrl-^\", \"ctrl-tab\", \"ctrl-enter\", \"ctrl-backspace\" or \"ctrl-esc\"";

/// The mode key: a Ctrl chord `keyname` accepts.
pub fn modeKey(text: []const u8) ?keyname.Key {
    const k = keyname.parse(text) orelse return null;
    return switch (k) {
        .ctrl, .ctrl_named => k,
        .char, .function => null,
    };
}

const quick_key_expected = "a Ctrl chord or a function key: \"ctrl-<key>\" (not \"ctrl-c\"), \"ctrl-<tab|enter|backspace|esc>\" or \"f1\" to \"f12\"";

/// A quick save or load key: a Ctrl chord or a function key `keyname`
/// accepts. A printable key would be typed in the explorer's prompt and
/// taken from the game.
pub fn quickKey(text: []const u8) ?keyname.Key {
    const k = keyname.parse(text) orelse return null;
    return switch (k) {
        .ctrl, .ctrl_named, .function => k,
        .char => null,
    };
}

/// The largest `saves.autosave_interval`: a day.
pub const max_autosave_interval = 86400;

/// `"a", "b" or "c"`.
fn choices(comptime E: type) []const u8 {
    return comptime term_text.joinList(term_text.quoted(std.meta.fieldNames(E)), " or ");
}

// ---- Keys ----------------------------------------------------------------------

/// A path: a non-empty string without NUL, `~` expanded.
fn pathValue(ctx: *Ctx, v: Value) Fail![]const u8 {
    if (v != .string or v.string.len == 0 or std.mem.indexOfScalar(u8, v.string, 0) != null) return error.Invalid;
    return path_mod.expandHome(ctx.cfg.allocator(), v.string, ctx.opts.home, ctx.opts.os);
}

fn applyRomsDir(ctx: *Ctx, v: Value) Fail!void {
    ctx.cfg.roms.dir = try pathValue(ctx, v);
}

fn applyLeader(ctx: *Ctx, v: Value) Fail!void {
    if (v != .string) return error.Invalid;
    ctx.cfg.input.leader = keyname.parse(v.string) orelse return refusedKey(ctx, keyname.expected, v);
}

fn applyModeKey(ctx: *Ctx, v: Value) Fail!void {
    if (v != .string) return error.Invalid;
    ctx.cfg.input.mode_key = modeKey(v.string) orelse return refusedKey(ctx, mode_key_expected, v);
}

/// `error.Invalid`, saying why when the key is a chord terminals can't
/// tell apart from another key.
fn refusedKey(ctx: *Ctx, expected: []const u8, v: Value) Fail {
    ctx.detail = .{ .at = "", .expected = expected, .got = v, .why = keyname.refusedWhy(v.string) };
    return error.Invalid;
}

fn quickKeyFor(comptime p: []const u8, comptime doc: []const u8) Key {
    const S = struct {
        fn apply(ctx: *Ctx, v: Value) Fail!void {
            if (v != .string) return error.Invalid;
            field(p, ctx.cfg).* = quickKey(v.string) orelse return refusedKey(ctx, quick_key_expected, v);
        }
    };
    return .{ .path = p, .doc = doc, .expected = quick_key_expected, .apply = S.apply };
}

/// Absolute as the browser takes it (`C:saves` is `C:\saves`), and
/// normalized, so the OS opens it as shown.
fn applySavesDir(ctx: *Ctx, v: Value) Fail!void {
    const p = try pathValue(ctx, v);
    if (!path_mod.isAbsolute(p, ctx.opts.os)) return error.Invalid;
    ctx.cfg.saves.dir = try path_mod.normalize(ctx.cfg.allocator(), p, ctx.opts.os);
}

fn applyAutosaveInterval(ctx: *Ctx, v: Value) Fail!void {
    ctx.cfg.saves.autosave_interval = @intCast(integer(v, 0, max_autosave_interval) orelse return error.Invalid);
}

fn applyVolume(ctx: *Ctx, v: Value) Fail!void {
    if (v == .string and std.mem.eql(u8, v.string, "last")) {
        ctx.cfg.audio.volume = .last;
        return;
    }
    ctx.cfg.audio.volume = .{ .pct = @intCast(integer(v, 0, 100) orelse return error.Invalid) };
}

fn applyStep(ctx: *Ctx, v: Value) Fail!void {
    ctx.cfg.audio.step = @intCast(integer(v, 1, 100) orelse return error.Invalid);
}

const once = "each terminal name, and default, once (case is ignored)";

fn applyRenderer(ctx: *Ctx, v: Value) Fail!void {
    if (v != .table) {
        ctx.cfg.video.renderer = .{ .default = try renderer(v) };
        return;
    }
    var r: Config.Renderer = .{};
    var terminals: std.ArrayList(Config.Renderer.Terminal) = .empty;
    var seen_default = false;
    for (v.table) |e| {
        if (e.key != .string or e.key.string.len == 0)
            return ctx.invalid(try std.fmt.allocPrint(ctx.scratch, "[{f}]", .{described(e.key)}), "a terminal name as the key", e.key);
        const at = try std.fmt.allocPrint(ctx.scratch, ".{s}", .{e.key.string});
        const b = renderer(e.value) catch return ctx.invalid(at, renderer_names, e.value);
        // Names are matched case-insensitively, `default` too, so each may
        // appear once in any case.
        if (std.ascii.eqlIgnoreCase(e.key.string, "default")) {
            if (seen_default) return ctx.invalid(at, once, e.key);
            seen_default = true;
            r.default = b;
        } else {
            const a = ctx.cfg.allocator();
            const name = try std.ascii.allocLowerString(a, e.key.string);
            for (terminals.items) |t| if (std.mem.eql(u8, t.name, name)) return ctx.invalid(at, once, e.key);
            try terminals.append(a, .{ .name = name, .backend = b });
        }
    }
    std.mem.sort(Config.Renderer.Terminal, terminals.items, {}, struct {
        fn lessThan(_: void, a: Config.Renderer.Terminal, b: Config.Renderer.Terminal) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    r.terminals = terminals.items;
    ctx.cfg.video.renderer = r;
}

fn applyPresentFps(ctx: *Ctx, v: Value) Fail!void {
    ctx.cfg.video.present_fps = positive(v) orelse return error.Invalid;
}

fn applySpeed(ctx: *Ctx, v: Value) Fail!void {
    if (v == .string and std.mem.eql(u8, v.string, "max")) {
        ctx.cfg.emulation.speed = .max;
        return;
    }
    ctx.cfg.emulation.speed = .{ .x = positive(v) orelse return error.Invalid };
}

fn applyBuildbotUrl(ctx: *Ctx, v: Value) Fail!void {
    if (v != .string) return error.Invalid;
    if (v.string.len == 0) {
        ctx.cfg.cores.buildbot_url = null;
        return;
    }
    const url = cores_context.baseUrl(v.string) catch return error.Invalid;
    ctx.cfg.cores.buildbot_url = try ctx.cfg.allocator().dupe(u8, url);
}

fn boolKey(comptime p: []const u8, comptime doc: []const u8) Key {
    const S = struct {
        fn apply(ctx: *Ctx, v: Value) Fail!void {
            if (v != .boolean) return error.Invalid;
            field(p, ctx.cfg).* = v.boolean;
        }
    };
    return .{ .path = p, .doc = doc, .expected = "true or false", .text = .boolean, .apply = S.apply };
}

fn enumKey(comptime p: []const u8, comptime E: type, comptime doc: []const u8, comptime all_commands: bool) Key {
    const S = struct {
        fn apply(ctx: *Ctx, v: Value) Fail!void {
            if (v != .string) return error.Invalid;
            field(p, ctx.cfg).* = std.meta.stringToEnum(E, v.string) orelse return error.Invalid;
        }
    };
    return .{ .path = p, .doc = doc, .expected = choices(E), .all_commands = all_commands, .apply = S.apply };
}

const component_expected = "a component: " ++ choices(statusline.Component);
const segments = std.meta.fieldNames(statusline.Layout);

fn layoutKey(comptime p: []const u8, comptime doc: []const u8) Key {
    const S = struct {
        fn apply(ctx: *Ctx, v: Value) Fail!void {
            if (v != .table) return error.Invalid;
            var lay = get(p, ctx.cfg);
            for (v.table) |e| {
                const seg = if (e.key == .string) e.key.string else {
                    try ctx.warn("{s}[{f}]: unknown key, ignored", .{ p, described(e.key) });
                    continue;
                };
                const known = inline for (segments) |name| {
                    if (std.mem.eql(u8, seg, name)) {
                        @field(lay, name) = try components(ctx, seg, e.value);
                        break true;
                    }
                } else false;
                if (!known) {
                    const shown = try std.fmt.allocPrint(ctx.scratch, "{s}.{s}", .{ p, seg });
                    try ctx.warnings.append(ctx.scratch, try unknownKey(ctx.scratch, shown, seg, segments));
                }
            }
            field(p, ctx.cfg).* = lay;
        }
    };
    return .{
        .path = p,
        .doc = doc,
        .expected = "a table of left, center and right component lists",
        .flag = false,
        .apply = S.apply,
    };
}

/// A list of component names, at `ctx.path ++ "." ++ seg`.
fn components(ctx: *Ctx, seg: []const u8, v: Value) Fail![]const statusline.Component {
    const at = try std.fmt.allocPrint(ctx.scratch, ".{s}", .{seg});
    if (v != .table) return ctx.invalid(at, "a list of component names", v);
    const out = try ctx.cfg.allocator().alloc(statusline.Component, v.table.len);
    for (v.table, 0..) |e, i| {
        if (e.key != .integer or e.key.integer != @as(i64, @intCast(i)) + 1) return ctx.invalid(at, "a list of component names", v);
        const c = if (e.value == .string) std.meta.stringToEnum(statusline.Component, e.value.string) else null;
        out[i] = c orelse return ctx.invalid(try std.fmt.allocPrint(ctx.scratch, "{s}[{d}]", .{ at, i + 1 }), component_expected, e.value);
    }
    return out;
}

// ---- Controls (item 11) -------------------------------------------------------

const controller_example = "{ keys = { a = \"l\", b = \"k\" } }";

fn controlsKey(comptime sys: map.System) Key {
    const p = "controls." ++ @tagName(sys);
    const S = struct {
        fn apply(ctx: *Ctx, v: Value) Fail!void {
            field(p, ctx.cfg).* = try mapping(ctx, sys, v);
        }
    };
    return .{
        .path = p,
        .doc = std.fmt.comptimePrint("Controllers for {s}: a list of 1 to {d}, each such as {s}; replaces the defaults", .{ switch (sys) {
            .snes => "SNES",
            .nes => "NES",
            .gb => "Game Boy and Game Boy Color",
            .retropad => "other systems (the full RetroPad)",
        }, sys.maxCount(), controller_example }),
        .expected = "a list of controllers, such as { " ++ controller_example ++ " }",
        .flag = false,
        .apply = S.apply,
    };
}

/// `sys`'s button names, for messages: `up, down, … or select`.
fn buttonList(sys: map.System) []const u8 {
    return switch (sys) {
        inline else => |t| comptime blk: {
            var names: []const []const u8 = &.{};
            for (t.buttons()) |b| names = names ++ &[_][]const u8{@tagName(b)};
            break :blk term_text.joinList(names, " or ");
        },
    };
}

/// A game key as a message shows it: `"k"`, `"space"`, `"lshift"`.
fn gameName(k: term_keys.Key) GameName {
    return .{ .k = k };
}

const GameName = struct {
    k: term_keys.Key,

    pub fn format(g: GameName, w: *Writer) Writer.Error!void {
        var buf: [keyname.max_game_name]u8 = undefined;
        var bw: Writer = .fixed(&buf);
        keyname.formatGame(g.k, &bw) catch unreachable; // sized for the longest
        try lua.writeString(w, bw.buffered());
    }
};

/// A `controls.<sys>` list. Collects every problem in `ctx.errors`; with
/// none, the mapping.
fn mapping(ctx: *Ctx, sys: map.System, v: Value) Fail!map.Mapping {
    if (v != .table) return error.Invalid;
    for (v.table, 1..) |e, n| if (e.key != .integer or e.key.integer != n) {
        // `{ keys = … }` alone: one controller without the list around it.
        if (v.get("keys") != null)
            ctx.detail = .{ .at = "", .expected = keys[controlsIndex(sys)].expected, .got = v, .why = "a controller without the list around it: wrap it in another { }" };
        return error.Invalid;
    };
    var m: map.Mapping = .{ .system = sys, .len = @intCast(@min(v.table.len, map.max_controllers)) };
    if (v.table.len < 1 or v.table.len > sys.maxCount())
        try ctx.fail("", "expected 1 to {d} controllers, got {d}", .{ sys.maxCount(), v.table.len });
    for (v.table[0..m.len], 0..) |e, port| try controller(ctx, &m, @intCast(port), e.value);
    if (ctx.errors.items.len > 0) return error.Invalid;
    return m;
}

/// Controller `port + 1` of `m`, from `v`.
fn controller(ctx: *Ctx, m: *map.Mapping, port: u8, v: Value) Fail!void {
    const at = try std.fmt.allocPrint(ctx.scratch, "[{d}]", .{port + 1});
    if (v != .table) return ctx.fail(at, "expected a controller such as {s}, got {f}", .{ controller_example, described(v) });
    for (v.table) |e| {
        if (e.key != .string) {
            try ctx.warn("{s}{s}{s}[{f}]: unknown key, ignored", .{ ctx.label, ctx.path, at, described(e.key) });
            continue;
        }
        if (!std.mem.eql(u8, e.key.string, "keys")) {
            const shown = try std.fmt.allocPrint(ctx.scratch, "{s}{s}{s}.{s}", .{ ctx.label, ctx.path, at, e.key.string });
            try ctx.warnings.append(ctx.scratch, try unknownKey(ctx.scratch, shown, e.key.string, &.{"keys"}));
            continue;
        }
        const kat = try std.fmt.allocPrint(ctx.scratch, "{s}.keys", .{at});
        if (e.value != .table) {
            try ctx.fail(kat, "expected a table of button = key name, such as {{ a = \"l\" }}, got {f}", .{described(e.value)});
            continue;
        }
        for (e.value.table) |b| try binding(ctx, m, port, kat, b);
    }
}

/// One `button = "key"` of controller `port + 1`, at `kat` (`[n].keys`).
fn binding(ctx: *Ctx, m: *map.Mapping, port: u8, kat: []const u8, e: lua.Entry) Fail!void {
    const sys = m.system;
    if (e.key != .string)
        return ctx.fail(try std.fmt.allocPrint(ctx.scratch, "{s}[{f}]", .{ kat, described(e.key) }), "expected a button name ({s}) as the key", .{buttonList(sys)});
    const at = try std.fmt.allocPrint(ctx.scratch, "{s}.{s}", .{ kat, e.key.string });
    const btn = std.meta.stringToEnum(map.Button, e.key.string) orelse
        return ctx.fail(at, "unknown button; {t} has {s}", .{ sys, buttonList(sys) });
    if (!sys.has(btn)) return ctx.fail(at, "{t} has no {t} button; it has {s}", .{ sys, btn, buttonList(sys) });
    if (e.value != .string) return ctx.fail(at, "expected {s}, got {f}", .{ keyname.expected_game, described(e.value) });
    const k = keyname.parseGame(e.value.string) orelse {
        const chord = if (keyname.parse(e.value.string)) |p| p == .ctrl or p == .ctrl_named else false;
        return ctx.fail(at, "expected {s}, got {f}{s}", .{ keyname.expected_game, described(e.value), if (chord) " (chords can't be bound)" else "" });
    };
    if (keyname.bindable(k)) |why| return ctx.fail(at, "expected {s}, got {f} ({s})", .{ keyname.expected_game, described(e.value), why });
    if (m.find(k)) |other| {
        if (other.port != port or other.button != btn)
            return ctx.fail(at, "{f} is also on {s}[{d}].keys.{t}; a key presses one button", .{ gameName(k), ctx.path, other.port + 1, other.button });
    }
    if (keyname.usShifted(k))
        try ctx.warn("{s}{s}{s}: {f} is typed with Shift on US keyboards; it matches only where the terminal reports it without Shift", .{ ctx.label, ctx.path, at, gameName(k) });
    m.controllers[port].keys.set(btn, k);
}

// ---- Writing values as Lua ---------------------------------------------------

/// Writes a config value as Lua, by its type: the template, the startup log
/// and tests use it. A union writes its payload, or its tag as a string when
/// it has none (`emulation.speed`: `2` or `"max"`).
fn writeValue(w: *Writer, v: anytype) Writer.Error!void {
    const T = @TypeOf(v);
    if (T == keyname.Key) {
        var buf: [16]u8 = undefined;
        return lua.writeString(w, std.fmt.bufPrint(&buf, "{f}", .{v}) catch unreachable);
    }
    if (T == ?Backend) return w.print("\"{s}\"", .{if (v) |b| @tagName(b) else "auto"});
    if (T == []const u8) return lua.writeString(w, v);
    if (T == Config.Renderer) {
        if (v.terminals.len == 0) return writeValue(w, v.default);
        try w.writeAll("{ default = ");
        try writeValue(w, v.default);
        for (v.terminals) |t| {
            try w.writeAll(", ");
            try lua.writeKey(w, t.name);
            try w.writeAll(" = ");
            try writeValue(w, t.backend);
        }
        return w.writeAll(" }");
    }
    if (T == map.Mapping) {
        // `{ { keys = { up = "e", … } }, { keys = {} } }`, buttons in the
        // system's display order.
        try w.writeAll("{ ");
        for (v.slice(), 0..) |*c, n| {
            if (n > 0) try w.writeAll(", ");
            try w.writeAll("{ keys = {");
            var first = true;
            for (v.system.buttons()) |b| {
                const k = c.keys.get(b) orelse continue;
                try w.print("{s} {t} = {f}", .{ if (first) "" else ",", b, gameName(k) });
                first = false;
            }
            try w.writeAll(if (first) "} }" else " } }");
        }
        return w.writeAll(" }");
    }
    if (T == statusline.Layout) {
        try w.writeAll("{ ");
        inline for (segments, 0..) |seg, i| {
            if (i > 0) try w.writeAll(", ");
            try w.writeAll(seg ++ " = {");
            for (@field(v, seg), 0..) |comp, j| try w.print("{s} \"{t}\"", .{ if (j == 0) "" else ",", comp });
            try w.writeAll(if (@field(v, seg).len == 0) "}" else " }");
        }
        return w.writeAll(" }");
    }
    switch (@typeInfo(T)) {
        .bool => return w.writeAll(if (v) "true" else "false"),
        .int, .float => return w.print("{d}", .{v}),
        .@"enum" => return w.print("\"{t}\"", .{v}),
        .optional => return if (v) |x| writeValue(w, x) else w.writeAll("nil"),
        .@"union" => switch (v) {
            inline else => |payload, tag| return if (@TypeOf(payload) == void) w.print("\"{t}\"", .{tag}) else writeValue(w, payload),
        },
        else => @compileError("no Lua form for " ++ @typeName(T)),
    }
}

// ---- Tests ---------------------------------------------------------------------

const testing = std.testing;

/// Test-only: what `checkForTest` returns.
pub const Checked = struct {
    arena: std.heap.ArenaAllocator,
    cfg: Config,
    report: Report,

    pub fn deinit(c: *Checked) void {
        c.cfg.deinit();
        c.arena.deinit();
    }
};

/// Test-only: how `checkForTest` runs the source.
pub const CheckOptions = struct {
    /// `lua.Options`' fields of the same names.
    module_dir: ?[]const u8 = null,
    empty_modules: []const []const u8 = &.{},
};

/// Test-only: runs `source` as `config.lua` and validates what it returns,
/// for Linux with home `/h`.
pub fn checkForTest(source: []const u8, opts: CheckOptions) !Checked {
    var c: Checked = .{ .arena = .init(testing.allocator), .cfg = try .init(testing.allocator), .report = undefined };
    errdefer c.deinit();
    const a = c.arena.allocator();
    const res = try lua.run(testing.io, a, .{ .source = source, .name = "config.lua", .module_dir = opts.module_dir, .empty_modules = opts.empty_modules });
    const v = switch (res.outcome) {
        .value => |v| v,
        .failed => |m| {
            std.debug.print("lua failed: {s}\n", .{m});
            return error.TestUnexpectedResult;
        },
    };
    c.report = try validate(&c.cfg, a, v, .{ .home = "/h", .os = .linux });
    return c;
}

/// Test-only: `show`'s text for the key at `p`, in a static buffer that the
/// next call overwrites.
pub fn showForTest(cfg: *const Config, p: []const u8) ![]const u8 {
    const S = struct {
        var buf: [512]u8 = undefined;
    };
    var w: Writer = .fixed(&S.buf);
    try show(cfg, find(p).?, &w);
    return w.buffered();
}

/// Test-only: fails, printing the report, unless it has exactly `errors`
/// and `warnings`.
pub fn expectReport(c: *const Checked, errors: []const []const u8, warnings: []const []const u8) !void {
    errdefer {
        for (c.report.errors) |e| std.debug.print("error: {s}\n", .{e});
        for (c.report.warnings) |e| std.debug.print("warning: {s}\n", .{e});
    }
    try testing.expectEqual(errors.len, c.report.errors.len);
    for (errors, c.report.errors) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expectEqual(warnings.len, c.report.warnings.len);
    for (warnings, c.report.warnings) |want, got| try testing.expectEqualStrings(want, got);
}

/// `return { <section> = { <name> = <lua> } }` for `p = section.name`.
fn sourceFor(buf: []u8, p: []const u8, value_lua: []const u8) ![]const u8 {
    const k = keys[find(p).?];
    return std.fmt.bufPrint(buf, "return {{ {s} = {{ {s} = {s} }} }}", .{ k.section(), k.name(), value_lua });
}

test "renderer_names lists auto and every backend" {
    try testing.expectEqualStrings("\"auto\", \"kitty\", \"halfblock\" or \"ascii\"", renderer_names);
}

test "every key: its default" {
    var c: Config = try .init(testing.allocator);
    defer c.deinit();
    const want = [_]struct { []const u8, []const u8 }{
        .{ "roms.dir", "nil" },
        .{ "roms.open_last", "false" },
        .{ "input.leader", "\"space\"" },
        .{ "input.mode_key", "\"ctrl-]\"" },
        .{ "input.quick_save", "\"ctrl-s\"" },
        .{ "input.quick_load", "\"ctrl-l\"" },
        .{ "audio.volume", "\"last\"" },
        .{ "audio.step", "20" },
        .{ "video.renderer", "\"auto\"" },
        .{ "video.present_fps", "nil" },
        .{ "emulation.speed", "1" },
        .{ "status_line.icons", "\"auto\"" },
        .{ "status_line.game", "{ left = { \"mode\", \"flags\", \"hint\" }, center = { \"game\", \"detailed_stats\" }, right = { \"audio\", \"basic_stats\" } }" },
        .{ "status_line.browser", "{ left = { \"mode\", \"flags\", \"hint\" }, center = { \"game\" }, right = { \"counts\" } }" },
        .{ "log.level", "\"info\"" },
        .{ "cores.buildbot_url", "nil" },
        .{ "saves.dir", "nil" },
        .{ "saves.autosave_interval", "10" },
        .{ "saves.resume", "true" },
        .{ "controls.snes", "{ { keys = { up = \"e\", down = \"d\", left = \"s\", right = \"f\", a = \"l\", b = \"k\", x = \"i\", y = \"j\", l = \"a\", r = \";\", start = \"h\", select = \"g\" } }, { keys = {} } }" },
        .{ "controls.nes", "{ { keys = { up = \"e\", down = \"d\", left = \"s\", right = \"f\", a = \"l\", b = \"k\", start = \"h\", select = \"g\" } }, { keys = {} } }" },
        .{ "controls.gb", "{ { keys = { up = \"e\", down = \"d\", left = \"s\", right = \"f\", a = \"l\", b = \"k\", start = \"h\", select = \"g\" } } }" },
        .{ "controls.retropad", "{ { keys = { up = \"e\", down = \"d\", left = \"s\", right = \"f\", a = \"l\", b = \"k\", x = \"i\", y = \"j\", l = \"a\", r = \";\", start = \"h\", select = \"g\" } } }" },
    };
    try testing.expectEqual(keys.len, want.len);
    for (want) |w| try testing.expectEqualStrings(w[1], try showForTest(&c, w[0]));
    // An empty config changes nothing.
    var e = try checkForTest("return {}", .{});
    defer e.deinit();
    try expectReport(&e, &.{}, &.{});
    for (want) |w| try testing.expectEqualStrings(w[1], try showForTest(&e.cfg, w[0]));
}

test "every key: a valid value in the config" {
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "roms.dir", "'~/roms'", "\"/h/roms\"" },
        .{ "roms.dir", "'/abs/José; x'", "\"/abs/José; x\"" },
        .{ "roms.open_last", "true", "true" },
        .{ "input.leader", "','", "\",\"" },
        .{ "input.leader", "'F1'", "\"f1\"" },
        .{ "input.leader", "'ctrl-g'", "\"ctrl-g\"" },
        .{ "input.mode_key", "'Ctrl-K'", "\"ctrl-k\"" },
        .{ "input.quick_save", "'F5'", "\"f5\"" },
        .{ "input.quick_save", "'ctrl+tab'", "\"ctrl-tab\"" },
        .{ "input.quick_load", "'ctrl-o'", "\"ctrl-o\"" },
        .{ "audio.volume", "60", "60" },
        .{ "audio.volume", "0", "0" },
        .{ "audio.volume", "100 / 2", "50" },
        .{ "audio.volume", "'last'", "\"last\"" },
        .{ "audio.step", "30", "30" },
        .{ "audio.step", "1", "1" },
        .{ "video.renderer", "'halfblock'", "\"halfblock\"" },
        .{ "video.renderer", "'auto'", "\"auto\"" },
        .{ "video.renderer", "{ WezTerm = 'halfblock', default = 'ascii', ['my term'] = 'auto' }", "{ default = \"ascii\", [\"my term\"] = \"auto\", wezterm = \"halfblock\" }" },
        .{ "video.renderer", "{ kitty = 'kitty' }", "{ default = \"auto\", kitty = \"kitty\" }" },
        .{ "video.renderer", "{ Default = 'ascii' }", "\"ascii\"" },
        .{ "video.present_fps", "30", "30" },
        .{ "video.present_fps", "0.5", "0.5" },
        .{ "emulation.speed", "2", "2" },
        .{ "emulation.speed", "0.25", "0.25" },
        .{ "emulation.speed", "'max'", "\"max\"" },
        .{ "status_line.icons", "'nerdfont'", "\"nerdfont\"" },
        .{ "status_line.game", "{ left = { 'mode' }, right = {} }", "{ left = { \"mode\" }, center = { \"game\", \"detailed_stats\" }, right = {} }" },
        .{ "status_line.browser", "{ center = { 'counts', 'game' } }", "{ left = { \"mode\", \"flags\", \"hint\" }, center = { \"counts\", \"game\" }, right = { \"counts\" } }" },
        .{ "log.level", "'debug'", "\"debug\"" },
        .{ "log.level", "'err'", "\"err\"" },
        .{ "cores.buildbot_url", "'https://mirror.example/nightly/'", "\"https://mirror.example/nightly\"" },
        .{ "cores.buildbot_url", "''", "nil" },
        .{ "saves.dir", "'~/saves'", "\"/h/saves\"" },
        .{ "saves.dir", "'/abs/dir'", "\"/abs/dir\"" },
        .{ "saves.autosave_interval", "0", "0" },
        .{ "saves.autosave_interval", "86400", "86400" },
        .{ "saves.autosave_interval", "60 / 2", "30" },
        .{ "saves.resume", "false", "false" },
        .{ "controls.gb", "{ { keys = { a = 'L', start = 'Enter', select = 'rshift' } }, {} }", "{ { keys = { a = \"l\", start = \"enter\", select = \"rshift\" } }, { keys = {} } }" },
        .{ "controls.nes", "{ {}, { keys = { up = 'up', b = 'end', a = 'F5' } } }", "{ { keys = {} }, { keys = { up = \"up\", a = \"f5\", b = \"end\" } } }" },
        .{ "controls.retropad", "{ { keys = { a = \"'\", b = '\\\\' } } }", "{ { keys = { a = \"'\", b = \"\\\\\" } } }" },
    };
    for (cases) |cs| {
        var buf: [256]u8 = undefined;
        var c = try checkForTest(try sourceFor(&buf, cs[0], cs[1]), .{});
        defer c.deinit();
        try expectReport(&c, &.{}, &.{});
        try testing.expectEqualStrings(cs[2], try showForTest(&c.cfg, cs[0]));
        try testing.expectEqual(Config.Source.config, c.cfg.source[find(cs[0]).?]);
    }
}

test "every key: an invalid value in the config" {
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "roms.dir", "42", "roms.dir: expected a path, got 42" },
        .{ "roms.dir", "''", "roms.dir: expected a path, got \"\"" },
        .{ "roms.open_last", "'yes'", "roms.open_last: expected true or false, got \"yes\"" },
        .{ "input.leader", "42", "input.leader: expected " ++ keyname.expected ++ ", got 42" },
        .{ "input.leader", "'esc'", "input.leader: expected " ++ keyname.expected ++ ", got \"esc\"" },
        .{ "input.leader", "'ctrl-c'", "input.leader: expected " ++ keyname.expected ++ ", got \"ctrl-c\" (reserved for quitting; it can't be used)" },
        .{ "input.mode_key", "'f1'", "input.mode_key: expected " ++ mode_key_expected ++ ", got \"f1\"" },
        .{ "input.mode_key", "'ctrl+c'", "input.mode_key: expected " ++ mode_key_expected ++ ", got \"ctrl+c\" (reserved for quitting; it can't be used)" },
        .{ "input.mode_key", "'ctrl-tabs'", "input.mode_key: expected " ++ mode_key_expected ++ ", got \"ctrl-tabs\"" },
        .{ "input.quick_save", "'s'", "input.quick_save: expected " ++ quick_key_expected ++ ", got \"s\"" },
        .{ "input.quick_save", "'space'", "input.quick_save: expected " ++ quick_key_expected ++ ", got \"space\"" },
        .{ "input.quick_load", "'ctrl-c'", "input.quick_load: expected " ++ quick_key_expected ++ ", got \"ctrl-c\" (reserved for quitting; it can't be used)" },
        .{ "input.quick_load", "true", "input.quick_load: expected " ++ quick_key_expected ++ ", got true" },
        .{ "saves.dir", "'rel/dir'", "saves.dir: expected an absolute path (~ expands), got \"rel/dir\"" },
        .{ "saves.dir", "''", "saves.dir: expected an absolute path (~ expands), got \"\"" },
        .{ "saves.dir", "1", "saves.dir: expected an absolute path (~ expands), got 1" },
        .{ "saves.dir", "'~user/x'", "saves.dir: expected an absolute path (~ expands), got \"~user/x\"" },
        .{ "saves.autosave_interval", "-1", "saves.autosave_interval: expected an integer from 0 to 86400, got -1" },
        .{ "saves.autosave_interval", "86401", "saves.autosave_interval: expected an integer from 0 to 86400, got 86401" },
        .{ "saves.autosave_interval", "1.5", "saves.autosave_interval: expected an integer from 0 to 86400, got 1.5" },
        .{ "saves.autosave_interval", "'10'", "saves.autosave_interval: expected an integer from 0 to 86400, got \"10\"" },
        .{ "saves.resume", "1", "saves.resume: expected true or false, got 1" },
        .{ "audio.volume", "101", "audio.volume: expected \"last\" or an integer from 0 to 100, got 101" },
        .{ "audio.volume", "50.5", "audio.volume: expected \"last\" or an integer from 0 to 100, got 50.5" },
        .{ "audio.volume", "'loud'", "audio.volume: expected \"last\" or an integer from 0 to 100, got \"loud\"" },
        .{ "audio.step", "0", "audio.step: expected an integer from 1 to 100, got 0" },
        .{ "audio.step", "true", "audio.step: expected an integer from 1 to 100, got true" },
        .{ "video.renderer", "'sixel'", "video.renderer: expected " ++ renderer_names ++ ", or a table of terminal = renderer, got \"sixel\"" },
        .{ "video.renderer", "{ wezterm = 'sixel' }", "video.renderer.wezterm: expected " ++ renderer_names ++ ", got \"sixel\"" },
        .{ "video.renderer", "{ 'kitty' }", "video.renderer[1]: expected a terminal name as the key, got 1" },
        .{ "video.present_fps", "0", "video.present_fps: expected a number from 0.001 to 1000000, got 0" },
        .{ "video.present_fps", "'max'", "video.present_fps: expected a number from 0.001 to 1000000, got \"max\"" },
        .{ "emulation.speed", "'fast'", "emulation.speed: expected a number from 0.001 to 1000000, or \"max\", got \"fast\"" },
        .{ "emulation.speed", "-1", "emulation.speed: expected a number from 0.001 to 1000000, or \"max\", got -1" },
        .{ "emulation.speed", "0/0", "emulation.speed: expected a number from 0.001 to 1000000, or \"max\", got nan" },
        .{ "emulation.speed", "print", "emulation.speed: expected a number from 0.001 to 1000000, or \"max\", got a function" },
        .{ "status_line.icons", "'emoji'", "status_line.icons: expected \"auto\", \"ascii\" or \"nerdfont\", got \"emoji\"" },
        .{ "status_line.game", "'mode'", "status_line.game: expected a table of left, center and right component lists, got \"mode\"" },
        .{ "status_line.game", "{ left = 'mode' }", "status_line.game.left: expected a list of component names, got \"mode\"" },
        .{ "status_line.game", "{ left = { x = 'mode' } }", "status_line.game.left: expected a list of component names, got a table" },
        .{ "status_line.game", "{ right = { 'audio', 'volume' } }", "status_line.game.right[2]: expected " ++ component_expected ++ ", got \"volume\"" },
        .{ "log.level", "'verbose'", "log.level: expected \"err\", \"warn\", \"info\" or \"debug\", got \"verbose\"" },
        .{ "cores.buildbot_url", "'http://mirror.example'", "cores.buildbot_url: expected a URL (" ++ Fetcher.url_rule ++ "), got \"http://mirror.example\"" },
    };
    for (cases) |cs| {
        var buf: [256]u8 = undefined;
        var c = try checkForTest(try sourceFor(&buf, cs[0], cs[1]), .{});
        defer c.deinit();
        errdefer std.debug.print("case: {s} = {s}\n", .{ cs[0], cs[1] });
        try expectReport(&c, &.{cs[2]}, &.{});
    }
}

test "every flag key: valid and invalid text" {
    const cases = [_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ "roms.dir", "~/r", "\"/h/r\"" },
        .{ "roms.dir", "", null },
        .{ "roms.open_last", "true", "true" },
        .{ "roms.open_last", "1", null },
        .{ "input.leader", ",", "\",\"" },
        .{ "input.leader", "enter", null },
        .{ "input.mode_key", "ctrl-a", "\"ctrl-a\"" },
        .{ "input.mode_key", "Ctrl+Tab", "\"ctrl-tab\"" },
        .{ "input.mode_key", "ctrl-enter", "\"ctrl-enter\"" },
        .{ "input.mode_key", "ctrl-m", "\"ctrl-m\"" },
        .{ "input.mode_key", "a", null },
        .{ "input.mode_key", "f1", null },
        .{ "input.quick_save", "f12", "\"f12\"" },
        .{ "input.quick_save", "ctrl-enter", "\"ctrl-enter\"" },
        .{ "input.quick_save", ",", null },
        .{ "input.quick_load", "Ctrl-L", "\"ctrl-l\"" },
        .{ "input.quick_load", "f13", null },
        .{ "audio.volume", "40", "40" },
        .{ "audio.volume", "last", "\"last\"" },
        .{ "audio.volume", "-5", null },
        .{ "audio.step", "25", "25" },
        .{ "audio.step", "25.0", "25" },
        .{ "audio.step", "1e1", null },
        .{ "video.renderer", "ascii", "\"ascii\"" },
        .{ "video.renderer", "2", null },
        .{ "video.present_fps", ".5", "0.5" },
        .{ "video.present_fps", "inf", null },
        .{ "emulation.speed", "max", "\"max\"" },
        .{ "emulation.speed", "4", "4" },
        .{ "emulation.speed", "fast", null },
        .{ "status_line.icons", "ascii", "\"ascii\"" },
        .{ "status_line.icons", "Ascii", null },
        .{ "log.level", "warn", "\"warn\"" },
        .{ "log.level", "3", null },
        .{ "cores.buildbot_url", "https://m.example/x", "\"https://m.example/x\"" },
        .{ "cores.buildbot_url", "ftp://x", null },
        .{ "saves.dir", "~", "\"/h\"" },
        .{ "saves.dir", "/s/", "\"/s\"" },
        .{ "saves.dir", "/s/./a/../b", "\"/s/b\"" },
        .{ "saves.dir", "s", null },
        .{ "saves.autosave_interval", "5", "5" },
        .{ "saves.autosave_interval", "max", null },
        .{ "saves.resume", "false", "false" },
        .{ "saves.resume", "no", null },
    };
    for (cases) |cs| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var cfg: Config = try .init(testing.allocator);
        defer cfg.deinit();
        const i = find(cs[0]).?;
        const flag = try std.fmt.allocPrint(arena.allocator(), "--{s}", .{cs[0]});
        const msg = try applyText(&cfg, arena.allocator(), i, cs[1], flag, .{ .home = "/h", .os = .linux });
        if (cs[2]) |want| {
            if (msg) |m| std.debug.print("{s}\n", .{m});
            try testing.expectEqual(null, msg);
            try testing.expectEqualStrings(want, try showForTest(&cfg, cs[0]));
            try testing.expectEqual(Config.Source.flag, cfg.source[i]);
        } else {
            const m = msg orelse return error.TestUnexpectedResult;
            try testing.expect(std.mem.startsWith(u8, m, try std.fmt.allocPrint(arena.allocator(), "--{s}: expected ", .{cs[0]})));
            try testing.expectEqual(Config.Source.default, cfg.source[i]);
        }
    }
    // The message a config would give, prefixed by the flag.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var cfg: Config = try .init(testing.allocator);
    defer cfg.deinit();
    try testing.expectEqualStrings(
        "--emulation.speed: expected a number from 0.001 to 1000000, or \"max\", got \"fast\"",
        (try applyText(&cfg, arena.allocator(), find("emulation.speed").?, "fast", "--emulation.speed", .{})).?,
    );
}

test "saves.dir on Windows: a drive letter is enough, a rooted path without one isn't, stored normalized" {
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "C:saves", "\"C:\\\\saves\"" },
        .{ "c:/a//b/", "\"C:\\\\a\\\\b\"" },
        .{ "\\\\srv\\share\\s", "\"\\\\\\\\srv\\\\share\\\\s\"" },
        .{ "\\saves", null },
        .{ "saves", null },
    };
    for (cases) |cs| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var cfg: Config = try .init(testing.allocator);
        defer cfg.deinit();
        const msg = try applyText(&cfg, arena.allocator(), find("saves.dir").?, cs[0], "--saves.dir", .{ .os = .windows });
        if (cs[1]) |want| {
            try testing.expectEqual(null, msg);
            try testing.expectEqualStrings(want, try showForTest(&cfg, "saves.dir"));
        } else try testing.expect(msg != null);
    }
}

test "only table-valued keys are not flags" {
    for (keys) |k| try testing.expectEqual(!std.mem.startsWith(u8, k.path, "status_line.game") and
        !std.mem.startsWith(u8, k.path, "status_line.browser") and
        !std.mem.startsWith(u8, k.path, "controls."), k.flag);
    try testing.expectEqualStrings("emulation.speed", suggestFlag("emulation.sped").?);
    try testing.expectEqualStrings("log.level", suggestFlag("log.levle").?);
    try testing.expectEqual(null, suggestFlag("status_line.gme"));
    try testing.expectEqual(null, suggestFlag("bogus"));
}

test "all errors are reported together" {
    var c = try checkForTest(
        \\return {
        \\  audio = { step = 0, volume = 'loud' },
        \\  emulation = { speed = 'fast' },
        \\  video = 3,
        \\}
    , .{});
    defer c.deinit();
    try expectReport(&c, &.{
        "audio.step: expected an integer from 1 to 100, got 0",
        "audio.volume: expected \"last\" or an integer from 0 to 100, got \"loud\"",
        "emulation.speed: expected a number from 0.001 to 1000000, or \"max\", got \"fast\"",
        "video: expected a table, got 3",
    }, &.{});
}

test "unknown keys are warnings, with the nearest key" {
    var c = try checkForTest(
        \\return {
        \\  audo = {},
        \\  audio = { volum = 50, step = 30, loudness = 1, [1] = 2 },
        \\  status_line = { game = { centre = {}, left = { 'mode' } } },
        \\  newthing = { x = 1 },
        \\  'positional',
        \\}
    , .{});
    defer c.deinit();
    try expectReport(&c, &.{}, &.{
        "[1]: unknown key, ignored",
        "audio[1]: unknown key, ignored",
        "audio.loudness: unknown key, ignored",
        "audio.volum: unknown key, ignored (did you mean audio.volume?)",
        "audo: unknown key, ignored (did you mean audio?)",
        "newthing: unknown key, ignored",
        "status_line.game.centre: unknown key, ignored (did you mean center?)",
    });
    // Known keys beside them still apply.
    try testing.expectEqual(@as(u8, 30), c.cfg.audio.step);
    try testing.expectEqual(@as(usize, 1), c.cfg.status_line.game.left.len);
}

test "the config must return a table" {
    var c = try checkForTest("local x = 1", .{});
    defer c.deinit();
    try expectReport(&c, &.{"the config returned nothing: end it with `return { ... }`"}, &.{});
    var d = try checkForTest("return 'x'", .{});
    defer d.deinit();
    try expectReport(&d, &.{"expected the config to return a table, got \"x\""}, &.{});
}

test "the leader and the mode key must differ" {
    var c = try checkForTest("return { input = { leader = 'ctrl-]' } }", .{});
    defer c.deinit();
    try expectReport(&c, &.{"input.leader: the same key as input.mode_key (ctrl-]); they must differ"}, &.{});
    var d = try checkForTest("return { input = { leader = 'ctrl-g', mode_key = 'ctrl-k' } }", .{});
    defer d.deinit();
    try expectReport(&d, &.{}, &.{});
    // Checked again after flags.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(null, try applyText(&d.cfg, arena.allocator(), find("input.mode_key").?, "ctrl-g", "--input.mode_key", .{}));
    try testing.expectEqual(1, (try crossCheck(&d.cfg, arena.allocator())).len);
}

test "the quick keys must differ from the leader, the mode key and each other" {
    var c = try checkForTest("return { input = { leader = 'f5', quick_save = 'f5', quick_load = 'ctrl-]' } }", .{});
    defer c.deinit();
    try expectReport(&c, &.{
        "input.quick_save: the same key as input.leader (f5); they must differ",
        "input.quick_load: the same key as input.mode_key (ctrl-]); they must differ",
    }, &.{});
    var d = try checkForTest("return { input = { quick_save = 'ctrl-l' } }", .{});
    defer d.deinit();
    try expectReport(&d, &.{"input.quick_load: the same key as input.quick_save (ctrl-l); they must differ"}, &.{});
    var e = try checkForTest("return { input = { quick_save = 'f5', quick_load = 'f9' } }", .{});
    defer e.deinit();
    try expectReport(&e, &.{}, &.{});
}

const controls_expected = "a list of controllers, such as { " ++ controller_example ++ " }";

test "controls: every error, with its key path" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "{ snes = 'x' }", "controls.snes: expected " ++ controls_expected ++ ", got \"x\"" },
        .{ "{ snes = { keys = { a = 'l' } } }", "controls.snes: expected " ++ controls_expected ++ ", got a table (a controller without the list around it: wrap it in another { })" },
        .{ "{ snes = {} }", "controls.snes: expected 1 to 5 controllers, got 0" },
        .{ "{ gb = { {}, {}, {} } }", "controls.gb: expected 1 to 2 controllers, got 3" },
        .{ "{ nes = { 3 } }", "controls.nes[1]: expected a controller such as " ++ controller_example ++ ", got 3" },
        .{ "{ nes = { { keys = 'l' } } }", "controls.nes[1].keys: expected a table of button = key name, such as { a = \"l\" }, got \"l\"" },
        .{ "{ nes = { { keys = { 'l' } } } }", "controls.nes[1].keys[1]: expected a button name (up, down, left, right, a, b, start or select) as the key" },
        .{ "{ nes = { { keys = { jump = 'l' } } } }", "controls.nes[1].keys.jump: unknown button; nes has up, down, left, right, a, b, start or select" },
        .{ "{ nes = { { keys = { A = 'l' } } } }", "controls.nes[1].keys.A: unknown button; nes has up, down, left, right, a, b, start or select" },
        .{ "{ nes = { { keys = { x = 'l' } } } }", "controls.nes[1].keys.x: nes has no x button; it has up, down, left, right, a, b, start or select" },
        .{ "{ gb = { { keys = { l2 = 'l' } } } }", "controls.gb[1].keys.l2: gb has no l2 button; it has up, down, left, right, a, b, start or select" },
        .{ "{ snes = { { keys = { a = 1 } } } }", "controls.snes[1].keys.a: expected " ++ keyname.expected_game ++ ", got 1" },
        .{ "{ snes = { { keys = { a = 'ab' } } } }", "controls.snes[1].keys.a: expected " ++ keyname.expected_game ++ ", got \"ab\"" },
        .{ "{ snes = { { keys = { a = 'f13' } } } }", "controls.snes[1].keys.a: expected " ++ keyname.expected_game ++ ", got \"f13\"" },
        .{ "{ snes = { { keys = { a = 'ctrl-g' } } } }", "controls.snes[1].keys.a: expected " ++ keyname.expected_game ++ ", got \"ctrl-g\" (chords can't be bound)" },
        .{ "{ snes = { { keys = { a = '\\t' } } } }", "controls.snes[1].keys.a: expected " ++ keyname.expected_game ++ ", got \"\\t\"" },
        .{ "{ snes = { { keys = { a = 'l' } }, { keys = { b = 'L' } } } }", "controls.snes[2].keys.b: \"l\" is also on controls.snes[1].keys.a; a key presses one button" },
        .{ "{ snes = { { keys = { a = 'l', b = 'l' } } } }", "controls.snes[1].keys.b: \"l\" is also on controls.snes[1].keys.a; a key presses one button" },
        // Reserved keys, after every key is applied.
        .{ "{ snes = { { keys = { a = 'esc' } } } }", "controls.snes[1].keys.a: \"esc\" is Esc, which leaves game mode and backs out of menus" },
        .{ "{ snes = { { keys = { a = 'space' } } } }", "controls.snes[1].keys.a: \"space\" is the leader" },
        .{ "{ snes = { { keys = { a = '=' } } } }", "controls.snes[1].keys.a: \"=\" is a speed key" },
    };
    // A configured quick key is reserved too.
    var q = try checkForTest("return { input = { quick_save = 'f5', quick_load = 'ctrl-h' }, controls = { snes = { { keys = { a = 'f5', b = 'backspace' } } } } }", .{});
    defer q.deinit();
    try expectReport(&q, &.{
        "controls.snes[1].keys.a: \"f5\" is the quick-save key",
        "controls.snes[1].keys.b: \"backspace\" is the quick-load key, as it arrives without the kitty keyboard protocol",
    }, &.{});
    for (cases) |cs| {
        var buf: [256]u8 = undefined;
        var c = try checkForTest(try std.fmt.bufPrint(&buf, "return {{ controls = {s} }}", .{cs[0]}), .{});
        defer c.deinit();
        errdefer std.debug.print("case: {s}\n", .{cs[0]});
        try expectReport(&c, &.{cs[1]}, &.{});
    }
}

test "controls: one key reports every problem; warnings beside them" {
    var c = try checkForTest(
        \\return { controls = { nes = {
        \\  { keys = { x = 'l', a = 'ctrl-g', b = 'k' }, key = {} },
        \\  { keys = { up = 'k', start = '!' }, [2] = 1 },
        \\  3,
        \\  {}, {},
        \\} } }
    , .{});
    defer c.deinit();
    try expectReport(&c, &.{
        "controls.nes: expected 1 to 4 controllers, got 5",
        "controls.nes[1].keys.a: expected " ++ keyname.expected_game ++ ", got \"ctrl-g\" (chords can't be bound)",
        "controls.nes[1].keys.x: nes has no x button; it has up, down, left, right, a, b, start or select",
        "controls.nes[2].keys.up: \"k\" is also on controls.nes[1].keys.b; a key presses one button",
        "controls.nes[3]: expected a controller such as " ++ controller_example ++ ", got 3",
    }, &.{
        "controls.nes[1].key: unknown key, ignored (did you mean keys?)",
        "controls.nes[2][2]: unknown key, ignored",
        "controls.nes[2].keys.start: \"!\" is typed with Shift on US keyboards; it matches only where the terminal reports it without Shift",
    });
    // The system keeps its default; others are untouched.
    try testing.expectEqual(Config.Source.default, c.cfg.source[controlsIndex(.nes)]);
}

test "controls: a valid list replaces the defaults wholesale" {
    var c = try checkForTest(
        \\return { controls = {
        \\  snes = { { keys = { a = 'm' } }, { keys = { up = 'up', down = 'down', a = 'l' } }, {} },
        \\} }
    , .{});
    defer c.deinit();
    try expectReport(&c, &.{}, &.{});
    const m = c.cfg.controlsFor(.snes);
    try testing.expectEqual(3, m.len);
    try testing.expectEqual(Config.Source.config, c.cfg.source[controlsIndex(.snes)]);
    try testing.expectEqual(map.Slot{ .port = 0, .button = .a }, m.find(.{ .char = 'm' }).?);
    try testing.expectEqual(map.Slot{ .port = 1, .button = .a }, m.find(.{ .char = 'l' }).?);
    try testing.expectEqual(map.Slot{ .port = 1, .button = .up }, m.find(.{ .named = .up }).?);
    // A button left out is unbound: the default `e` is gone.
    try testing.expectEqual(null, m.find(.{ .char = 'e' }));
    try testing.expect(!m.controllers[2].bound());
    // Systems not given keep their defaults.
    const nes = map.System.nes.defaults();
    try testing.expect(c.cfg.controlsFor(.nes).eql(&nes));
    try testing.expectEqual(Config.Source.default, c.cfg.source[controlsIndex(.nes)]);
    // What `show` writes reads back as the same mapping.
    var again = try checkForTest(try std.fmt.allocPrint(c.arena.allocator(), "return {{ controls = {{ snes = {s} }} }}", .{try showForTest(&c.cfg, "controls.snes")}), .{});
    defer again.deinit();
    try expectReport(&again, &.{}, &.{});
    try testing.expect(again.cfg.controlsFor(.snes).eql(m));
}

test "controls: reserved keys follow the leader and mode key, flags included" {
    // The config's own leader: `k` (a default binding) is only a notice,
    // but a binding the config writes on it is an error.
    var c = try checkForTest("return { input = { leader = 'k', mode_key = 'ctrl-i' }, controls = { gb = { { keys = { a = 'k', b = 'tab' } } } } }", .{});
    defer c.deinit();
    try expectReport(&c, &.{
        "controls.gb[1].keys.a: \"k\" is the leader",
        "controls.gb[1].keys.b: \"tab\" is the mode key, as it arrives without the kitty keyboard protocol",
    }, &.{});

    // Checked again after flags: a flag can make a binding reserved...
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg: Config = try .init(testing.allocator);
    defer cfg.deinit();
    const res = try lua.run(testing.io, a, .{ .source = "return { controls = { nes = { { keys = { a = ',' } } } } }", .name = "config.lua" });
    try testing.expectEqual(0, (try validate(&cfg, a, res.outcome.value, .{ .cross_check = false })).errors.len);
    try testing.expectEqual(0, (try crossCheck(&cfg, a)).len);
    try testing.expectEqual(null, try applyText(&cfg, a, find("input.leader").?, ",", "--input.leader", .{}));
    const got = try crossCheck(&cfg, a);
    try testing.expectEqual(1, got.len);
    try testing.expectEqualStrings("controls.nes[1].keys.a: \",\" is the leader (--input.leader)", got[0]);

    // ...or undo one the file made.
    var d: Config = try .init(testing.allocator);
    defer d.deinit();
    const res2 = try lua.run(testing.io, a, .{ .source = "return { input = { leader = 'm' }, controls = { nes = { { keys = { a = 'm' } } } } }", .name = "config.lua" });
    try testing.expectEqual(0, (try validate(&d, a, res2.outcome.value, .{ .cross_check = false })).errors.len);
    try testing.expectEqual(1, (try crossCheck(&d, a)).len);
    try testing.expectEqual(null, try applyText(&d, a, find("input.leader").?, "f1", "--input.leader", .{}));
    try testing.expectEqual(0, (try crossCheck(&d, a)).len);
}

test "video.renderer: a terminal or default given twice, in any case" {
    for ([_][]const u8{
        "return { video = { renderer = { WezTerm = 'halfblock', wezterm = 'ascii' } } }",
        "return { video = { renderer = { Default = 'ascii', default = 'kitty' } } }",
    }) |src| {
        var c = try checkForTest(src, .{});
        defer c.deinit();
        try testing.expectEqual(@as(usize, 1), c.report.errors.len);
        const m = c.report.errors[0];
        try testing.expect(std.mem.startsWith(u8, m, "video.renderer."));
        try testing.expect(std.mem.indexOf(u8, m, ": expected " ++ once ++ ", got \"") != null);
    }
}

test "long strings are cut in messages" {
    var c = try checkForTest("return { log = { level = string.rep('x', 100) } }", .{});
    defer c.deinit();
    try testing.expect(std.mem.endsWith(u8, c.report.errors[0], "got \"" ++ @as([40]u8, @splat('x')) ++ "\"..."));
}

test "numeric" {
    try testing.expectEqual(@as(i64, 2), numeric("2").?.integer);
    try testing.expectEqual(@as(i64, -1), numeric("-1").?.integer);
    try testing.expectEqual(@as(f64, 0.5), numeric(".5").?.float);
    try testing.expectEqual(@as(f64, 5), numeric("5.").?.float);
    try testing.expectEqual(@as(f64, 1e20), numeric("100000000000000000000").?.float);
    for ([_][]const u8{ "", "-", ".", "+1", "1e3", "inf", "nan", "1.2.3", " 1", "1_0", "0x10" }) |bad| {
        try testing.expectEqual(null, numeric(bad));
    }
}
