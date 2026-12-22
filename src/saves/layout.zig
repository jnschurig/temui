//! Where a ROM's saves and states live under the save directory (D11):
//!
//!     saves/<system>/<rom>.srm                    SRAM (+ .srm.bak)
//!     states/<system>/<rom>/slotN.state           N = 1–9 (+ .bak)
//!     states/<system>/<rom>/quick.state           (+ .bak)
//!     states/<system>/<rom>/resume.state          (+ .bak)
//!     states/<system>/<rom>/named/<name>.state    (+ .bak)
//!
//! Paths here are relative to the save directory and use `/`, which every
//! OS's `Io.Dir` calls accept. `Root` opens the save directory and creates
//! and opens directories under it.

const std = @import("std");
const Io = std.Io;
const catalog = @import("../cores/catalog.zig");
const atomic = @import("../fs/atomic.zig");
const dirs = @import("../fs/dirs.zig");
const fs_path = @import("../fs/path.zig");
const registry = @import("../control/registry.zig");
const names = @import("names.zig");

const log = std.log.scoped(.saves);

/// The system directory a ROM's saves go under: the catalog's systems, and
/// `other` for a ROM temui can't place (a core path with an unknown
/// extension, the test core).
pub const System = enum {
    snes,
    nes,
    gb,
    gbc,
    other,

    fn fromCatalog(c: catalog.System) System {
        return switch (c) {
            .snes => .snes,
            .nes => .nes,
            .gb => .gb,
            .gbc => .gbc,
        };
    }

    /// The system for `rom` (`catalog.placeRom`), or null.
    pub fn place(rom: []const u8, core_arg: []const u8) ?System {
        return if (catalog.placeRom(rom, core_arg)) |c| fromCatalog(c) else null;
    }

    /// `place`, or `other`.
    pub fn forRom(rom: []const u8, core_arg: []const u8) System {
        return place(rom, core_arg) orelse .other;
    }
};

/// The longest ROM stem saves are kept for: `<rom>.srm.bak` and the
/// temporary name of `<rom>.srm` stay within `atomic.max_name` and the
/// usual 255-byte file name limit.
const max_stem = 180;

/// Room for any relative path made here.
pub const max_path = 512;
pub const PathBuf = [max_path]u8;

/// A save state's place among a ROM's states.
pub const Which = union(enum) {
    /// 1–9.
    slot: u8,
    quick,
    @"resume",
    /// Checked by `names.validate`.
    named: []const u8,

    pub fn eql(a: Which, b: Which) bool {
        return switch (a) {
            .slot => |n| b == .slot and b.slot == n,
            .quick => b == .quick,
            .@"resume" => b == .@"resume",
            .named => |n| b == .named and std.mem.eql(u8, n, b.named),
        };
    }

    /// For notices and logs: `slot 3`, `quick`, `resume`, `'boss'`.
    pub fn format(w: Which, out: *Io.Writer) Io.Writer.Error!void {
        switch (w) {
            .slot => |n| try out.print("slot {d}", .{n}),
            .quick => try out.writeAll("quick"),
            .@"resume" => try out.writeAll("resume"),
            .named => |n| try out.print("'{s}'", .{n}),
        }
    }
};

