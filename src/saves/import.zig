//! `temui saves import <rom> [<srm>] [--force]` (D11): copies an SRAM file,
//! by default the `.srm` beside the ROM, in as the ROM's save under the save
//! directory. temui never reads a `.srm` beside a ROM on its own, so this is
//! how a save made elsewhere comes in. Needs no terminal: a terminal only
//! lets it ask before replacing a save.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Writer = Io.Writer;
const cli = @import("../cli.zig");
const layout = @import("layout.zig");
const catalog = @import("../cores/catalog.zig");
const log_mod = @import("../log.zig");
const atomic = @import("../fs/atomic.zig");

const log = std.log.scoped(.saves);

/// SRAM is kilobytes; anything past this isn't one.
pub const max_srm_size = 16 * 1024 * 1024;

/// The question asked before replacing a save: true replaces it. Null: no
/// terminal to ask on, so an existing save is replaced only with `--force`.
pub const Confirm = *const fn (io: Io, question: []const u8) bool;

/// Runs the import: the exit status. `save_dir` is the save directory
/// (`saves.dir`, else the data directory), null when there is none.
/// Messages go to `err`, the result to `out`.
pub fn run(io: Io, arena: Allocator, c: *const cli.SavesCmd, save_dir: ?[]const u8, confirm: ?Confirm, out: *Writer, err: *Writer) !u8 {
    copy(io, arena, c, save_dir, confirm, out, err) catch |e| switch (e) {
        error.Reported => return 1,
        else => return e,
    };
    return 0;
}

fn copy(io: Io, arena: Allocator, c: *const cli.SavesCmd, save_dir: ?[]const u8, confirm: ?Confirm, out: *Writer, err: *Writer) !void {
    const cwd = Io.Dir.cwd();
    const rom = c.rom;

    const rom_stat = cwd.statFile(io, rom, .{}) catch |e| return log_mod.report(.saves, err, "cannot read the ROM {s}: {s}", .{ rom, why(e) });
    if (rom_stat.kind == .directory) return log_mod.report(.saves, err, "{s} is a directory, not a ROM", .{rom});
    const system = layout.System.place(rom, "") orelse
        return log_mod.report(.saves, err, "unknown system for {s}: expected a " ++ catalog.rom_extensions_or ++ " ROM", .{rom});
    const r = layout.Rom.init(rom, system) catch |e|
        return log_mod.report(.saves, err, "the ROM's file name can't be used for saves: {s} ({t})", .{ rom, e });

    var nb: layout.PathBuf = undefined;
    const srm_name = r.sramName(&nb);
    const src = c.srm orelse try std.fs.path.join(arena, &.{ std.fs.path.dirname(rom) orelse ".", srm_name });
    const bytes = cwd.readFileAlloc(io, src, arena, .limited(max_srm_size)) catch |e| switch (e) {
        error.FileNotFound => return log_mod.report(.saves, err, "no SRAM file at {s}{s}", .{ src, if (c.srm == null) " (name one: temui saves import <rom> <srm>)" else "" }),
        error.StreamTooLong => return log_mod.report(.saves, err, "{s} is over {d} MiB: not an SRAM file", .{ src, max_srm_size >> 20 }),
        else => return log_mod.report(.saves, err, "cannot read {s}: {s}", .{ src, why(e) }),
    };

    const dir_path = save_dir orelse
        return log_mod.report(.saves, err, "no save directory: saves.dir isn't set and there is no home directory", .{});
    var db: layout.PathBuf = undefined;
    const sram_dir = r.sramDir(&db);
    // For messages: native separators (`sram_dir` uses `/`, which every OS opens).
    const target = try std.fs.path.join(arena, &.{ dir_path, "saves", @tagName(r.system), srm_name });
    var bb: layout.PathBuf = undefined;
    const bak = r.sramBakName(&bb);

    var root = layout.Root.open(io, dir_path) catch |e|
        return log_mod.report(.saves, err, "cannot use the save directory {s}: {s}", .{ dir_path, why(e) });
    defer root.close();
    var sdir = root.openDir(sram_dir) catch |e|
        return log_mod.report(.saves, err, "cannot use the save directory {s}: {s}", .{ std.fs.path.dirname(target).?, why(e) });
    defer sdir.close(io);

    try err.print("temui: warning: from now on temui reads and writes this game's save at\n  {s}\nnot {s}\n", .{ target, src });

    const exists = if (sdir.statFile(io, srm_name, .{})) |_| true else |e| switch (e) {
        error.FileNotFound => false,
        else => return log_mod.report(.saves, err, "cannot read {s}: {s}", .{ target, why(e) }),
    };
    if (exists and !c.force) {
        const ask = confirm orelse
            return log_mod.report(.saves, err, "a save already exists there; nothing copied (--force replaces it, keeping it as {s})", .{bak});
        const q = try std.fmt.allocPrint(arena, "A save already exists there. Replace it? It is kept as {s} first. [y/N] ", .{bak});
        if (!ask(io, q)) return log_mod.report(.saves, err, "nothing copied", .{});
    }

    atomic.writeAtomicIn(io, root.dir, sram_dir, srm_name, bytes, .{ .keep_bak = exists }) catch |e| {
        return log_mod.report(.saves, err, "cannot write {s}: {s}", .{ target, why(e) });
    };
    log.info("imported {s} -> {s} ({d} bytes){s}", .{ src, target, bytes.len, if (exists) ", previous kept as .srm.bak" else "" });
    try out.print("imported {s} to {s}\n", .{ src, target });
    if (exists) try out.print("kept the previous save as {s}\n", .{bak});
}

