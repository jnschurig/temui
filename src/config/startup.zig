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
const keyname = @import("keyname.zig");
const load = @import("load.zig");
const caps = @import("../term/caps.zig");
const leader = @import("../ui/leader.zig");
const conflicts = @import("conflicts.zig");
const map = @import("../controls/map.zig");

const log = std.log.scoped(.config);

pub const Startup = struct {
    cfg: Config,
    file: File,
    output: []const u8 = "",
    warnings: []const []const u8 = &.{},
    controls_path: ?[]const u8 = null,

    pub const File = union(enum) {
        read: []const u8,
        defaults: load.Loaded.Why,
        not_read,
    };

    pub fn deinit(s: *Startup) void {
        s.cfg.deinit();
    }
};

pub const Failure = struct {
    kind: Kind,
    path: []const u8 = "",
    messages: []const []const u8,

    pub const Kind = enum { file, invalid, flags };

    pub fn write(f: Failure, w: *Writer) Writer.Error!void {
        switch (f.kind) {
            .file => {
                const m = f.messages[0];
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

pub fn resolve(io: Io, gpa: Allocator, arena: Allocator, opts: *const cli.Options, o: Options) Allocator.Error!Result {
    var cfg: Config = try .init(gpa);
    errdefer cfg.deinit();
    const schema_opts: schema.Options = .{ .home = dirs.homeDir(o.os, o.env), .os = o.os };
    var s: Startup = .{ .cfg = undefined, .file = .not_read };
    if (opts.command == .help or opts.command == .version) {
        for (opts.sets()) |st| _ = try schema.applyText(&cfg, arena, st.key, st.text, st.flag, schema_opts);
        s.cfg = cfg;
        return .{ .ok = s };
    }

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
            .failed => |f| return fail(&cfg, .{ .kind = .file, .path = f.path, .messages = try arena.dupe([]const u8, &.{f.message}) }),
            .loaded => |l| {
                s.file = if (l.builtin) .{ .defaults = .{ .missing = l.path } } else .{ .read = l.path };
                invalid_path = if (!l.builtin) l.path else if (l.controls != null) l.controls_path else null;
                s.output = l.output;
                s.controls_path = l.controls_path;
                var validate_opts = schema_opts;
                validate_opts.cross_check = false;
                const report = try schema.validateLayered(&cfg, arena, l.value, l.controls, l.requires(load.controls_module), validate_opts);
                if (report.errors.len > 0) return fail(&cfg, .{ .kind = .invalid, .path = invalid_path orelse l.path, .messages = report.errors });
                s.warnings = report.warnings;
                if (opts.command == .run or opts.command == .saves) schema.keepRunKeys(&cfg, opts.command == .run and opts.run.playable);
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
        var from_flag = false;
        for (std.enums.values(keyname.Reserved.Which)) |w| {
            if (cfg.source[schema.reservedIndex(w)] == .flag) from_flag = true;
        }
        return fail(&cfg, if (from_flag or invalid_path == null)
            .{ .kind = .flags, .messages = clashes }
        else
            .{ .kind = .invalid, .path = invalid_path.?, .messages = clashes });
    }
    const shadowed = try schema.shadowedInControlsLua(&cfg, arena);
    if (shadowed.len > 0) s.warnings = try std.mem.concat(arena, []const u8, &.{ s.warnings, shadowed });
    s.cfg = cfg;
    return .{ .ok = s };
}

fn playsGames(c: cli.Command) bool {
    return c == .play or c == .attach or c == .browse or c == .run;
}

fn fail(cfg: *Config, f: Failure) Result {
    cfg.deinit();
    return .{ .err = f };
}

pub fn applyTo(s: *const Startup, opts: *cli.Options) void {
    const cfg = &s.cfg;
    opts.video_renderer = cfg.video.renderer;
    opts.renderer_flag = cfg.source[comptime schema.find("video.renderer").?] == .flag;
    opts.status_line = cfg.status_line;
    opts.controls = .init(cfg, s.controls_path);
    const tuning: cli.Tuning = .{
        .speed = cfg.emulation.speed,
        .present_fps = cfg.video.present_fps,
        .keys = cfg.input,
        .audio_buffer_ms = cfg.audio.buffer_ms,
        .audio_period_ms = cfg.audio.period_ms,
        .volume_step = cfg.audio.step,
        .volume = switch (cfg.audio.volume) {
            .last => null,
            .pct => |p| p,
        },
        .saves = cfg.saves,
    };
    opts.play.tuning = tuning;
    opts.attach.tuning = tuning;
    const b = &opts.browse;
    b.tuning = tuning;
    b.buildbot_url = cfg.cores.buildbot_url;
    b.roms_dir = cfg.roms.dir;
    b.open_last = cfg.roms.open_last;
    opts.run.saves = cfg.saves;
    opts.saves.dir = cfg.saves.dir;
}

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
        const cut = if (schema.show(&s.cfg, i, &w)) false else |_| true;
        const src = if (systemOf(i)) |sys| @tagName(s.cfg.controls_from.get(sys)) else @tagName(s.cfg.source[i]);
        log.info("{s} = {s}{s} ({s})", .{ k.path, w.buffered(), if (cut) " ... (cut)" else "", src });
    }
    logControls(s);
}

fn systemOf(i: usize) ?map.System {
    for (std.enums.values(map.System)) |sys| if (schema.controlsIndex(sys) == i) return sys;
    return null;
}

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

const testing = std.testing;
const logs = @import("../testing/logs.zig");

const Fixture = struct {
    d: load.TestDir,

    fn init() !Fixture {
        return .{ .d = try .init() };
    }

    fn deinit(f: *Fixture) void {
        f.d.deinit();
    }

    fn run(f: *Fixture, args: []const [:0]const u8) !Result {
        const parsed = cli.parse(args);
        if (parsed == .err) return error.TestUnexpectedResult;
        return resolve(testing.io, testing.allocator, f.d.a(), &parsed.ok, .{ .env = f.d.env() });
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

test "no file: defaults" {
    var f: Fixture = try .init();
    defer f.deinit();
    var r = (try f.run(&.{ "play", "g" })).ok;
    defer r.deinit();
    try testing.expect(r.file.defaults == .missing);
    try testing.expectEqualStrings("1", try schema.showForTest(&r.cfg, "emulation.speed"));
}

test "flags beat the file, which beats the defaults" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.d.write("temui/config.lua", "print('hello')\nreturn { emulation = { speed = 2 }, audio = { step = 30 }, nope = {} }");
    var r = (try f.run(&.{ "play", "g", "--emulation.speed", "4", "-v" })).ok;
    defer r.deinit();
    try testing.expect(r.file == .read);
    try testing.expectEqualStrings("hello\n", r.output);
    try testing.expectEqual(1, r.warnings.len);
    try testing.expectEqualStrings("4", try schema.showForTest(&r.cfg, "emulation.speed"));
    try testing.expectEqualStrings("30", try schema.showForTest(&r.cfg, "audio.step"));
    try testing.expectEqualStrings("\"debug\"", try schema.showForTest(&r.cfg, "log.level"));
    try testing.expectEqual(Config.Source.flag, r.cfg.source[schema.find("emulation.speed").?]);
    try testing.expectEqual(Config.Source.config, r.cfg.source[schema.find("audio.step").?]);
    try testing.expectEqual(Config.Source.default, r.cfg.source[schema.find("video.renderer").?]);
    var a = (try f.run(&.{ "play", "g", "--speed", "max" })).ok;
    defer a.deinit();
    try testing.expectEqualStrings("\"max\"", try schema.showForTest(&a.cfg, "emulation.speed"));
}

test "--no-config and --config" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.d.write("temui/config.lua", "return { audio = { step = 30 } }");
    var n = (try f.run(&.{ "play", "g", "--no-config" })).ok;
    defer n.deinit();
    try testing.expect(n.file.defaults == .skipped);
    try testing.expectEqualStrings("20", try schema.showForTest(&n.cfg, "audio.step"));
    try f.d.write("other.lua", "return { audio = { step = 40 } }");
    const other = try f.d.sub("other.lua");
    var c = (try f.run(&.{ "play", "g", "--config", other })).ok;
    defer c.deinit();
    try testing.expectEqualStrings("40", try schema.showForTest(&c.cfg, "audio.step"));
}

test "run keeps only the keys every command uses, and saves.dir" {
    var f: Fixture = try .init();
    defer f.deinit();
    const windows = builtin.os.tag == .windows;
    const dir_in = if (windows) "C:/s" else "/s";
    const dir_out = if (windows) "C:\\s" else "/s";
    try f.d.write("temui/config.lua", "return { emulation = { speed = 2 }, log = { level = 'warn' }, saves = { dir = '" ++ dir_in ++ "', resume = false } }");
    var r = (try f.run(&.{ "run", "--headless", "--rom", "g", "--frames", "1" })).ok;
    defer r.deinit();
    try testing.expectEqualStrings("1", try schema.showForTest(&r.cfg, "emulation.speed"));
    try testing.expectEqualStrings(if (windows) "\"C:\\\\s\"" else "\"/s\"", try schema.showForTest(&r.cfg, "saves.dir"));
    try testing.expectEqualStrings("true", try schema.showForTest(&r.cfg, "saves.resume"));
    var opts = cli.parse(&.{ "run", "--headless", "--rom", "g", "--frames", "1" }).ok;
    applyTo(&r, &opts);
    try testing.expectEqualStrings(dir_out, opts.run.saves.dir.?);
    try testing.expectEqual(Config.Source.default, r.cfg.source[schema.find("emulation.speed").?]);
    try testing.expectEqualStrings("\"warn\"", try schema.showForTest(&r.cfg, "log.level"));
    var c = (try f.run(&.{ "core", "list" })).ok;
    defer c.deinit();
    try testing.expectEqualStrings("2", try schema.showForTest(&c.cfg, "emulation.speed"));
}

test "run --playable keeps all of saves, and nothing else that run doesn't read" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.d.write("temui/config.lua", "return { emulation = { speed = 2 }, audio = { step = 30 }, saves = { resume = false, autosave_interval = 3 } }");
    for ([_][]const [:0]const u8{
        &.{ "run", "--headless", "--rom", "g", "--playable" },
        &.{ "ctl", "spawn", "--rom", "g", "--playable" },
    }) |args| {
        var r = (try f.run(args)).ok;
        defer r.deinit();
        var opts = cli.parse(args).ok;
        applyTo(&r, &opts);
        try testing.expect(!opts.run.saves.@"resume");
        try testing.expectEqual(3, opts.run.saves.autosave_interval);
        try testing.expect(opts.run.speed.eql(.normal));
        try testing.expectEqualStrings("1", try schema.showForTest(&r.cfg, "emulation.speed"));
        try testing.expectEqualStrings("20", try schema.showForTest(&r.cfg, "audio.step"));
    }
    const args = [_][:0]const u8{ "run", "--headless", "--rom", "g", "--playable", "--saves.autosave_interval", "7" };
    var r = (try f.run(&args)).ok;
    defer r.deinit();
    var opts = cli.parse(&args).ok;
    applyTo(&r, &opts);
    try testing.expectEqual(7, opts.run.saves.autosave_interval);
}

test "detect and config read no file, but -v still applies" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.d.write("temui/config.lua", "error('should not run')");
    var r = (try f.run(&.{ "detect", "-v" })).ok;
    defer r.deinit();
    try testing.expect(r.file == .not_read);
    try testing.expectEqualStrings("\"debug\"", try schema.showForTest(&r.cfg, "log.level"));
}