/// One ROM's place in the layout.
pub const Rom = struct {
    system: System,
    stem_buf: [max_stem]u8 = undefined,
    stem_len: usize = 0,

    pub const Error = error{ EmptyName, NameTooLong };

    /// `rom_path`'s file name without its extension.
    pub fn init(rom_path: []const u8, system: System) Error!Rom {
        const s = Io.Dir.path.stem(rom_path);
        if (s.len == 0) return error.EmptyName;
        if (s.len > max_stem) return error.NameTooLong;
        var r: Rom = .{ .system = system, .stem_len = s.len };
        @memcpy(r.stem_buf[0..s.len], s);
        return r;
    }

    pub fn stem(r: *const Rom) []const u8 {
        return r.stem_buf[0..r.stem_len];
    }

    /// `saves/<system>`: SRAM, and the core's own files (`GET_SAVE_DIRECTORY`).
    pub fn sramDir(r: *const Rom, buf: *PathBuf) []const u8 {
        return std.mem.print(buf, "saves/{t}", .{r.system}) catch unreachable;
    }

    /// `<rom>.srm`.
    pub fn sramName(r: *const Rom, buf: *PathBuf) []const u8 {
        return std.mem.print(buf, "{s}.srm", .{r.stem()}) catch unreachable;
    }

    /// `<rom>.srm.bak`.
    pub fn sramBakName(r: *const Rom, buf: *PathBuf) []const u8 {
        return std.mem.print(buf, "{s}.srm.bak", .{r.stem()}) catch unreachable;
    }

    /// `states/<system>/<rom>`, or its `named` directory for a named state.
    pub fn stateDir(r: *const Rom, buf: *PathBuf, which: Which) []const u8 {
        const tail: []const u8 = if (which == .named) "/named" else "";
        return std.mem.print(buf, "states/{t}/{s}{s}", .{ r.system, r.stem(), tail }) catch unreachable;
    }

    /// `states/<system>/<rom>/named`.
    pub fn namedDir(r: *const Rom, buf: *PathBuf) []const u8 {
        return r.stateDir(buf, .{ .named = "" });
    }
};

/// The suffix of every state file.
pub const state_ext = ".state";

/// A state's file name: `slot3.state`, `quick.state`, `resume.state`,
/// `<name>.state`.
pub fn stateName(buf: *PathBuf, which: Which) []const u8 {
    return switch (which) {
        .slot => |n| std.mem.print(buf, "slot{d}" ++ state_ext, .{n}),
        .quick => std.mem.print(buf, "quick" ++ state_ext, .{}),
        .@"resume" => std.mem.print(buf, "resume" ++ state_ext, .{}),
        .named => |n| std.mem.print(buf, "{s}" ++ state_ext, .{n}),
    } catch unreachable;
}

/// `dir/name` in `buf`.
pub fn join(buf: *PathBuf, dir: []const u8, name: []const u8) []const u8 {
    return std.mem.print(buf, "{s}/{s}", .{ dir, name }) catch unreachable;
}

/// Which state to save or load (`--state`'s value, and the control
/// protocol's): a state file, or one of the ROM's states.
pub const StateArg = union(enum) {
    /// Absolute, or `~` followed by a separator (or alone): expanded and
    /// checked again by the caller, which knows the home directory.
    path: []const u8,
    /// `1`–`9`, `quick`, `resume`, or a named state.
    which: Which,

    /// For logs: as `Which`, or the path.
    pub fn format(a: StateArg, out: *Io.Writer) Io.Writer.Error!void {
        switch (a) {
            .path => |p| try out.writeAll(p),
            .which => |w| try w.format(out),
        }
    }

    pub const Error = error{
        /// Neither absolute nor a name: holds a separator, or ends in
        /// `.state` (a file in the working directory, most likely).
        RelativePath,
        /// Otherwise not a usable state name (`names.validate`).
        BadName,
    };

    /// `text` as `--state` reads it, on `os`.
    pub fn parse(text: []const u8, os: std.Target.Os.Tag) Error!StateArg {
        const win = os == .windows;
        const isSep = struct {
            fn f(ch: u8, w: bool) bool {
                return ch == '/' or (w and ch == '\\');
            }
        }.f;
        if (text.len > 0 and text[0] == '~' and (text.len == 1 or isSep(text[1], win))) return .{ .path = text };
        const abs = if (win) Io.Dir.path.isAbsoluteWindows(text) else Io.Dir.path.isAbsolutePosix(text);
        if (abs) return .{ .path = text };
        const seps: []const u8 = if (win) "/\\:" else "/\\";
        if (std.mem.findAny(u8, text, seps) != null or std.mem.endsWith(u8, text, state_ext)) return error.RelativePath;
        if (text.len == 1 and text[0] >= '1' and text[0] <= '9') return .{ .which = .{ .slot = text[0] - '0' } };
        if (std.mem.eql(u8, text, "quick")) return .{ .which = .quick };
        if (std.mem.eql(u8, text, "resume")) return .{ .which = .@"resume" };
        if (names.validate(text) != null) return error.BadName;
        return .{ .which = .{ .named = text } };
    }
};

