//! What temui remembers between runs, in `state.json` in the per-user state
//! directory (`dirs.stateDir`, D11): the directory a ROM was last launched
//! from in the browser, the last ROM played (by the browser or `play`) with
//! its core, and the audio level and mute. Config (`config.lua`) is the
//! user's; this file is temui's.
//!
//! It is disposable: a file that can't be read, doesn't parse or has an
//! unknown version is logged and ignored, and a field that isn't usable is
//! dropped alone (logged); the next save replaces the file. Writes go
//! through a temporary file and a rename.
//!
//! `browser-state.json`, its predecessor, is still read for the directory
//! when `state.json` has none, and is never written (it stays, so an older
//! temui keeps its directory).
//!
//! `temui run` never touches it.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const atomic = @import("fs/atomic.zig");
const dirs = @import("fs/dirs.zig");
const text = @import("term/text.zig");
const path = @import("fs/path.zig");

const log = std.log.scoped(.state);
const os = builtin.os.tag;

pub const file_name = "state.json";
/// The browser's file before `state.json` (08); read for `dir` only.
pub const legacy_file_name = "browser-state.json";
pub const version = 1;

/// Anything bigger is not ours.
const max_bytes = 64 * 1024;

/// How long an audio change waits before it is written: changes in a burst
/// (a held key) are written once.
pub const audio_delay_ns: i96 = std.time.ns_per_s;

pub const LastRom = struct {
    /// Absolute.
    path: []const u8,
    /// The library it was played with. Absolute.
    core: []const u8,
};

pub const Audio = struct {
    volume_pct: u8 = 100,
    muted: bool = false,
};

/// The file's contents. Strings are owned by the `Store` (or the loader's
/// allocator).
pub const State = struct {
    /// The browser's last launch directory. Absolute.
    dir: ?[]const u8 = null,
    last_rom: ?LastRom = null,
    audio: ?Audio = null,
};

/// The state in memory, and the directory it is saved to. One per process,
/// used from the main loop only.
pub const Store = struct {
    io: Io,
    gpa: Allocator,
    /// Null when there is no usable state directory: nothing is saved.
    dir: ?Io.Dir,
    state: State = .{},
    /// When the unsaved audio change is written, if there is one.
    save_at: ?i96 = null,

    /// Opens (creating) the state directory, sweeps stale temporary files
    /// and loads the state. Never fails: without a directory nothing is
    /// remembered (logged).
    pub fn open(gpa: Allocator, io: Io, env: *const std.process.Environ.Map) Store {
        return .openIn(gpa, io, openDir(gpa, io, env));
    }

    /// As `open`, in `dir` (opened with `.iterate`; null: none), which the
    /// store then owns.
    pub fn openIn(gpa: Allocator, io: Io, dir: ?Io.Dir) Store {
        if (dir) |d| {
            if (atomic.sweepTemps(io, d, Io.Clock.real.now(io), atomic.default_temp_max_age)) |n| {
                if (n > 0) log.info("removed {d} stale temporary file(s) from the state directory", .{n});
            } else |err| log.warn("sweeping the state directory: {t}", .{err});
        }
        return .init(gpa, io, dir);
    }

    /// Loads from `dir` (if any), which the store then owns.
    pub fn init(gpa: Allocator, io: Io, dir: ?Io.Dir) Store {
        return .{ .io = io, .gpa = gpa, .dir = dir, .state = if (dir) |d| load(io, gpa, d) else .{} };
    }

    /// Frees the state and closes the directory. Doesn't save: call `flush`
    /// first.
    pub fn deinit(s: *Store) void {
        freeState(s.gpa, s.state);
        if (s.dir) |*d| d.close(s.io);
        s.* = undefined;
    }

    /// The level to start a game at for `audio.volume`: a number is that
    /// level, unmuted; `"last"` (null) is the remembered level, else full
    /// volume.
    pub fn startAudio(s: *const Store, configured: ?u8) Audio {
        if (configured) |pct| return .{ .volume_pct = pct };
        return s.state.audio orelse .{};
    }

    /// A ROM was launched: remembers it, and the browser's directory if
    /// `dir` is given, and saves now. A path that isn't absolute or can't go
    /// in JSON is logged and not remembered; the rest still is.
    pub fn launched(s: *Store, dir: ?[]const u8, rom: []const u8, core: []const u8) void {
        if (dir) |d| {
            if (usable("the launch directory", d)) replace(s.gpa, &s.state.dir, d);
        }
        if (usable("the ROM", rom) and usable("the core", core)) {
            const p = s.gpa.dupe(u8, rom) catch return log.warn("not remembering the last ROM: out of memory", .{});
            const c = s.gpa.dupe(u8, core) catch {
                s.gpa.free(p);
                return log.warn("not remembering the last ROM: out of memory", .{});
            };
            if (s.state.last_rom) |old| freeLastRom(s.gpa, old);
            s.state.last_rom = .{ .path = p, .core = c };
        }
        s.save();
    }

    /// The audio level changed at `now`: saved `audio_delay_ns` after the
    /// first unsaved change, or by `flush`.
    pub fn setAudio(s: *Store, a: Audio, now: i96) void {
        if (s.state.audio) |old| if (std.meta.eql(old, a)) return;
        s.state.audio = a;
        if (s.save_at == null) s.save_at = now + audio_delay_ns;
    }

    /// When the loop must wake for `tick`, if at all.
    pub fn deadline(s: *const Store) ?i96 {
        return s.save_at;
    }

    /// Saves a pending audio change once it is due.
    pub fn tick(s: *Store, now: i96) void {
        const at = s.save_at orelse return;
        if (now >= at) s.save();
    }

    /// Saves a pending audio change now (on exit).
    pub fn flush(s: *Store) void {
        if (s.save_at != null) s.save();
    }

    fn save(s: *Store) void {
        s.save_at = null;
        const d = s.dir orelse return;
        write(s.io, s.gpa, d, s.state) catch |err| log.warn("cannot save {s}: {t}", .{ file_name, err });
    }
};

