const std = @import("std");
const Io = std.Io;
const atomic = @import("../fs/atomic.zig");
const catalog = @import("catalog.zig");
const pin_mod = @import("pin.zig");
const Pin = pin_mod.Pin;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Temp = atomic.Temp;
pub const default_temp_max_age = atomic.default_temp_max_age;
const inUse = atomic.inUse;

comptime {
    std.debug.assert(catalog.max_core_name + "_libretro.dylib.zip".len <= atomic.max_name);
}

const max_pin_bytes = 64 * 1024;

pub const Status = enum {
    ok,
    modified,
    missing,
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

pub const Check = struct {
    status: Status,
    pin: ?std.json.Parsed(Pin),

    pub fn deinit(c: Check) void {
        if (c.pin) |p| p.deinit();
    }
};

pub const Store = struct {
    io: Io,
    dir: Io.Dir,
    path: []const u8,
    platform: catalog.Platform,

    pub fn libName(s: Store, buf: *catalog.LibNameBuf, core: []const u8) []const u8 {
        return catalog.libFileName(buf, core, s.platform);
    }

    pub fn pinName(buf: *PinNameBuf, core: []const u8) []const u8 {
        std.debug.assert(catalog.validCoreName(core));
        return std.mem.print(buf, "{s}.json", .{core}) catch unreachable;
    }

    pub fn pathOf(s: Store, gpa: std.mem.Allocator, name: []const u8) ![]u8 {
        return Io.Dir.path.join(gpa, &.{ s.path, name });
    }

    pub fn libPath(s: Store, gpa: std.mem.Allocator, core: []const u8) ![]u8 {
        var buf: catalog.LibNameBuf = undefined;
        return s.pathOf(gpa, s.libName(&buf, core));
    }

    pub fn createTemp(s: Store, final_name: []const u8) !Temp {
        return atomic.createTemp(s.io, s.dir, final_name);
    }

    pub fn writeAtomic(s: Store, name: []const u8, bytes: []const u8) !void {
        return atomic.writeAtomic(s.io, s.dir, name, bytes, .{});
    }

    pub fn writePin(s: Store, gpa: std.mem.Allocator, p: Pin) !void {
        const json = try pin_mod.stringify(gpa, p);
        defer gpa.free(json);
        var buf: PinNameBuf = undefined;
        try s.writeAtomic(pinName(&buf, p.core), json);
    }

    pub fn hashFile(s: Store, name: []const u8) ![32]u8 {
        const file = try s.dir.openFile(s.io, name, .{});
        defer file.close(s.io);
        var rbuf: [16 * 1024]u8 = undefined;
        var r = file.reader(s.io, &rbuf);
        var hbuf: [32 * 1024]u8 = undefined;
        var hashing: Io.Writer.Hashing(Sha256) = .init(&hbuf);
        _ = r.interface.streamRemaining(&hashing.writer) catch |err| switch (err) {
            error.ReadFailed => return r.err.?,
            error.WriteFailed => unreachable,
        };
        hashing.writer.flush() catch unreachable;
        return hashing.hasher.finalResult();
    }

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

    pub fn check(s: Store, gpa: std.mem.Allocator, core: []const u8) !Check {
        const p = s.readPin(gpa, core) catch |err| switch (err) {
            error.BrokenRecord => return .{ .status = .broken, .pin = null },
            else => return err,
        };
        errdefer p.deinit();
        var lbuf: catalog.LibNameBuf = undefined;
        const st: Status = if (s.hashFile(s.libName(&lbuf, core))) |h|
            (if (std.mem.eql(u8, &h, &p.value.hash())) .ok else .modified)
        else |err| switch (err) {
            error.FileNotFound => .missing,
            else => return err,
        };
        return .{ .status = st, .pin = p };
    }

    pub fn status(s: Store, gpa: std.mem.Allocator, core: []const u8) !Status {
        const c = try s.check(gpa, core);
        defer c.deinit();
        return c.status;
    }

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

    pub fn sweepTemps(s: Store, now: Io.Timestamp, max_age: Io.Duration) !u32 {
        return atomic.sweepTemps(s.io, s.dir, now, max_age);
    }
};

pub const PinNameBuf = [catalog.max_core_name + ".json".len]u8;

fn lessThan(_: void, a: []u8, b: []u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const testing = std.testing;

pub fn installForTest(s: Store, gpa: std.mem.Allocator, core: []const u8, lib: []const u8, version: ?[]const u8) !void {
    var lbuf: catalog.LibNameBuf = undefined;
    try s.writeAtomic(s.libName(&lbuf, core), lib);
    var h: [32]u8 = undefined;
    Sha256.hash(lib, &h, .{});
    const hex = pin_mod.hexHash(h);
    var p = pin_mod.testPin(&hex);
    p.core = core;
    if (version) |v| p.library_version = v;
    try s.writePin(gpa, p);
}

pub fn fileNamesForTest(s: Store, gpa: std.mem.Allocator) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer Store.freeList(gpa, out.items);
    defer out.deinit(gpa);
    var it = s.dir.iterate();
    while (try it.next(s.io)) |e| try out.append(gpa, try gpa.dupe(u8, e.name));
    std.mem.sort([]u8, out.items, {}, lessThan);
    return out.toOwnedSlice(gpa);
}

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
};

