//! The cores directory: one `{core}_libretro.{ext}` library and one
//! `{core}.json` pin record per installed core. Every write goes to a
//! dot-prefixed temporary file created exclusively in the same directory and
//! is renamed into place, so an interrupted install never leaves something
//! that looks installed but isn't whole.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const catalog = @import("catalog.zig");
const pin_mod = @import("pin.zig");
const Pin = pin_mod.Pin;
const Sha256 = std.crypto.hash.sha2.Sha256;

const log = std.log.scoped(.cores);

/// Pin records are small; anything bigger is not ours.
const max_pin_bytes = 64 * 1024;

pub const Status = enum {
    ok,
    /// The library's hash doesn't match the pin.
    modified,
    /// A record without a library.
    missing,
    /// A record temui can't parse.
    broken,

    pub fn label(s: Status) []const u8 {
        return switch (s) {
            .ok => "ok",
            .modified => "modified",
            .missing => "missing",
            .broken => "broken record",
        };
    }
};

/// A pin record and the library's state against it.
pub const Check = struct {
    status: Status,
    /// Null when the record is broken.
    pin: ?std.json.Parsed(Pin),
    /// The library's current hash, when it exists.
    lib_hash: ?[32]u8,

    pub fn deinit(c: Check) void {
        if (c.pin) |p| p.deinit();
    }
};

