//! The registry (D5): one entry per running instance in the runtime
//! directory (`rundir.zig`), written by the instance itself. An entry is up
//! to four files named by the instance's id:
//!
//! - `<id>.lock`: held locked for as long as the instance lives. The system
//!   releases it however the process ends, so a free lock is a dead entry,
//!   whatever its metadata's pid now names. Created first, removed last.
//! - `<id>.sock`: the control socket (`sock.zig`).
//! - `<id>.json`: `Metadata`, written once the socket listens, so an entry
//!   with metadata can be connected to.
//! - `<id>.frame`: the shared-memory frame file.
//!
//! `registry.lock` guards the directory while someone claims an id or a name
//! or sweeps dead entries. All under it are short file operations, so a
//! probe of an instance's lock is never mistaken for the instance itself.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const atomic = @import("../fs/atomic.zig");
const temui_log = @import("../log.zig");

const is_windows = builtin.os.tag == .windows;
const log = std.log.scoped(.control);

pub const id_len = 6;
/// Lowercase base32.
pub const Id = [id_len]u8;
const alphabet = "abcdefghijklmnopqrstuvwxyz234567";

/// The length of a socket's file name.
pub const socket_name_len = @typeInfo(FileName(.sock)).array.len;

pub const max_name = 32;

const guard_name = "registry.lock";
/// How long to wait for someone else's claim or sweep. They take
/// milliseconds; only a process stopped in the middle of one takes longer.
const guard_timeout: Io.Duration = .fromSeconds(2);

const max_metadata = 64 * 1024;

pub const Kind = enum { play, run, browser };

/// What `<id>.json` says: only what doesn't change while the instance runs.
/// Fields may be added within a version; readers ignore unknown ones.
pub const Metadata = struct {
    version: u32 = 1,
    id: []const u8,
    name: ?[]const u8 = null,
    pid: u32,
    kind: Kind,
    detached: bool = false,
    /// `--frames N`.
    frame_limit: ?u64 = null,
    /// The protocol version its socket speaks.
    protocol: u32,
    /// temui's version.
    temui: []const u8,
    rom: []const u8,
    core: []const u8,
    system: ?[]const u8 = null,
    /// Unix time, in seconds.
    started: i64,
    socket: []const u8,
};

/// `[a-z0-9_-]`, at most `max_name` characters.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    for (name) |c| switch (c) {
        'a'...'z', '0'...'9', '_', '-' => {},
        else => return false,
    };
    return true;
}

// ---- An instance's own entry ---------------------------------------------

/// An instance's hold on its entry, from `claim` to `release`.
pub const Claim = struct {
    io: Io,
    /// The runtime directory; borrowed.
    dir: Io.Dir,
    id: Id,
    lock: Io.File,

    /// `<id><ext>`, the name of one of the entry's files.
    pub fn fileName(c: *const Claim, comptime ext: Ext) FileName(ext) {
        return nameOf(c.id, ext);
    }

    /// Writes the metadata, which lists the instance: call it once the
    /// socket listens. error.NameTaken when another instance took the name
    /// since `claim`.
    pub fn publish(c: *const Claim, gpa: Allocator, meta: Metadata) !void {
        std.debug.assert(std.mem.eql(u8, meta.id, &c.id));
        const json = try std.json.Stringify.valueAlloc(gpa, meta, .{ .whitespace = .indent_2 });
        defer gpa.free(json);
        const guard: Guard = try .acquire(c.io, c.dir, guard_timeout);
        defer guard.release();
        if (meta.name) |n| {
            var live = try sweep(gpa, c.io, c.dir);
            defer live.deinit(gpa);
            if (try nameTaken(gpa, c.io, c.dir, live.items, n)) return error.NameTaken;
        }
        try atomic.writeAtomic(c.io, c.dir, &c.fileName(.json), json, .{});
    }

    /// Removes the entry, its socket and frame file included.
    pub fn release(c: *Claim) void {
        removeEntry(c.io, c.dir, c.id, c.lock);
        c.* = undefined;
    }
};

