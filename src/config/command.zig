//! `temui config path|check [<file>]|init`. Needs no terminal: `check`
//! runs the file and validates it as startup would.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Writer = Io.Writer;
const Os = std.Target.Os.Tag;
const cli = @import("../cli.zig");
const dirs = @import("../fs/dirs.zig");
const Config = @import("Config.zig");
const schema = @import("schema.zig");
const load = @import("load.zig");
const fs_reason = @import("../fs/reason.zig");
const controls_file = @import("../controls/file.zig");

pub const Options = struct {
    os: Os = builtin.os.tag,
    env: dirs.Env,
    budget: Io.Duration = .fromSeconds(1),
    /// `init`'s question when files exist: true replaces them. Null: no
    /// terminal to ask on (stdin and stderr), so init refuses unless
    /// `--force`.
    confirm: ?*const fn (io: Io, question: []const u8) bool = null,
};

/// Runs the subcommand: the exit status.
pub fn run(io: Io, gpa: Allocator, arena: Allocator, opts: *const cli.Options, o: Options, out: *Writer, err: *Writer) !u8 {
    const c = opts.config;
    const explicit = if (c.sub == .check) c.file orelse opts.config_path else opts.config_path;
    const lopts: load.Options = .{ .explicit = explicit, .os = o.os, .env = o.env, .budget = o.budget };
    return switch (c.sub) {
        .path => path(io, arena, lopts, out, err),
        .check => check(io, gpa, arena, blk: {
            var l = lopts;
            l.controls = true;
            break :blk l;
        }, out, err),
        .init => init(io, arena, lopts, c.force, o.confirm, out, err),
    };
}

/// Prints the path alone on stdout (for `$EDITOR "$(temui config path)"`),
/// and a note on stderr when there is no file there.
fn path(io: Io, arena: Allocator, lopts: load.Options, out: *Writer, err: *Writer) !u8 {
    const p = try load.resolvePath(arena, lopts) orelse return noHome(err);
    try out.print("{s}\n", .{p});
    Io.Dir.cwd().access(io, p, .{}) catch |e| switch (e) {
        error.FileNotFound => try err.writeAll("temui: no file there: built-in defaults apply ('temui config init' writes one)\n"),
        else => try err.print("temui: cannot read it: {s}\n", .{fs_reason.of(e)}),
    };
    return 0;
}

fn noHome(err: *Writer) !u8 {
    try err.writeAll("temui: no config path: home directory not set (use --config <file>)\n");
    return 1;
}

/// Runs and validates the file, and `controls.lua` beside it, as startup
/// would: errors, warnings and the file's output on stdout; exit 1 on
/// errors.
fn check(io: Io, gpa: Allocator, arena: Allocator, lopts: load.Options, out: *Writer, err: *Writer) !u8 {
    const l = switch (try load.load(io, arena, lopts)) {
        .defaults => |why| switch (why) {
            .missing => |p| {
                try out.print("{s}: no file; built-in defaults apply\n", .{p});
                return 0;
            },
            .no_home => return noHome(err),
            .skipped => unreachable, // `config` refuses --no-config
        },
        .failed => |f| {
            try writeOutput(out, f.output);
            try out.print("error: {s}\n{s}: failed\n", .{ f.message, f.path });
            return 1;
        },
        .loaded => |l| l,
    };
    if (l.builtin) {
        try out.print("{s}: no file; built-in defaults apply\n", .{l.path});
        if (l.controls == null) return 0;
    }
    try writeOutput(out, l.output);
    var cfg: Config = try .init(gpa);
    defer cfg.deinit();
    const report = try schema.validateLayered(&cfg, arena, l.value, l.controls, l.requires(load.controls_module), .{ .home = dirs.homeDir(lopts.os, lopts.env), .os = lopts.os });
    for (report.warnings) |w| try out.print("warning: {s}\n", .{w});
    for (report.errors) |e| try out.print("error: {s}\n", .{e});
    // The files checked: the config and controls.lua, when each exists.
    const checked = if (l.builtin) "" else l.path;
    const controls = if (l.controls != null) l.controls_path.? else "";
    const sep = if (checked.len > 0 and controls.len > 0) " and " else "";
    const n = report.errors.len;
    if (n > 0) {
        try out.print("{s}{s}{s}: {d} error{s}\n", .{ checked, sep, controls, n, if (n == 1) "" else "s" });
        return 1;
    }
    try out.print("{s}{s}{s}: ok\n", .{ checked, sep, controls });
    if (!l.builtin and !cfg.requires_controls)
        try out.print("note: the config doesn't require \"controls\": remaps made in the controls screen won't apply (add `controls = require \"controls\"`)\n", .{});
    return 0;
}