test "atomic write leaves only the final file" {
    const gpa = testing.allocator;
    var t = TestStore.init();
    defer t.deinit();
    try t.store.writeAtomic("a.json", "one");
    try t.store.writeAtomic("a.json", "two");
    const got = try t.tmp.dir.readFileAlloc(testing.io, "a.json", gpa, .limited(16));
    defer gpa.free(got);
    try testing.expectEqualStrings("two", got);
    const names = try fileNamesForTest(t.store, gpa);
    defer Store.freeList(gpa, names);
    try testing.expectEqual(@as(usize, 1), names.len);
}

test "discard deletes the temp file" {
    const gpa = testing.allocator;
    var t = TestStore.init();
    defer t.deinit();
    var tf = try t.store.createTemp("a.json");
    tf.discard();
    const names = try fileNamesForTest(t.store, gpa);
    defer Store.freeList(gpa, names);
    try testing.expectEqual(@as(usize, 0), names.len);
}

test "status of each kind" {
    const gpa = testing.allocator;
    var t = TestStore.init();
    defer t.deinit();
    try testing.expectError(error.NotInstalled, t.store.status(gpa, "snes9x"));

    try installForTest(t.store, gpa, "snes9x", "library", null);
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

    try installForTest(t.store, gpa, "gambatte", "gb", null);
    const json = try t.tmp.dir.readFileAlloc(testing.io, "gambatte.json", gpa, .limited(max_pin_bytes));
    defer gpa.free(json);
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "snes9x.json", .data = json });
    try testing.expectError(error.BrokenRecord, t.store.readPin(gpa, "snes9x"));
}

test "check reads the record before the library" {
    const gpa = testing.allocator;
    var t = TestStore.init();
    defer t.deinit();
    try t.tmp.dir.createDir(testing.io, "snes9x_libretro.so", .default_dir);
    try testing.expectError(error.NotInstalled, t.store.status(gpa, "snes9x"));
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "snes9x.json", .data = "{" });
    try testing.expectEqual(Status.broken, try t.store.status(gpa, "snes9x"));
}

test "readPin leaks nothing" {
    const gpa = testing.allocator;
    var t = TestStore.init();
    defer t.deinit();
    try installForTest(t.store, gpa, "snes9x", "library", null);
    const p = try t.store.readPin(gpa, "snes9x");
    p.deinit();
    const c = try t.store.check(gpa, "snes9x");
    c.deinit();
}

test "list ignores temp files and foreign names" {
    const gpa = testing.allocator;
    var t = TestStore.init();
    defer t.deinit();
    try installForTest(t.store, gpa, "snes9x", "a", null);
    try installForTest(t.store, gpa, "fceumm", "b", null);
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
    try installForTest(t.store, gpa, "snes9x", "a", null);
    try t.store.remove("snes9x");
    try testing.expectError(error.NotInstalled, t.store.status(gpa, "snes9x"));
    const names = try fileNamesForTest(t.store, gpa);
    defer Store.freeList(gpa, names);
    try testing.expectEqual(@as(usize, 0), names.len);

    try installForTest(t.store, gpa, "snes9x", "a", null);
    try t.tmp.dir.deleteFile(testing.io, "snes9x_libretro.so");
    try t.store.remove("snes9x");
    try testing.expectError(error.NotInstalled, t.store.remove("snes9x"));
}

test "sweepTemps deletes only old temp files" {
    const gpa = testing.allocator;
    var t = TestStore.init();
    defer t.deinit();
    try installForTest(t.store, gpa, "snes9x", "a", null);
    var old = try t.store.createTemp("snes9x_libretro.so");
    try old.close();
    var fresh = try t.store.createTemp("snes9x.json");
    try fresh.close();
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "" });

    const now = Io.Timestamp.now(testing.io, .real);
    const two_hours_ago = now.subDuration(.fromSeconds(2 * 60 * 60));
    for ([_][]const u8{ old.name(), "notes.txt", "snes9x_libretro.so" }) |n| {
        const f = try t.tmp.dir.openFile(testing.io, n, .{ .mode = .read_write });
        defer f.close(testing.io);
        try f.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = two_hours_ago } });
    }

    try testing.expectEqual(@as(u32, 1), try t.store.sweepTemps(now, default_temp_max_age));
    const names = try fileNamesForTest(t.store, gpa);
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