/// Claims a new id, sweeping dead entries first. `name`, if any, must be
/// valid (`validName`) and not a live instance's (error.NameTaken).
pub fn claim(gpa: Allocator, io: Io, dir: Io.Dir, name: ?[]const u8) !Claim {
    if (name) |n| if (!validName(n)) return error.InvalidName;
    const guard: Guard = try .acquire(io, dir, guard_timeout);
    defer guard.release();
    var live = try sweep(gpa, io, dir);
    defer live.deinit(gpa);
    if (name) |n| if (try nameTaken(gpa, io, dir, live.items, n)) return error.NameTaken;
    // Metadata someone was killed while writing.
    _ = try atomic.sweepTemps(io, dir, Io.Timestamp.now(io, .real), atomic.default_temp_max_age);
    var attempts: u32 = 0;
    while (true) : (attempts += 1) {
        var bytes: Id = undefined;
        try io.randomSecure(&bytes);
        return claimId(io, dir, idFrom(bytes)) catch |err| switch (err) {
            // A live instance's: the dead ones are gone.
            error.PathAlreadyExists => if (attempts < 100) continue else return err,
            else => return err,
        };
    }
}

fn claimId(io: Io, dir: Io.Dir, id: Id) !Claim {
    const lock = try dir.createFile(io, &nameOf(id, .lock), .{
        .exclusive = true,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .permissions = private_file,
    });
    return .{ .io = io, .dir = dir, .id = id, .lock = lock };
}

fn idFrom(bytes: Id) Id {
    var id: Id = undefined;
    for (&id, bytes) |*c, b| c.* = alphabet[b % alphabet.len];
    return id;
}

/// Whether one of the `live` instances is listed under `name`. Under the
/// guard.
fn nameTaken(gpa: Allocator, io: Io, dir: Io.Dir, live: []const Id, name: []const u8) !bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (live) |id| {
        const e = try readEntry(arena.allocator(), io, dir, id) orelse continue;
        if (e.meta.name) |n| if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

// ---- Listing -------------------------------------------------------------

pub const Entry = struct {
    id: Id,
    meta: Metadata,
};

pub const List = struct {
    arena: std.heap.ArenaAllocator,
    /// Oldest first.
    entries: []const Entry,

    pub fn deinit(l: *List) void {
        l.arena.deinit();
        l.* = undefined;
    }
};

/// Sweeps dead entries and returns the live, listed ones.
pub fn list(gpa: Allocator, io: Io, dir: Io.Dir) !List {
    var ids = ids: {
        const guard: Guard = try .acquire(io, dir, guard_timeout);
        defer guard.release();
        break :ids try sweep(gpa, io, dir);
    };
    defer ids.deinit(gpa);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var entries: std.ArrayList(Entry) = .empty;
    for (ids.items) |id| {
        const e = try readEntry(arena.allocator(), io, dir, id) orelse continue;
        try entries.append(arena.allocator(), e);
    }
    std.mem.sortUnstable(Entry, entries.items, {}, struct {
        fn older(_: void, a: Entry, b: Entry) bool {
            if (a.meta.started != b.meta.started) return a.meta.started < b.meta.started;
            return std.mem.lessThan(u8, &a.id, &b.id);
        }
    }.older);
    return .{ .arena = arena, .entries = entries.items };
}

/// A live entry's metadata; null when it isn't listed (yet, or any more) or
/// can't be used (logged).
fn readEntry(arena: Allocator, io: Io, dir: Io.Dir, id: Id) !?Entry {
    const name = nameOf(id, .json);
    const bytes = dir.readFileAlloc(io, &name, arena, .limited(max_metadata)) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.OutOfMemory, error.Canceled => |e| return e,
        else => {
            log.warn("ignoring instance {s}: cannot read its metadata: {t}", .{ id, err });
            return null;
        },
    };
    const meta = std.json.parseFromSliceLeaky(Metadata, arena, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.warn("ignoring instance {s}: its metadata doesn't parse: {t}", .{ id, err });
            return null;
        },
    };
    if (!std.mem.eql(u8, meta.id, &id)) {
        log.warn("ignoring instance {s}: its metadata is another's", .{id});
        return null;
    }
    return .{ .id = id, .meta = meta };
}