fn writeOutput(out: *Writer, output: []const u8) !void {
    if (output.len == 0) return;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, output, "\n"), '\n');
    while (lines.next()) |line| try out.print("output: {s}\n", .{line});
}

/// Writes both templates, `config.lua` and `controls.lua` beside it,
/// creating the directory. Existing files are replaced only when the user
/// says so (or `--force`), each renamed to a free backup first.
fn init(io: Io, arena: Allocator, lopts: load.Options, force: bool, confirm: ?*const fn (Io, []const u8) bool, out: *Writer, err: *Writer) !u8 {
    const p = try load.resolvePath(arena, lopts) orelse return noHome(err);
    const dir = std.fs.path.dirname(p);
    const files = [2][]const u8{ p, try std.fs.path.join(arena, &.{ dir orelse ".", controls_file.name }) };
    var datas: [2][]const u8 = undefined;
    {
        var aw: Writer.Allocating = .init(arena);
        try template(&aw.writer);
        datas[0] = aw.written();
        var cw: Writer.Allocating = .init(arena);
        const defaults: Config = .{};
        try controls_file.template(&cw.writer, defaults.input.leader, defaults.input.mode_key);
        datas[1] = cw.written();
    }
    const cwd = Io.Dir.cwd();

    var existing: std.ArrayList([]const u8) = .empty;
    for (files) |f| {
        cwd.access(io, f, .{}) catch |e| switch (e) {
            error.FileNotFound => continue,
            else => {
                try err.print("temui: cannot read {s}: {t}\n", .{ f, e });
                return 1;
            },
        };
        try existing.append(arena, f);
    }
    if (existing.items.len > 0 and !force) {
        const them = if (existing.items.len == 1) "it" else "them";
        var q: Writer.Allocating = .init(arena);
        for (existing.items) |f| try q.writer.print("{s} already exists\n", .{f});
        const ask = confirm orelse {
            try err.writeAll(q.written());
            try err.print("temui: nothing written; --force replaces {s} (keeping a backup)\n", .{them});
            return 1;
        };
        try q.writer.print("Replace {s}? Each is kept as a backup first. [y/N] ", .{them});
        if (!ask(io, q.written())) {
            try err.writeAll("temui: nothing written\n");
            return 1;
        }
    }

    if (dir) |d| cwd.createDirPath(io, d) catch |e| {
        try err.print("temui: cannot create {s}: {t}\n", .{ d, e });
        return 1;
    };
    // One file at a time, backed up then written, and its backup put back
    // if the write fails: a failure never leaves a file moved aside with
    // nothing in its place.
    for (files, datas) |f, data| {
        const was = for (existing.items) |x| {
            if (std.mem.eql(u8, x, f)) break true;
        } else false;
        const bak: ?[]const u8 = if (was) backup(io, arena, f) catch |e| {
            try err.print("temui: cannot back up {s}: {t}\n", .{ f, e });
            return 1;
        } else null;
        cwd.writeFile(io, .{ .sub_path = f, .data = data, .flags = .{ .exclusive = true } }) catch |e| {
            try err.print("temui: cannot write {s}: {t}\n", .{ f, e });
            if (bak) |b| cwd.renamePreserve(b, cwd, f, io) catch |re| {
                try err.print("temui: cannot put {s} back from {s}: {t}\n", .{ f, b, re });
            };
            return 1;
        };
        if (bak) |b| try out.print("backed up {s} to {s}\n", .{ f, b });
        try out.print("wrote {s}\n", .{f});
    }
    return 0;
}

