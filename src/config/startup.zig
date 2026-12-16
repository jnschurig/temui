//! Builds the one `Config` a run uses: built-in defaults, then `config.lua`
//! (for the commands that read it), then the config keys set on the command
//! line. Runs before logging starts and before the terminal is touched, so
//! a problem is printed to stderr on a normal screen; `logStartup` records
//! the outcome once logging is up.
//!
//! `run` (headless, for scripts) reads the file but keeps only the keys
//! every command uses (`log.level`, `cores.buildbot_url`) and `saves.dir`
//! (to find a `--state` by name), so a user's config can't change a
//! scripted run's behavior.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Writer = Io.Writer;
const Os = std.Target.Os.Tag;
const cli = @import("../cli.zig");
const dirs = @import("../fs/dirs.zig");
const Config = @import("Config.zig");
const statusline = @import("../ui/statusline.zig");
const schema = @import("schema.zig");
const load = @import("load.zig");
const caps = @import("../term/caps.zig");
const leader = @import("../ui/leader.zig");
const conflicts = @import("conflicts.zig");
const map = @import("../controls/map.zig");
const Speed = cli.Speed;

const log = std.log.scoped(.config);

pub const Startup = struct {
    /// Call `deinit`.
    cfg: Config,
    file: File,
    /// What config code printed (`print`, `io.write`).
    output: []const u8 = "",
    /// Unknown keys in the file.
    warnings: []const []const u8 = &.{},
    /// `controls.lua` beside the config in use, where the controls screen
    /// saves (whether or not it exists yet); null when nothing would load
    /// it (`--no-config`, no home directory, a command that doesn't play).
    controls_path: ?[]const u8 = null,

    pub const File = union(enum) {
        /// The file that was run.
        read: []const u8,
        /// No file was run (the built-in config may have: `missing`);
        /// built-in defaults apply.
        defaults: load.Loaded.Why,
        /// The command reads no config.
        not_read,
    };

    pub fn deinit(s: *Startup) void {
        s.cfg.deinit();
    }
};

pub const Failure = struct {
    kind: Kind,
    /// The config file, for `.file` and `.invalid`.
    path: []const u8 = "",
    /// Lua's `file:line: message` or why the file couldn't be read (one);
    /// each validation error; or each bad flag value.
    messages: []const []const u8,

    pub const Kind = enum { file, invalid, flags };

    /// The message for stderr. Exit 2 after it.
    pub fn write(f: Failure, w: *Writer) Writer.Error!void {
        switch (f.kind) {
            .file => {
                const m = f.messages[0];
                // A read error already names the file.
                if (std.mem.startsWith(u8, m, f.path))
                    try w.print("temui: config: {s}\n", .{m})
                else
                    try w.print("temui: error in config {s}:\n  {s}\n", .{ f.path, m });
            },
            .invalid => {
                const n = f.messages.len;
                try w.print("temui: {d} error{s} in config {s}:\n", .{ n, if (n == 1) "" else "s", f.path });
                for (f.messages) |m| try w.print("  {s}\n", .{m});
            },
            .flags => {
                for (f.messages) |m| try w.print("temui: {s}\n", .{m});
                try w.writeAll("Try 'temui --help' for more information.\n");
            },
        }
    }
};

pub const Result = union(enum) {
    ok: Startup,
    err: Failure,
};

pub const Options = struct {
    os: Os = builtin.os.tag,
    env: dirs.Env,
    budget: Io.Duration = .fromSeconds(1),
};