/// An error in words, for the common ones.
fn why(e: anyerror) []const u8 {
    return switch (e) {
        error.FileNotFound => "there is no such file",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.NotDir => "a part of the path is not a directory",
        error.IsDir => "it is a directory",
        error.NoSpaceLeft => "no space left on the device",
        error.ReadOnlyFileSystem => "the file system is read-only",
        else => @errorName(e),
    };
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    base: []const u8,
    out: Writer.Allocating,
    err: Writer.Allocating,
    log_level: std.log.Level,

    fn init() !Fixture {
        // Refusals log warnings on purpose.
        const level = testing.log_level;
        testing.log_level = .err;
        var f: Fixture = .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator), .base = undefined, .out = .init(testing.allocator), .err = .init(testing.allocator), .log_level = level };
        f.base = try f.tmp.dir.realPathFileAlloc(testing.io, ".", f.arena.allocator());
        try f.tmp.dir.createDirPath(testing.io, "roms");
        return f;
    }

    fn deinit(f: *Fixture) void {
        testing.log_level = f.log_level;
        f.out.deinit();
        f.err.deinit();
        f.arena.deinit();
        f.tmp.cleanup();
    }

    /// `<base>/<sub>`, with `sub`'s `/` as the native separator, as
    /// messages show paths.
    fn path(f: *Fixture, sub: []const u8) ![]const u8 {
        const a = f.arena.allocator();
        const native = try a.dupe(u8, sub);
        std.mem.replaceScalar(u8, native, '/', std.fs.path.sep);
        return std.fs.path.join(a, &.{ f.base, native });
    }

    fn write(f: *Fixture, sub: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub)) |d| try f.tmp.dir.createDirPath(testing.io, d);
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = sub, .data = data });
    }

    fn read(f: *Fixture, sub: []const u8) ![]const u8 {
        return f.tmp.dir.readFileAlloc(testing.io, sub, f.arena.allocator(), .limited(1 << 20));
    }

    /// `saves import` with these arguments, into `<base>/data` unless
    /// `save_dir` says otherwise.
    fn cmd(f: *Fixture, args: []const [:0]const u8, save_dir: ?[]const u8, confirm: ?Confirm) !u8 {
        f.out.clearRetainingCapacity();
        f.err.clearRetainingCapacity();
        const o = cli.parse(args).ok;
        return run(testing.io, f.arena.allocator(), &o.saves, save_dir, confirm, &f.out.writer, &f.err.writer);
    }

    fn dataDir(f: *Fixture) ![]const u8 {
        return f.path("data");
    }

    fn argZ(f: *Fixture, sub: []const u8) ![:0]const u8 {
        return f.arena.allocator().dupeSentinel(u8, try f.path(sub), 0);
    }

    fn expectErr(f: *Fixture, want: []const u8) !void {
        if (std.mem.indexOf(u8, f.err.written(), want) == null) {
            std.debug.print("stderr lacks '{s}':\n{s}\n", .{ want, f.err.written() });
            return error.TestUnexpectedResult;
        }
    }
};

var asked: ?[]const u8 = null;
fn yes(_: Io, q: []const u8) bool {
    asked = q;
    return true;
}
fn no(_: Io, q: []const u8) bool {
    asked = q;
    return false;
}

test "import copies the .srm beside the ROM, with a warning naming the new place" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("roms/Game.sfc", "rom");
    try f.write("roms/Game.srm", "sram-1");
    try testing.expectEqual(0, try f.cmd(&.{ "saves", "import", try f.argZ("roms/Game.sfc") }, try f.dataDir(), null));
    try testing.expectEqualStrings("sram-1", try f.read("data/saves/snes/Game.srm"));
    try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(testing.io, "data/saves/snes/Game.srm.bak", .{}));
    const target = try f.path("data/saves/snes/Game.srm");
    try f.expectErr(try std.fmt.allocPrint(f.arena.allocator(), "temui: warning: from now on temui reads and writes this game's save at\n  {s}\nnot {s}\n", .{ target, try f.path("roms/Game.srm") }));
    try testing.expect(std.mem.startsWith(u8, f.out.written(), "imported "));
    // The source is left as it is.
    try testing.expectEqualStrings("sram-1", try f.read("roms/Game.srm"));
}