/// Renames `path` to the first free `path.bak`, `path.1.bak`, `path.2.bak`…
/// and returns that name. The rename never replaces a file, so a backup is
/// never overwritten.
fn backup(io: Io, arena: Allocator, file: []const u8) ![]const u8 {
    const cwd = Io.Dir.cwd();
    var n: usize = 0;
    while (true) : (n += 1) {
        const bak = if (n == 0)
            try std.fmt.allocPrint(arena, "{s}.bak", .{file})
        else
            try std.fmt.allocPrint(arena, "{s}.{d}.bak", .{ file, n });
        cwd.renamePreserve(file, cwd, bak, io) catch |e| switch (e) {
            error.PathAlreadyExists => continue,
            else => return e,
        };
        return bak;
    }
}

/// The commented `config.lua` template: every key at its default,
/// commented out. Generated from `schema.keys`, so it can't drift.
pub fn template(w: *Writer) Writer.Error!void {
    try w.writeAll(
        \\-- temui config: a Lua file that returns a table. temui reads it when it
        \\-- starts, so a change applies at the next start. Check it with
        \\-- `temui config check`.
        \\--
        \\-- Every key is shown at its default, commented out: uncomment a line to
        \\-- change it. A key with a simple value can also be set for one run on the
        \\-- command line, such as `temui --emulation.speed 2`.
        \\return {
        \\  -- Game controls: the remaps made in temui's controls screen (leader c),
        \\  -- which temui saves to controls.lua beside this file; that file also
        \\  -- lists every system's default keys. Removing this line stops the remaps
        \\  -- from applying. To set some systems here and take the rest from
        \\  -- controls.lua, merge them instead (a system set here wins):
        \\  --
        \\  --   controls = (function()
        \\  --     local c = require "controls"
        \\  --     c.nes = { { keys = { a = "l", b = "k", start = "h", select = "g" } } }
        \\  --     return c
        \\  --   end)(),
        \\  controls = require "controls",
        \\
    );
    const defaults: Config = .{};
    for (schema.sections) |sec| {
        // Set above, from controls.lua.
        if (std.mem.eql(u8, sec, "controls")) continue;
        try w.writeByte('\n');
        try w.print("  {s} = {{\n", .{sec});
        for (schema.keys, 0..) |k, i| {
            if (!std.mem.eql(u8, k.section(), sec)) continue;
            try w.print("    -- {s}\n", .{k.doc});
            if (k.note) |note| {
                var lines = std.mem.splitScalar(u8, note, '\n');
                while (lines.next()) |line| try w.print("    -- {s}\n", .{line});
            }
            try w.print("    -- {s} = ", .{k.name()});
            try schema.show(&defaults, i, w);
            try w.writeAll(",\n");
        }
        try w.writeAll("  },\n");
    }
    try w.writeAll("}\n");
}

// ---- Tests --------------------------------------------------------------------

const testing = std.testing;
const lua = @import("lua.zig");
const map = @import("../controls/map.zig");

fn validates(source: []const u8) !Config {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // `require "controls"` with no controls.lua: `{}`, as at startup.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena.allocator());
    const res = try lua.run(testing.io, arena.allocator(), .{ .source = source, .name = "config.lua", .module_dir = dir, .empty_modules = &.{load.controls_module} });
    if (res.outcome == .failed) {
        std.debug.print("{s}\n", .{res.outcome.failed});
        return error.TestUnexpectedResult;
    }
    var cfg: Config = try .init(testing.allocator);
    errdefer cfg.deinit();
    const report = try schema.validate(&cfg, arena.allocator(), res.outcome.value, .{ .home = "/h" });
    for (report.errors) |e| std.debug.print("error: {s}\n", .{e});
    for (report.warnings) |e| std.debug.print("warning: {s}\n", .{e});
    try testing.expectEqual(0, report.errors.len + report.warnings.len);
    return cfg;
}

test "the template carries the mode key's note, as comments after its doc line" {
    var aw: Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try template(&aw.writer);
    const want =
        \\    -- Ctrl chord that switches between TUI mode and game mode; Esc also does, in terminals with the kitty keyboard protocol
        \\    -- Warning: a chord with i, h, j, m, [, tab, enter, backspace or esc may
        \\    -- already be a hotkey of your terminal or OS, or arrive as plain Tab,
        \\    -- Backspace, Enter or Esc in terminals without the kitty keyboard protocol
        \\    -- mode_key = "ctrl-]",
    ;
    try testing.expect(std.mem.indexOf(u8, aw.written(), want) != null);
}

test "the template has the saves keys and the quick keys" {
    var aw: Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try template(&aw.writer);
    for ([_][]const u8{
        "    -- quick_save = \"ctrl-s\",",
        "    -- quick_load = \"ctrl-l\",",
        "  saves = {\n    -- Where saves and save states live; nil: the data directory\n    -- dir = nil,",
        "    -- autosave_interval = 10,",
        "    -- resume = true,",
    }) |want| {
        if (std.mem.indexOf(u8, aw.written(), want) == null) {
            std.debug.print("template lacks '{s}'\n", .{want});
            return error.TestUnexpectedResult;
        }
    }
}

test "the template is valid as written and with every key uncommented, and changes nothing" {
    var aw: Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try template(&aw.writer);
    const t = aw.written();
    var as_is = try validates(t);
    as_is.deinit();

    // Uncomment the `-- name = value,` lines (not the doc lines).
    var un: std.ArrayList(u8) = .empty;
    defer un.deinit(testing.allocator);
    var lines = std.mem.splitScalar(u8, t, '\n');
    var uncommented: usize = 0;
    while (lines.next()) |line| {
        const body = "    -- ";
        if (std.mem.startsWith(u8, line, body) and std.mem.endsWith(u8, line, ",") and std.mem.indexOf(u8, line, " = ") != null) {
            try un.appendSlice(testing.allocator, "    ");
            try un.appendSlice(testing.allocator, line[body.len..]);
            uncommented += 1;
        } else try un.appendSlice(testing.allocator, line);
        try un.append(testing.allocator, '\n');
    }
    // Every key but `controls.*`, which the template sets from controls.lua.
    try testing.expectEqual(schema.keys.len - std.enums.values(map.System).len, uncommented);
    var cfg = try validates(un.items);
    defer cfg.deinit();
    const defaults: Config = .{};
    for (schema.keys, 0..) |_, i| {
        var a: [512]u8 = undefined;
        var b: [512]u8 = undefined;
        var wa: Writer = .fixed(&a);
        var wb: Writer = .fixed(&b);
        try schema.show(&cfg, i, &wa);
        try schema.show(&defaults, i, &wb);
        try testing.expectEqualStrings(wb.buffered(), wa.buffered());
    }
}

const Tmp = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: dirs.Env,
    out: Writer.Allocating,
    err: Writer.Allocating,

    fn init() !Tmp {
        var t: Tmp = .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator), .env = undefined, .out = .init(testing.allocator), .err = .init(testing.allocator) };
        const base = try t.tmp.dir.realPathFileAlloc(testing.io, ".", t.arena.allocator());
        t.env = if (builtin.os.tag == .windows) .{ .app_data = base, .home = base } else .{ .xdg_config_home = base, .home = base };
        return t;
    }

    fn deinit(t: *Tmp) void {
        t.out.deinit();
        t.err.deinit();
        t.arena.deinit();
        t.tmp.cleanup();
    }

    fn cmd(t: *Tmp, args: []const [:0]const u8) !u8 {
        return t.cmdAsking(args, null);
    }

    fn cmdAsking(t: *Tmp, args: []const [:0]const u8, confirm: ?*const fn (Io, []const u8) bool) !u8 {
        t.out.clearRetainingCapacity();
        t.err.clearRetainingCapacity();
        const o = cli.parse(args).ok;
        return run(testing.io, testing.allocator, t.arena.allocator(), &o, .{ .env = t.env, .confirm = confirm }, &t.out.writer, &t.err.writer);
    }

    fn read(t: *Tmp, sub: []const u8) ![]const u8 {
        return t.tmp.dir.readFileAlloc(testing.io, sub, t.arena.allocator(), .limited(1 << 20));
    }

    fn configPath(t: *Tmp) ![]const u8 {
        return std.fs.path.join(t.arena.allocator(), &.{ t.env.home.?, "temui", "config.lua" });
    }
};

