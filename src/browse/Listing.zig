//! One directory's browsable entries: its subdirectories, then its ROM files
//! (files whose extension `catalog.systemForRom` maps), each sorted
//! case-insensitively by name and then by bytes. Nothing recurses.
//!
//! `read` runs on the reader thread (`Reader.zig`), so it reports progress
//! and checks a cancel flag through atomics, and allocates only from the
//! allocator it is given (one arena, freed by `deinit`).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const catalog = @import("../cores/catalog.zig");
const fs_reason = @import("../fs/reason.zig");

const Listing = @This();

arena: std.heap.ArenaAllocator,
/// Directories first, then ROMs.
entries: []Entry,
/// The number of directories at the front of `entries`.
dir_count: usize,
/// The read stopped at `Options.max_entries` entries seen.
truncated: bool,

pub const Entry = struct {
    name: []const u8,
    /// Null for a directory.
    system: ?catalog.System,
    /// Show the extension: another ROM here has the same stem and system.
    show_ext: bool = false,

    pub fn isDir(e: Entry) bool {
        return e.system == null;
    }

    /// The name without its extension, for a ROM; the whole name for a
    /// directory.
    pub fn stem(e: Entry) []const u8 {
        if (e.isDir()) return e.name;
        return e.name[0 .. e.name.len - Io.Dir.path.extension(e.name).len];
    }
};

pub const Options = struct {
    /// Path completion offers hidden entries when the typed component starts
    /// with `.`; browsing never shows them.
    include_hidden: bool = false,
    /// Entries seen (of any kind) before the read stops.
    max_entries: u32 = 50_000,
};

pub const Outcome = union(enum) {
    done: Listing,
    failed: anyerror,
    canceled,
};

/// Reads directory `path` (absolute). `progress` counts entries seen;
/// `cancel` is checked once per entry. Errors opening or iterating the
/// directory are returned as `.failed` (see `reason`).
pub fn read(
    io: Io,
    gpa: Allocator,
    path: []const u8,
    opts: Options,
    progress: *std.atomic.Value(u32),
    cancel: *const std.atomic.Value(bool),
) Outcome {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    const result = readInto(io, &arena, path, opts, progress, cancel) catch |err| {
        arena.deinit();
        return switch (err) {
            error.Canceled => .canceled,
            else => .{ .failed = err },
        };
    };
    return .{ .done = .{
        .arena = arena,
        .entries = result.entries,
        .dir_count = result.dir_count,
        .truncated = result.truncated,
    } };
}

const Raw = struct { entries: []Entry, dir_count: usize, truncated: bool };

fn readInto(
    io: Io,
    arena: *std.heap.ArenaAllocator,
    path: []const u8,
    opts: Options,
    progress: *std.atomic.Value(u32),
    cancel: *const std.atomic.Value(bool),
) !Raw {
    const a = arena.allocator();
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);

    var list: std.ArrayList(Entry) = .empty;
    var truncated = false;
    var seen: u32 = 0;
    var it = dir.iterateAssumeFirstIteration();
    while (try it.next(io)) |e| {
        if (cancel.load(.monotonic)) return error.Canceled;
        if (seen == opts.max_entries) {
            truncated = true;
            break;
        }
        seen += 1;
        _ = progress.fetchAdd(1, .monotonic);
        if (!opts.include_hidden and e.name.len > 0 and e.name[0] == '.') continue;
        const is_dir = switch (e.kind) {
            .directory => true,
            .file => false,
            .sym_link, .unknown => follow: {
                const st = dir.statFile(io, e.name, .{}) catch continue; // broken link
                break :follow switch (st.kind) {
                    .directory => true,
                    .file => false,
                    else => continue,
                };
            },
            else => continue,
        };
        const system: ?catalog.System = if (is_dir) null else catalog.systemForRom(e.name) orelse continue;
        try list.append(a, .{ .name = try a.dupe(u8, e.name), .system = system });
    }
    if (cancel.load(.monotonic)) return error.Canceled;

    std.mem.sort(Entry, list.items, {}, lessThan);
    try markDuplicateStems(a, list.items);
    var dir_count: usize = 0;
    while (dir_count < list.items.len and list.items[dir_count].isDir()) dir_count += 1;
    return .{ .entries = list.items, .dir_count = dir_count, .truncated = truncated };
}