/// Whether `p` can be remembered: absolute, and storable in JSON.
fn usable(what: []const u8, p: []const u8) bool {
    const why = pathProblem(p) orelse return true;
    log.warn("not remembering {s} {f}: {s}", .{ what, text.escaped(p), why });
    return false;
}

/// Why `p` can't go in the state file, or null if it can.
fn pathProblem(p: []const u8) ?[]const u8 {
    if (!path.isAbsolute(p, os)) return "it isn't absolute";
    if (!path.storable(p, os)) return if (os == .windows) "it isn't valid WTF-8" else "it isn't valid UTF-8";
    return null;
}

fn replace(gpa: Allocator, field: *?[]const u8, value: []const u8) void {
    const new = gpa.dupe(u8, value) catch return log.warn("not remembering {f}: out of memory", .{text.escaped(value)});
    if (field.*) |old| gpa.free(old);
    field.* = new;
}

fn freeLastRom(gpa: Allocator, r: LastRom) void {
    gpa.free(r.path);
    gpa.free(r.core);
}

pub fn freeState(gpa: Allocator, st: State) void {
    if (st.dir) |d| gpa.free(d);
    if (st.last_rom) |r| freeLastRom(gpa, r);
}

/// The per-user state directory, created if needed and opened for
/// iteration, or null (logged) when there is none.
fn openDir(gpa: Allocator, io: Io, env: *const std.process.Environ.Map) ?Io.Dir {
    const p = dirs.stateDir(gpa, os, dirs.envFromProcess(env)) catch |err| {
        log.warn("no state directory: {t}; nothing will be remembered", .{err});
        return null;
    };
    defer gpa.free(p);
    Io.Dir.cwd().createDirPath(io, p) catch |err| {
        log.warn("cannot create the state directory {f}: {t}", .{ text.escaped(p), err });
        return null;
    };
    return Io.Dir.cwd().openDir(io, p, .{ .iterate = true }) catch |err| {
        log.warn("cannot open the state directory {f}: {t}", .{ text.escaped(p), err });
        return null;
    };
}

// ---- The file ------------------------------------------------------------

/// The state in `dir`, strings allocated with `gpa` (free with `freeState`).
/// Whatever can't be used is logged and left out. Without a directory in
/// `state.json`, the one in `browser-state.json`, if usable.
pub fn load(io: Io, gpa: Allocator, dir: Io.Dir) State {
    var st = loadFile(io, gpa, dir, file_name, .state);
    if (st.dir == null) {
        const legacy = loadFile(io, gpa, dir, legacy_file_name, .legacy);
        st.dir = legacy.dir;
        if (st.dir) |d| log.info("the launch directory {f} is from {s}", .{ text.escaped(d), legacy_file_name });
    }
    return st;
}