test "config path, init, check" {
    var t: Tmp = try .init();
    defer t.deinit();
    const p = try t.configPath();

    try testing.expectEqual(0, try t.cmd(&.{ "config", "path" }));
    try testing.expectEqualStrings(try std.fmt.allocPrint(t.arena.allocator(), "{s}\n", .{p}), t.out.written());
    try testing.expect(std.mem.indexOf(u8, t.err.written(), "no file there") != null);

    try testing.expectEqual(0, try t.cmd(&.{ "config", "check" }));
    try testing.expect(std.mem.endsWith(u8, t.out.written(), ": no file; built-in defaults apply\n"));

    try testing.expectEqual(0, try t.cmd(&.{ "config", "init" }));
    const cp = try std.fs.path.join(t.arena.allocator(), &.{ std.fs.path.dirname(p).?, "controls.lua" });
    try testing.expectEqualStrings(try std.fmt.allocPrint(t.arena.allocator(), "wrote {s}\nwrote {s}\n", .{ p, cp }), t.out.written());

    try testing.expectEqual(0, try t.cmd(&.{ "config", "path" }));
    try testing.expectEqualStrings("", t.err.written());
    try testing.expectEqual(0, try t.cmd(&.{ "config", "check" }));
    // Both files, ok, and no "doesn't require controls" note.
    try testing.expectEqualStrings(try std.fmt.allocPrint(t.arena.allocator(), "{s} and {s}: ok\n", .{ p, cp }), t.out.written());
}