/// The file a state name means for `rom`, under the save directory
/// `save_dir` (absolute). Allocated with `gpa`.
pub fn statePath(gpa: std.mem.Allocator, save_dir: []const u8, rom: *const Rom, which: Which) error{OutOfMemory}![]u8 {
    var db: PathBuf = undefined;
    var nb: PathBuf = undefined;
    const p = try Io.Dir.path.join(gpa, &.{ save_dir, rom.stateDir(&db, which), stateName(&nb, which) });
    // The layout's names hold `/` everywhere; users and scripts see this one.
    if (@import("builtin").os.tag == .windows) std.mem.replaceScalar(u8, p, '/', '\\');
    return p;
}

/// The save directory: `configured` (`saves.dir`, absolute) if set, else
/// the per-user data directory, allocated with `gpa`. Null when neither
/// exists (no home directory), logged.
pub fn saveDir(gpa: std.mem.Allocator, configured: ?[]const u8, env: *const std.process.Environ.Map) error{OutOfMemory}!?[]const u8 {
    if (configured) |c| return try gpa.dupe(u8, c);
    return dirs.dataDir(gpa, @import("builtin").os.tag, dirs.envFromProcess(env)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => {
            log.warn("no data directory: {t}", .{err});
            return null;
        },
    };
}

pub const PersistError = error{
    /// Neither a directory (no separator in it) nor a usable name.
    BadPersistName,
    /// A directory that isn't absolute once `~` expands.
    RelativePersistDir,
    /// A name, and no save directory to put it under.
    NoSaveDir,
    OutOfMemory,
};

/// The environment variable that stands in for `--persist`.
pub const persist_env = "TEMUI_PERSIST";

/// What is wrong with the value, for the user; null for OutOfMemory.
pub fn persistFailedText(err: PersistError) ?[]const u8 {
    return switch (err) {
        error.BadPersistName => std.fmt.comptimePrint("a name is at most {d} of a-z, 0-9, _ and -; a directory needs a separator in it", .{registry.max_name}),
        error.RelativePersistDir => "a relative directory (or no home directory for ~); use an absolute path or a name",
        error.NoSaveDir => "a name needs a save directory, but saves.dir isn't set and there is no home directory",
        error.OutOfMemory => null,
    };
}

/// The directory a headless run saves to, allocated with `gpa`: `--persist`
/// (`flag`), else `TEMUI_PERSIST` (`env_value`; empty counts as unset), or
/// null when neither is given and the run saves nothing. A value with a
/// separator is a directory; else it is a name (`registry.validName`),
/// which means `runs/<name>` under `save_dir` (`saveDir`).
pub fn persistDir(
    gpa: std.mem.Allocator,
    flag: ?[]const u8,
    env_value: ?[]const u8,
    save_dir: ?[]const u8,
    home: ?[]const u8,
    os: std.Target.Os.Tag,
) PersistError!?[]u8 {
    const v = flag orelse env_value orelse return null;
    if (v.len == 0 and flag == null) return null;
    const is_dir = for (v) |ch| {
        if (fs_path.isSeparator(ch, os)) break true;
    } else false;
    if (is_dir) {
        const x = try fs_path.expandHome(gpa, v, home, os);
        defer gpa.free(x);
        if (!fs_path.isAbsolute(x, os)) return error.RelativePersistDir;
        return try fs_path.normalize(gpa, x, os);
    }
    if (!registry.validName(v)) return error.BadPersistName;
    var nb: [registry.max_name + 5]u8 = undefined;
    const sub = std.mem.print(&nb, "runs/{s}", .{v}) catch unreachable;
    return try fs_path.join(gpa, save_dir orelse return error.NoSaveDir, sub, os);
}

