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
    confirm: ?*const fn (io: Io, question: []const u8) bool = null,
};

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

fn check(io: Io, gpa: Allocator, arena: Allocator, lopts: load.Options, out: *Writer, err: *Writer) !u8 {
    const l = switch (try load.load(io, arena, lopts)) {
        .defaults => |why| switch (why) {
            .missing => |p| {
                try out.print("{s}: no file; built-in defaults apply\n", .{p});
                return 0;
            },
            .no_home => return noHome(err),
            .skipped => unreachable,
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

fn init(io: Io, arena: Allocator, lopts: load.Options, force: bool, confirm: ?*const fn (Io, []const u8) bool, out: *Writer, err: *Writer) !u8 {
    const p = try load.resolvePath(arena, lopts) orelse return noHome(err);
    const dir = Io.Dir.path.dirname(p);
    const files = [2][]const u8{ p, try Io.Dir.path.join(arena, &.{ dir orelse ".", controls_file.name }) };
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
    for (files, datas) |f, data| {
        const was = for (existing.items) |x| {
            if (std.mem.eql(u8, x, f)) break true;
        } else false;
        if (was) {
            const bak = try replaceKeepingBackup(io, arena, f, data, err) orelse return 1;
            try out.print("backed up {s} to {s}\n", .{ f, bak });
        } else if (!try writeNew(io, f, data, err)) return 1;
        try out.print("wrote {s}\n", .{f});
    }
    return 0;
}

fn replaceKeepingBackup(io: Io, arena: Allocator, file: []const u8, data: []const u8, err: *Writer) !?[]const u8 {
    const bak = backup(io, arena, file) catch |e| {
        try err.print("temui: cannot back up {s}: {t}\n", .{ file, e });
        return null;
    };
    if (try writeNew(io, file, data, err)) return bak;
    const cwd = Io.Dir.cwd();
    cwd.renamePreserve(bak, cwd, file, io) catch |e| {
        try err.print("temui: cannot put {s} back from {s}: {t}\n", .{ file, bak, e });
    };
    return null;
}

fn writeNew(io: Io, file: []const u8, data: []const u8, err: *Writer) !bool {
    createWhole(io, file, data) catch |e| {
        try err.print("temui: cannot write {s}: {t}\n", .{ file, e });
        return false;
    };
    return true;
}

fn createWhole(io: Io, file: []const u8, data: []const u8) !void {
    const cwd = Io.Dir.cwd();
    const created = try cwd.createFile(io, file, .{ .exclusive = true });
    errdefer cwd.deleteFile(io, file) catch {};
    defer created.close(io);
    try created.writeStreamingAll(io, data);
}

fn backup(io: Io, arena: Allocator, file: []const u8) ![]const u8 {
    const cwd = Io.Dir.cwd();
    var n: usize = 0;
    while (true) : (n += 1) {
        const bak = if (n == 0)
            try arena.print("{s}.bak", .{file})
        else
            try arena.print("{s}.{d}.bak", .{ file, n });
        cwd.renamePreserve(file, cwd, bak, io) catch |e| switch (e) {
            error.PathAlreadyExists => continue,
            else => return e,
        };
        return bak;
    }
}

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

const testing = std.testing;
const map = @import("../controls/map.zig");

fn validates(source: []const u8) !schema.Checked {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    var c = try schema.checkForTest(source, .{ .module_dir = dir, .empty_modules = &.{load.controls_module} });
    errdefer c.deinit();
    try schema.expectReport(&c, &.{}, &.{});
    return c;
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
    try testing.expect(std.mem.find(u8, aw.written(), want) != null);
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
        if (std.mem.find(u8, aw.written(), want) == null) {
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

    var un: std.ArrayList(u8) = .empty;
    defer un.deinit(testing.allocator);
    var lines = std.mem.splitScalar(u8, t, '\n');
    var uncommented: usize = 0;
    while (lines.next()) |line| {
        const body = "    -- ";
        if (std.mem.startsWith(u8, line, body) and std.mem.endsWith(u8, line, ",") and std.mem.find(u8, line, " = ") != null) {
            try un.appendSlice(testing.allocator, "    ");
            try un.appendSlice(testing.allocator, line[body.len..]);
            uncommented += 1;
        } else try un.appendSlice(testing.allocator, line);
        try un.append(testing.allocator, '\n');
    }
    try testing.expectEqual(schema.keys.len - std.enums.values(map.System).len, uncommented);
    var checked = try validates(un.items);
    defer checked.deinit();

    const defaults: Config = .{};
    for (schema.keys, 0..) |_, i| {
        var a: [512]u8 = undefined;
        var b: [512]u8 = undefined;
        var wa: Writer = .fixed(&a);
        var wb: Writer = .fixed(&b);
        try schema.show(&checked.cfg, i, &wa);
        try schema.show(&defaults, i, &wb);
        try testing.expectEqualStrings(wb.buffered(), wa.buffered());
    }
}

const Tmp = struct {
    d: load.TestDir,
    out: Writer.Allocating,
    err: Writer.Allocating,

    fn init() !Tmp {
        return .{ .d = try .init(), .out = .init(testing.allocator), .err = .init(testing.allocator) };
    }

    fn deinit(t: *Tmp) void {
        t.out.deinit();
        t.err.deinit();
        t.d.deinit();
    }

    fn cmd(t: *Tmp, args: []const [:0]const u8) !u8 {
        return t.cmdAsking(args, null);
    }

    fn cmdAsking(t: *Tmp, args: []const [:0]const u8, confirm: ?*const fn (Io, []const u8) bool) !u8 {
        t.out.clearRetainingCapacity();
        t.err.clearRetainingCapacity();
        const o = cli.parse(args).ok;
        return run(testing.io, testing.allocator, t.d.a(), &o, .{ .env = t.d.env(), .confirm = confirm }, &t.out.writer, &t.err.writer);
    }
};

test "config path, init, check" {
    var t: Tmp = try .init();
    defer t.deinit();
    const p = try t.d.configPath();

    try testing.expectEqual(0, try t.cmd(&.{ "config", "path" }));
    try testing.expectEqualStrings(try t.d.a().print("{s}\n", .{p}), t.out.written());
    try testing.expect(std.mem.find(u8, t.err.written(), "no file there") != null);

    try testing.expectEqual(0, try t.cmd(&.{ "config", "check" }));
    try testing.expect(std.mem.endsWith(u8, t.out.written(), ": no file; built-in defaults apply\n"));

    try testing.expectEqual(0, try t.cmd(&.{ "config", "init" }));
    const cp = try Io.Dir.path.join(t.d.a(), &.{ Io.Dir.path.dirname(p).?, "controls.lua" });
    try testing.expectEqualStrings(try t.d.a().print("wrote {s}\nwrote {s}\n", .{ p, cp }), t.out.written());

    try testing.expectEqual(0, try t.cmd(&.{ "config", "path" }));
    try testing.expectEqualStrings("", t.err.written());
    try testing.expectEqual(0, try t.cmd(&.{ "config", "check" }));
    try testing.expectEqualStrings(try t.d.a().print("{s} and {s}: ok\n", .{ p, cp }), t.out.written());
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
    const a = t.d.a();
    const p = try t.d.configPath();
    const cp = try Io.Dir.path.join(a, &.{ Io.Dir.path.dirname(p).?, "controls.lua" });
    try t.d.write("temui/controls.lua", "-- mine\nreturn {}");

    try testing.expectEqual(1, try t.cmd(&.{ "config", "init" }));
    try testing.expectEqualStrings(try a.print("{s} already exists\ntemui: nothing written; --force replaces it (keeping a backup)\n", .{cp}), t.err.written());
    try testing.expectEqualStrings("", t.out.written());
    try testing.expectError(error.FileNotFound, t.d.read("temui/config.lua"));

    try testing.expectEqual(1, try t.cmdAsking(&.{ "config", "init" }, no));
    try testing.expectEqualStrings(try a.print("{s} already exists\nReplace it? Each is kept as a backup first. [y/N] ", .{cp}), asked.?);
    try testing.expectEqualStrings("temui: nothing written\n", t.err.written());
    try testing.expectEqualStrings("-- mine\nreturn {}", try t.d.read("temui/controls.lua"));

    try testing.expectEqual(0, try t.cmdAsking(&.{ "config", "init" }, yes));
    try testing.expectEqualStrings(try a.print("wrote {s}\nbacked up {s} to {s}.bak\nwrote {s}\n", .{ p, cp, cp, cp }), t.out.written());
    try testing.expectEqualStrings("-- mine\nreturn {}", try t.d.read("temui/controls.lua.bak"));
    try testing.expect(std.mem.startsWith(u8, try t.d.read("temui/controls.lua"), controls_file.header));

    asked = null;
    try testing.expectEqual(1, try t.cmdAsking(&.{ "config", "init" }, no));
    try testing.expect(std.mem.endsWith(u8, asked.?, "Replace them? Each is kept as a backup first. [y/N] "));
    asked = null;
    try testing.expectEqual(0, try t.cmdAsking(&.{ "config", "init", "--force" }, no));
    try testing.expectEqual(null, asked);
    try testing.expectEqualStrings(try a.print("backed up {s} to {s}.bak\nwrote {s}\nbacked up {s} to {s}.1.bak\nwrote {s}\n", .{ p, p, p, cp, cp, cp }), t.out.written());
    try testing.expectEqual(0, try t.cmd(&.{ "config", "init", "--force" }));
    try testing.expect(std.mem.find(u8, t.out.written(), "controls.lua.2.bak\n") != null);
    try testing.expect(std.mem.find(u8, t.out.written(), "config.lua.1.bak\n") != null);
    try testing.expectEqualStrings("-- mine\nreturn {}", try t.d.read("temui/controls.lua.bak"));
    try testing.expectEqual(0, try t.cmd(&.{ "config", "check" }));
}

test "config check: controls.lua, alone and required" {
    var t: Tmp = try .init();
    defer t.deinit();
    const a = t.d.a();
    const p = try t.d.configPath();
    const cp = try Io.Dir.path.join(a, &.{ t.d.path, "temui", "controls.lua" });
    try t.d.write("temui/controls.lua", "return { gb = { { keys = { x = 'm' } } } }");
    try testing.expectEqual(1, try t.cmd(&.{ "config", "check" }));
    try testing.expectEqualStrings(try a.print(
        \\{s}: no file; built-in defaults apply
        \\error: controls.lua: gb[1].keys.x: gb has no x button; it has up, down, left, right, a, b, start or select
        \\{s}: 1 error
        \\
    , .{ p, cp }), t.out.written());
    try t.d.write("temui/config.lua", "return { controls = require 'controls' }");
    try testing.expectEqual(1, try t.cmd(&.{ "config", "check" }));
    try testing.expectEqualStrings(try a.print(
        \\error: controls.lua: gb[1].keys.x: gb has no x button; it has up, down, left, right, a, b, start or select
        \\{s} and {s}: 1 error
        \\
    , .{ p, cp }), t.out.written());
    try t.d.write("temui/controls.lua", "return { gb = { { keys = { a = 'm' } } } }");
    try testing.expectEqual(0, try t.cmd(&.{ "config", "check" }));
    try testing.expectEqualStrings(try a.print("{s} and {s}: ok\n", .{ p, cp }), t.out.written());
    try t.d.write("temui/config.lua", "return {}");
    try testing.expectEqual(0, try t.cmd(&.{ "config", "check" }));
    try testing.expect(std.mem.find(u8, t.out.written(), "note: the config doesn't require \"controls\"") != null);
}

test "config check: output, warnings and errors; a file argument" {
    var t: Tmp = try .init();
    defer t.deinit();
    try t.d.write("a.lua", "print('hi')\nreturn { audio = { step = 0, volum = 1 } }");
    const a = try t.d.sub("a.lua");
    try testing.expectEqual(1, try t.cmd(&.{ "config", "check", a }));
    try testing.expectEqualStrings(try t.d.a().print(
        \\output: hi
        \\warning: audio.volum: unknown key, ignored (did you mean audio.volume?)
        \\error: audio.step: expected an integer from 1 to 100, got 0
        \\{s}: 1 error
        \\
    , .{a}), t.out.written());

    try t.d.write("b.lua", "return {\n x = }");
    const b = try t.d.sub("b.lua");
    try testing.expectEqual(1, try t.cmd(&.{ "--config", b, "config", "check" }));
    try testing.expect(std.mem.startsWith(u8, t.out.written(), "error: b.lua:2: "));

    const missing = try t.d.sub("nope.lua");
    try testing.expectEqual(1, try t.cmd(&.{ "config", "check", missing }));
    try testing.expect(std.mem.endsWith(u8, t.out.written(), ": failed\n"));
}

fn refuseToCreate(_: ?*anyopaque, _: Io.Dir, _: []const u8, _: Io.Dir.CreateFileOptions) Io.File.OpenError!Io.File {
    return error.NoSpaceLeft;
}

test "config init: a file that can't be written is put back from its backup" {
    var t: Tmp = try .init();
    defer t.deinit();
    const p = try t.d.configPath();
    try t.d.write("temui/config.lua", "-- mine\nreturn {}");
    var vtable = testing.io.vtable.*;
    vtable.dirCreateFile = refuseToCreate;
    const full_disk: Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    try testing.expectEqual(null, try replaceKeepingBackup(full_disk, t.d.a(), p, "new", &t.err.writer));
    try testing.expectEqualStrings(try t.d.a().print("temui: cannot write {s}: NoSpaceLeft\n", .{p}), t.err.written());
    try testing.expectEqualStrings("-- mine\nreturn {}", try t.d.read("temui/config.lua"));
    try testing.expectError(error.FileNotFound, t.d.read("temui/config.lua.bak"));
}

fn runOutOfSpace(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
    const room = 3;
    var partial = operation;
    switch (partial) {
        .file_write_streaming => |*write| {
            if (write.data[0].len <= room) return .{ .file_write_streaming = error.NoSpaceLeft };
            write.data = &.{write.data[0][0..room]};
            return testing.io.vtable.operate(userdata, partial);
        },
        else => return testing.io.vtable.operate(userdata, operation),
    }
}

test "config init: a file that is only partly written is replaced by its backup" {
    var t: Tmp = try .init();
    defer t.deinit();
    const p = try t.d.configPath();
    try t.d.write("temui/config.lua", "-- mine\nreturn {}");
    var vtable = testing.io.vtable.*;
    vtable.operate = runOutOfSpace;
    const filling_disk: Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    try testing.expectEqual(null, try replaceKeepingBackup(filling_disk, t.d.a(), p, "new file", &t.err.writer));
    try testing.expectEqualStrings(try t.d.a().print("temui: cannot write {s}: NoSpaceLeft\n", .{p}), t.err.written());
    try testing.expectEqualStrings("-- mine\nreturn {}", try t.d.read("temui/config.lua"));
    try testing.expectError(error.FileNotFound, t.d.read("temui/config.lua.bak"));
}

test "config init: a file that another program just made is left alone" {
    var t: Tmp = try .init();
    defer t.deinit();
    const p = try t.d.configPath();
    try t.d.write("temui/config.lua", "-- theirs");
    try testing.expectEqual(false, try writeNew(testing.io, p, "new file", &t.err.writer));
    try testing.expectEqualStrings("-- theirs", try t.d.read("temui/config.lua"));
}

test "config init writes where --config says" {
    var t: Tmp = try .init();
    defer t.deinit();
    const p = try t.d.sub("sub/dir/mine.lua");
    try testing.expectEqual(0, try t.cmd(&.{ "--config", p, "config", "init" }));
    try testing.expectEqual(0, try t.cmd(&.{ "config", "check", p }));
}