/// Resolves the config for `opts.command`. Messages, paths and the file's
/// output are allocated in `arena`; the `Config` owns its own values.
pub fn resolve(io: Io, gpa: Allocator, arena: Allocator, opts: *const cli.Options, o: Options) Allocator.Error!Result {
    var cfg: Config = try .init(gpa);
    errdefer cfg.deinit();
    const schema_opts: schema.Options = .{ .home = dirs.homeDir(o.os, o.env), .os = o.os };
    var s: Startup = .{ .cfg = undefined, .file = .not_read };
    // Help and version win over everything, bad flags included; the good
    // ones still apply (`--verbose --version` logs at debug).
    if (opts.command == .help or opts.command == .version) {
        for (opts.sets()) |st| _ = try schema.applyText(&cfg, arena, st.key, st.text, st.flag, schema_opts);
        s.cfg = cfg;
        return .{ .ok = s };
    }

    // The file named in a validation failure: the config, or with only the
    // built-in config, controls.lua.
    var invalid_path: ?[]const u8 = null;
    if (opts.readsConfig()) {
        const loaded = try load.load(io, arena, .{
            .explicit = opts.config_path,
            .skip = opts.no_config,
            .os = o.os,
            .env = o.env,
            .budget = o.budget,
            .controls = playsGames(opts.command),
        });
        switch (loaded) {
            .defaults => |why| s.file = .{ .defaults = why },
            .failed => |f| return fail(&cfg, .{ .kind = .file, .path = f.path, .messages = try one(arena, f.message) }),
            .loaded => |l| {
                s.file = if (l.builtin) .{ .defaults = .{ .missing = l.path } } else .{ .read = l.path };
                invalid_path = if (!l.builtin) l.path else if (l.controls != null) l.controls_path else null;
                s.output = l.output;
                s.controls_path = l.controls_path;
                var validate_opts = schema_opts;
                validate_opts.cross_check = false; // after the flags, below
                const report = try schema.validateLayered(&cfg, arena, l.value, l.controls, l.requires(load.controls_module), validate_opts);
                if (report.errors.len > 0) return fail(&cfg, .{ .kind = .invalid, .path = invalid_path orelse l.path, .messages = report.errors });
                s.warnings = report.warnings;
                if (opts.command == .run or opts.command == .saves) schema.keepRunKeys(&cfg);
            },
        }
    }

    var errors: std.ArrayList([]const u8) = .empty;
    for (opts.sets()) |st| {
        if (try schema.applyText(&cfg, arena, st.key, st.text, st.flag, schema_opts)) |m| try errors.append(arena, m);
    }
    if (errors.items.len > 0) return fail(&cfg, .{ .kind = .flags, .messages = errors.items });
    const clashes = try schema.crossCheck(&cfg, arena);
    if (clashes.len > 0) {
        // From the file alone, or with a flag's help.
        var from_flag = false;
        inline for (.{ "input.leader", "input.mode_key", "input.quick_save", "input.quick_load" }) |k| {
            if (cfg.source[comptime schema.find(k).?] == .flag) from_flag = true;
        }
        return fail(&cfg, if (from_flag or invalid_path == null)
            .{ .kind = .flags, .messages = clashes }
        else
            .{ .kind = .invalid, .path = invalid_path.?, .messages = clashes });
    }
    // After the flags (and `run`'s reset), which decide what is reserved.
    const shadowed = try schema.shadowedInControlsLua(&cfg, arena);
    if (shadowed.len > 0) s.warnings = try std.mem.concat(arena, []const u8, &.{ s.warnings, shadowed });
    s.cfg = cfg;
    return .{ .ok = s };
}

/// The commands that play games read `controls.lua` (`run` only to
/// validate it: it keeps nothing of the config's controls).
fn playsGames(c: cli.Command) bool {
    return c == .play or c == .browse or c == .run;
}

fn fail(cfg: *Config, f: Failure) Result {
    cfg.deinit();
    return .{ .err = f };
}

fn one(arena: Allocator, m: []const u8) Allocator.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, 1);
    out[0] = m;
    return out;
}

/// Copies what the config sets (flags included) into the `play`, browser
/// and `run` options, the controls screen's store included.
pub fn applyTo(s: *const Startup, opts: *cli.Options) void {
    const cfg = &s.cfg;
    opts.video_renderer = cfg.video.renderer;
    opts.renderer_flag = cfg.source[comptime schema.find("video.renderer").?] == .flag;
    opts.status_line = cfg.status_line;
    opts.controls = .init(cfg, s.controls_path);
    const start_volume: ?u8 = switch (cfg.audio.volume) {
        .last => null,
        .pct => |p| p,
    };
    const p = &opts.play;
    p.speed = cfg.emulation.speed;
    p.present_fps = cfg.video.present_fps;
    p.mode_key = cfg.input.mode_key;
    p.leader = cfg.input.leader;
    p.quick_save = cfg.input.quick_save;
    p.quick_load = cfg.input.quick_load;
    p.volume_step = cfg.audio.step;
    p.volume = start_volume;
    p.saves = cfg.saves;
    const b = &opts.browse;
    b.speed = cfg.emulation.speed;
    b.present_fps = cfg.video.present_fps;
    b.mode_key = cfg.input.mode_key;
    b.leader = cfg.input.leader;
    b.quick_save = cfg.input.quick_save;
    b.quick_load = cfg.input.quick_load;
    b.volume_step = cfg.audio.step;
    b.volume = start_volume;
    b.buildbot_url = cfg.cores.buildbot_url;
    b.roms_dir = cfg.roms.dir;
    b.open_last = cfg.roms.open_last;
    b.saves = cfg.saves;
    opts.run.saves_dir = cfg.saves.dir;
    opts.saves.dir = cfg.saves.dir;
}

/// The status-line notice `play` and the browser show once at startup: the
/// file's unknown keys, then the bindings the leader shadows, each logged
/// as a warning. Empty if there are none.
pub fn startupNotice(arena: Allocator, s: *const Startup) Allocator.Error![]const u8 {
    var w: Writer.Allocating = .init(arena);
    const all = s.cfg.mappings();
    noticeText(s.warnings, s.cfg.input.leader, &all, &w.writer) catch return error.OutOfMemory;
    return w.written();
}