/// The save directory, open. Directories under it are created on demand,
/// and each one opened is swept of temporary files left by a killed run.
pub const Root = struct {
    io: Io,
    dir: Io.Dir,

    /// Creates `path` (absolute) if missing and opens it.
    pub fn open(io: Io, path: []const u8) !Root {
        const dir = try Io.Dir.cwd().createDirPathOpen(io, path, .{});
        return .{ .io = io, .dir = dir };
    }

    pub fn close(r: *Root) void {
        r.dir.close(r.io);
    }

    /// Creates `sub` (relative) if missing, opens it for iteration, and
    /// sweeps its stale temporary files (best effort, logged).
    pub fn openDir(r: *const Root, sub: []const u8) !Io.Dir {
        const d = try r.dir.createDirPathOpen(r.io, sub, .{ .open_options = .{ .iterate = true } });
        r.sweep(d, sub);
        return d;
    }

    /// Sweeps `sub`'s stale temporary files if it exists, without creating
    /// it (best effort, logged): for directories written through the
    /// `Writer`, which doesn't sweep.
    pub fn sweepExisting(r: *const Root, sub: []const u8) void {
        var d = (r.openExisting(sub) catch |err| {
            log.warn("could not open {s} to sweep it: {t}", .{ sub, err });
            return;
        }) orelse return;
        defer d.close(r.io);
        r.sweep(d, sub);
    }

    fn sweep(r: *const Root, d: Io.Dir, sub: []const u8) void {
        const now = Io.Timestamp.now(r.io, .real);
        _ = atomic.sweepTemps(r.io, d, now, atomic.default_temp_max_age) catch |err| {
            log.warn("could not sweep temporary files in {s}: {t}", .{ sub, err });
        };
    }

    /// Opens `sub` if it exists (no creating, no sweep), for reading.
    /// Null when it doesn't.
    pub fn openExisting(r: *const Root, sub: []const u8) !?Io.Dir {
        return r.dir.openDir(r.io, sub, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => err,
        };
    }
};

// ---- Tests -------------------------------------------------------------

const testing = std.testing;

const rep = @import("../testing/strings.zig").rep;

test "the system comes from --core, then the extension, else other" {
    try testing.expectEqual(System.snes, System.forRom("/r/Game.sfc", ""));
    try testing.expectEqual(System.gbc, System.forRom("/r/Game.GBC", ""));
    try testing.expectEqual(System.gb, System.forRom("/r/Game.gb", ""));
    try testing.expectEqual(System.nes, System.forRom("/r/Game.bin", "nes"));
    try testing.expectEqual(System.nes, System.forRom("/r/Game.bin", "fceumm"));
    // A core shared by GB and GBC keeps the extension's choice.
    try testing.expectEqual(System.gbc, System.forRom("/r/Game.gbc", "gambatte"));
    try testing.expectEqual(System.gb, System.forRom("/r/Game.bin", "gambatte"));
    try testing.expectEqual(System.snes, System.forRom("/r/Game.gb", "snes"));
    try testing.expectEqual(System.other, System.forRom("/r/testcore.rom", "/x/temui_test_libretro.so"));
    try testing.expectEqual(@as(?System, null), System.place("/r/testcore.rom", ""));
}

test "paths for a ROM" {
    const r = try Rom.init("/roms/Super Game (USA).sfc", .snes);
    var b: PathBuf = undefined;
    try testing.expectEqualStrings("Super Game (USA)", r.stem());
    try testing.expectEqualStrings("saves/snes", r.sramDir(&b));
    try testing.expectEqualStrings("Super Game (USA).srm", r.sramName(&b));
    try testing.expectEqualStrings("Super Game (USA).srm.bak", r.sramBakName(&b));
    try testing.expectEqualStrings("states/snes/Super Game (USA)", r.stateDir(&b, .{ .slot = 3 }));
    try testing.expectEqualStrings("states/snes/Super Game (USA)/named", r.stateDir(&b, .{ .named = "boss" }));
    try testing.expectEqualStrings("states/snes/Super Game (USA)/named", r.namedDir(&b));
    try testing.expectEqualStrings("slot3.state", stateName(&b, .{ .slot = 3 }));
    try testing.expectEqualStrings("quick.state", stateName(&b, .quick));
    try testing.expectEqualStrings("resume.state", stateName(&b, .@"resume"));
    try testing.expectEqualStrings("boss fight.state", stateName(&b, .{ .named = "boss fight" }));
    try testing.expectEqualStrings("a/b", join(&b, "a", "b"));
}

test "a ROM name that is empty or too long is refused" {
    try testing.expectError(error.EmptyName, Rom.init("", .snes));
    const long = "/r/" ++ comptime rep("x", max_stem + 1) ++ ".sfc";
    try testing.expectError(error.NameTooLong, Rom.init(long, .snes));
    _ = try Rom.init("/r/" ++ comptime rep("x", max_stem) ++ ".sfc", .snes);
}