pub const Store = struct {
    io: Io,
    /// The cores directory, opened with `.iterate = true` for `list` and
    /// `sweepTemps`.
    dir: Io.Dir,
    /// Its path, for `pathOf` (libraries are loaded by path).
    path: []const u8,
    platform: catalog.Platform,

    pub fn libName(s: Store, buf: *catalog.LibNameBuf, core: []const u8) []const u8 {
        return catalog.libFileName(buf, core, s.platform);
    }

    pub fn pinName(buf: *PinNameBuf, core: []const u8) []const u8 {
        std.debug.assert(catalog.validCoreName(core));
        return std.fmt.bufPrint(buf, "{s}.json", .{core}) catch unreachable;
    }

    /// The full path of a file in the cores directory. Caller owns it.
    pub fn pathOf(s: Store, gpa: std.mem.Allocator, name: []const u8) ![]u8 {
        return std.fs.path.join(gpa, &.{ s.path, name });
    }

    /// The full path of a core's library. Caller owns it.
    pub fn libPath(s: Store, gpa: std.mem.Allocator, core: []const u8) ![]u8 {
        var buf: catalog.LibNameBuf = undefined;
        return s.pathOf(gpa, s.libName(&buf, core));
    }

    // ---- Writing ----------------------------------------------------------

    /// Creates a temporary file for `final_name`, which `Temp.commit` renames
    /// into place.
    pub fn createTemp(s: Store, final_name: []const u8) !Temp {
        var token: [8]u8 = undefined;
        s.io.random(&token);
        return s.createTempWith(final_name, token);
    }

    /// `createTemp` with a chosen token, so tests can collide on purpose.
    pub fn createTempWith(s: Store, final_name: []const u8, token: [8]u8) !Temp {
        var t: Temp = .{ .store = s, .file = undefined, .final_name = undefined, .final_len = final_name.len, .name_len = 0 };
        @memcpy(t.final_name[0..final_name.len], final_name);
        t.name_len = tempName(&t.name_buf, final_name, token).len;
        // Exclusive: a pre-placed file or symlink can't redirect the write.
        t.file = try s.dir.createFile(s.io, t.name(), .{ .exclusive = true });
        t.open = true;
        return t;
    }

    /// Writes `bytes` to `name` atomically.
    pub fn writeAtomic(s: Store, name: []const u8, bytes: []const u8) !void {
        var t = try s.createTemp(name);
        errdefer t.discard();
        var buf: [4096]u8 = undefined;
        var fw = t.file.writer(s.io, &buf);
        try fw.interface.writeAll(bytes);
        try fw.interface.flush();
        try t.close();
        try t.commit();
    }

    pub fn writePin(s: Store, gpa: std.mem.Allocator, p: Pin) !void {
        const json = try pin_mod.stringify(gpa, p);
        defer gpa.free(json);
        var buf: PinNameBuf = undefined;
        try s.writeAtomic(pinName(&buf, p.core), json);
    }

    // ---- Reading ----------------------------------------------------------

    pub fn hashFile(s: Store, name: []const u8) ![32]u8 {
        const file = try s.dir.openFile(s.io, name, .{});
        defer file.close(s.io);
        var rbuf: [16 * 1024]u8 = undefined;
        var r = file.reader(s.io, &rbuf);
        var hbuf: [32 * 1024]u8 = undefined;
        var hashing: Io.Writer.Hashing(Sha256) = .init(&hbuf);
        _ = r.interface.streamRemaining(&hashing.writer) catch |err| switch (err) {
            error.ReadFailed => return r.err.?,
            error.WriteFailed => unreachable, // hashing never fails
        };
        hashing.writer.flush() catch unreachable;
        return hashing.hasher.finalResult();
    }

    /// The pin record for `core`. `NotInstalled` if there is none,
    /// `BrokenRecord` if it can't be used (including a record whose core
    /// name disagrees with its file name). Call `deinit` on the result.
    pub fn readPin(s: Store, gpa: std.mem.Allocator, core: []const u8) !std.json.Parsed(Pin) {
        var buf: PinNameBuf = undefined;
        const bytes = s.dir.readFileAlloc(s.io, pinName(&buf, core), gpa, .limited(max_pin_bytes)) catch |err| switch (err) {
            error.FileNotFound => return error.NotInstalled,
            error.StreamTooLong => return error.BrokenRecord,
            else => return err,
        };
        defer gpa.free(bytes);
        const parsed = try pin_mod.parse(gpa, bytes);
        if (!std.mem.eql(u8, parsed.value.core, core)) {
            parsed.deinit();
            return error.BrokenRecord;
        }
        return parsed;
    }

    /// Reads `core`'s record and hashes its library. `NotInstalled` if there
    /// is no record. Call `deinit` on the result.
    pub fn check(s: Store, gpa: std.mem.Allocator, core: []const u8) !Check {
        var lbuf: catalog.LibNameBuf = undefined;
        const lib_hash: ?[32]u8 = s.hashFile(s.libName(&lbuf, core)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        const p = s.readPin(gpa, core) catch |err| switch (err) {
            error.BrokenRecord => return .{ .status = .broken, .pin = null, .lib_hash = lib_hash },
            else => return err,
        };
        const st: Status = if (lib_hash) |h|
            (if (std.mem.eql(u8, &h, &p.value.hash())) .ok else .modified)
        else
            .missing;
        return .{ .status = st, .pin = p, .lib_hash = lib_hash };
    }

    pub fn status(s: Store, gpa: std.mem.Allocator, core: []const u8) !Status {
        const c = try s.check(gpa, core);
        defer c.deinit();
        return c.status;
    }

    /// The cores that have a record, sorted. Temporary files and names that
    /// aren't valid core names are ignored. Free with `freeList`.
    pub fn list(s: Store, gpa: std.mem.Allocator) ![][]u8 {
        var names: std.ArrayList([]u8) = .empty;
        errdefer freeList(gpa, names.items);
        defer names.deinit(gpa);
        var it = s.dir.iterate();
        while (try it.next(s.io)) |e| {
            if (e.kind != .file or e.name[0] == '.') continue;
            if (!std.mem.endsWith(u8, e.name, ".json")) continue;
            const core = e.name[0 .. e.name.len - ".json".len];
            if (!catalog.validCoreName(core)) continue;
            try names.ensureUnusedCapacity(gpa, 1);
            names.appendAssumeCapacity(try gpa.dupe(u8, core));
        }
        std.mem.sort([]u8, names.items, {}, lessThan);
        return names.toOwnedSlice(gpa);
    }

    pub fn freeList(gpa: std.mem.Allocator, names: []const []u8) void {
        for (names) |n| gpa.free(n);
        gpa.free(names);
    }

    // ---- Removing ---------------------------------------------------------

    /// Deletes `core`'s library and record. `NotInstalled` if it has no
    /// record. The library goes first, so a library that can't be deleted
    /// (`InUse`) keeps its record.
    pub fn remove(s: Store, core: []const u8) !void {
        var pbuf: PinNameBuf = undefined;
        const pin_name = pinName(&pbuf, core);
        _ = s.dir.statFile(s.io, pin_name, .{}) catch |err| switch (err) {
            error.FileNotFound => return error.NotInstalled,
            else => return err,
        };
        var lbuf: catalog.LibNameBuf = undefined;
        s.dir.deleteFile(s.io, s.libName(&lbuf, core)) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return inUse(Io.Dir.DeleteFileError, err),
        };
        try s.dir.deleteFile(s.io, pin_name);
    }

    /// Deletes temporary files (`.{name}.{token}.tmp{ext}`) older than
    /// `max_age`, left by a killed run. The age limit keeps a concurrent
    /// install's files safe. Best effort: a file that can't be deleted is
    /// logged and left. Returns how many were deleted.
    pub fn sweepTemps(s: Store, now: Io.Timestamp, max_age: Io.Duration) !u32 {
        var deleted: u32 = 0;
        var it = s.dir.iterate();
        while (try it.next(s.io)) |e| {
            if (e.kind != .file or !isTempName(e.name)) continue;
            const st = s.dir.statFile(s.io, e.name, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            if (st.mtime.durationTo(now).nanoseconds <= max_age.nanoseconds) continue;
            s.dir.deleteFile(s.io, e.name) catch |err| switch (err) {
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
};

pub const default_temp_max_age: Io.Duration = .fromSeconds(60 * 60);

pub const PinNameBuf = [catalog.max_core_name + ".json".len]u8;

/// A temporary file in the cores directory. Write through `file`, `close`
/// it (it is synced first), then `commit` it into place; `discard` it on any
/// failure.
pub const Temp = struct {
    store: Store,
    file: Io.File,
    open: bool = false,
    name_buf: TempNameBuf = undefined,
    name_len: usize,
    final_name: [max_name]u8,
    final_len: usize,

    /// The longest final name: a library's downloaded zip.
    const max_name = catalog.max_core_name + "_libretro.dylib.zip".len;

    pub fn name(t: *const Temp) []const u8 {
        return t.name_buf[0..t.name_len];
    }

    pub fn finalName(t: *const Temp) []const u8 {
        return t.final_name[0..t.final_len];
    }

    /// Syncs and closes the file, so it can be loaded or renamed (Windows
    /// can't rename an open file).
    pub fn close(t: *Temp) !void {
        if (!t.open) return;
        t.open = false;
        defer t.file.close(t.store.io);
        try t.file.sync(t.store.io);
    }

    /// Renames the temporary file over the final name.
    pub fn commit(t: *Temp) !void {
        try t.close();
        const d = t.store.dir;
        d.rename(t.name(), d, t.finalName(), t.store.io) catch |err| return inUse(Io.Dir.RenameError, err);
    }

    /// Closes and deletes the temporary file, ignoring failures: it is
    /// already a failure path, and `sweepTemps` catches what is left.
    pub fn discard(t: *Temp) void {
        if (t.open) {
            t.open = false;
            t.file.close(t.store.io);
        }
        t.store.dir.deleteFile(t.store.io, t.name()) catch |err| {
            log.warn("could not delete temporary file {s}: {t}", .{ t.name(), err });
        };
    }
};

const TempNameBuf = [1 + Temp.max_name + 1 + 16 + ".tmp".len]u8;

/// `.{stem}.{token}.tmp{ext}`: the extension stays last, so Windows
/// `LoadLibrary` doesn't append `.dll` when the post-install check loads it.
fn tempName(buf: *TempNameBuf, final_name: []const u8, token: [8]u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, final_name, '.') orelse final_name.len;
    const hex = std.fmt.bytesToHex(token, .lower);
    return std.fmt.bufPrint(buf, ".{s}.{s}.tmp{s}", .{ final_name[0..dot], &hex, final_name[dot..] }) catch unreachable;
}

fn isTempName(n: []const u8) bool {
    return n.len > 1 and n[0] == '.' and std.mem.indexOf(u8, n, ".tmp") != null;
}

/// On Windows a loaded DLL can't be replaced or deleted; say so plainly.
fn inUse(comptime E: type, err: E) (E || error{InUse}) {
    if (builtin.os.tag == .windows) switch (err) {
        error.AccessDenied, error.FileBusy => return error.InUse,
        else => {},
    };
    return err;
}

fn lessThan(_: void, a: []u8, b: []u8) bool {
    return std.mem.lessThan(u8, a, b);
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;

const TestStore = struct {
    tmp: testing.TmpDir,
    store: Store,

    fn init() TestStore {
        const tmp = testing.tmpDir(.{ .iterate = true });
        return .{ .tmp = tmp, .store = .{ .io = testing.io, .dir = tmp.dir, .path = "unused", .platform = .linux_x86_64 } };
    }

    fn deinit(t: *TestStore) void {
        t.tmp.cleanup();
    }

    fn names(t: *TestStore, gpa: std.mem.Allocator) ![][]u8 {
        var out: std.ArrayList([]u8) = .empty;
        errdefer Store.freeList(gpa, out.items);
        defer out.deinit(gpa);
        var it = t.tmp.dir.iterate();
        while (try it.next(testing.io)) |e| try out.append(gpa, try gpa.dupe(u8, e.name));
        std.mem.sort([]u8, out.items, {}, lessThan);
        return out.toOwnedSlice(gpa);
    }

    /// Installs `core` with library bytes `lib` and a matching pin.
    fn install(t: *TestStore, gpa: std.mem.Allocator, core: []const u8, lib: []const u8) !void {
        var lbuf: catalog.LibNameBuf = undefined;
        try t.store.writeAtomic(t.store.libName(&lbuf, core), lib);
        var h: [32]u8 = undefined;
        Sha256.hash(lib, &h, .{});
        const hex = pin_mod.hexHash(h);
        var p = pin_mod.testPin(&hex);
        p.core = core;
        try t.store.writePin(gpa, p);
    }
};

test "temp names keep the extension last" {
    var buf: TempNameBuf = undefined;
    const tok: [8]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 0xff };
    try testing.expectEqualStrings(".snes9x_libretro.00010203040506ff.tmp.dll", tempName(&buf, "snes9x_libretro.dll", tok));
    try testing.expectEqualStrings(".snes9x.00010203040506ff.tmp.json", tempName(&buf, "snes9x.json", tok));
    try testing.expect(isTempName(".snes9x.00010203040506ff.tmp.json"));
    try testing.expect(!isTempName("snes9x.json"));
}

test "atomic write leaves only the final file" {
    const gpa = testing.allocator;
    var t = TestStore.init();
    defer t.deinit();
    try t.store.writeAtomic("a.json", "one");
    try t.store.writeAtomic("a.json", "two");
    const got = try t.tmp.dir.readFileAlloc(testing.io, "a.json", gpa, .limited(16));
    defer gpa.free(got);
    try testing.expectEqualStrings("two", got);
    const names = try t.names(gpa);
    defer Store.freeList(gpa, names);
    try testing.expectEqual(@as(usize, 1), names.len);
}

test "temp files are created exclusively" {
    var t = TestStore.init();
    defer t.deinit();
    const tok: [8]u8 = @splat(7);
    var buf: TempNameBuf = undefined;
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = tempName(&buf, "a.json", tok), .data = "planted" });
    try testing.expectError(error.PathAlreadyExists, t.store.createTempWith("a.json", tok));
}

test "discard deletes the temp file" {
    const gpa = testing.allocator;
    var t = TestStore.init();
    defer t.deinit();
    var tf = try t.store.createTemp("a.json");
    tf.discard();
    const names = try t.names(gpa);
    defer Store.freeList(gpa, names);
    try testing.expectEqual(@as(usize, 0), names.len);
}

test "status of each kind" {
    const gpa = testing.allocator;
    var t = TestStore.init();
    defer t.deinit();
    try testing.expectError(error.NotInstalled, t.store.status(gpa, "snes9x"));

    try t.install(gpa, "snes9x", "library");
    try testing.expectEqual(Status.ok, try t.store.status(gpa, "snes9x"));
    {
        const p = try t.store.readPin(gpa, "snes9x");
        defer p.deinit();
        try testing.expectEqualStrings("snes9x", p.value.core);
    }

    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "snes9x_libretro.so", .data = "tampered" });
    try testing.expectEqual(Status.modified, try t.store.status(gpa, "snes9x"));

    try t.tmp.dir.deleteFile(testing.io, "snes9x_libretro.so");
    try testing.expectEqual(Status.missing, try t.store.status(gpa, "snes9x"));

    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "snes9x.json", .data = "{" });
    try testing.expectEqual(Status.broken, try t.store.status(gpa, "snes9x"));
    try testing.expectError(error.BrokenRecord, t.store.readPin(gpa, "snes9x"));

    // A record whose core name disagrees with its file name.
    try t.install(gpa, "gambatte", "gb");
    const json = try t.tmp.dir.readFileAlloc(testing.io, "gambatte.json", gpa, .limited(max_pin_bytes));
    defer gpa.free(json);
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "snes9x.json", .data = json });
    try testing.expectError(error.BrokenRecord, t.store.readPin(gpa, "snes9x"));
}