fn noticeText(warnings: []const []const u8, lead: leader.Key, mappings: *const map.Mappings, w: *Writer) Writer.Error!void {
    if (warnings.len > 0) {
        try w.writeAll("config.lua: ");
        for (warnings, 0..) |x, i| {
            if (i > 0) try w.writeAll("; ");
            try w.writeAll(x);
        }
    }
    // Only built-in bindings can be left: one the config wrote on the
    // leader is an error.
    const found = conflicts.find(lead, mappings);
    if (found.len == 0) return;
    for (found.slice()) |c| {
        var buf: [256]u8 = undefined;
        var cw: Writer = .fixed(&buf);
        conflicts.formatConflict(c, &cw) catch {};
        log.warn("input.leader {f} shadows {s}", .{ leader.fmt(lead), cw.buffered() });
    }
    if (warnings.len > 0) try w.writeAll("; ");
    try conflicts.formatConflicts(lead, found.slice(), w);
}

/// Logs where the config came from, what it printed, its warnings and every
/// key's resolved value with its source.
pub fn logStartup(s: *const Startup) void {
    switch (s.file) {
        .read => |p| log.info("file: {s}", .{p}),
        .defaults => |why| switch (why) {
            .skipped => log.info("file: none (--no-config); defaults", .{}),
            .missing => |p| log.info("file: none at {s}; defaults", .{p}),
            .no_home => log.info("file: none (no home directory); defaults", .{}),
        },
        .not_read => log.info("file: not read by this command", .{}),
    }
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, s.output, "\n"), '\n');
    if (s.output.len > 0) while (lines.next()) |line| log.info("output: {s}", .{line});
    for (s.warnings) |w| log.warn("{s}", .{w});
    for (schema.keys, 0..) |k, i| {
        var buf: [2048]u8 = undefined;
        var w: Writer = .fixed(&buf);
        // Fills the buffer, then fails: the value is cut there.
        const cut = if (schema.show(&s.cfg, i, &w)) false else |_| true;
        var src_buf: [16]u8 = undefined;
        const src = if (systemOf(i)) |sys|
            @tagName(s.cfg.controls_from.get(sys))
        else
            std.fmt.bufPrint(&src_buf, "{t}", .{s.cfg.source[i]}) catch unreachable;
        log.info("{s} = {s}{s} ({s})", .{ k.path, w.buffered(), if (cut) " ... (cut)" else "", src });
    }
    logControls(s);
}

/// The system of `controls.<sys>`, by its index in `schema.keys`.
fn systemOf(i: usize) ?map.System {
    for (std.enums.values(map.System)) |sys| if (schema.controlsIndex(sys) == i) return sys;
    return null;
}

/// Where remaps are saved, and the saves that won't take effect.
fn logControls(s: *const Startup) void {
    const p = s.controls_path orelse {
        if (s.file != .not_read) log.info("controls: remaps are not saved (no config is read)", .{});
        return;
    };
    log.info("controls: remaps are saved to {s}{s}", .{ p, if (s.cfg.controls_lua == null) " (not written yet)" else "" });
    if (!s.cfg.requires_controls) {
        log.warn("config.lua doesn't require \"controls\": remaps made in the controls screen last only until temui quits", .{});
        return;
    }
    for (std.enums.values(map.System)) |sys| if (s.cfg.overridesControlsLua(sys))
        log.warn("controls.{t}: config.lua overrides controls.lua: its remaps there don't apply", .{sys});
}

// ---- Tests --------------------------------------------------------------------

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: dirs.Env,

    fn init() !Fixture {
        var f: Fixture = .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator), .env = undefined };
        const base = try f.tmp.dir.realPathFileAlloc(testing.io, ".", f.arena.allocator());
        f.env = if (builtin.os.tag == .windows) .{ .app_data = base, .home = base } else .{ .xdg_config_home = base, .home = base };
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }

    fn writeConfig(f: *Fixture, source: []const u8) !void {
        try f.tmp.dir.createDirPath(testing.io, "temui");
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "temui/config.lua", .data = source });
    }

    fn writeControls(f: *Fixture, source: []const u8) !void {
        try f.tmp.dir.createDirPath(testing.io, "temui");
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "temui/controls.lua", .data = source });
    }

    fn run(f: *Fixture, args: []const [:0]const u8) !Result {
        const parsed = cli.parse(args);
        if (parsed == .err) return error.TestUnexpectedResult;
        // `resolve` keeps no pointer into the options past the call.
        return resolve(testing.io, testing.allocator, f.arena.allocator(), &parsed.ok, .{ .env = f.env });
    }

    fn message(r: Result) ![]const u8 {
        const S = struct {
            var buf: [2048]u8 = undefined;
        };
        var w: Writer = .fixed(&S.buf);
        try r.err.write(&w);
        return w.buffered();
    }
};

