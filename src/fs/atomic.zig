//! Atomic file writes in one directory. Every write goes to a dot-prefixed
//! temporary file created exclusively next to its final name, and is renamed
//! into place, so an interrupted write never leaves a partial file under the
//! final name. Used by the cores directory, `state.json`, `controls.lua`
//! and every save file (with `keep_bak`).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const log = std.log.scoped(.atomic_file);

/// Temporary files older than this are left by a killed run; younger ones
/// may belong to a concurrent writer.
pub const default_temp_max_age: Io.Duration = .fromSeconds(60 * 60);

const max_file_name = 255;
const token_len = 8;

pub const max_name = max_file_name - tempNameLen(0);

fn tempNameLen(final_len: usize) usize {
    return ".".len + final_len + ".".len + 2 * token_len + ".tmp".len;
}

/// A temporary file in `dir`. Write through `file`, `close` it (it is synced
/// first), then `commit` it into place; `discard` it on any failure.
pub const Temp = struct {
    io: Io,
    dir: Io.Dir,
    file: Io.File,
    open: bool = false,
    name_buf: TempNameBuf = undefined,
    name_len: usize,
    final_name: [max_name]u8,
    final_len: usize,

    pub fn name(t: *const Temp) []const u8 {
        return t.name_buf[0..t.name_len];
    }

    fn finalName(t: *const Temp) []const u8 {
        return t.final_name[0..t.final_len];
    }

    /// Syncs and closes the file, so it can be loaded or renamed (Windows
    /// can't rename an open file).
    pub fn close(t: *Temp) !void {
        if (!t.open) return;
        t.open = false;
        defer t.file.close(t.io);
        try t.file.sync(t.io);
    }

    /// Renames the temporary file over the final name.
    pub fn commit(t: *Temp) !void {
        try t.close();
        t.dir.rename(t.name(), t.dir, t.finalName(), t.io) catch |err| return inUse(Io.Dir.RenameError, err);
    }

    /// Closes and deletes the temporary file, ignoring failures: it is
    /// already a failure path, and `sweepTemps` catches what is left.
    pub fn discard(t: *Temp) void {
        if (t.open) {
            t.open = false;
            t.file.close(t.io);
        }
        t.dir.deleteFile(t.io, t.name()) catch |err| {
            log.warn("could not delete temporary file {s}: {t}", .{ t.name(), err });
        };
    }
};

/// Creates a temporary file for `final_name` in `dir`, which `Temp.commit`
/// renames into place.
pub fn createTemp(io: Io, dir: Io.Dir, final_name: []const u8) !Temp {
    var token: [token_len]u8 = undefined;
    io.random(&token);
    return createTempWith(io, dir, final_name, token);
}

/// `createTemp` with a chosen token, so tests can collide on purpose.
fn createTempWith(io: Io, dir: Io.Dir, final_name: []const u8, token: [token_len]u8) !Temp {
    if (final_name.len > max_name) return error.NameTooLong;
    var t: Temp = .{ .io = io, .dir = dir, .file = undefined, .final_name = undefined, .final_len = final_name.len, .name_len = 0 };
    @memcpy(t.final_name[0..final_name.len], final_name);
    t.name_len = tempName(&t.name_buf, final_name, token).len;
    // Exclusive: a pre-placed file or symlink can't redirect the write.
    t.file = try dir.createFile(io, t.name(), .{ .exclusive = true });
    t.open = true;
    return t;
}

pub const WriteOptions = struct {
    /// Keep the file being replaced as `<name>.bak`.
    keep_bak: bool = false,
};

/// Writes `bytes` to `name` in `dir` atomically. A failed write returns its
/// cause (`NoSpaceLeft`, `AccessDenied`, …).
pub fn writeAtomic(io: Io, dir: Io.Dir, name: []const u8, bytes: []const u8, opts: WriteOptions) !void {
    var t = try createTemp(io, dir, name);
    errdefer t.discard();
    try t.file.writeStreamingAll(io, bytes);
    if (opts.keep_bak) try replaceKeepingBak(&t) else try t.commit();
}

