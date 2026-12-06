//! The config's keys, declared once: each key's path, doc line, what it
//! accepts, how to read it (from `config.lua`'s value tree or from a
//! dotted-key flag's text) and how to print it as Lua. Validation, the
//! `--a.b` flags, the startup log of resolved values and the `config init`
//! template all come from this table, so they can't drift apart.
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
const statusline = @import("../play/statusline.zig");
const path_mod = @import("../browse/path.zig");
const cores_context = @import("../cores/Context.zig");
const fetch = @import("../cores/fetch.zig");
const cli = @import("../cli.zig");
const Config = @import("Config.zig");
const keyname = @import("keyname.zig");
const lua = @import("lua.zig");
const Value = lua.Value;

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
    /// What the key accepts, for messages: `expected <this>, got …`.
    expected: []const u8,
    /// Settable as `--<path>`: false for keys whose value is a table.
    flag: bool = true,
    text: Text = .string,
    /// Used by `run` and `core` too; else only by `play` and bare `temui`.
    all_commands: bool = false,
    /// Sets the key in `ctx.cfg` from `v`, or returns `error.Invalid`
    /// (with `ctx.detail` set for a problem inside a table).
    apply: *const fn (ctx: *Ctx, v: Value) Fail!void,
    /// Writes the key's value in `c` as Lua.
    show: *const fn (c: *const Config, w: *Writer) Writer.Error!void,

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
};

/// What an `apply` works with.
pub const Ctx = struct {
    cfg: *Config,
    /// Messages and other short-lived allocations.
    scratch: Allocator,
    opts: Options,
    /// The key being applied.
    path: []const u8,
    warnings: *std.ArrayList([]const u8),
    /// A problem inside the value, at `path ++ at`.
    detail: ?Detail = null,

    pub const Detail = struct { at: []const u8, expected: []const u8, got: Value };

    /// Records a problem at `path ++ at` and returns `error.Invalid`.
    fn invalid(ctx: *Ctx, at: []const u8, expected: []const u8, got: Value) Fail {
        ctx.detail = .{ .at = at, .expected = expected, .got = got };
        return error.Invalid;
    }

    fn warn(ctx: *Ctx, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try ctx.warnings.append(ctx.scratch, try std.fmt.allocPrint(ctx.scratch, fmt, args));
    }
};

pub const keys = [_]Key{
    .{
        .path = "roms.dir",
        .doc = "The browser's home directory (~ jumps there); nil: none",
        .expected = "a path",
        .apply = applyRomsDir,
        .show = showString("roms.dir"),
    },
    boolKey("roms.open_last", "Bare temui opens the last ROM played"),
    .{
        .path = "input.leader",
        .doc = "Opens the menu; always wins over other bindings",
        .expected = keyname.expected,
        .apply = applyLeader,
        .show = showKeyName("input.leader"),
    },
    .{
        .path = "input.mode_key",
        .doc = "Switches between game mode and TUI mode",
        .expected = mode_key_expected,
        .apply = applyModeKey,
        .show = showKeyName("input.mode_key"),
    },
    .{
        .path = "audio.volume",
        .doc = "\"last\": the remembered volume and mute; a number 0-100: start there, unmuted",
        .expected = "\"last\" or an integer from 0 to 100",
        .text = .number,
        .apply = applyVolume,
        .show = showVolume,
    },
    .{
        .path = "audio.step",
        .doc = "Percent per volume up/down press",
        .expected = "an integer from 1 to 100",
        .text = .number,
        .apply = applyStep,
        .show = showStep,
    },
    .{
        .path = "video.renderer",
        .doc = "A renderer, or a table of terminal = renderer with an optional default",
        .expected = renderer_names ++ ", or a table of terminal = renderer",
        .apply = applyRenderer,
        .show = showRenderer,
    },
    .{
        .path = "video.present_fps",
        .doc = "Draw at most this many frames per second; nil: the core's fps",
        .expected = std.fmt.comptimePrint("a number from {d} to {d}", .{ cli.min_number, cli.max_number }),
        .text = .number,
        .apply = applyPresentFps,
        .show = showPresentFps,
    },
    .{
        .path = "emulation.speed",
        .doc = "Starting speed: a multiple such as 0.25 or 4, or \"max\"",
        .expected = std.fmt.comptimePrint("a number from {d} to {d}, or \"max\"", .{ cli.min_number, cli.max_number }),
        .text = .number,
        .apply = applySpeed,
        .show = showSpeed,
    },
    enumKey("status_line.icons", Config.Icons, "\"nerdfont\": Nerd Font symbols; \"auto\": where the terminal ships them", false),
    layoutKey("status_line.game", "The status line while playing"),
    layoutKey("status_line.browser", "The status line in the browser"),
    enumKey("log.level", std.log.Level, "The log file's level", true),
    .{
        .path = "cores.buildbot_url",
        .doc = "Where cores are downloaded from; nil: the libretro nightly buildbot. TEMUI_BUILDBOT_URL wins",
        .expected = "a URL (" ++ fetch.url_rule ++ ")",
        .all_commands = true,
        .apply = applyBuildbotUrl,
        .show = showString("cores.buildbot_url"),
    },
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
};