test "readPin leaks nothing" {
    const gpa = testing.allocator;
    var t = TestStore.init();
    defer t.deinit();
    try t.install(gpa, "snes9x", "library");
    const p = try t.store.readPin(gpa, "snes9x");
    p.deinit();
    const c = try t.store.check(gpa, "snes9x");
    c.deinit();
}

test "list ignores temp files and foreign names" {
    const gpa = testing.allocator;
    var t = TestStore.init();
    defer t.deinit();
    try t.install(gpa, "snes9x", "a");
    try t.install(gpa, "fceumm", "b");
    var tf = try t.store.createTemp("gambatte.json");
    try tf.close();
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "Not-A-Core.json", .data = "{}" });
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "" });
    const names = try t.store.list(gpa);
    defer Store.freeList(gpa, names);
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings("fceumm", names[0]);
    try testing.expectEqualStrings("snes9x", names[1]);
}

test "remove" {
    const gpa = testing.allocator;
    var t = TestStore.init();
    defer t.deinit();
    try testing.expectError(error.NotInstalled, t.store.remove("snes9x"));
    try t.install(gpa, "snes9x", "a");
    try t.store.remove("snes9x");
    try testing.expectError(error.NotInstalled, t.store.status(gpa, "snes9x"));
    const names = try t.names(gpa);
    defer Store.freeList(gpa, names);
    try testing.expectEqual(@as(usize, 0), names.len);

    // A record without a library still removes.
    try t.install(gpa, "snes9x", "a");
    try t.tmp.dir.deleteFile(testing.io, "snes9x_libretro.so");
    try t.store.remove("snes9x");
    try testing.expectError(error.NotInstalled, t.store.remove("snes9x"));
}