test "import takes a named SRAM file and places the system by extension" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("roms/Pocket.gbc", "rom");
    try f.write("elsewhere/old save.sav", "sram-2");
    try testing.expectEqual(0, try f.cmd(&.{ "saves", "import", try f.argZ("roms/Pocket.gbc"), try f.argZ("elsewhere/old save.sav") }, try f.dataDir(), null));
    try testing.expectEqualStrings("sram-2", try f.read("data/saves/gbc/Pocket.srm"));
}

test "an existing save is replaced with --force or a yes, and kept as .srm.bak" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("roms/Game.nes", "rom");
    try f.write("roms/Game.srm", "new");
    try f.write("data/saves/nes/Game.srm", "old");
    const rom = try f.argZ("roms/Game.nes");

    // No terminal and no --force: refused, nothing changed.
    try testing.expectEqual(1, try f.cmd(&.{ "saves", "import", rom }, try f.dataDir(), null));
    try f.expectErr("a save already exists there; nothing copied (--force replaces it, keeping it as Game.srm.bak)");
    try testing.expectEqualStrings("old", try f.read("data/saves/nes/Game.srm"));
    try testing.expectEqualStrings("", f.out.written());

    // Asked, and no.
    asked = null;
    try testing.expectEqual(1, try f.cmd(&.{ "saves", "import", rom }, try f.dataDir(), no));
    try testing.expectEqualStrings("A save already exists there. Replace it? It is kept as Game.srm.bak first. [y/N] ", asked.?);
    try f.expectErr("temui: nothing copied\n");
    try testing.expectEqualStrings("old", try f.read("data/saves/nes/Game.srm"));
    try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(testing.io, "data/saves/nes/Game.srm.bak", .{}));

    // Asked, and yes.
    try testing.expectEqual(0, try f.cmd(&.{ "saves", "import", rom }, try f.dataDir(), yes));
    try testing.expectEqualStrings("new", try f.read("data/saves/nes/Game.srm"));
    try testing.expectEqualStrings("old", try f.read("data/saves/nes/Game.srm.bak"));
    try testing.expect(std.mem.endsWith(u8, f.out.written(), "kept the previous save as Game.srm.bak\n"));

    // --force asks nothing; the .bak now holds what it replaced.
    try f.write("roms/Game.srm", "newer");
    asked = null;
    try testing.expectEqual(0, try f.cmd(&.{ "saves", "import", rom, "--force" }, try f.dataDir(), yes));
    try testing.expectEqual(null, asked);
    try testing.expectEqualStrings("newer", try f.read("data/saves/nes/Game.srm"));
    try testing.expectEqualStrings("new", try f.read("data/saves/nes/Game.srm.bak"));
}

test "import errors exit 1 with a message" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("roms/Game.gb", "rom");
    try f.write("roms/thing.rom", "rom");
    try f.write("roms/thing.srm", "sram");
    try f.write("not-a-dir", "file");
    const data = try f.dataDir();

    // Missing SRAM: the default, and a named one.
    try testing.expectEqual(1, try f.cmd(&.{ "saves", "import", try f.argZ("roms/Game.gb") }, data, null));
    try f.expectErr("no SRAM file at ");
    try f.expectErr("(name one: temui saves import <rom> <srm>)");
    try testing.expectEqual(1, try f.cmd(&.{ "saves", "import", try f.argZ("roms/Game.gb"), try f.argZ("nope.srm") }, data, null));
    try f.expectErr("no SRAM file at ");
    try testing.expect(std.mem.indexOf(u8, f.err.written(), "name one") == null);

    // Missing ROM.
    try testing.expectEqual(1, try f.cmd(&.{ "saves", "import", try f.argZ("roms/Gone.gb") }, data, null));
    try f.expectErr("cannot read the ROM ");
    try f.expectErr(": there is no such file\n");

    // Unknown system.
    try testing.expectEqual(1, try f.cmd(&.{ "saves", "import", try f.argZ("roms/thing.rom") }, data, null));
    try f.expectErr("unknown system for ");

    // Unusable save directory: none at all, or a file in the way.
    try f.write("roms/Game.srm", "sram");
    try testing.expectEqual(1, try f.cmd(&.{ "saves", "import", try f.argZ("roms/Game.gb") }, null, null));
    try f.expectErr("no save directory: saves.dir isn't set and there is no home directory\n");
    try testing.expectEqual(1, try f.cmd(&.{ "saves", "import", try f.argZ("roms/Game.gb") }, try f.path("not-a-dir"), null));
    try f.expectErr("cannot use the save directory ");
    try testing.expectEqualStrings("", f.out.written());
    // Nothing reached the data directory.
    try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(testing.io, "data", .{}));
}