test "a Lua error names file:line" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.d.write("temui/config.lua", "local x = 1\nerror('boom')");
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
    try f.d.write("temui/config.lua", "return { audio = { step = 0, volume = 'loud' } }");
    const r = try f.run(&.{ "play", "g" });
    const m = try Fixture.message(r);
    try testing.expect(std.mem.find(u8, m, "2 errors in config ") != null);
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
    try f.d.write("temui/config.lua", "return { input = { leader = 'ctrl-g' } }");
    const fromFile = try f.run(&.{ "play", "g", "--input.leader", "ctrl-]" });
    try testing.expectEqual(Failure.Kind.flags, fromFile.err.kind);
    try f.d.write("temui/config.lua", "return { input = { leader = 'ctrl-]' } }");
    const r = try f.run(&.{ "play", "g" });
    try testing.expectEqual(Failure.Kind.invalid, r.err.kind);
    var fixed = (try f.run(&.{ "play", "g", "--input.mode_key", "ctrl-g" })).ok;
    defer fixed.deinit();
    try testing.expectEqualStrings("\"ctrl-]\"", try schema.showForTest(&fixed.cfg, "input.leader"));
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
        try testing.expect(opts.play.tuning.keys.mode_key.eql(.{ .ctrl_named = .tab }));
        try testing.expect(opts.browse.tuning.keys.mode_key.eql(.{ .ctrl_named = .tab }));
    }
    const bad = try f.run(&.{ "play", "g", "--mode-key", "ctrl-c" });
    try testing.expectEqual(Failure.Kind.flags, bad.err.kind);
    try testing.expect(std.mem.find(u8, bad.err.messages[0], "reserved for quitting; it can't be used") != null);
}