pub const Resolved = union(enum) {
    one: *const Entry,
    none,
    /// The instances `ref` could mean; allocated.
    many: []const *const Entry,
};

/// The instance `ref` names: its id, else its name, else its pid, else the
/// start of its id. The first of these that matches any instance decides.
pub fn resolve(gpa: Allocator, entries: []const Entry, ref: []const u8) Allocator.Error!Resolved {
    if (ref.len == 0) return .none;
    var found: std.ArrayList(*const Entry) = .empty;
    defer found.deinit(gpa);
    for ([_]Match{ .id, .name, .pid, .prefix }) |how| {
        for (entries) |*e| if (how.matches(e, ref)) try found.append(gpa, e);
        switch (found.items.len) {
            0 => {},
            1 => return .{ .one = found.items[0] },
            else => return .{ .many = try found.toOwnedSlice(gpa) },
        }
    }
    return .none;
}

const Match = enum {
    id,
    name,
    pid,
    prefix,

    fn matches(m: Match, e: *const Entry, ref: []const u8) bool {
        return switch (m) {
            .id => std.mem.eql(u8, &e.id, ref),
            .name => if (e.meta.name) |n| std.mem.eql(u8, n, ref) else false,
            .pid => e.meta.pid == (std.fmt.parseInt(u32, ref, 10) catch return false),
            .prefix => std.mem.startsWith(u8, &e.id, ref),
        };
    }
};

// ---- Files ---------------------------------------------------------------

const Ext = enum {
    lock,
    sock,
    json,
    frame,
};

pub fn FileName(comptime ext: Ext) type {
    return [id_len + 1 + @tagName(ext).len]u8;
}

pub fn nameOf(id: Id, comptime ext: Ext) FileName(ext) {
    return id ++ ("." ++ @tagName(ext)).*;
}

pub const private_file: Io.File.Permissions = if (is_windows) .default_file else .fromMode(0o600);

/// Removes every entry whose lock is free, and returns the ids of the rest,
/// listed or not. Under the guard.
fn sweep(gpa: Allocator, io: Io, dir: Io.Dir) !std.ArrayList(Id) {
    var ids: std.ArrayList(Id) = .empty;
    errdefer ids.deinit(gpa);
    // First all names, then the deleting: a directory that changes while
    // it is read may skip some.
    var it = dir.iterate();
    while (try it.next(io)) |e| if (idOfLock(e.name)) |id| try ids.append(gpa, id);

    var i: usize = 0;
    while (i < ids.items.len) {
        const id = ids.items[i];
        const lock = dir.openFile(io, &nameOf(id, .lock), .{ .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
            error.WouldBlock => {
                i += 1;
                continue;
            },
            error.FileNotFound => {
                _ = ids.swapRemove(i);
                continue;
            },
            else => |e| return e,
        };
        _ = ids.swapRemove(i);
        removeEntry(io, dir, id, lock);
        log.info("instance {s} is gone; removed its entry", .{id});
    }
    return ids;
}

fn idOfLock(name: []const u8) ?Id {
    if (name.len != id_len + ".lock".len or !std.mem.endsWith(u8, name, ".lock")) return null;
    const id = name[0..id_len].*;
    for (id) |c| if (std.mem.findScalar(u8, alphabet, c) == null) return null;
    return id;
}

/// Removes an entry whose lock is held, and lets go of the lock. The lock
/// file stays while another file can't be deleted (logged), so that the next
/// sweep finds the entry again.
fn removeEntry(io: Io, dir: Io.Dir, id: Id, lock: Io.File) void {
    // The metadata first: what isn't there any more shouldn't be listed.
    const gone = deleteFile(io, dir, &nameOf(id, .json)) and
        deleteFile(io, dir, &nameOf(id, .sock)) and
        deleteFile(io, dir, &nameOf(id, .frame));
    // Windows can't delete an open file; elsewhere delete it still locked.
    if (is_windows) closeLock(io, lock);
    if (gone) _ = deleteFile(io, dir, &nameOf(id, .lock));
    if (!is_windows) closeLock(io, lock);
}

/// Whether the file is gone, deleted now or before.
fn deleteFile(io: Io, dir: Io.Dir, name: []const u8) bool {
    dir.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => {
            log.warn("cannot delete {s} from the runtime directory: {t}", .{ name, err });
            return false;
        },
    };
    return true;
}