fn showOf(cfg: *const Config, p: []const u8) ![]const u8 {
    const S = struct {
        var buf: [512]u8 = undefined;
    };
    var w: Writer = .fixed(&S.buf);
    try schema.show(cfg, schema.find(p).?, &w);
    return w.buffered();
}

test "no file: defaults" {
    var f: Fixture = try .init();
    defer f.deinit();
    var r = (try f.run(&.{ "play", "g" })).ok;
    defer r.deinit();
    try testing.expect(r.file.defaults == .missing);
    try testing.expectEqualStrings("1", try showOf(&r.cfg, "emulation.speed"));
}

test "flags beat the file, which beats the defaults" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.writeConfig("print('hello')\nreturn { emulation = { speed = 2 }, audio = { step = 30 }, nope = {} }");
    var r = (try f.run(&.{ "play", "g", "--emulation.speed", "4", "-v" })).ok;
    defer r.deinit();
    try testing.expect(r.file == .read);
    try testing.expectEqualStrings("hello\n", r.output);
    try testing.expectEqual(1, r.warnings.len);
    try testing.expectEqualStrings("4", try showOf(&r.cfg, "emulation.speed"));
    try testing.expectEqualStrings("30", try showOf(&r.cfg, "audio.step"));
    try testing.expectEqualStrings("\"debug\"", try showOf(&r.cfg, "log.level"));
    try testing.expectEqual(Config.Source.flag, r.cfg.source[schema.find("emulation.speed").?]);
    try testing.expectEqual(Config.Source.config, r.cfg.source[schema.find("audio.step").?]);
    try testing.expectEqual(Config.Source.default, r.cfg.source[schema.find("video.renderer").?]);
    // An alias is the same key.
    var a = (try f.run(&.{ "play", "g", "--speed", "max" })).ok;
    defer a.deinit();
    try testing.expectEqualStrings("\"max\"", try showOf(&a.cfg, "emulation.speed"));
}

test "--no-config and --config" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.writeConfig("return { audio = { step = 30 } }");
    var n = (try f.run(&.{ "play", "g", "--no-config" })).ok;
    defer n.deinit();
    try testing.expect(n.file.defaults == .skipped);
    try testing.expectEqualStrings("20", try showOf(&n.cfg, "audio.step"));
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "other.lua", .data = "return { audio = { step = 40 } }" });
    const other = try std.fs.path.joinZ(f.arena.allocator(), &.{ f.env.home.?, "other.lua" });
    var c = (try f.run(&.{ "play", "g", "--config", other })).ok;
    defer c.deinit();
    try testing.expectEqualStrings("40", try showOf(&c.cfg, "audio.step"));
}

test "run keeps only the keys every command uses, and saves.dir" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.writeConfig("return { emulation = { speed = 2 }, log = { level = 'warn' }, saves = { dir = '/s', resume = false } }");
    var r = (try f.run(&.{ "run", "--headless", "--rom", "g", "--frames", "1" })).ok;
    defer r.deinit();
    try testing.expectEqualStrings("1", try showOf(&r.cfg, "emulation.speed"));
    // `saves.dir` too, to find `--state` by name; not the other saves keys.
    try testing.expectEqualStrings("\"/s\"", try showOf(&r.cfg, "saves.dir"));
    try testing.expectEqualStrings("true", try showOf(&r.cfg, "saves.resume"));
    var opts = cli.parse(&.{ "run", "--headless", "--rom", "g", "--frames", "1" }).ok;
    applyTo(&r, &opts);
    try testing.expectEqualStrings("/s", opts.run.saves_dir.?);
    try testing.expectEqual(Config.Source.default, r.cfg.source[schema.find("emulation.speed").?]);
    try testing.expectEqualStrings("\"warn\"", try showOf(&r.cfg, "log.level"));
    // `core` reads the whole file.
    var c = (try f.run(&.{ "core", "list" })).ok;
    defer c.deinit();
    try testing.expectEqualStrings("2", try showOf(&c.cfg, "emulation.speed"));
}

test "detect and config read no file, but -v still applies" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.writeConfig("error('should not run')");
    var r = (try f.run(&.{ "detect", "-v" })).ok;
    defer r.deinit();
    try testing.expect(r.file == .not_read);
    try testing.expectEqualStrings("\"debug\"", try showOf(&r.cfg, "log.level"));
}

test "a Lua error names file:line" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.writeConfig("local x = 1\nerror('boom')");
    const r = try f.run(&.{ "play", "g" });
    try testing.expectEqual(Failure.Kind.file, r.err.kind);
    const m = try Fixture.message(r);
    try testing.expect(std.mem.startsWith(u8, m, "temui: error in config "));
    try testing.expect(std.mem.endsWith(u8, m, ":\n  config.lua:2: boom\n"));
}