test "help and version: valid flags apply, bad ones don't stop them" {
    var f: Fixture = try .init();
    defer f.deinit();
    var r = (try f.run(&.{ "--verbose", "--version", "--speed", "fast" })).ok;
    defer r.deinit();
    try testing.expect(r.file == .not_read);
    try testing.expectEqualStrings("\"debug\"", try schema.showForTest(&r.cfg, "log.level"));
    var h = (try f.run(&.{ "--help", "--emulation.speed=fast" })).ok;
    defer h.deinit();
    try testing.expectEqualStrings("1", try schema.showForTest(&h.cfg, "emulation.speed"));
}

test "applyTo: play and the browser get speed, present fps, sound buffer, mode key, quick keys, renderer, buildbot URL and the roms keys" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.d.write("temui/config.lua",
        \\return {
        \\  emulation = { speed = 2 }, video = { present_fps = { default = 30, snes = 60.1 }, renderer = { wezterm = 'halfblock', default = 'ascii' } },
        \\  input = { mode_key = 'ctrl-g', quick_save = 'f5', quick_load = 'f9' }, cores = { buildbot_url = 'https://mirror.example/nightly' },
        \\  roms = { dir = '/r/roms', open_last = true }, audio = { buffer_ms = 20, period_ms = 3 },
        \\}
    );
    for ([_][]const [:0]const u8{ &.{ "play", "g" }, &.{} }) |args| {
        var r = (try f.run(args)).ok;
        defer r.deinit();
        var opts = cli.parse(args).ok;
        applyTo(&r, &opts);
        for ([_]cli.Tuning{ opts.play.tuning, opts.attach.tuning, opts.browse.tuning }) |t| {
            try testing.expect(t.speed.eql(.{ .x = 2 }));
            try testing.expectEqual(@as(?f64, 60.1), t.present_fps.of(.snes));
            try testing.expectEqual(@as(?f64, 30), t.present_fps.of(.nes));
            try testing.expectEqual(20, t.audio_buffer_ms);
            try testing.expectEqual(3, t.audio_period_ms);
            try testing.expect(t.keys.mode_key.eql(.{ .ctrl = 'g' }));
            try testing.expect(t.keys.quick_save.eql(.{ .function = 5 }));
            try testing.expect(t.keys.quick_load.eql(.{ .function = 9 }));
        }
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
    try f.d.write("temui/config.lua",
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
    try f.d.write("temui/config.lua", "return { video = { renderer = { wezterm = 'halfblock', default = 'ascii' } } }");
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
    const a = f.d.a();
    const lv = logs.quiet();
    defer logs.restore(lv);

    try f.d.write("temui/config.lua", "return { input = { leader = ',' } }");
    var clean = (try f.run(&.{ "play", "g" })).ok;
    defer clean.deinit();
    try testing.expectEqualStrings("", try startupNotice(a, &clean));

    try f.d.write("temui/config.lua", "return { input = { leader = 'q', leadr = 1 } }");
    var both = (try f.run(&.{ "play", "g" })).ok;
    defer both.deinit();
    try testing.expectEqualStrings(
        "config.lua: input.leadr: unknown key, ignored (did you mean input.leader?); Leader q shadows: quit / close (menu); quit temui (quit menu); quit (browser menu)",
        try startupNotice(a, &both),
    );
    try f.d.write("temui/config.lua", "return { input = { leader = 'g' }, controls = require 'controls' }");
    var shadow = (try f.run(&.{ "play", "g" })).ok;
    defer shadow.deinit();
    try testing.expect(std.mem.find(u8, try startupNotice(a, &shadow), "select (game") != null);
    try f.d.write("temui/controls.lua", "return { snes = { { keys = { select = 'v' } } }, nes = { { keys = { select = 'v' } } }, gb = { { keys = { select = 'v' } } }, retropad = { { keys = { select = 'v' } } } }");
    var moved = (try f.run(&.{ "play", "g" })).ok;
    defer moved.deinit();
    try testing.expect(std.mem.find(u8, try startupNotice(a, &moved), "select (game") == null);
}

const gb_m = "return { gb = { { keys = { a = 'm' } } } }";

fn gbA(cfg: *const Config) ?@import("../term/keys.zig").Key {
    return cfg.controlsFor(.gb).controllers[0].keys.get(.a);
}

test "controls.lua: picked up without a config.lua; --no-config ignores it; core doesn't read it" {
    var f: Fixture = try .init();
    defer f.deinit();
    var none = (try f.run(&.{ "play", "g" })).ok;
    defer none.deinit();
    try testing.expect(none.file.defaults == .missing);
    try testing.expect(std.mem.endsWith(u8, none.controls_path.?, "controls.lua"));
    try testing.expectEqual(null, none.cfg.controls_lua);
    try testing.expect(none.cfg.requires_controls);

    try f.d.write("temui/controls.lua", gb_m);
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

    try f.d.write("temui/controls.lua", "error('broken')");
    var c = (try f.run(&.{ "core", "list" })).ok;
    defer c.deinit();
    try testing.expectEqual(Failure.Kind.file, (try f.run(&.{ "run", "--headless", "--rom", "g", "--frames", "1" })).err.kind);
    try f.d.write("temui/controls.lua", gb_m);
    var run = (try f.run(&.{ "run", "--headless", "--rom", "g", "--frames", "1" })).ok;
    defer run.deinit();
    try testing.expect(gbA(&run.cfg).?.eql(.{ .char = 'l' }));
}

test "controls.lua: a broken file is exit 2 with file:line, required or not" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.d.write("temui/controls.lua", "return {\n  gb = ,\n}");
    for ([_]?[]const u8{ null, "return {}", "return { controls = require 'controls' }" }) |config| {
        if (config) |c| try f.d.write("temui/config.lua", c);
        const r = try f.run(&.{ "play", "g" });
        try testing.expectEqual(Failure.Kind.file, r.err.kind);
        try testing.expect(std.mem.endsWith(u8, r.err.path, "controls.lua"));
        try testing.expect(std.mem.find(u8, try Fixture.message(r), "\n  controls.lua:2: ") != null);
    }
}