fn replaceKeepingBak(t: *Temp) !void {
    try t.close();
    const name = t.finalName();
    var bak_buf: [max_name + ".bak".len]u8 = undefined;
    const bak = std.mem.print(&bak_buf, "{s}.bak", .{name}) catch unreachable;
    const had_old = if (t.dir.rename(name, t.dir, bak, t.io)) |_| true else |err| switch (err) {
        error.FileNotFound => false,
        else => return inUse(Io.Dir.RenameError, err),
    };
    t.commit() catch |err| {
        if (had_old) t.dir.rename(bak, t.dir, name, t.io) catch |e|
            log.err("could not restore {s} from {s}: {t}", .{ name, bak, e });
        return err;
    };
}

/// `writeAtomic` into `dir_path` under `root`, creating the directory first.
pub fn writeAtomicIn(io: Io, root: Io.Dir, dir_path: []const u8, name: []const u8, bytes: []const u8, opts: WriteOptions) !void {
    var dir = try root.createDirPathOpen(io, dir_path, .{});
    defer dir.close(io);
    return writeAtomic(io, dir, name, bytes, opts);
}

/// Deletes temporary files (`.{name}.{token}.tmp{ext}`) in `dir` older than
/// `max_age`, left by a killed run. `dir` must be opened with
/// `.iterate = true`. The age limit keeps a concurrent writer's files safe.
/// Best effort: a file that can't be deleted is logged and left. Returns how
/// many were deleted.
pub fn sweepTemps(io: Io, dir: Io.Dir, now: Io.Timestamp, max_age: Io.Duration) !u32 {
    var deleted: u32 = 0;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file or !isTempName(e.name)) continue;
        const st = dir.statFile(io, e.name, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (st.mtime.durationTo(now).nanoseconds <= max_age.nanoseconds) continue;
        dir.deleteFile(io, e.name) catch |err| switch (err) {
            error.FileNotFound => continue,
            error.Canceled => return error.Canceled,
            else => {
                log.warn("could not delete stale temporary file {s}: {t}", .{ e.name, err });
                continue;
            },
        };
        log.info("deleted stale temporary file {s}", .{e.name});
        deleted += 1;
    }
    return deleted;
}

const TempNameBuf = [tempNameLen(max_name)]u8;

/// `.{stem}.{token}.tmp{ext}`: the extension stays last, so Windows
/// `LoadLibrary` doesn't append `.dll` when the post-install check loads it.
fn tempName(buf: *TempNameBuf, final_name: []const u8, token: [token_len]u8) []const u8 {
    const dot = std.mem.findScalarLast(u8, final_name, '.') orelse final_name.len;
    const hex = std.fmt.bytesToHex(token, .lower);
    return std.mem.print(buf, ".{s}.{s}.tmp{s}", .{ final_name[0..dot], &hex, final_name[dot..] }) catch unreachable;
}

fn isTempName(n: []const u8) bool {
    return n.len > 1 and n[0] == '.' and std.mem.find(u8, n, ".tmp") != null;
}

/// On Windows an open or loaded file can't be replaced or deleted; say so
/// plainly.
pub fn inUse(E: type, err: E) (E || error{InUse}) {
    if (builtin.os.tag == .windows) switch (err) {
        error.AccessDenied, error.FileBusy => return error.InUse,
        else => {},
    };
    return err;
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;
const tmp_mod = @import("../testing/tmp.zig");

test "temp names keep the extension last" {
    var buf: TempNameBuf = undefined;
    const tok: [8]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 0xff };
    try testing.expectEqualStrings(".snes9x_libretro.00010203040506ff.tmp.dll", tempName(&buf, "snes9x_libretro.dll", tok));
    try testing.expectEqualStrings(".snes9x.00010203040506ff.tmp.json", tempName(&buf, "snes9x.json", tok));
    try testing.expectEqualStrings(".noext.00010203040506ff.tmp", tempName(&buf, "noext", tok));
    try testing.expect(isTempName(".snes9x.00010203040506ff.tmp.json"));
    try testing.expect(!isTempName("snes9x.json"));
}