test "sweepTemps deletes only old temp files" {
    const gpa = testing.allocator;
    var t = TestStore.init();
    defer t.deinit();
    try t.install(gpa, "snes9x", "a");
    var old = try t.store.createTemp("snes9x_libretro.so");
    try old.close();
    var fresh = try t.store.createTemp("snes9x.json");
    try fresh.close();
    // An old non-temp file, which must survive.
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "" });

    const now = Io.Timestamp.now(testing.io, .real);
    const two_hours_ago = now.subDuration(.fromSeconds(2 * 60 * 60));
    for ([_][]const u8{ old.name(), "notes.txt", "snes9x_libretro.so" }) |n| {
        const f = try t.tmp.dir.openFile(testing.io, n, .{ .mode = .read_write });
        defer f.close(testing.io);
        try f.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = two_hours_ago } });
    }

    try testing.expectEqual(@as(u32, 1), try t.store.sweepTemps(now, default_temp_max_age));
    const names = try t.names(gpa);
    defer Store.freeList(gpa, names);
    try testing.expectEqual(@as(usize, 4), names.len);
    for (names) |n| try testing.expect(!std.mem.eql(u8, n, old.name()));
    try testing.expectEqual(Status.ok, try t.store.status(gpa, "snes9x"));
}

test "hashFile matches SHA-256 across buffer boundaries" {
    const gpa = testing.allocator;
    var t = TestStore.init();
    defer t.deinit();
    const data = try gpa.alloc(u8, 200 * 1024 + 7);
    defer gpa.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 31);
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "big", .data = data });
    var want: [32]u8 = undefined;
    Sha256.hash(data, &want, .{});
    try testing.expectEqual(want, try t.store.hashFile("big"));
}