test "a missing --config file" {
    var f: Fixture = try .init();
    defer f.deinit();
    const r = try f.run(&.{ "play", "g", "--config", "/nonexistent/c.lua" });
    try testing.expectEqualStrings("temui: config: /nonexistent/c.lua: no such file\n", try Fixture.message(r));
}

test "validation errors are all reported" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.writeConfig("return { audio = { step = 0, volume = 'loud' } }");
    const r = try f.run(&.{ "play", "g" });
    const m = try Fixture.message(r);
    try testing.expect(std.mem.indexOf(u8, m, "2 errors in config ") != null);
    try testing.expect(std.mem.endsWith(u8, m, ":\n  audio.step: expected an integer from 1 to 100, got 0\n  audio.volume: expected \"last\" or an integer from 0 to 100, got \"loud\"\n"));
}

test "a bad flag value: the config's message, prefixed by the flag as typed" {
    var f: Fixture = try .init();
    defer f.deinit();
    const r = try f.run(&.{ "play", "g", "--speed", "fast", "--audio.step=0" });
    try testing.expectEqualStrings(
        "temui: --speed: expected a number from 0.001 to 1000000, or \"max\", got \"fast\"\n" ++
            "temui: --audio.step: expected an integer from 1 to 100, got 0\n" ++
            "Try 'temui --help' for more information.\n",
        try Fixture.message(r),
    );
}

test "the leader and mode key clash: in the file, or through a flag" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.writeConfig("return { input = { leader = 'ctrl-g' } }");
    const fromFile = try f.run(&.{ "play", "g", "--input.leader", "ctrl-]" });
    try testing.expectEqual(Failure.Kind.flags, fromFile.err.kind);
    try f.writeConfig("return { input = { leader = 'ctrl-]' } }");
    const r = try f.run(&.{ "play", "g" });
    try testing.expectEqual(Failure.Kind.invalid, r.err.kind);
    // A flag can undo a clash in the file.
    var fixed = (try f.run(&.{ "play", "g", "--input.mode_key", "ctrl-g" })).ok;
    defer fixed.deinit();
    try testing.expectEqualStrings("\"ctrl-]\"", try showOf(&fixed.cfg, "input.leader"));
    // `run` keeps neither key, so their clash doesn't stop it.
    var run = (try f.run(&.{ "run", "--headless", "--rom", "g", "--frames", "1" })).ok;
    defer run.deinit();
}

test "a named mode key from a flag, as ctrl+ too" {
    var f: Fixture = try .init();
    defer f.deinit();
    for ([_][]const [:0]const u8{
        &.{ "play", "g", "--mode-key", "ctrl-tab" },
        &.{ "play", "g", "--input.mode_key=Ctrl+Tab" },
        &.{ "--mode-key", "ctrl-tab" },
    }) |args| {
        var r = (try f.run(args)).ok;
        defer r.deinit();
        var opts = cli.parse(args).ok;
        applyTo(&r, &opts);
        try testing.expect(opts.play.mode_key.eql(.{ .ctrl_named = .tab }));
        try testing.expect(opts.browse.mode_key.eql(.{ .ctrl_named = .tab }));
    }
    const bad = try f.run(&.{ "play", "g", "--mode-key", "ctrl-c" });
    try testing.expectEqual(Failure.Kind.flags, bad.err.kind);
    try testing.expect(std.mem.indexOf(u8, bad.err.messages[0], "reserved for quitting; it can't be used") != null);
}

test "help and version: valid flags apply, bad ones don't stop them" {
    var f: Fixture = try .init();
    defer f.deinit();
    var r = (try f.run(&.{ "--verbose", "--version", "--speed", "fast" })).ok;
    defer r.deinit();
    try testing.expect(r.file == .not_read);
    try testing.expectEqualStrings("\"debug\"", try showOf(&r.cfg, "log.level"));
    var h = (try f.run(&.{ "--help", "--emulation.speed=fast" })).ok;
    defer h.deinit();
    try testing.expectEqualStrings("1", try showOf(&h.cfg, "emulation.speed"));
}