var asked: ?[]const u8 = null;
fn yes(_: Io, q: []const u8) bool {
    asked = q;
    return true;
}
fn no(_: Io, q: []const u8) bool {
    asked = q;
    return false;
}

test "config init: existing files are refused, or asked about, or forced; backups never overwritten" {
    var t: Tmp = try .init();
    defer t.deinit();
    const a = t.arena.allocator();
    const p = try t.configPath();
    const cp = try std.fs.path.join(a, &.{ std.fs.path.dirname(p).?, "controls.lua" });
    try t.tmp.dir.createDirPath(testing.io, "temui");
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "temui/controls.lua", .data = "-- mine\nreturn {}" });

    // No terminal: refused, naming the file, and nothing changes.
    try testing.expectEqual(1, try t.cmd(&.{ "config", "init" }));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s} already exists\ntemui: nothing written; --force replaces it (keeping a backup)\n", .{cp}), t.err.written());
    try testing.expectEqualStrings("", t.out.written());
    try testing.expectError(error.FileNotFound, t.read("temui/config.lua"));

    // Asked, and anything but yes: nothing changes.
    try testing.expectEqual(1, try t.cmdAsking(&.{ "config", "init" }, no));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s} already exists\nReplace it? Each is kept as a backup first. [y/N] ", .{cp}), asked.?);
    try testing.expectEqualStrings("temui: nothing written\n", t.err.written());
    try testing.expectEqualStrings("-- mine\nreturn {}", try t.read("temui/controls.lua"));

    // Yes: the existing one is backed up, the missing one simply written.
    try testing.expectEqual(0, try t.cmdAsking(&.{ "config", "init" }, yes));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "wrote {s}\nbacked up {s} to {s}.bak\nwrote {s}\n", .{ p, cp, cp, cp }), t.out.written());
    try testing.expectEqualStrings("-- mine\nreturn {}", try t.read("temui/controls.lua.bak"));
    try testing.expect(std.mem.startsWith(u8, try t.read("temui/controls.lua"), controls_file.header));

    // Both exist now: asked about both; --force doesn't ask, and the next
    // backups are numbered (.bak exists for controls.lua).
    asked = null;
    try testing.expectEqual(1, try t.cmdAsking(&.{ "config", "init" }, no));
    try testing.expect(std.mem.endsWith(u8, asked.?, "Replace them? Each is kept as a backup first. [y/N] "));
    asked = null;
    try testing.expectEqual(0, try t.cmdAsking(&.{ "config", "init", "--force" }, no));
    try testing.expectEqual(null, asked);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "backed up {s} to {s}.bak\nwrote {s}\nbacked up {s} to {s}.1.bak\nwrote {s}\n", .{ p, p, p, cp, cp, cp }), t.out.written());
    try testing.expectEqual(0, try t.cmd(&.{ "config", "init", "--force" }));
    try testing.expect(std.mem.indexOf(u8, t.out.written(), "controls.lua.2.bak\n") != null);
    try testing.expect(std.mem.indexOf(u8, t.out.written(), "config.lua.1.bak\n") != null);
    try testing.expectEqualStrings("-- mine\nreturn {}", try t.read("temui/controls.lua.bak"));
    try testing.expectEqual(0, try t.cmd(&.{ "config", "check" }));
}

