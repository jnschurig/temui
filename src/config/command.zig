//! `temui config path|check [<file>]|init`. Needs no terminal: `check`
//! runs the file and validates it as startup would.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Writer = Io.Writer;
const Os = std.Target.Os.Tag;
const cli = @import("../cli.zig");
const paths = @import("../paths.zig");
const Config = @import("Config.zig");
const schema = @import("schema.zig");
const load = @import("load.zig");

pub const Options = struct {
    os: Os = builtin.os.tag,
    env: paths.Env,
    budget: Io.Duration = .fromSeconds(1),
};

/// Runs the subcommand: the exit status.
pub fn run(io: Io, gpa: Allocator, arena: Allocator, opts: *const cli.Options, o: Options, out: *Writer, err: *Writer) !u8 {
    const c = opts.config;
    const explicit = if (c.sub == .check) c.file orelse opts.config_path else opts.config_path;
    const lopts: load.Options = .{ .explicit = explicit, .os = o.os, .env = o.env, .budget = o.budget };
    return switch (c.sub) {
        .path => path(io, arena, lopts, out, err),
        .check => check(io, gpa, arena, lopts, out, err),
        .init => init(io, arena, lopts, out, err),
    };
}

/// Prints the path alone on stdout (for `$EDITOR "$(temui config path)"`),
/// and a note on stderr when there is no file there.
fn path(io: Io, arena: Allocator, lopts: load.Options, out: *Writer, err: *Writer) !u8 {
    const p = try load.resolvePath(arena, lopts) orelse return noHome(err);
    try out.print("{s}\n", .{p});
    Io.Dir.cwd().access(io, p, .{}) catch |e| switch (e) {
        error.FileNotFound => try err.writeAll("temui: no file there: built-in defaults apply ('temui config init' writes one)\n"),
        else => try err.print("temui: cannot read it: {t}\n", .{e}),
    };
    return 0;
}

fn noHome(err: *Writer) !u8 {
    try err.writeAll("temui: no config path: home directory not set (use --config <file>)\n");
    return 1;
}

/// Runs and validates the file: errors, warnings and the file's output on
/// stdout; exit 1 on errors.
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
    try writeOutput(out, l.output);
    var cfg: Config = try .init(gpa);
    defer cfg.deinit();
    const report = try schema.validate(&cfg, arena, l.value, .{ .home = paths.homeDir(lopts.os, lopts.env), .os = lopts.os });
    for (report.warnings) |w| try out.print("warning: {s}\n", .{w});
    for (report.errors) |e| try out.print("error: {s}\n", .{e});
    const n = report.errors.len;
    if (n > 0) {
        try out.print("{s}: {d} error{s}\n", .{ l.path, n, if (n == 1) "" else "s" });
        return 1;
    }
    try out.print("{s}: ok\n", .{l.path});
    return 0;
}

fn writeOutput(out: *Writer, output: []const u8) !void {
    if (output.len == 0) return;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, output, "\n"), '\n');
    while (lines.next()) |line| try out.print("output: {s}\n", .{line});
}

/// Writes the template, creating the directory; refuses an existing file.
fn init(io: Io, arena: Allocator, lopts: load.Options, out: *Writer, err: *Writer) !u8 {
    const p = try load.resolvePath(arena, lopts) orelse return noHome(err);
    var aw: Writer.Allocating = .init(arena);
    try template(&aw.writer);
    const cwd = Io.Dir.cwd();
    if (std.fs.path.dirname(p)) |d| cwd.createDirPath(io, d) catch |e| {
        try err.print("temui: cannot create {s}: {t}\n", .{ d, e });
        return 1;
    };
    cwd.writeFile(io, .{ .sub_path = p, .data = aw.written(), .flags = .{ .exclusive = true } }) catch |e| {
        switch (e) {
            error.PathAlreadyExists => try err.print("temui: {s} already exists; not overwritten\n", .{p}),
            else => try err.print("temui: cannot write {s}: {t}\n", .{ p, e }),
        }
        return 1;
    };
    try out.print("wrote {s}\n", .{p});
    return 0;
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
        \\
    );
    const defaults: Config = .{};
    for (schema.sections, 0..) |sec, si| {
        if (si > 0) try w.writeByte('\n');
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

fn validates(source: []const u8) !Config {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const res = try lua.run(testing.io, arena.allocator(), .{ .source = source, .name = "config.lua" });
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
    try testing.expectEqual(schema.keys.len, uncommented);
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
    env: paths.Env,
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
        t.out.clearRetainingCapacity();
        t.err.clearRetainingCapacity();
        const o = cli.parse(args).ok;
        return run(testing.io, testing.allocator, t.arena.allocator(), &o, .{ .env = t.env }, &t.out.writer, &t.err.writer);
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
    try testing.expectEqualStrings(try std.fmt.allocPrint(t.arena.allocator(), "wrote {s}\n", .{p}), t.out.written());
    try testing.expectEqual(1, try t.cmd(&.{ "config", "init" }));
    try testing.expect(std.mem.endsWith(u8, t.err.written(), "already exists; not overwritten\n"));

    try testing.expectEqual(0, try t.cmd(&.{ "config", "path" }));
    try testing.expectEqualStrings("", t.err.written());
    try testing.expectEqual(0, try t.cmd(&.{ "config", "check" }));
    try testing.expectEqualStrings(try std.fmt.allocPrint(t.arena.allocator(), "{s}: ok\n", .{p}), t.out.written());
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