/// Applies `root`, the value `config.lua` returned, to `cfg`, marking each
/// key it sets as `.config`. Messages are allocated in `scratch`. With
/// errors, `cfg` is partly applied and should not be used.
pub fn validate(cfg: *Config, scratch: Allocator, root: Value, opts: Options) Allocator.Error!Report {
    var errors: std.ArrayList([]const u8) = .empty;
    var warnings: std.ArrayList([]const u8) = .empty;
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
        if (e.value != .table) {
            try errors.append(scratch, try std.fmt.allocPrint(scratch, "{s}: expected a table, got {f}", .{ sec, described(e.value) }));
            continue;
        }
        for (e.value.table) |f| {
            if (f.key != .string) {
                try warnings.append(scratch, try std.fmt.allocPrint(scratch, "{s}[{f}]: unknown key, ignored", .{ sec, described(f.key) }));
                continue;
            }
            const full = try std.fmt.allocPrint(scratch, "{s}.{s}", .{ sec, f.key.string });
            const i = find(full) orelse {
                try warnings.append(scratch, try unknownKey(scratch, full, full, &key_paths));
                continue;
            };
            if (try applyOne(cfg, scratch, i, f.value, opts, &warnings, keys[i].path)) |m| {
                try errors.append(scratch, m);
                continue;
            }
            cfg.source[i] = .config;
        }
    }
    if (errors.items.len == 0) if (try crossCheck(cfg, scratch)) |m| try errors.append(scratch, m);
    return .{ .errors = errors.items, .warnings = warnings.items };
}

/// Applies `<flag> text` to `keys[i]`, marking the key as `.flag`. `flag`
/// is the option as typed: `--emulation.speed` or an alias such as
/// `--speed`. Returns null, or the message: `--speed: expected …, got
/// "fast"`. Call `crossCheck` once every flag is applied.
pub fn applyText(cfg: *Config, scratch: Allocator, i: usize, text: []const u8, flag: []const u8, opts: Options) Allocator.Error!?[]const u8 {
    std.debug.assert(keys[i].flag);
    var warnings: std.ArrayList([]const u8) = .empty;
    if (try applyOne(cfg, scratch, i, fromText(keys[i].text, text), opts, &warnings, flag)) |m| return m;
    cfg.source[i] = .flag;
    return null;
}

/// Resets every key that isn't `all_commands` to its default: what `run`
/// keeps of a config file.
pub fn keepAllCommandKeys(cfg: *Config) void {
    const defaults: Config = .{};
    inline for (keys, 0..) |k, i| if (!k.all_commands) {
        field(k.path, cfg).* = get(k.path, &defaults);
        cfg.source[i] = .default;
    };
}