test "applyTo: play and the browser get speed, present fps, mode key, quick keys, renderer, buildbot URL and the roms keys" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.writeConfig(
        \\return {
        \\  emulation = { speed = 2 }, video = { present_fps = 30, renderer = { wezterm = 'halfblock', default = 'ascii' } },
        \\  input = { mode_key = 'ctrl-g', quick_save = 'f5', quick_load = 'f9' }, cores = { buildbot_url = 'https://mirror.example/nightly' },
        \\  roms = { dir = '/r/roms', open_last = true },
        \\}
    );
    for ([_][]const [:0]const u8{ &.{ "play", "g" }, &.{} }) |args| {
        var r = (try f.run(args)).ok;
        defer r.deinit();
        var opts = cli.parse(args).ok;
        applyTo(&r, &opts);
        for ([_]Speed{ opts.play.speed, opts.browse.speed }) |s| try testing.expect(s.eql(.{ .x = 2 }));
        try testing.expectEqual(@as(?f64, 30), opts.play.present_fps);
        try testing.expectEqual(@as(?f64, 30), opts.browse.present_fps);
        try testing.expect(opts.play.mode_key.eql(.{ .ctrl = 'g' }));
        try testing.expect(opts.browse.mode_key.eql(.{ .ctrl = 'g' }));
        for ([_]@import("keyname.zig").Key{ opts.play.quick_save, opts.browse.quick_save }) |k| try testing.expect(k.eql(.{ .function = 5 }));
        for ([_]@import("keyname.zig").Key{ opts.play.quick_load, opts.browse.quick_load }) |k| try testing.expect(k.eql(.{ .function = 9 }));
        try testing.expectEqualStrings("https://mirror.example/nightly", opts.browse.buildbot_url.?);
        try testing.expectEqualStrings("/r/roms", opts.browse.roms_dir.?);
        try testing.expect(opts.browse.open_last);
        try testing.expect(!opts.renderer_flag);
        try testing.expectEqual(@as(?caps.Backend, .halfblock), opts.video_renderer.pick("WezTerm", null).backend);
        try testing.expectEqual(@as(?caps.Backend, .ascii), opts.video_renderer.pick("ghostty", null).backend);
    }
}

test "applyTo: the status line's layouts and icons, from config and the icons flag" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.writeConfig(
        \\return { status_line = {
        \\  icons = 'nerdfont',
        \\  game = { left = { 'mode' }, right = { 'audio' } },
        \\  browser = { center = {}, right = { 'counts', 'flags' } },
        \\} }
    );
    const Comp = statusline.Component;
    for ([_][]const [:0]const u8{ &.{ "play", "g" }, &.{} }) |args| {
        var r = (try f.run(args)).ok;
        defer r.deinit();
        var opts = cli.parse(args).ok;
        applyTo(&r, &opts);
        const sl = opts.status_line;
        try testing.expectEqual(Config.Icons.nerdfont, sl.icons);
        try testing.expectEqualSlices(Comp, &.{.mode}, sl.game.left);
        try testing.expectEqualSlices(Comp, &.{.audio}, sl.game.right);
        // A list the config leaves out keeps its default.
        try testing.expectEqualSlices(Comp, statusline.default_layout.center, sl.game.center);
        try testing.expectEqualSlices(Comp, statusline.browser_layout.left, sl.browser.left);
        try testing.expectEqualSlices(Comp, &.{}, sl.browser.center);
        try testing.expectEqualSlices(Comp, &.{ .counts, .flags }, sl.browser.right);
    }
    const args: []const [:0]const u8 = &.{ "--status_line.icons", "ascii" };
    var r = (try f.run(args)).ok;
    defer r.deinit();
    var opts = cli.parse(args).ok;
    applyTo(&r, &opts);
    try testing.expectEqual(Config.Icons.ascii, opts.status_line.icons);
}

test "a renderer flag replaces the config's whole table" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.writeConfig("return { video = { renderer = { wezterm = 'halfblock', default = 'ascii' } } }");
    for ([_][:0]const u8{ "--renderer", "--video.renderer" }) |flag| {
        const args: []const [:0]const u8 = &.{ "play", "g", flag, "kitty" };
        var r = (try f.run(args)).ok;
        defer r.deinit();
        var opts = cli.parse(args).ok;
        applyTo(&r, &opts);
        try testing.expect(opts.renderer_flag);
        const p = opts.video_renderer.pick("WezTerm", "WezTerm");
        try testing.expectEqual(@as(?caps.Backend, .kitty), p.backend);
        try testing.expect(p.why == .default);
    }
}

test "startupNotice: unknown keys, then what the leader shadows; empty when neither" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();
    // The conflict is logged as a warning, which the test runner prints.
    const prev = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = prev;

    try f.writeConfig("return { input = { leader = ',' } }");
    var clean = (try f.run(&.{ "play", "g" })).ok;
    defer clean.deinit();
    try testing.expectEqualStrings("", try startupNotice(a, &clean));

    try f.writeConfig("return { input = { leader = 'q', leadr = 1 } }");
    var both = (try f.run(&.{ "play", "g" })).ok;
    defer both.deinit();
    try testing.expectEqualStrings(
        "config.lua: input.leadr: unknown key, ignored (did you mean input.leader?); Leader q shadows: quit / close (menu); quit temui (quit menu); quit (browser menu)",
        try startupNotice(a, &both),
    );
    // A default binding the leader shadows is a notice; a remapped one no longer is.
    try f.writeConfig("return { input = { leader = 'g' }, controls = require 'controls' }");
    var shadow = (try f.run(&.{ "play", "g" })).ok;
    defer shadow.deinit();
    try testing.expect(std.mem.indexOf(u8, try startupNotice(a, &shadow), "select (game") != null);
    try f.writeControls("return { snes = { { keys = { select = 'v' } } }, nes = { { keys = { select = 'v' } } }, gb = { { keys = { select = 'v' } } }, retropad = { { keys = { select = 'v' } } } }");
    var moved = (try f.run(&.{ "play", "g" })).ok;
    defer moved.deinit();
    try testing.expect(std.mem.indexOf(u8, try startupNotice(a, &moved), "select (game") == null);
}