fn loadFile(io: Io, gpa: Allocator, dir: Io.Dir, name: []const u8, kind: enum { state, legacy }) State {
    const bytes = dir.readFileAlloc(io, name, gpa, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => {
            log.warn("ignoring {s}: cannot read it: {t}", .{ name, err });
            return .{};
        },
    };
    defer gpa.free(bytes);
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, bytes, .{}) catch |err| {
        log.warn("ignoring {s}: it doesn't parse: {t}", .{ name, err });
        return .{};
    };
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => {
            log.warn("ignoring {s}: it isn't an object", .{name});
            return .{};
        },
    };
    const v = obj.get("version") orelse .null;
    if (v != .integer or v.integer != version) {
        log.warn("ignoring {s}: unknown version", .{name});
        return .{};
    }
    var st: State = .{};
    st.dir = pathField(gpa, name, obj, "dir") catch null;
    if (kind == .legacy) return st;
    if (obj.get("last_rom")) |lr| st.last_rom = lastRomField(gpa, name, lr);
    if (obj.get("audio")) |a| st.audio = audioField(name, a);
    return st;
}

/// The absolute, storable path at `key`, allocated; null when absent.
/// error.Unusable (logged) when present but not usable.
fn pathField(gpa: Allocator, file: []const u8, obj: std.json.ObjectMap, key: []const u8) error{Unusable}!?[]u8 {
    const v = obj.get(key) orelse return null;
    const s = switch (v) {
        .string => |s| s,
        else => {
            warnUnusable(file, key, "not a string");
            return error.Unusable;
        },
    };
    const why = pathProblem(s) orelse return gpa.dupe(u8, s) catch {
        warnUnusable(file, key, "out of memory");
        return error.Unusable;
    };
    warnUnusable(file, key, why);
    return error.Unusable;
}

fn warnUnusable(file: []const u8, key: []const u8, why: []const u8) void {
    log.warn("{s}: ignoring {s}: {s}", .{ file, key, why });
}

fn lastRomField(gpa: Allocator, file: []const u8, v: std.json.Value) ?LastRom {
    const obj = switch (v) {
        .object => |o| o,
        else => {
            warnUnusable(file, "last_rom", "not an object");
            return null;
        },
    };
    const p = (pathField(gpa, file, obj, "path") catch return null) orelse {
        warnUnusable(file, "last_rom", "no path");
        return null;
    };
    const c = (pathField(gpa, file, obj, "core") catch null) orelse {
        gpa.free(p);
        warnUnusable(file, "last_rom", "no usable core");
        return null;
    };
    return .{ .path = p, .core = c };
}

fn audioField(file: []const u8, v: std.json.Value) ?Audio {
    const obj = switch (v) {
        .object => |o| o,
        else => {
            warnUnusable(file, "audio", "not an object");
            return null;
        },
    };
    const pct = obj.get("volume_pct") orelse .null;
    const muted = obj.get("muted") orelse .null;
    if (pct != .integer or pct.integer < 0 or pct.integer > 100 or muted != .bool) {
        warnUnusable(file, "audio", "expected volume_pct 0-100 and muted true or false");
        return null;
    }
    return .{ .volume_pct = @intCast(pct.integer), .muted = muted.bool };
}

const Record = struct {
    version: u32 = version,
    dir: ?[]const u8,
    last_rom: ?LastRom,
    audio: ?Audio,
};