test "atomic write leaves only the final file" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeAtomic(testing.io, tmp.dir, "a.json", "one", .{});
    try writeAtomic(testing.io, tmp.dir, "a.json", "two", .{});
    const got = try tmp.dir.readFileAlloc(testing.io, "a.json", gpa, .limited(16));
    defer gpa.free(got);
    try testing.expectEqualStrings("two", got);
    try testing.expectEqual(@as(usize, 1), try tmp_mod.countEntries(tmp.dir));
}

test "keep_bak keeps the replaced file, and only when there is one" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeAtomicIn(testing.io, tmp.dir, "d/e", "a.srm", "one", .{ .keep_bak = true });
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "d/e/a.srm.bak", .{}));
    try writeAtomicIn(testing.io, tmp.dir, "d/e", "a.srm", "two", .{ .keep_bak = true });
    for ([_][2][]const u8{ .{ "d/e/a.srm", "two" }, .{ "d/e/a.srm.bak", "one" } }) |f| {
        const got = try tmp.dir.readFileAlloc(testing.io, f[0], gpa, .limited(16));
        defer gpa.free(got);
        try testing.expectEqualStrings(f[1], got);
    }
}

test "a failed commit puts the old file back" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeAtomic(testing.io, tmp.dir, "a.srm", "old", .{});
    var t = try createTemp(testing.io, tmp.dir, "a.srm");
    try t.close();
    try tmp.dir.deleteFile(testing.io, t.name());
    try testing.expectError(error.FileNotFound, replaceKeepingBak(&t));
    const got = try tmp.dir.readFileAlloc(testing.io, "a.srm", gpa, .limited(16));
    defer gpa.free(got);
    try testing.expectEqualStrings("old", got);
    try testing.expectEqual(@as(usize, 1), try tmp_mod.countEntries(tmp.dir));
}

test "the longest name's temporary name fits the file name limit" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const longest: [max_name]u8 = @splat('a');
    var t = try createTemp(testing.io, tmp.dir, &longest);
    defer t.discard();
    try testing.expectEqual(@as(usize, max_file_name), t.name().len);
}

test "temp files are created exclusively" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tok: [8]u8 = @splat(7);
    var buf: TempNameBuf = undefined;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = tempName(&buf, "a.json", tok), .data = "planted" });
    try testing.expectError(error.PathAlreadyExists, createTempWith(testing.io, tmp.dir, "a.json", tok));
}

test "a final name that is too long is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const long: [max_name + 1]u8 = @splat('a');
    try testing.expectError(error.NameTooLong, createTemp(testing.io, tmp.dir, &long));
}

test "discard deletes the temp file" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var tf = try createTemp(testing.io, tmp.dir, "a.json");
    tf.discard();
    try testing.expectEqual(@as(usize, 0), try tmp_mod.countEntries(tmp.dir));
}

test "sweepTemps deletes only old temp files" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var old = try createTemp(testing.io, tmp.dir, "a.json");
    try old.close();
    var fresh = try createTemp(testing.io, tmp.dir, "b.json");
    try fresh.close();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "" });

    const now = Io.Timestamp.now(testing.io, .real);
    const two_hours_ago = now.subDuration(.fromSeconds(2 * 60 * 60));
    for ([_][]const u8{ old.name(), "notes.txt" }) |n| {
        const f = try tmp.dir.openFile(testing.io, n, .{ .mode = .read_write });
        defer f.close(testing.io);
        try f.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = two_hours_ago } });
    }

    try testing.expectEqual(@as(u32, 1), try sweepTemps(testing.io, tmp.dir, now, default_temp_max_age));
    try testing.expectEqual(@as(usize, 2), try tmp_mod.countEntries(tmp.dir));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, old.name(), .{}));
}
