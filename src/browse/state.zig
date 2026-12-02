//! The browser's state file, `browser-state.json` in the per-user state
//! directory (`paths.stateDir`). It holds one thing: the directory a ROM was
//! last launched from, in logical form. It is disposable: a file that can't
//! be used is logged and ignored, and the next save replaces it.
//!
//! `temui play` and `temui run` never touch it.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const atomic_file = @import("../atomic_file.zig");
const text = @import("../play/text.zig");

const log = std.log.scoped(.browse);

pub const file_name = "browser-state.json";
pub const version = 1;

/// Anything bigger is not ours.
const max_bytes = 64 * 1024;

const Record = struct {
    version: u32,
    dir: []const u8,
};

/// Whether `p` can be stored: valid UTF-8, or WTF-8 on Windows (where paths
/// may hold unpaired surrogates).
pub fn storable(p: []const u8, os: std.Target.Os.Tag) bool {
    return if (os == .windows) std.unicode.wtf8ValidateSlice(p) else std.unicode.utf8ValidateSlice(p);
}

/// The saved directory, allocated with `gpa`, or null when there is none:
/// no file, or one that can't be read, doesn't parse, has an unknown
/// version or a path that isn't storable (each logged).
pub fn load(io: Io, gpa: std.mem.Allocator, dir: Io.Dir) ?[]u8 {
    const bytes = dir.readFileAlloc(io, file_name, gpa, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => {
            log.warn("ignoring {s}: cannot read it: {t}", .{ file_name, err });
            return null;
        },
    };
    defer gpa.free(bytes);
    const parsed = std.json.parseFromSlice(Record, gpa, bytes, .{ .ignore_unknown_fields = true }) catch |err| {
        log.warn("ignoring {s}: it doesn't parse: {t}", .{ file_name, err });
        return null;
    };
    defer parsed.deinit();
    if (parsed.value.version != version) {
        log.warn("ignoring {s}: unknown version {d}", .{ file_name, parsed.value.version });
        return null;
    }
    const d = parsed.value.dir;
    if (d.len == 0 or !storable(d, builtin.os.tag)) {
        log.warn("ignoring {s}: its directory is not a usable path", .{file_name});
        return null;
    }
    return gpa.dupe(u8, d) catch {
        log.warn("ignoring {s}: out of memory", .{file_name});
        return null;
    };
}

/// Saves `path` as the last launch directory. A path that isn't storable
/// is logged and not saved, so the previous file stays. I/O errors are
/// returned for the caller to log; they never stop a launch.
pub fn save(io: Io, gpa: std.mem.Allocator, dir: Io.Dir, path: []const u8) !void {
    if (!storable(path, builtin.os.tag)) {
        log.warn("not saving the launch directory {f}: it isn't valid {s}", .{ text.escaped(path), if (builtin.os.tag == .windows) "WTF-8" else "UTF-8" });
        return;
    }
    const json = try std.json.Stringify.valueAlloc(gpa, Record{ .version = version, .dir = path }, .{ .whitespace = .indent_2 });
    defer gpa.free(json);
    try atomic_file.writeAtomic(io, dir, file_name, json);
    log.info("saved the launch directory {f}", .{text.escaped(path)});
}

/// Removes temporary files older than an hour, left by a killed run. `dir`
/// must be opened with `.iterate = true`.
pub fn sweep(io: Io, dir: Io.Dir, now: Io.Timestamp) !u32 {
    return atomic_file.sweepTemps(io, dir, now, atomic_file.default_temp_max_age);
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;

/// These tests feed broken input on purpose, and their warnings are expected.
fn quiet() std.log.Level {
    const prev = testing.log_level;
    testing.log_level = .err;
    return prev;
}

fn expectLoaded(dir: Io.Dir, want: ?[]const u8) !void {
    const got = load(testing.io, testing.allocator, dir);
    defer if (got) |g| testing.allocator.free(g);
    if (want) |w| {
        try testing.expectEqualStrings(w, got orelse return error.TestExpectedEqual);
    } else {
        try testing.expectEqual(null, got);
    }
}

fn writeState(dir: Io.Dir, data: []const u8) !void {
    try dir.writeFile(testing.io, .{ .sub_path = file_name, .data = data });
}

test "round trip" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try save(testing.io, testing.allocator, tmp.dir, "/roms/snes/Super Game (USA) 日本");
    try expectLoaded(tmp.dir, "/roms/snes/Super Game (USA) 日本");
    try save(testing.io, testing.allocator, tmp.dir, "/roms/gb");
    try expectLoaded(tmp.dir, "/roms/gb");
    // Only the state file: no temp files left.
    var it = tmp.dir.iterate();
    var n: usize = 0;
    while (try it.next(testing.io)) |_| n += 1;
    try testing.expectEqual(@as(usize, 1), n);
}