/// Writes `st` to `dir` atomically.
pub fn write(io: Io, gpa: Allocator, dir: Io.Dir, st: State) !void {
    const json = try std.json.Stringify.valueAlloc(gpa, Record{ .dir = st.dir, .last_rom = st.last_rom, .audio = st.audio }, .{
        .whitespace = .indent_2,
        .emit_null_optional_fields = false,
    });
    defer gpa.free(json);
    try atomic.writeAtomic(io, dir, file_name, json, .{});
    log.debug("saved {s}", .{file_name});
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;
const logs = @import("testing/logs.zig");
const tmp_mod = @import("testing/tmp.zig");

/// A handle of its own on `tmp`'s directory, for a `Store` to own.
fn ownDir(tmp: *const testing.TmpDir) !Io.Dir {
    return tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
}

fn writeFile(dir: Io.Dir, name: []const u8, data: []const u8) !void {
    try dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
}

fn loadTest(dir: Io.Dir) State {
    return load(testing.io, testing.allocator, dir);
}

fn expectStr(want: ?[]const u8, got: ?[]const u8) !void {
    if (want) |w| return testing.expectEqualStrings(w, got orelse return error.TestExpectedEqual);
    try testing.expectEqual(null, got);
}

const abs = if (os == .windows) "C:\\roms" else "/roms";
const abs_rom = if (os == .windows) "C:\\roms\\Super Game (USA) 日本.sfc" else "/roms/Super Game (USA) 日本.sfc";
const abs_core = if (os == .windows) "C:\\cores\\snes9x.dll" else "/cores/snes9x.so";

/// `s` as a JSON string literal.
inline fn js(comptime s: []const u8) []const u8 {
    return comptime blk: {
        var out: []const u8 = "\"";
        for (s) |c| out = out ++ if (c == '\\') "\\\\" else &[_]u8{c};
        break :blk out ++ "\"";
    };
}

test "round trip, one file, no temporaries left" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var s: Store = .init(testing.allocator, testing.io, try ownDir(&tmp));
    defer s.deinit();
    s.launched(abs, abs_rom, abs_core);
    s.setAudio(.{ .volume_pct = 60, .muted = true }, 0);
    s.flush();
    const st = loadTest(tmp.dir);
    defer freeState(testing.allocator, st);
    try expectStr(abs, st.dir);
    try expectStr(abs_rom, st.last_rom.?.path);
    try expectStr(abs_core, st.last_rom.?.core);
    try testing.expectEqual(Audio{ .volume_pct = 60, .muted = true }, st.audio.?);
    try testing.expectEqual(@as(usize, 1), try tmp_mod.countEntries(tmp.dir));
}

test "play's launch keeps the browser's directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .init(testing.allocator, testing.io, try ownDir(&tmp));
    defer s.deinit();
    s.launched(abs, abs_rom, abs_core);
    s.launched(null, abs_core, abs_core);
    const st = loadTest(tmp.dir);
    defer freeState(testing.allocator, st);
    try expectStr(abs, st.dir);
    try expectStr(abs_core, st.last_rom.?.path);
}

test "a missing file loads nothing; garbage loads nothing" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "", "not json {", "[]", "{}", "{\"version\":2,\"dir\":" ++ js(abs) ++ "}", "{\"version\":true}" }) |data| {
        if (data.len > 0) try writeFile(tmp.dir, file_name, data);
        const st = loadTest(tmp.dir);
        try testing.expectEqual(State{}, st);
    }
}

test "an unusable field is dropped alone" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_][]const u8{
        "{\"version\":1,\"dir\":42,\"audio\":{\"volume_pct\":40,\"muted\":false}}",
        "{\"version\":1,\"dir\":\"relative/roms\",\"audio\":{\"volume_pct\":40,\"muted\":false},\"later\":true}",
        "{\"version\":1,\"dir\":[47,255],\"last_rom\":{\"path\":\"x\",\"core\":" ++ js(abs_core) ++ "},\"audio\":{\"volume_pct\":40,\"muted\":false}}",
        "{\"version\":1,\"last_rom\":{\"path\":" ++ js(abs_rom) ++ "},\"audio\":{\"volume_pct\":40,\"muted\":false}}",
    };
    for (cases) |data| {
        try writeFile(tmp.dir, file_name, data);
        const st = loadTest(tmp.dir);
        defer freeState(testing.allocator, st);
        try testing.expectEqual(null, st.dir);
        try testing.expectEqual(null, st.last_rom);
        try testing.expectEqual(Audio{ .volume_pct = 40 }, st.audio.?);
    }
    for ([_][]const u8{ "{\"volume_pct\":101,\"muted\":false}", "{\"volume_pct\":50}", "{\"volume_pct\":-1,\"muted\":true}", "7" }) |a| {
        var buf: [256]u8 = undefined;
        try writeFile(tmp.dir, file_name, try std.fmt.bufPrint(&buf, "{{\"version\":1,\"dir\":{s},\"audio\":{s}}}", .{ js(abs), a }));
        const st = loadTest(tmp.dir);
        defer freeState(testing.allocator, st);
        try expectStr(abs, st.dir);
        try testing.expectEqual(null, st.audio);
    }
}