/// Unlocks before closing: Windows may release a closed file's lock late.
fn closeLock(io: Io, file: Io.File) void {
    file.unlock(io);
    file.close(io);
}

/// The directory's lock, held for a claim, a publish or a sweep.
const Guard = struct {
    io: Io,
    file: Io.File,

    fn acquire(io: Io, dir: Io.Dir, timeout: Io.Duration) !Guard {
        const give_up = Io.Clock.awake.now(io).addDuration(timeout);
        const file = while (true) {
            break dir.createFile(io, guard_name, .{ .truncate = false, .permissions = private_file }) catch |err| switch (err) {
                // macOS: others are creating it at the same moment.
                error.FileNotFound => {
                    if (Io.Clock.awake.now(io).nanoseconds >= give_up.nanoseconds) return err;
                    try io.sleep(.fromMilliseconds(1), .awake);
                    continue;
                },
                else => return err,
            };
        };
        errdefer file.close(io);
        while (!try file.tryLock(io, .exclusive)) {
            if (Io.Clock.awake.now(io).nanoseconds >= give_up.nanoseconds) return error.RegistryBusy;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        return .{ .io = io, .file = file };
    }

    fn release(g: Guard) void {
        closeLock(g.io, g.file);
    }
};

// ---- Tests -------------------------------------------------------------

const testing = std.testing;
const logs = @import("../testing/logs.zig");
const tmp_mod = @import("../testing/tmp.zig");

fn testMeta(c: *const Claim, name: ?[]const u8) Metadata {
    return .{
        .id = &c.id,
        .name = name,
        .pid = temui_log.pid(),
        .kind = .run,
        .protocol = 1,
        .temui = "0.0.0",
        .rom = "/roms/a.sfc",
        .core = "snes9x",
        .started = 1000,
        .socket = "/r/x.sock",
    };
}

fn exists(dir: Io.Dir, name: []const u8) bool {
    dir.access(testing.io, name, .{}) catch return false;
    return true;
}

/// Leaves the entry as a killed process does: files in place, lock free.
fn abandon(c: *Claim) void {
    closeLock(testing.io, c.lock);
}

fn expectLive(dir: Io.Dir, want: usize) !void {
    var l = try list(testing.allocator, testing.io, dir);
    defer l.deinit();
    try testing.expectEqual(want, l.entries.len);
}

test "an entry is listed from publish to release" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var c = try claim(testing.allocator, testing.io, tmp.dir, "bot-1");
    var held = true;
    defer if (held) c.release();
    // Claimed, but not listening yet.
    try expectLive(tmp.dir, 0);
    try testing.expect(exists(tmp.dir, &c.fileName(.lock)));

    var meta = testMeta(&c, "bot-1");
    meta.frame_limit = 600;
    meta.system = "snes";
    try c.publish(testing.allocator, meta);
    {
        var l = try list(testing.allocator, testing.io, tmp.dir);
        defer l.deinit();
        try testing.expectEqual(1, l.entries.len);
        try testing.expectEqualStrings(&c.id, &l.entries[0].id);
        try testing.expectEqualDeep(meta, l.entries[0].meta);
    }

    for ([_][]const u8{ &c.fileName(.sock), &c.fileName(.frame) }) |n|
        try tmp.dir.writeFile(testing.io, .{ .sub_path = n, .data = "" });
    c.release();
    held = false;
    try expectLive(tmp.dir, 0);
    // Only the guard's file is left.
    try testing.expectEqual(1, try tmp_mod.countEntries(tmp.dir));
}