test "config check: controls.lua, alone and required" {
    var t: Tmp = try .init();
    defer t.deinit();
    const a = t.arena.allocator();
    const p = try t.configPath();
    const cp = try std.fs.path.join(a, &.{ t.env.home.?, "temui", "controls.lua" });
    try t.tmp.dir.createDirPath(testing.io, "temui");
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "temui/controls.lua", .data = "return { gb = { { keys = { x = 'm' } } } }" });
    // No config.lua: the built-in config requires it; its error is reported once.
    try testing.expectEqual(1, try t.cmd(&.{ "config", "check" }));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a,
        \\{s}: no file; built-in defaults apply
        \\error: controls.lua: gb[1].keys.x: gb has no x button; it has up, down, left, right, a, b, start or select
        \\{s}: 1 error
        \\
    , .{ p, cp }), t.out.written());
    // A config that requires it: the same, once.
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "temui/config.lua", .data = "return { controls = require 'controls' }" });
    try testing.expectEqual(1, try t.cmd(&.{ "config", "check" }));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a,
        \\error: controls.lua: gb[1].keys.x: gb has no x button; it has up, down, left, right, a, b, start or select
        \\{s} and {s}: 1 error
        \\
    , .{ p, cp }), t.out.written());
    // Fixed: ok, and one that doesn't require it gets a note.
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "temui/controls.lua", .data = "return { gb = { { keys = { a = 'm' } } } }" });
    try testing.expectEqual(0, try t.cmd(&.{ "config", "check" }));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s} and {s}: ok\n", .{ p, cp }), t.out.written());
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "temui/config.lua", .data = "return {}" });
    try testing.expectEqual(0, try t.cmd(&.{ "config", "check" }));
    try testing.expect(std.mem.indexOf(u8, t.out.written(), "note: the config doesn't require \"controls\"") != null);
}

test "config check: output, warnings and errors; a file argument" {
    var t: Tmp = try .init();
    defer t.deinit();
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.lua", .data = "print('hi')\nreturn { audio = { step = 0, volum = 1 } }" });
    const a = try std.fs.path.joinZ(t.arena.allocator(), &.{ t.env.home.?, "a.lua" });
    try testing.expectEqual(1, try t.cmd(&.{ "config", "check", a }));
    try testing.expectEqualStrings(try std.fmt.allocPrint(t.arena.allocator(),
        \\output: hi
        \\warning: audio.volum: unknown key, ignored (did you mean audio.volume?)
        \\error: audio.step: expected an integer from 1 to 100, got 0
        \\{s}: 1 error
        \\
    , .{a}), t.out.written());

    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.lua", .data = "return {\n x = }" });
    const b = try std.fs.path.joinZ(t.arena.allocator(), &.{ t.env.home.?, "b.lua" });
    // --config names the file too.
    try testing.expectEqual(1, try t.cmd(&.{ "--config", b, "config", "check" }));
    try testing.expect(std.mem.startsWith(u8, t.out.written(), "error: b.lua:2: "));

    const missing = try std.fs.path.joinZ(t.arena.allocator(), &.{ t.env.home.?, "nope.lua" });
    try testing.expectEqual(1, try t.cmd(&.{ "config", "check", missing }));
    try testing.expect(std.mem.endsWith(u8, t.out.written(), ": failed\n"));
}

test "config init writes where --config says" {
    var t: Tmp = try .init();
    defer t.deinit();
    const p = try std.fs.path.joinZ(t.arena.allocator(), &.{ t.env.home.?, "sub", "dir", "mine.lua" });
    try testing.expectEqual(0, try t.cmd(&.{ "--config", p, "config", "init" }));
    try testing.expectEqual(0, try t.cmd(&.{ "config", "check", p }));
}