test "the longest names fit fs/atomic" {
    var b: PathBuf = undefined;
    const r = try Rom.init("/r/" ++ comptime rep("x", max_stem) ++ ".sfc", .snes);
    try testing.expect(r.sramBakName(&b).len <= atomic.max_name);
}

test "--state's value: a path, a slot, quick, or a name; a relative path is refused" {
    const P = StateArg;
    const ok = struct {
        fn f(text: []const u8, os: std.Target.Os.Tag) !P {
            return P.parse(text, os);
        }
    }.f;
    try testing.expectEqualStrings("/s/a.state", (try ok("/s/a.state", .linux)).path);
    try testing.expectEqualStrings("~/a.state", (try ok("~/a.state", .macos)).path);
    try testing.expectEqualStrings("~", (try ok("~", .linux)).path);
    try testing.expectEqualStrings("C:\\s\\a.state", (try ok("C:\\s\\a.state", .windows)).path);
    try testing.expectEqualStrings("~\\a.state", (try ok("~\\a.state", .windows)).path);
    for (1..10) |n| {
        const text = [_]u8{'0' + @as(u8, @intCast(n))};
        try testing.expect((try ok(&text, .linux)).which.eql(.{ .slot = @intCast(n) }));
    }
    try testing.expect((try ok("quick", .linux)).which.eql(.quick));
    try testing.expect((try ok("boss fight", .linux)).which.eql(.{ .named = "boss fight" }));
    // Not a slot: a name.
    try testing.expect((try ok("10", .linux)).which.eql(.{ .named = "10" }));
    try testing.expect((try ok("0", .linux)).which.eql(.{ .named = "0" }));
    try testing.expect((try ok("resume", .linux)).which.eql(.@"resume"));
    for ([_][]const u8{ "a/b.state", "./a", "a.state", "~user/a", "a\\b" }) |t| {
        try testing.expectError(error.RelativePath, P.parse(t, .linux));
    }
    try testing.expectError(error.RelativePath, P.parse("C:a.state", .windows));
    for ([_][]const u8{ "", ".hidden", "trailing.", "a*b", "a\x01" }) |t| {
        try testing.expectError(error.BadName, P.parse(t, .linux));
    }
}

test "a state name's file for a ROM" {
    const r = try Rom.init("/roms/Game.sfc", .snes);
    for ([_]struct { Which, []const u8 }{
        .{ .{ .slot = 3 }, "/d/states/snes/Game/slot3.state" },
        .{ .quick, "/d/states/snes/Game/quick.state" },
        .{ .{ .named = "boss" }, "/d/states/snes/Game/named/boss.state" },
    }) |c| {
        const p = try statePath(testing.allocator, "/d", &r, c[0]);
        defer testing.allocator.free(p);
        const want = try testing.allocator.dupe(u8, c[1]);
        defer testing.allocator.free(want);
        std.mem.replaceScalar(u8, want, '/', Io.Dir.path.sep);
        try testing.expectEqualStrings(want, p);
    }
}