test "controls.lua: an invalid value is reported once, against controls.lua, required or not" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.d.write("temui/controls.lua", "return { gb = { { keys = { x = 'm' } } }, gbc = {} }");
    const want_err = "controls.lua: gb[1].keys.x: gb has no x button; it has up, down, left, right, a, b, start or select";
    for ([_]?[]const u8{ null, "return { controls = require 'controls' }", "return {}" }) |config| {
        if (config) |c| try f.d.write("temui/config.lua", c);
        const r = try f.run(&.{ "play", "g" });
        try testing.expectEqual(Failure.Kind.invalid, r.err.kind);
        try testing.expectEqual(1, r.err.messages.len);
        try testing.expectEqualStrings(want_err, r.err.messages[0]);
        try testing.expectEqual(config == null, std.mem.endsWith(u8, r.err.path, "controls.lua"));
    }
    try f.d.write("temui/controls.lua", "return { gbc = {} }");
    var w = (try f.run(&.{ "play", "g" })).ok;
    defer w.deinit();
    try testing.expectEqual(1, w.warnings.len);
    try testing.expectEqualStrings("controls.lua: gbc: unknown key, ignored (did you mean gb?)", w.warnings[0]);
}

test "controls.lua: not required, and overridden by the config" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.d.write("temui/controls.lua", "return { gb = { { keys = { a = 'm' } } }, nes = { { keys = { a = 'n' } } } }");
    try f.d.write("temui/config.lua", "return { audio = { step = 30 } }");
    var not_req = (try f.run(&.{ "play", "g" })).ok;
    defer not_req.deinit();
    try testing.expect(!not_req.cfg.requires_controls);
    try testing.expect(gbA(&not_req.cfg).?.eql(.{ .char = 'l' }));
    try testing.expect(!not_req.cfg.overridesControlsLua(.gb));
    try testing.expect(not_req.cfg.inControlsLua(.gb));

    try f.d.write("temui/config.lua",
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
    try f.d.write("temui/controls.lua", gb_m);
    var r = (try f.run(&.{ "play", "g", "--input.leader", "m" })).ok;
    defer r.deinit();
    try testing.expectEqual(1, r.warnings.len);
    try testing.expectEqualStrings("controls.lua: gb[1].keys.a: \"m\" is the leader (--input.leader), so it does nothing", r.warnings[0]);
    try f.d.write("temui/config.lua", "return { input = { leader = 'm' }, controls = require 'controls' }");
    var c = (try f.run(&.{ "play", "g" })).ok;
    defer c.deinit();
    try testing.expectEqualStrings("controls.lua: gb[1].keys.a: \"m\" is the leader, so it does nothing", c.warnings[0]);
    try f.d.write("temui/config.lua", "return { input = { leader = ',' }, controls = require 'controls' }");
    try f.d.write("temui/controls.lua", "return { gb = { { keys = { a = 'space' } } } }");
    var play = (try f.run(&.{ "play", "g" })).ok;
    defer play.deinit();
    try testing.expectEqual(0, play.warnings.len);
    var run_ = (try f.run(&.{ "run", "--headless", "--rom", "g", "--frames", "1" })).ok;
    defer run_.deinit();
    try testing.expectEqualStrings("controls.lua: gb[1].keys.a: \"space\" is the leader, so it does nothing", run_.warnings[0]);
    try f.d.write("temui/config.lua", "return { input = { leader = 'm' }, controls = { snes = { { keys = { b = 'm' } } } } }");
    try f.d.write("temui/controls.lua", "return {}");
    const own = try f.run(&.{ "play", "g" });
    try testing.expectEqualStrings("controls.snes[1].keys.b: \"m\" is the leader", own.err.messages[0]);
    try f.d.write("temui/config.lua", "return { input = { quick_save = 'f5' }, controls = require 'controls' }");
    try f.d.write("temui/controls.lua", "return { gb = { { keys = { a = 'f5', b = 'f9' } } } }");
    var q = (try f.run(&.{ "play", "g", "--input.quick_load", "f9" })).ok;
    defer q.deinit();
    try testing.expectEqual(2, q.warnings.len);
    try testing.expectEqualStrings("controls.lua: gb[1].keys.a: \"f5\" is the quick-save key, so it does nothing", q.warnings[0]);
    try testing.expectEqualStrings("controls.lua: gb[1].keys.b: \"f9\" is the quick-load key (--input.quick_load), so it does nothing", q.warnings[1]);
    const clash = try f.run(&.{ "play", "g", "--input.quick_load", "f5" });
    try testing.expectEqual(Failure.Kind.flags, clash.err.kind);
    try testing.expectEqualStrings("input.quick_load: the same key as input.quick_save (f5); they must differ", clash.err.messages[0]);
}