test "metadata on disk: null fields written, unknown ones ignored" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const gpa = testing.allocator;
    var c = try claim(gpa, testing.io, tmp.dir, null);
    defer c.release();
    try c.publish(gpa, testMeta(&c, null));
    const got = try tmp.dir.readFileAlloc(testing.io, &c.fileName(.json), gpa, .limited(max_metadata));
    defer gpa.free(got);
    try testing.expect(std.mem.find(u8, got, "\"frame_limit\": null") != null);
    try testing.expect(std.mem.find(u8, got, "\"kind\": \"run\"") != null);

    const newer = try std.mem.concat(gpa, u8, &.{ "{\"later\": [1],", got[1..] });
    defer gpa.free(newer);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = &c.fileName(.json), .data = newer });
    try expectLive(tmp.dir, 1);

    const lv = logs.quiet();
    defer logs.restore(lv);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = &c.fileName(.json), .data = "{" });
    try expectLive(tmp.dir, 0);
}

test "a sweep goes by the lock, not the pid" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const gpa = testing.allocator;
    var live = try claim(gpa, testing.io, tmp.dir, null);
    defer live.release();
    try live.publish(gpa, testMeta(&live, null));

    // Dead, though its metadata names a live process: this one.
    var dead = try claim(gpa, testing.io, tmp.dir, null);
    try dead.publish(gpa, testMeta(&dead, null));
    for ([_][]const u8{ &dead.fileName(.sock), &dead.fileName(.frame) }) |n|
        try tmp.dir.writeFile(testing.io, .{ .sub_path = n, .data = "" });
    // Dead before it was listed.
    var early = try claim(gpa, testing.io, tmp.dir, null);
    // Not an entry's.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.lock", .data = "" });
    try expectLive(tmp.dir, 2);
    abandon(&dead);
    abandon(&early);

    try expectLive(tmp.dir, 1);
    // The live entry's lock and metadata, the guard's file and the notes.
    try testing.expectEqual(4, try tmp_mod.countEntries(tmp.dir));
    try testing.expect(exists(tmp.dir, &live.fileName(.lock)));
}

test "an entry that can't be removed is found again" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var c = try claim(testing.allocator, testing.io, tmp.dir, null);
    const frame = c.fileName(.frame);
    // A directory can't be deleted as a file.
    try tmp.dir.createDir(testing.io, &frame, .default_dir);
    const lv = logs.quiet();
    defer logs.restore(lv);
    c.release();
    try expectLive(tmp.dir, 0);
    try testing.expect(exists(tmp.dir, &frame));
    try tmp.dir.deleteDir(testing.io, &frame);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = &frame, .data = "" });
    try expectLive(tmp.dir, 0);
    try testing.expectEqual(1, try tmp_mod.countEntries(tmp.dir));
}

test "a claim sweeps too, and ids differ" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dead = try claim(testing.allocator, testing.io, tmp.dir, null);
    const dead_lock = dead.fileName(.lock);
    abandon(&dead);

    var claims: [20]Claim = undefined;
    var n: usize = 0;
    defer for (claims[0..n]) |*c| c.release();
    while (n < claims.len) : (n += 1) claims[n] = try claim(testing.allocator, testing.io, tmp.dir, null);
    try testing.expect(!exists(tmp.dir, &dead_lock));
    for (claims, 0..) |a, i| {
        try testing.expect(idOfLock(&a.fileName(.lock)) != null);
        for (claims[0..i]) |b| try testing.expect(!std.mem.eql(u8, &a.id, &b.id));
    }
    // An id in use can't be claimed again.
    try testing.expectError(error.PathAlreadyExists, claimId(testing.io, tmp.dir, claims[0].id));
}

test "names: rules, and one live instance each" {
    for ([_][]const u8{ "a", "bot-1", "a_b", "0", &@as([max_name]u8, @splat('z')) }) |n| try testing.expect(validName(n));
    for ([_][]const u8{ "", "A", "a b", "a.b", "a/b", "é", &@as([max_name + 1]u8, @splat('z')) }) |n| try testing.expect(!validName(n));

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const gpa = testing.allocator;
    try testing.expectError(error.InvalidName, claim(gpa, testing.io, tmp.dir, "A"));
    // Two that start at once: the second to listen loses.
    var a = try claim(gpa, testing.io, tmp.dir, "bot");
    var b = try claim(gpa, testing.io, tmp.dir, "bot");
    defer b.release();
    try a.publish(gpa, testMeta(&a, "bot"));
    try testing.expectError(error.NameTaken, b.publish(gpa, testMeta(&b, "bot")));
    try testing.expectError(error.NameTaken, claim(gpa, testing.io, tmp.dir, "bot"));
    // Free again once its instance is gone.
    abandon(&a);
    try b.publish(gpa, testMeta(&b, "bot"));
}