test "browser-state.json gives the directory when state.json has none, and isn't written" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, legacy_file_name, "{\"version\":1,\"dir\":" ++ js(abs) ++ "}");
    var s: Store = .init(testing.allocator, testing.io, try ownDir(&tmp));
    defer s.deinit();
    try expectStr(abs, s.state.dir);
    s.setAudio(.{ .volume_pct = 20 }, 0);
    s.flush();
    // The new file carries the directory on; the old one is untouched.
    const st = loadTest(tmp.dir);
    defer freeState(testing.allocator, st);
    try expectStr(abs, st.dir);
    const old = try tmp.dir.readFileAlloc(testing.io, legacy_file_name, testing.allocator, .limited(1024));
    defer testing.allocator.free(old);
    try testing.expectEqualStrings("{\"version\":1,\"dir\":" ++ js(abs) ++ "}", old);
    // state.json's own directory wins.
    try writeFile(tmp.dir, file_name, "{\"version\":1,\"dir\":" ++ js(abs ++ "2") ++ "}");
    const st2 = loadTest(tmp.dir);
    defer freeState(testing.allocator, st2);
    try expectStr(abs ++ "2", st2.dir);
}

test "a path that isn't absolute or valid UTF-8 isn't remembered; the rest is" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .init(testing.allocator, testing.io, try ownDir(&tmp));
    defer s.deinit();
    s.launched(abs, abs_rom, abs_core);
    const bad = if (os == .windows) "C:\\roms\\\xff" else "/roms/\xff\xfe";
    s.launched(bad, "relative.sfc", abs_core);
    const st = loadTest(tmp.dir);
    defer freeState(testing.allocator, st);
    try expectStr(abs, st.dir);
    try expectStr(abs_rom, st.last_rom.?.path);
}

test "audio: saved once, a second after the first unsaved change; nothing when unchanged" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .init(testing.allocator, testing.io, try ownDir(&tmp));
    defer s.deinit();
    const ms = std.time.ns_per_ms;
    s.setAudio(.{ .volume_pct = 80 }, 0);
    try testing.expectEqual(@as(?i96, audio_delay_ns), s.deadline());
    s.setAudio(.{ .volume_pct = 60 }, 500 * ms);
    try testing.expectEqual(@as(?i96, audio_delay_ns), s.deadline());
    s.tick(999 * ms);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, file_name, .{}));
    s.tick(1000 * ms);
    try testing.expectEqual(null, s.deadline());
    {
        const st = loadTest(tmp.dir);
        try testing.expectEqual(Audio{ .volume_pct = 60 }, st.audio.?);
    }
    // The same level again: nothing to save.
    s.setAudio(.{ .volume_pct = 60 }, 2000 * ms);
    try testing.expectEqual(null, s.deadline());
    // A change, then exit before it is due: `flush` saves it.
    s.setAudio(.{ .volume_pct = 60, .muted = true }, 3000 * ms);
    s.flush();
    try testing.expectEqual(null, s.deadline());
    const st = loadTest(tmp.dir);
    try testing.expectEqual(Audio{ .volume_pct = 60, .muted = true }, st.audio.?);
}

test "startAudio: a number unmuted; last is the saved level, else full volume" {
    var s: Store = .init(testing.allocator, testing.io, null);
    try testing.expectEqual(Audio{ .volume_pct = 100 }, s.startAudio(null));
    s.setAudio(.{ .volume_pct = 40, .muted = true }, 0);
    try testing.expectEqual(Audio{ .volume_pct = 40, .muted = true }, s.startAudio(null));
    try testing.expectEqual(Audio{ .volume_pct = 70 }, s.startAudio(70));
    // No directory: nothing is written, and nothing fails.
    s.flush();
    s.deinit();
}

test "openIn sweeps stale temp files of state.json, then loads" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeFile(tmp.dir, file_name, "{\"version\":1,\"dir\":" ++ js(abs) ++ "}");
    var old = try atomic.createTemp(testing.io, tmp.dir, file_name);
    try old.close();
    {
        const f = try tmp.dir.openFile(testing.io, old.name(), .{ .mode = .read_write });
        defer f.close(testing.io);
        const two_hours_ago = Io.Timestamp.now(testing.io, .real).subDuration(.fromSeconds(2 * 60 * 60));
        try f.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = two_hours_ago } });
    }
    var s: Store = .openIn(testing.allocator, testing.io, try ownDir(&tmp));
    defer s.deinit();
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, old.name(), .{}));
    try expectStr(abs, s.state.dir);
}