fn lessThan(_: void, l: Entry, r: Entry) bool {
    if (l.isDir() != r.isDir()) return l.isDir();
    return switch (std.ascii.orderIgnoreCase(l.name, r.name)) {
        .lt => true,
        .gt => false,
        .eq => std.mem.lessThan(u8, l.name, r.name),
    };
}

/// Sets `show_ext` on ROMs sharing a stem and system with another ROM.
/// Such ROMs need not be adjacent in display order (`Game.sfc`,
/// `Game.sfc.gb`, `Game.smc`), so they are grouped through a sorted index.
fn markDuplicateStems(a: Allocator, entries: []Entry) !void {
    if (entries.len < 2) return;
    const idx = try a.alloc(usize, entries.len);
    defer a.free(idx);
    for (idx, 0..) |*x, i| x.* = i;
    const Ctx = struct {
        e: []const Entry,
        fn less(c: @This(), l: usize, r: usize) bool {
            const el = c.e[l];
            const er = c.e[r];
            const sl: u8 = if (el.system) |s| @as(u8, @backingInt(s)) + 1 else 0;
            const sr: u8 = if (er.system) |s| @as(u8, @backingInt(s)) + 1 else 0;
            if (sl != sr) return sl < sr;
            return std.mem.lessThan(u8, el.stem(), er.stem());
        }
        fn same(c: @This(), l: usize, r: usize) bool {
            return !c.less(l, r) and !c.less(r, l);
        }
    };
    const ctx: Ctx = .{ .e = entries };
    std.mem.sort(usize, idx, ctx, Ctx.less);
    for (idx[0..idx.len -| 1], idx[1..]) |l, r| {
        if (entries[l].isDir() or !ctx.same(l, r)) continue;
        entries[l].show_ext = true;
        entries[r].show_ext = true;
    }
}

pub fn deinit(l: *Listing) void {
    l.arena.deinit();
    l.* = undefined;
}

/// The index of the entry named exactly `name`.
pub fn find(l: *const Listing, name: []const u8) ?usize {
    for (l.entries, 0..) |e, i| if (std.mem.eql(u8, e.name, name)) return i;
    return null;
}