test "a headless run's save directory: a name, a directory, the flag over the environment" {
    const Case = struct {
        flag: ?[]const u8 = null,
        env: ?[]const u8 = null,
        save_dir: ?[]const u8 = "/data/temui",
        home: ?[]const u8 = "/home/u",
        os: std.Target.Os.Tag = .linux,
        want: PersistError!?[]const u8,
    };
    const long = comptime rep("x", registry.max_name);
    for ([_]Case{
        .{ .want = null },
        .{ .env = "", .want = null },
        .{ .flag = "bot-1", .want = "/data/temui/runs/bot-1" },
        .{ .env = "bot_2", .want = "/data/temui/runs/bot_2" },
        .{ .flag = "a", .env = "b", .want = "/data/temui/runs/a" },
        .{ .flag = "/x/y/", .env = "b", .want = "/x/y" },
        .{ .flag = "~/runs/t", .want = "/home/u/runs/t" },
        .{ .flag = "/x", .save_dir = null, .want = "/x" },
        .{ .flag = long, .want = "/data/temui/runs/" ++ long },
        .{ .flag = "C:\\runs\\t", .os = .windows, .want = "C:\\runs\\t" },
        .{ .flag = "~/t", .home = "C:\\u", .os = .windows, .want = "C:\\u\\t" },
        .{ .flag = "t", .save_dir = "C:\\d\\temui", .os = .windows, .want = "C:\\d\\temui\\runs\\t" },
        .{ .flag = "", .env = "b", .want = error.BadPersistName },
        .{ .flag = "Bot", .want = error.BadPersistName },
        .{ .flag = "..", .want = error.BadPersistName },
        .{ .flag = "~", .want = error.BadPersistName },
        .{ .flag = "a\\b", .want = error.BadPersistName },
        .{ .flag = long ++ "x", .want = error.BadPersistName },
        .{ .flag = "./t", .want = error.RelativePersistDir },
        .{ .flag = "~/t", .home = null, .want = error.RelativePersistDir },
        .{ .env = "a/b", .want = error.RelativePersistDir },
        .{ .flag = "t", .save_dir = null, .want = error.NoSaveDir },
    }) |c| {
        const got = persistDir(testing.allocator, c.flag, c.env, c.save_dir, c.home, c.os);
        defer if (got) |g| {
            if (g) |p| testing.allocator.free(p);
        } else |_| {};
        errdefer std.debug.print("flag {?s}, env {?s}\n", .{ c.flag, c.env });
        if (c.want) |want| {
            if (want) |w| try testing.expectEqualStrings(w, (try got).?) else try testing.expect(try got == null);
        } else |err| try testing.expectError(err, got);
    }
}

test "which formats for notices" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("slot 3", try std.mem.print(&buf, "{f}", .{Which{ .slot = 3 }}));
    try testing.expectEqualStrings("'boss'", try std.mem.print(&buf, "{f}", .{Which{ .named = "boss" }}));
    try testing.expect((Which{ .named = "a" }).eql(.{ .named = "a" }));
    try testing.expect(!(Which{ .slot = 1 }).eql(.{ .slot = 2 }));
}

test "Root creates directories and sweeps stale temporaries" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: Root = .{ .io = testing.io, .dir = tmp.dir };
    var d = try root.openDir("states/snes/Game");
    defer d.close(testing.io);
    var t = try atomic.createTemp(testing.io, d, "slot1.state");
    try t.close();
    // Age it past the sweep limit, then open again.
    const old = Io.Timestamp.now(testing.io, .real).subDuration(.fromSeconds(2 * 60 * 60));
    {
        const f = try d.openFile(testing.io, t.name(), .{ .mode = .read_write });
        defer f.close(testing.io);
        try f.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = old } });
    }
    var d2 = try root.openDir("states/snes/Game");
    defer d2.close(testing.io);
    try testing.expectError(error.FileNotFound, d2.statFile(testing.io, t.name(), .{}));
    try testing.expectEqual(@as(?Io.Dir, null), try root.openExisting("states/nes"));
}

test "sweepExisting sweeps stale temporaries and creates nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: Root = .{ .io = testing.io, .dir = tmp.dir };
    root.sweepExisting("states/snes/Missing");
    try testing.expectEqual(@as(?Io.Dir, null), try root.openExisting("states/snes/Missing"));

    try tmp.dir.createDirPath(testing.io, "states/snes/Game");
    var d = (try root.openExisting("states/snes/Game")).?;
    defer d.close(testing.io);
    var stale = try atomic.createTemp(testing.io, d, "resume.state");
    try stale.close();
    var fresh = try atomic.createTemp(testing.io, d, "slot1.state");
    try fresh.close();
    const old = Io.Timestamp.now(testing.io, .real).subDuration(.fromSeconds(2 * 60 * 60));
    {
        const f = try d.openFile(testing.io, stale.name(), .{ .mode = .read_write });
        defer f.close(testing.io);
        try f.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = old } });
    }
    root.sweepExisting("states/snes/Game");
    try testing.expectError(error.FileNotFound, d.statFile(testing.io, stale.name(), .{}));
    // A temporary under the age limit may be a write in progress: kept.
    _ = try d.statFile(testing.io, fresh.name(), .{});
}