test "a guard someone keeps is an error, not a hang" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const g: Guard = try .acquire(testing.io, tmp.dir, .zero);
    try testing.expectError(error.RegistryBusy, Guard.acquire(testing.io, tmp.dir, .fromMilliseconds(5)));
    g.release();
    const again: Guard = try .acquire(testing.io, tmp.dir, .zero);
    again.release();
}

test "claims at once from many threads" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const Worker = struct {
        fn run(path: []const u8, failed: *std.atomic.Value(bool)) void {
            churn(path) catch |err| {
                std.debug.print("a claim failed: {t}\n", .{err});
                failed.store(true, .release);
            };
        }
        /// Claims, lists and dies or leaves, as processes do.
        fn churn(path: []const u8) !void {
            // Its own handle: iterating moves a shared one's position.
            const dir = try Io.Dir.cwd().openDir(testing.io, path, .{ .iterate = true });
            defer dir.close(testing.io);
            for (0..10) |i| {
                var c = try claim(testing.allocator, testing.io, dir, null);
                errdefer c.release();
                try c.publish(testing.allocator, testMeta(&c, null));
                var l = try list(testing.allocator, testing.io, dir);
                defer l.deinit();
                for (l.entries) |e| {
                    if (std.mem.eql(u8, &e.id, &c.id)) break;
                } else return error.OwnEntryMissing;
                if (i % 2 == 0) c.release() else abandon(&c);
            }
        }
    };
    var buf: tmp_mod.PathBuf = undefined;
    const path = tmp_mod.tmpPath(&buf, &tmp, "");
    var failed: std.atomic.Value(bool) = .init(false);
    var threads: [4]std.Thread = undefined;
    var n: usize = 0;
    {
        defer for (threads[0..n]) |t| t.join();
        while (n < threads.len) : (n += 1) threads[n] = try .spawn(.{}, Worker.run, .{ path, &failed });
    }
    try testing.expect(!failed.load(.acquire));
    try expectLive(tmp.dir, 0);
    try testing.expectEqual(1, try tmp_mod.countEntries(tmp.dir));
}

fn testEntry(id: *const Id, name: ?[]const u8, pid: u32) Entry {
    return .{ .id = id.*, .meta = .{ .id = id, .name = name, .pid = pid, .kind = .run, .protocol = 1, .temui = "", .rom = "", .core = "", .started = 0, .socket = "" } };
}

test "resolve: id, name, pid, then prefix" {
    const entries = [_]Entry{
        testEntry("abcdef", null, 100),
        testEntry("abzzzz", "bot", 200),
        testEntry("23aaaa", "abcdeg", 300),
        testEntry("botbot", null, 23),
        testEntry("q77777", null, 300),
        testEntry("x88888", "200", 400),
    };
    const gpa = testing.allocator;
    const Case = struct { []const u8, ?usize };
    for ([_]Case{
        .{ "abcdef", 0 },
        .{ "abc", 0 },
        .{ "q", 4 },
        // A name wins over the start of an id, and so does a pid.
        .{ "bot", 1 },
        .{ "botb", 3 },
        .{ "23", 3 },
        .{ "23a", 2 },
        .{ "200", 5 },
        .{ "400", 5 },
        .{ "", null },
        .{ "zz", null },
        .{ "bo t", null },
        .{ "999", null },
        .{ "abcdefg", null },
    }) |c| {
        const got = try resolve(gpa, &entries, c[0]);
        if (c[1]) |i| try testing.expectEqual(&entries[i], got.one) else try testing.expectEqual(Resolved.none, got);
    }
    for ([_]struct { []const u8, [2]usize }{ .{ "ab", .{ 0, 1 } }, .{ "300", .{ 2, 4 } } }) |c| {
        const got = try resolve(gpa, &entries, c[0]);
        defer gpa.free(got.many);
        try testing.expectEqualSlices(*const Entry, &.{ &entries[c[1][0]], &entries[c[1][1]] }, got.many);
    }
}