const gb_m = "return { gb = { { keys = { a = 'm' } } } }";

fn gbA(cfg: *const Config) ?@import("../term/keys.zig").Key {
    return cfg.controlsFor(.gb).controllers[0].keys.get(.a);
}

test "controls.lua: picked up without a config.lua; --no-config ignores it; core doesn't read it" {
    var f: Fixture = try .init();
    defer f.deinit();
    // No file yet: defaults, and where a remap would go.
    var none = (try f.run(&.{ "play", "g" })).ok;
    defer none.deinit();
    try testing.expect(none.file.defaults == .missing);
    try testing.expect(std.mem.endsWith(u8, none.controls_path.?, "controls.lua"));
    try testing.expectEqual(null, none.cfg.controls_lua);
    try testing.expect(none.cfg.requires_controls);

    try f.writeControls(gb_m);
    var r = (try f.run(&.{ "play", "g" })).ok;
    defer r.deinit();
    try testing.expect(r.file.defaults == .missing);
    try testing.expect(gbA(&r.cfg).?.eql(.{ .char = 'm' }));
    try testing.expectEqual(Config.ControlsFrom.@"controls.lua", r.cfg.controls_from.get(.gb));
    try testing.expectEqual(Config.ControlsFrom.default, r.cfg.controls_from.get(.snes));
    try testing.expect(r.cfg.inControlsLua(.gb) and !r.cfg.inControlsLua(.snes));
    try testing.expect(!r.cfg.overridesControlsLua(.gb));
    var opts = cli.parse(&.{ "play", "g" }).ok;
    applyTo(&r, &opts);
    try testing.expect(opts.controls.mapping(.gb).controllers[0].keys.get(.a).?.eql(.{ .char = 'm' }));
    try testing.expectEqualStrings(r.controls_path.?, opts.controls.path.?);

    var n = (try f.run(&.{ "play", "g", "--no-config" })).ok;
    defer n.deinit();
    try testing.expectEqual(null, n.controls_path);
    try testing.expect(gbA(&n.cfg).?.eql(.{ .char = 'l' }));

    try f.writeControls("error('broken')");
    var c = (try f.run(&.{ "core", "list" })).ok;
    defer c.deinit();
    // `run` reads it (and fails on it), but keeps nothing of the controls.
    try testing.expectEqual(Failure.Kind.file, (try f.run(&.{ "run", "--headless", "--rom", "g", "--frames", "1" })).err.kind);
    try f.writeControls(gb_m);
    var run = (try f.run(&.{ "run", "--headless", "--rom", "g", "--frames", "1" })).ok;
    defer run.deinit();
    try testing.expect(gbA(&run.cfg).?.eql(.{ .char = 'l' }));
}

test "controls.lua: a broken file is exit 2 with file:line, required or not" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.writeControls("return {\n  gb = ,\n}");
    for ([_]?[]const u8{ null, "return {}", "return { controls = require 'controls' }" }) |config| {
        if (config) |c| try f.writeConfig(c);
        const r = try f.run(&.{ "play", "g" });
        try testing.expectEqual(Failure.Kind.file, r.err.kind);
        try testing.expect(std.mem.endsWith(u8, r.err.path, "controls.lua"));
        try testing.expect(std.mem.indexOf(u8, try Fixture.message(r), "\n  controls.lua:2: ") != null);
    }
}

test "controls.lua: an invalid value is reported once, against controls.lua, required or not" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.writeControls("return { gb = { { keys = { x = 'm' } } }, gbc = {} }");
    const want_err = "controls.lua: gb[1].keys.x: gb has no x button; it has up, down, left, right, a, b, start or select";
    for ([_]?[]const u8{ null, "return { controls = require 'controls' }", "return {}" }) |config| {
        if (config) |c| try f.writeConfig(c);
        const r = try f.run(&.{ "play", "g" });
        try testing.expectEqual(Failure.Kind.invalid, r.err.kind);
        try testing.expectEqual(1, r.err.messages.len);
        try testing.expectEqualStrings(want_err, r.err.messages[0]);
        // With only the built-in config, the error names controls.lua.
        try testing.expectEqual(config == null, std.mem.endsWith(u8, r.err.path, "controls.lua"));
    }
    // Warnings once, too.
    try f.writeControls("return { gbc = {} }");
    var w = (try f.run(&.{ "play", "g" })).ok;
    defer w.deinit();
    try testing.expectEqual(1, w.warnings.len);
    try testing.expectEqualStrings("controls.lua: gbc: unknown key, ignored (did you mean gb?)", w.warnings[0]);
}