/// The text for "cannot read <dir>: <reason>".
pub fn reason(err: anyerror) []const u8 {
    return if (err == error.FileNotFound) "no such directory" else fs_reason.of(err);
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;
const posix_fs = builtin.os.tag != .windows;

/// Test-only: a listing of `names`, read from no directory. A name ending
/// in `/` is a directory, one ending in `!` a ROM shown with its extension,
/// anything else a ROM.
pub fn fakeForTest(names: []const []const u8) !Listing {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const entries = try a.alloc(Entry, names.len);
    var dirs: usize = 0;
    for (names, entries) |n, *e| {
        if (std.mem.endsWith(u8, n, "/")) {
            e.* = .{ .name = try a.dupe(u8, n[0 .. n.len - 1]), .system = null };
            dirs += 1;
        } else if (std.mem.endsWith(u8, n, "!")) {
            const name = n[0 .. n.len - 1];
            e.* = .{ .name = try a.dupe(u8, name), .system = catalog.systemForRom(name).?, .show_ext = true };
        } else e.* = .{ .name = try a.dupe(u8, n), .system = catalog.systemForRom(n).? };
    }
    return .{ .arena = arena, .entries = entries, .dir_count = dirs, .truncated = false };
}

/// Test-only: reads `path` as the reader thread does, on this thread.
pub fn readForTest(path: []const u8, opts: Options) !Listing {
    var progress: std.atomic.Value(u32) = .init(0);
    var cancel: std.atomic.Value(bool) = .init(false);
    return switch (Listing.read(testing.io, testing.allocator, path, opts, &progress, &cancel)) {
        .done => |l| l,
        .failed => |err| err,
        .canceled => error.Canceled,
    };
}

/// Test-only: a temporary directory to list.
pub const TestTree = struct {
    tmp: testing.TmpDir,
    /// Its absolute path.
    path: [:0]u8,

    pub fn init() !TestTree {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const p = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        return .{ .tmp = tmp, .path = p };
    }

    pub fn deinit(t: *TestTree) void {
        testing.allocator.free(t.path);
        t.tmp.cleanup();
    }

    /// Empty files, at paths relative to the tree.
    pub fn files(t: *TestTree, names: []const []const u8) !void {
        for (names) |n| try t.tmp.dir.writeFile(testing.io, .{ .sub_path = n, .data = "" });
    }

    pub fn dirs(t: *TestTree, names: []const []const u8) !void {
        for (names) |n| try t.tmp.dir.createDirPath(testing.io, n);
    }

    pub fn read(t: *const TestTree, opts: Options) !Listing {
        return readForTest(t.path, opts);
    }
};

fn expectNames(l: Listing, want: []const []const u8) !void {
    try testing.expectEqual(want.len, l.entries.len);
    for (want, l.entries) |w, e| try testing.expectEqualStrings(w, e.name);
}

test "directories first, then ROMs, case-insensitive then by bytes" {
    var t: TestTree = try .init();
    defer t.deinit();
    try t.files(&[_][]const u8{ "b.gb", "B.nes", "a.sfc", "Zelda.smc", "c.gbc" });
    try t.dirs(&[_][]const u8{ "snes", "GB", "nes" });
    var l = try t.read(.{});
    defer l.deinit();
    try expectNames(l, &.{ "GB", "nes", "snes", "a.sfc", "b.gb", "B.nes", "c.gbc", "Zelda.smc" });
    try testing.expectEqual(@as(usize, 3), l.dir_count);
    try testing.expect(!l.truncated);
    try testing.expectEqual(catalog.System.snes, l.entries[3].system.?);
    try testing.expectEqualStrings("a", l.entries[3].stem());
    try testing.expectEqualStrings("snes", l.entries[2].stem());
    // Names equal but for case (not creatable on macOS or Windows) order by bytes.
    const upper: Entry = .{ .name = "Nes", .system = null };
    const lower: Entry = .{ .name = "nes", .system = null };
    try testing.expect(lessThan({}, upper, lower));
    try testing.expect(!lessThan({}, lower, upper));
}

test "an empty directory, or one with nothing shown, lists nothing" {
    var t: TestTree = try .init();
    defer t.deinit();
    var empty = try t.read(.{});
    defer empty.deinit();
    try expectNames(empty, &.{});
    try t.files(&.{"notes.txt"});
    var none = try t.read(.{});
    defer none.deinit();
    try expectNames(none, &.{});
    try testing.expectEqual(@as(usize, 0), none.dir_count);
}

test "hidden, non-ROM and zip entries are skipped" {
    var t: TestTree = try .init();
    defer t.deinit();
    try t.files(&[_][]const u8{ ".hidden.sfc", "notes.txt", "game.zip", "game.sfc", "noext" });
    try t.dirs(&.{".git"});
    var l = try t.read(.{});
    defer l.deinit();
    try expectNames(l, &.{"game.sfc"});
    var h = try t.read(.{ .include_hidden = true });
    defer h.deinit();
    try expectNames(h, &.{ ".git", ".hidden.sfc", "game.sfc" });
}

test "symlinks are followed, broken ones skipped" {
    if (!posix_fs) return error.SkipZigTest;
    var t: TestTree = try .init();
    defer t.deinit();
    try t.dirs(&.{"real"});
    try t.files(&.{"real/game.gb"});
    try t.files(&.{"notes.txt"});
    const d = t.tmp.dir;
    try d.symLink(testing.io, "real", "linkdir", .{ .is_directory = true });
    try d.symLink(testing.io, "real/game.gb", "link.gb", .{});
    try d.symLink(testing.io, "missing", "broken", .{});
    try d.symLink(testing.io, "missing.sfc", "broken.sfc", .{});
    try d.symLink(testing.io, "notes.txt", "notes-link.nes", .{});
    try d.symLink(testing.io, "loop", "loop", .{});
    var l = try t.read(.{});
    defer l.deinit();
    // A link named like a ROM is a ROM, whatever its target is called.
    try expectNames(l, &.{ "linkdir", "real", "link.gb", "notes-link.nes" });
    try testing.expect(l.entries[0].isDir());
}

test "the extension is shown for ROMs sharing a stem and system" {
    var t: TestTree = try .init();
    defer t.deinit();
    try t.files(&[_][]const u8{ "Game.sfc", "Game.smc", "Game.sfc.gb", "Game.gb", "Other.nes", "Game.nes" });
    try t.dirs(&.{"Game"});
    var l = try t.read(.{});
    defer l.deinit();
    try expectNames(l, &.{ "Game", "Game.gb", "Game.nes", "Game.sfc", "Game.sfc.gb", "Game.smc", "Other.nes" });
    const want = [_]bool{ false, false, false, true, false, true, false };
    for (want, l.entries) |w, e| try testing.expectEqual(w, e.show_ext);
}

test "the read stops at the cap" {
    var t: TestTree = try .init();
    defer t.deinit();
    try t.files(&[_][]const u8{ "a.gb", "b.gb", "c.gb", "d.gb", "e.gb" });
    var l = try t.read(.{ .max_entries = 3 });
    defer l.deinit();
    try testing.expectEqual(@as(usize, 3), l.entries.len);
    try testing.expect(l.truncated);
    var all = try t.read(.{ .max_entries = 5 });
    defer all.deinit();
    try testing.expectEqual(@as(usize, 5), all.entries.len);
    try testing.expect(!all.truncated);
}

test "progress counts entries, and cancel stops the read" {
    var t: TestTree = try .init();
    defer t.deinit();
    try t.files(&[_][]const u8{ "a.gb", "b.txt", ".c" });
    var progress: std.atomic.Value(u32) = .init(0);
    var cancel: std.atomic.Value(bool) = .init(false);
    var out = Listing.read(testing.io, testing.allocator, t.path, .{}, &progress, &cancel);
    out.done.deinit();
    try testing.expectEqual(@as(u32, 3), progress.load(.monotonic));
    cancel.store(true, .monotonic);
    out = Listing.read(testing.io, testing.allocator, t.path, .{}, &progress, &cancel);
    try testing.expect(out == .canceled);
}

test "a missing directory or a file fails with a reason" {
    var t: TestTree = try .init();
    defer t.deinit();
    var progress: std.atomic.Value(u32) = .init(0);
    var cancel: std.atomic.Value(bool) = .init(false);
    const missing = try std.mem.concat(testing.allocator, u8, &.{ t.path, Io.Dir.path.sep_str, "nope" });
    defer testing.allocator.free(missing);
    const out = Listing.read(testing.io, testing.allocator, missing, .{}, &progress, &cancel);
    // The path prompt's Enter tells a missing path and a file apart by
    // these two errors.
    try testing.expectEqual(error.FileNotFound, out.failed);
    try testing.expectEqualStrings("no such directory", reason(out.failed));

    try t.files(&.{"file.gb"});
    const file = try std.mem.concat(testing.allocator, u8, &.{ t.path, Io.Dir.path.sep_str, "file.gb" });
    defer testing.allocator.free(file);
    const out2 = Listing.read(testing.io, testing.allocator, file, .{}, &progress, &cancel);
    try testing.expectEqual(error.NotDir, out2.failed);
    try testing.expectEqualStrings("not a directory", reason(out2.failed));
}

test "an unreadable directory fails with a reason" {
    // Root reads anything, so the permission check needs a normal user.
    if (!posix_fs) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var t: TestTree = try .init();
    defer t.deinit();
    var progress: std.atomic.Value(u32) = .init(0);
    var cancel: std.atomic.Value(bool) = .init(false);
    try t.dirs(&.{"locked"});
    const locked = try std.mem.concat(testing.allocator, u8, &.{ t.path, "/locked" });
    defer testing.allocator.free(locked);
    try t.tmp.dir.setFilePermissions(testing.io, "locked", .fromMode(0o000), .{});
    defer t.tmp.dir.setFilePermissions(testing.io, "locked", .fromMode(0o755), .{}) catch {};
    try testing.expectEqualStrings("permission denied", reason(Listing.read(testing.io, testing.allocator, locked, .{}, &progress, &cancel).failed));
}

test "find" {
    var t: TestTree = try .init();
    defer t.deinit();
    try t.files(&.{"a.gb"});
    try t.dirs(&.{"x"});
    var l = try t.read(.{});
    defer l.deinit();
    try testing.expectEqual(@as(?usize, 1), l.find("a.gb"));
    try testing.expectEqual(@as(?usize, 0), l.find("x"));
    try testing.expectEqual(@as(?usize, null), l.find("A.gb"));
}