test "a missing file loads nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try expectLoaded(tmp.dir, null);
}

test "garbage loads nothing" {
    const prev = quiet();
    defer testing.log_level = prev;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeState(tmp.dir, "not json {");
    try expectLoaded(tmp.dir, null);
    try writeState(tmp.dir, "");
    try expectLoaded(tmp.dir, null);
    try writeState(tmp.dir, "{\"version\":1}");
    try expectLoaded(tmp.dir, null);
    try writeState(tmp.dir, "{\"version\":1,\"dir\":\"\"}");
    try expectLoaded(tmp.dir, null);
}

test "an unknown version loads nothing" {
    const prev = quiet();
    defer testing.log_level = prev;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeState(tmp.dir, "{\"version\":2,\"dir\":\"/roms\"}");
    try expectLoaded(tmp.dir, null);
    try writeState(tmp.dir, "{\"version\":true,\"dir\":\"/roms\"}");
    try expectLoaded(tmp.dir, null);
}

test "a non-string dir loads nothing" {
    const prev = quiet();
    defer testing.log_level = prev;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeState(tmp.dir, "{\"version\":1,\"dir\":42}");
    try expectLoaded(tmp.dir, null);
    try writeState(tmp.dir, "{\"version\":1,\"dir\":null}");
    try expectLoaded(tmp.dir, null);
    // std.json reads an array of bytes as a string; a non-storable one is refused.
    try writeState(tmp.dir, "{\"version\":1,\"dir\":[47,255]}");
    try expectLoaded(tmp.dir, null);
}

test "unknown fields are ignored" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeState(tmp.dir, "{\"version\":1,\"dir\":\"/roms\",\"later\":true}");
    try expectLoaded(tmp.dir, "/roms");
}

test "a path that isn't valid UTF-8 is not saved, and the old file stays" {
    const prev = quiet();
    defer testing.log_level = prev;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try save(testing.io, testing.allocator, tmp.dir, "/roms");
    try save(testing.io, testing.allocator, tmp.dir, "/roms/\xff\xfe");
    try expectLoaded(tmp.dir, "/roms");
}

test "storable" {
    try testing.expect(storable("/roms/日本", .linux));
    try testing.expect(!storable("/roms/\xff", .linux));
    // An unpaired surrogate (WTF-8) is a valid Windows path, not valid UTF-8.
    try testing.expect(storable("C:\\a\xed\xa0\x80", .windows));
    try testing.expect(!storable("/a\xed\xa0\x80", .macos));
    try testing.expect(!storable("C:\\\xff", .windows));
}

test "sweep removes stale temp files and keeps fresh ones" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var old = try atomic_file.createTemp(testing.io, tmp.dir, file_name);
    try old.close();
    var fresh = try atomic_file.createTemp(testing.io, tmp.dir, file_name);
    try fresh.close();
    const now = Io.Timestamp.now(testing.io, .real);
    {
        const f = try tmp.dir.openFile(testing.io, old.name(), .{ .mode = .read_write });
        defer f.close(testing.io);
        try f.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = now.subDuration(.fromSeconds(2 * 60 * 60)) } });
    }
    try testing.expectEqual(@as(u32, 1), try sweep(testing.io, tmp.dir, now));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, old.name(), .{}));
    _ = try tmp.dir.statFile(testing.io, fresh.name(), .{});
}