test "controls.lua: not required, and overridden by the config" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.writeControls("return { gb = { { keys = { a = 'm' } } }, nes = { { keys = { a = 'n' } } } }");
    try f.writeConfig("return { audio = { step = 30 } }");
    var not_req = (try f.run(&.{ "play", "g" })).ok;
    defer not_req.deinit();
    try testing.expect(!not_req.cfg.requires_controls);
    try testing.expect(gbA(&not_req.cfg).?.eql(.{ .char = 'l' }));
    // Not "overrides": nothing requires it at all.
    try testing.expect(!not_req.cfg.overridesControlsLua(.gb));
    try testing.expect(not_req.cfg.inControlsLua(.gb));

    try f.writeConfig(
        \\local c = require "controls"
        \\c.gb = { { keys = { a = "z" } } }
        \\return { controls = c }
    );
    var over = (try f.run(&.{ "play", "g" })).ok;
    defer over.deinit();
    try testing.expect(over.cfg.requires_controls);
    try testing.expect(gbA(&over.cfg).?.eql(.{ .char = 'z' }));
    try testing.expectEqual(Config.ControlsFrom.config, over.cfg.controls_from.get(.gb));
    try testing.expect(over.cfg.overridesControlsLua(.gb));
    try testing.expectEqual(Config.ControlsFrom.@"controls.lua", over.cfg.controls_from.get(.nes));
    try testing.expect(!over.cfg.overridesControlsLua(.nes));
    try testing.expect(!over.cfg.overridesControlsLua(.snes));
}

test "controls.lua: reserved keys, after the flags, are warnings; the config's are errors" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.writeControls(gb_m);
    // A flag makes its binding the leader: a warning naming the flag.
    var r = (try f.run(&.{ "play", "g", "--input.leader", "m" })).ok;
    defer r.deinit();
    try testing.expectEqual(1, r.warnings.len);
    try testing.expectEqualStrings("controls.lua: gb[1].keys.a: \"m\" is the leader (--input.leader), so it does nothing", r.warnings[0]);
    // A leader set in the config: still a warning, required or not.
    try f.writeConfig("return { input = { leader = 'm' }, controls = require 'controls' }");
    var c = (try f.run(&.{ "play", "g" })).ok;
    defer c.deinit();
    try testing.expectEqualStrings("controls.lua: gb[1].keys.a: \"m\" is the leader, so it does nothing", c.warnings[0]);
    // `run` keeps the default leader: Space bound in controls.lua while the
    // config's leader is another key doesn't stop it.
    try f.writeConfig("return { input = { leader = ',' }, controls = require 'controls' }");
    try f.writeControls("return { gb = { { keys = { a = 'space' } } } }");
    var play = (try f.run(&.{ "play", "g" })).ok;
    defer play.deinit();
    try testing.expectEqual(0, play.warnings.len);
    var run_ = (try f.run(&.{ "run", "--headless", "--rom", "g", "--frames", "1" })).ok;
    defer run_.deinit();
    try testing.expectEqualStrings("controls.lua: gb[1].keys.a: \"space\" is the leader, so it does nothing", run_.warnings[0]);
    // A config binding of its own is named as the config's, and an error.
    try f.writeConfig("return { input = { leader = 'm' }, controls = { snes = { { keys = { b = 'm' } } } } }");
    try f.writeControls("return {}");
    const own = try f.run(&.{ "play", "g" });
    try testing.expectEqualStrings("controls.snes[1].keys.b: \"m\" is the leader", own.err.messages[0]);
    // The quick keys, from the config or a flag.
    try f.writeConfig("return { input = { quick_save = 'f5' }, controls = require 'controls' }");
    try f.writeControls("return { gb = { { keys = { a = 'f5', b = 'f9' } } } }");
    var q = (try f.run(&.{ "play", "g", "--input.quick_load", "f9" })).ok;
    defer q.deinit();
    try testing.expectEqual(2, q.warnings.len);
    try testing.expectEqualStrings("controls.lua: gb[1].keys.a: \"f5\" is the quick-save key, so it does nothing", q.warnings[0]);
    try testing.expectEqualStrings("controls.lua: gb[1].keys.b: \"f9\" is the quick-load key (--input.quick_load), so it does nothing", q.warnings[1]);
    // A clash of the quick keys through a flag is a flag error.
    const clash = try f.run(&.{ "play", "g", "--input.quick_load", "f5" });
    try testing.expectEqual(Failure.Kind.flags, clash.err.kind);
    try testing.expectEqualStrings("input.quick_load: the same key as input.quick_save (f5); they must differ", clash.err.messages[0]);
}