/// Checks across keys, once every key is applied: null, or the message.
pub fn crossCheck(cfg: *const Config, scratch: Allocator) Allocator.Error!?[]const u8 {
    if (cfg.input.leader.eql(cfg.input.mode_key))
        return try std.fmt.allocPrint(scratch, "input.leader: the same key as input.mode_key ({f}); they must differ", .{cfg.input.leader});
    return null;
}

/// Writes `keys[i]`'s value in `cfg` as Lua.
pub fn show(cfg: *const Config, i: usize, w: *Writer) Writer.Error!void {
    return keys[i].show(cfg, w);
}

/// The key path nearest `name` among the flag keys, for an unknown
/// `--name` (without the dashes).
pub fn suggestFlag(name: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_d: usize = max_suggest_distance + 1;
    for (keys) |k| {
        if (!k.flag) continue;
        const d = distance(name, k.path);
        if (d < best_d) {
            best = k.path;
            best_d = d;
        }
    }
    return best;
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

/// Null, or the error message, prefixed by `prefix`.
fn applyOne(
    cfg: *Config,
    scratch: Allocator,
    i: usize,
    v: Value,
    opts: Options,
    warnings: *std.ArrayList([]const u8),
    prefix: []const u8,
) Allocator.Error!?[]const u8 {
    var ctx: Ctx = .{ .cfg = cfg, .scratch = scratch, .opts = opts, .path = keys[i].path, .warnings = warnings };
    keys[i].apply(&ctx, v) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {
            const d = ctx.detail orelse Ctx.Detail{ .at = "", .expected = keys[i].expected, .got = v };
            return try std.fmt.allocPrint(scratch, "{s}{s}: expected {s}, got {f}", .{ prefix, d.at, d.expected, described(d.got) });
        },
    };
    return null;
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

fn unknownKey(scratch: Allocator, shown: []const u8, name: []const u8, candidates: []const []const u8) Allocator.Error![]const u8 {
    if (nearest(name, candidates)) |s| return std.fmt.allocPrint(scratch, "{s}: unknown key, ignored (did you mean {s}?)", .{ shown, s });
    return std.fmt.allocPrint(scratch, "{s}: unknown key, ignored", .{shown});
}

/// Suggestions are at most this many edits away.
const max_suggest_distance = 2;

fn nearest(name: []const u8, candidates: []const []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_d: usize = max_suggest_distance + 1;
    for (candidates) |c| {
        const d = distance(name, c);
        if (d < best_d) {
            best = c;
            best_d = d;
        }
    }
    return best;
}

/// Levenshtein distance, ignoring ASCII case; names over 64 bytes are
/// never near anything.
fn distance(a: []const u8, b: []const u8) usize {
    const max = 64;
    if (a.len > max or b.len > max) return std.math.maxInt(usize);
    var row: [max + 1]usize = undefined;
    for (0..b.len + 1) |j| row[j] = j;
    for (a, 1..) |ca, i| {
        var diag = row[0];
        row[0] = i;
        for (b, 1..) |cb, j| {
            const sub = diag + @intFromBool(std.ascii.toLower(ca) != std.ascii.toLower(cb));
            diag = row[j];
            row[j] = @min(sub, row[j] + 1, row[j - 1] + 1);
        }
    }
    return row[b.len];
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
/// `nan` (as `cli`'s numbers).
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

/// A flag's text as a number in `cli`'s range for speeds and rates.
pub fn positiveText(s: []const u8) ?f64 {
    return positive(numeric(s) orelse return null);
}

/// A number in `cli`'s range for speeds and rates.
fn positive(v: Value) ?f64 {
    const x = number(v) orelse return null;
    return if (x >= cli.min_number and x <= cli.max_number) x else null;
}

const renderer_names = "\"auto\", \"kitty\", \"halfblock\" or \"ascii\"";

/// A renderer name; null is `auto`.
fn renderer(v: Value) error{Invalid}!?Backend {
    if (v != .string) return error.Invalid;
    if (std.mem.eql(u8, v.string, "auto")) return null;
    return std.meta.stringToEnum(Backend, v.string) orelse error.Invalid;
}

const mode_key_expected = "a Ctrl chord: \"ctrl-a\" to \"ctrl-z\", \"ctrl-]\", \"ctrl-\\\\\" or \"ctrl-^\" (not ctrl-c, ctrl-h, ctrl-i, ctrl-j or ctrl-m)";

/// The mode key: a Ctrl chord `keyname` accepts.
pub fn modeKey(text: []const u8) ?keyname.Key {
    const k = keyname.parse(text) orelse return null;
    return if (k == .ctrl) k else null;
}

/// `"a", "b" or "c"`.
fn choices(comptime E: type) []const u8 {
    return comptime blk: {
        const names = std.meta.fieldNames(E);
        var out: []const u8 = "";
        for (names, 0..) |n, i| {
            const sep = if (i == 0) "" else if (i == names.len - 1) " or " else ", ";
            out = out ++ sep ++ "\"" ++ n ++ "\"";
        }
        break :blk out;
    };
}

// ---- Keys ----------------------------------------------------------------------

fn applyRomsDir(ctx: *Ctx, v: Value) Fail!void {
    if (v != .string or v.string.len == 0 or std.mem.indexOfScalar(u8, v.string, 0) != null) return error.Invalid;
    ctx.cfg.roms.dir = try path_mod.expandHome(ctx.cfg.allocator(), v.string, ctx.opts.home, ctx.opts.os);
}

fn applyLeader(ctx: *Ctx, v: Value) Fail!void {
    if (v != .string) return error.Invalid;
    ctx.cfg.input.leader = keyname.parse(v.string) orelse return error.Invalid;
}

fn applyModeKey(ctx: *Ctx, v: Value) Fail!void {
    if (v != .string) return error.Invalid;
    ctx.cfg.input.mode_key = modeKey(v.string) orelse return error.Invalid;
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

fn applyRenderer(ctx: *Ctx, v: Value) Fail!void {
    if (v != .table) {
        ctx.cfg.video.renderer = .{ .default = try renderer(v) };
        return;
    }
    var r: Config.Renderer = .{};
    var terminals: std.ArrayList(Config.Renderer.Terminal) = .empty;
    for (v.table) |e| {
        if (e.key != .string or e.key.string.len == 0)
            return ctx.invalid(try std.fmt.allocPrint(ctx.scratch, "[{f}]", .{described(e.key)}), "a terminal name as the key", e.key);
        const b = renderer(e.value) catch
            return ctx.invalid(try std.fmt.allocPrint(ctx.scratch, ".{s}", .{e.key.string}), renderer_names, e.value);
        if (std.mem.eql(u8, e.key.string, "default")) {
            r.default = b;
        } else {
            const a = ctx.cfg.allocator();
            try terminals.append(a, .{ .name = try std.ascii.allocLowerString(a, e.key.string), .backend = b });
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
        fn show(c: *const Config, w: *Writer) Writer.Error!void {
            try w.writeAll(if (get(p, c)) "true" else "false");
        }
    };
    return .{ .path = p, .doc = doc, .expected = "true or false", .text = .boolean, .apply = S.apply, .show = S.show };
}

fn enumKey(comptime p: []const u8, comptime E: type, comptime doc: []const u8, comptime all_commands: bool) Key {
    const S = struct {
        fn apply(ctx: *Ctx, v: Value) Fail!void {
            if (v != .string) return error.Invalid;
            field(p, ctx.cfg).* = std.meta.stringToEnum(E, v.string) orelse return error.Invalid;
        }
        fn show(c: *const Config, w: *Writer) Writer.Error!void {
            try w.print("\"{t}\"", .{get(p, c)});
        }
    };
    return .{ .path = p, .doc = doc, .expected = choices(E), .all_commands = all_commands, .apply = S.apply, .show = S.show };
}

const component_expected = "a component: " ++ choices(statusline.Component);
const segments = [_][]const u8{ "left", "center", "right" };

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
                const list = if (std.mem.eql(u8, seg, "left"))
                    &lay.left
                else if (std.mem.eql(u8, seg, "center"))
                    &lay.center
                else if (std.mem.eql(u8, seg, "right"))
                    &lay.right
                else {
                    const shown = try std.fmt.allocPrint(ctx.scratch, "{s}.{s}", .{ p, seg });
                    try ctx.warnings.append(ctx.scratch, try unknownKey(ctx.scratch, shown, seg, &segments));
                    continue;
                };
                list.* = try components(ctx, seg, e.value);
            }
            field(p, ctx.cfg).* = lay;
        }
        fn show(c: *const Config, w: *Writer) Writer.Error!void {
            const lay = get(p, c);
            try w.writeAll("{ ");
            inline for (.{ "left", "center", "right" }, 0..) |seg, i| {
                if (i > 0) try w.writeAll(", ");
                try w.writeAll(seg ++ " = {");
                for (@field(lay, seg), 0..) |comp, j| try w.print("{s} \"{t}\"", .{ if (j == 0) "" else ",", comp });
                try w.writeAll(if (@field(lay, seg).len == 0) "}" else " }");
            }
            try w.writeAll(" }");
        }
    };
    return .{
        .path = p,
        .doc = doc,
        .expected = "a table of left, center and right component lists",
        .flag = false,
        .apply = S.apply,
        .show = S.show,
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

fn showString(comptime p: []const u8) fn (*const Config, *Writer) Writer.Error!void {
    return struct {
        fn show(c: *const Config, w: *Writer) Writer.Error!void {
            if (get(p, c)) |s| try writeLuaString(w, s) else try w.writeAll("nil");
        }
    }.show;
}

fn showKeyName(comptime p: []const u8) fn (*const Config, *Writer) Writer.Error!void {
    return struct {
        fn show(c: *const Config, w: *Writer) Writer.Error!void {
            var buf: [16]u8 = undefined;
            try writeLuaString(w, std.fmt.bufPrint(&buf, "{f}", .{get(p, c)}) catch unreachable);
        }
    }.show;
}

fn showVolume(c: *const Config, w: *Writer) Writer.Error!void {
    switch (c.audio.volume) {
        .last => try w.writeAll("\"last\""),
        .pct => |n| try w.print("{d}", .{n}),
    }
}

fn showStep(c: *const Config, w: *Writer) Writer.Error!void {
    try w.print("{d}", .{c.audio.step});
}

fn writeRendererName(w: *Writer, b: ?Backend) Writer.Error!void {
    try w.print("\"{s}\"", .{if (b) |x| @tagName(x) else "auto"});
}

fn showRenderer(c: *const Config, w: *Writer) Writer.Error!void {
    const r = c.video.renderer;
    if (r.terminals.len == 0) return writeRendererName(w, r.default);
    try w.writeAll("{ default = ");
    try writeRendererName(w, r.default);
    for (r.terminals) |t| {
        try w.writeAll(", ");
        if (isIdentifier(t.name)) try w.writeAll(t.name) else {
            try w.writeByte('[');
            try writeLuaString(w, t.name);
            try w.writeByte(']');
        }
        try w.writeAll(" = ");
        try writeRendererName(w, t.backend);
    }
    try w.writeAll(" }");
}

fn showPresentFps(c: *const Config, w: *Writer) Writer.Error!void {
    if (c.video.present_fps) |x| try w.print("{d}", .{x}) else try w.writeAll("nil");
}

fn showSpeed(c: *const Config, w: *Writer) Writer.Error!void {
    switch (c.emulation.speed) {
        .max => try w.writeAll("\"max\""),
        .x => |x| try w.print("{d}", .{x}),
    }
}

// ---- Writing values ------------------------------------------------------------

/// A Lua string literal: `"…"` with `\\`, `\"` and control bytes escaped.
pub fn writeLuaString(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        0...8, 11...31, 127 => try w.print("\\{d:0>3}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

const lua_reserved = [_][]const u8{ "and", "break", "do", "else", "elseif", "end", "false", "for", "function", "global", "goto", "if", "in", "local", "nil", "not", "or", "repeat", "return", "then", "true", "until", "while" };

fn isIdentifier(s: []const u8) bool {
    if (s.len == 0 or std.ascii.isDigit(s[0])) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    for (lua_reserved) |r| if (std.mem.eql(u8, r, s)) return false;
    return true;
}

/// A value as a message shows it: `42`, `0.5`, `"fast"` (cut at 40
/// bytes), `true`, `a table`, `a function`.
fn described(v: Value) Described {
    return .{ .v = v };
}

const Described = struct {
    v: Value,

    pub fn format(d: Described, w: *Writer) Writer.Error!void {
        switch (d.v) {
            .nil => try w.writeAll("nil"),
            .boolean => |b| try w.writeAll(if (b) "true" else "false"),
            .integer => |i| try w.print("{d}", .{i}),
            .float => |f| if (std.math.isNan(f)) try w.writeAll("nan") else if (@abs(f) < 1e15) try w.print("{d}", .{f}) else try w.print("{e}", .{f}),
            .string => |s| {
                const max = 40;
                try writeLuaString(w, s[0..@min(s.len, max)]);
                if (s.len > max) try w.writeAll("...");
            },
            .table => try w.writeAll("a table"),
            .other => |t| try w.print("a {s}", .{t}),
        }
    }
};

// ---- Tests ---------------------------------------------------------------------

const testing = std.testing;

const Checked = struct {
    arena: std.heap.ArenaAllocator,
    cfg: Config,
    report: Report,

    fn deinit(c: *Checked) void {
        c.cfg.deinit();
        c.arena.deinit();
    }
};

/// Runs `source` as `config.lua` and validates what it returns.
fn check(source: []const u8) !Checked {
    var c: Checked = .{ .arena = .init(testing.allocator), .cfg = try .init(testing.allocator), .report = undefined };
    errdefer c.deinit();
    const a = c.arena.allocator();
    const res = try lua.run(testing.io, a, .{ .source = source, .name = "config.lua" });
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

fn showOf(cfg: *const Config, p: []const u8) ![]const u8 {
    const S = struct {
        var buf: [512]u8 = undefined;
    };
    var w: Writer = .fixed(&S.buf);
    try show(cfg, find(p).?, &w);
    return w.buffered();
}

fn expectReport(c: *const Checked, errors: []const []const u8, warnings: []const []const u8) !void {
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

test "every key: its default" {
    var c: Config = try .init(testing.allocator);
    defer c.deinit();
    const want = [_]struct { []const u8, []const u8 }{
        .{ "roms.dir", "nil" },
        .{ "roms.open_last", "false" },
        .{ "input.leader", "\"space\"" },
        .{ "input.mode_key", "\"ctrl-]\"" },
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
    };
    try testing.expectEqual(keys.len, want.len);
    for (want) |w| try testing.expectEqualStrings(w[1], try showOf(&c, w[0]));
    // An empty config changes nothing.
    var e = try check("return {}");
    defer e.deinit();
    try expectReport(&e, &.{}, &.{});
    for (want) |w| try testing.expectEqualStrings(w[1], try showOf(&e.cfg, w[0]));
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
    };
    for (cases) |cs| {
        var buf: [256]u8 = undefined;
        var c = try check(try sourceFor(&buf, cs[0], cs[1]));
        defer c.deinit();
        try expectReport(&c, &.{}, &.{});
        try testing.expectEqualStrings(cs[2], try showOf(&c.cfg, cs[0]));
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
        .{ "input.leader", "'ctrl-c'", "input.leader: expected " ++ keyname.expected ++ ", got \"ctrl-c\"" },
        .{ "input.mode_key", "'f1'", "input.mode_key: expected " ++ mode_key_expected ++ ", got \"f1\"" },
        .{ "input.mode_key", "'ctrl-m'", "input.mode_key: expected " ++ mode_key_expected ++ ", got \"ctrl-m\"" },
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
        .{ "cores.buildbot_url", "'http://mirror.example'", "cores.buildbot_url: expected a URL (" ++ fetch.url_rule ++ "), got \"http://mirror.example\"" },
    };
    for (cases) |cs| {
        var buf: [256]u8 = undefined;
        var c = try check(try sourceFor(&buf, cs[0], cs[1]));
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
        .{ "input.mode_key", "a", null },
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
            try testing.expectEqualStrings(want, try showOf(&cfg, cs[0]));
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

test "only table-valued keys are not flags" {
    for (keys) |k| try testing.expectEqual(!std.mem.startsWith(u8, k.path, "status_line.game") and !std.mem.startsWith(u8, k.path, "status_line.browser"), k.flag);
    try testing.expectEqualStrings("emulation.speed", suggestFlag("emulation.sped").?);
    try testing.expectEqualStrings("log.level", suggestFlag("log.levle").?);
    try testing.expectEqual(null, suggestFlag("status_line.gme"));
    try testing.expectEqual(null, suggestFlag("bogus"));
}

test "all errors are reported together" {
    var c = try check(
        \\return {
        \\  audio = { step = 0, volume = 'loud' },
        \\  emulation = { speed = 'fast' },
        \\  video = 3,
        \\}
    );
    defer c.deinit();
    try expectReport(&c, &.{
        "audio.step: expected an integer from 1 to 100, got 0",
        "audio.volume: expected \"last\" or an integer from 0 to 100, got \"loud\"",
        "emulation.speed: expected a number from 0.001 to 1000000, or \"max\", got \"fast\"",
        "video: expected a table, got 3",
    }, &.{});
}

test "unknown keys are warnings, with the nearest key" {
    var c = try check(
        \\return {
        \\  audo = {},
        \\  audio = { volum = 50, step = 30, loudness = 1, [1] = 2 },
        \\  status_line = { game = { centre = {}, left = { 'mode' } } },
        \\  newthing = { x = 1 },
        \\  'positional',
        \\}
    );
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
    var c = try check("local x = 1");
    defer c.deinit();
    try expectReport(&c, &.{"the config returned nothing: end it with `return { ... }`"}, &.{});
    var d = try check("return 'x'");
    defer d.deinit();
    try expectReport(&d, &.{"expected the config to return a table, got \"x\""}, &.{});
}

test "the leader and the mode key must differ" {
    var c = try check("return { input = { leader = 'ctrl-]' } }");
    defer c.deinit();
    try expectReport(&c, &.{"input.leader: the same key as input.mode_key (ctrl-]); they must differ"}, &.{});
    var d = try check("return { input = { leader = 'ctrl-g', mode_key = 'ctrl-k' } }");
    defer d.deinit();
    try expectReport(&d, &.{}, &.{});
    // Checked again after flags.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(null, try applyText(&d.cfg, arena.allocator(), find("input.mode_key").?, "ctrl-g", "--input.mode_key", .{}));
    try testing.expect(try crossCheck(&d.cfg, arena.allocator()) != null);
}

test "long strings are cut in messages" {
    var c = try check("return { log = { level = string.rep('x', 100) } }");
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

test "distance" {
    try testing.expectEqual(@as(usize, 0), distance("audio", "AUDIO"));
    try testing.expectEqual(@as(usize, 1), distance("audo", "audio"));
    try testing.expectEqual(@as(usize, 2), distance("levle", "level"));
    try testing.expectEqual(@as(usize, 3), distance("", "abc"));
}

test "writeLuaString" {
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try writeLuaString(&w, "a\"b\\c\nd\x01é");
    try testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\\001é\"", w.buffered());
}
