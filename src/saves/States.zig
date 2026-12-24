//! A loaded game's save states (D11): the nine slots, the quick state, the
//! resume state and named states, under `states/<system>/<rom>/`.
//!
//! A save serializes the core on the loop and hands the file (header and
//! payload, `state_file.zig`) to the background `Writer`, which keeps the
//! file it replaces as `.bak`; its notice comes when the writer reports
//! (`onResult`). A load first waits for every pending write, so it never
//! reads a file being replaced, then checks the header and unserializes.
//! A refused load leaves the game untouched.
//!
//! A state can also be a file anywhere (`saveFile`, `loadPath`): what a
//! script names by path, and all a read-only run can save.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const host = @import("../libretro/host.zig");
const layout = @import("layout.zig");
const names = @import("names.zig");
const atomic = @import("../fs/atomic.zig");
const rom_hash_mod = @import("rom_hash.zig");
const state_file = @import("state_file.zig");
const Writer = @import("Writer.zig");

const log = std.log.scoped(.saves);

const States = @This();

/// The largest state file read: far above any real core's state.
const max_file = 256 << 20;

/// Room for a notice about one state.
pub const Notice = [names.max_bytes + 96]u8;

gpa: std.mem.Allocator,
io: Io,
/// All three borrowed: they must outlive this. No root: a read-only run,
/// which has states by path only.
root: ?*const layout.Root,
rom: *const layout.Rom,
writer: *Writer,
rom_hash: u64,
seq: u24 = 0,
/// Saves queued, until the writer reports them.
pending: std.ArrayList(Pending) = .empty,

const Pending = struct {
    seq: u24,
    /// The caller's (`save`).
    token: ?u64,
    kind: Kind,
    /// A named state's name, or a file's (cut if it is too long to be
    /// written); empty for the others.
    name_buf: [atomic.max_name]u8 = undefined,
    name_len: u8 = 0,
    slot: u8 = 0,

    fn init(target: layout.StateArg, token: ?u64) Pending {
        var p: Pending = .{ .seq = 0, .token = token, .kind = .file };
        const name = switch (target) {
            .path => |f| Io.Dir.path.basename(f),
            .which => |w| blk: {
                p.kind = switch (w) {
                    inline else => |_, tag| @field(Kind, @tagName(tag)),
                };
                if (w == .slot) p.slot = w.slot;
                break :blk if (w == .named) w.named else "";
            },
        };
        p.name_len = @intCast(@min(name.len, p.name_buf.len));
        @memcpy(p.name_buf[0..p.name_len], name[0..p.name_len]);
        return p;
    }

    /// What was saved; a file by its name alone.
    fn what(p: *const Pending) layout.StateArg {
        const name = p.name_buf[0..p.name_len];
        return switch (p.kind) {
            .slot => .{ .which = .{ .slot = p.slot } },
            .quick => .{ .which = .quick },
            .@"resume" => .{ .which = .@"resume" },
            .named => .{ .which = .{ .named = name } },
            .file => .{ .path = name },
        };
    }
};

const Kind = enum { slot, quick, @"resume", named, file };

pub fn init(gpa: std.mem.Allocator, io: Io, root: ?*const layout.Root, rom: *const layout.Rom, writer: *Writer) !States {
    // Temporaries a killed run left behind (the writer doesn't sweep).
    if (root) |r| {
        var db: layout.PathBuf = undefined;
        r.sweepExisting(rom.stateDir(&db, .{ .slot = 1 }));
        r.sweepExisting(rom.namedDir(&db));
    }
    return .{ .gpa = gpa, .io = io, .root = root, .rom = rom, .writer = writer, .rom_hash = try romHash(io) };
}

/// The loaded ROM's hash, as states record it: of its bytes as the host
/// loaded them, else of its file.
pub fn romHash(io: Io) !u64 {
    return if (host.romData()) |d| rom_hash_mod.ofBytes(d) else rom_hash_mod.ofFile(io, host.romPath());
}

pub fn deinit(s: *States) void {
    s.pending.deinit(s.gpa);
    s.* = undefined;
}

/// Whether the core can save states at all.
pub fn supported() bool {
    return host.serializeSize() != 0;
}

fn unixNow(io: Io) i64 {
    return Io.Clock.real.now(io).toSeconds();
}

// ---- Saving ------------------------------------------------------------

pub const SaveError = error{
    Unsupported,
    SerializeFailed,
    /// There is no directory to put the file in (`saveFile`).
    NoDirectory,
    OutOfMemory,
};

/// Serializes the core and queues the state's write, keeping the file it
/// replaces as `.bak`. `onResult` hands `token` back with the result.
pub fn save(s: *States, which: layout.Which, token: ?u64) SaveError!void {
    std.debug.assert(s.root != null);
    var db: layout.PathBuf = undefined;
    var nb: layout.PathBuf = undefined;
    return s.queue(.{ .which = which }, s.rom.stateDir(&db, which), layout.stateName(&nb, which), true, token);
}

/// `save` to the file `p` (absolute), and to nothing else: a file it
/// replaces isn't kept, and its directory must exist.
pub fn saveFile(s: *States, p: []const u8, token: ?u64) SaveError!void {
    const dir = Io.Dir.path.dirname(p) orelse return error.NoDirectory;
    // The writer would create it.
    var d = Io.Dir.cwd().openDir(s.io, dir, .{}) catch |err| {
        log.warn("save {s}: could not open its directory: {t}", .{ p, err });
        return error.NoDirectory;
    };
    d.close(s.io);
    return s.queue(.{ .path = p }, dir, Io.Dir.path.basename(p), false, token);
}

fn queue(s: *States, target: layout.StateArg, dir: []const u8, name: []const u8, keep_bak: bool, token: ?u64) SaveError!void {
    const size = host.serializeSize();
    if (size == 0) {
        log.info("save {f}: the core doesn't support save states", .{target});
        return error.Unsupported;
    }
    const si = host.systemInfo();
    const h: state_file.Header = .{
        .time = unixNow(s.io),
        .rom_hash = s.rom_hash,
        .payload_len = size,
        .core_name = si.name,
        .core_version = si.version,
    };
    const hlen = state_file.headerLen(h);
    const bytes = try s.gpa.alloc(u8, hlen + size);
    var owned = true;
    defer if (owned) s.gpa.free(bytes);
    host.serialize(bytes[hlen..]) catch {
        log.warn("save {f}: retro_serialize failed", .{target});
        return error.SerializeFailed;
    };
    var hw: Io.Writer = .fixed(bytes[0..hlen]);
    state_file.encodeHeader(&hw, h) catch unreachable;

    try s.pending.ensureUnusedCapacity(s.gpa, 1);
    var p: Pending = .init(target, token);
    p.seq = s.seq +% 1;
    owned = false;
    try s.writer.submit(.{ .kind = .state, .seq = p.seq }, dir, name, bytes, keep_bak);
    s.seq = p.seq;
    s.pending.appendAssumeCapacity(p);
    log.info("save {f}: queued {s}/{s} ({d} bytes)", .{ target, dir, name, bytes.len });
}

/// A finished save.
pub const Saved = struct {
    /// `save`'s.
    token: ?u64,
    /// Null for the resume state's success, which says nothing.
    notice: ?[]const u8,
};

/// Takes in a writer result, if it is a state's. The notice is in `out`.
pub fn onResult(s: *States, r: *const Writer.Result, out: *Notice) ?Saved {
    if (r.tag.kind != .state) return null;
    const i = for (s.pending.items, 0..) |p, i| {
        if (p.seq == r.tag.seq) break i;
    } else return null;
    const p = s.pending.orderedRemove(i);
    const l: Label = .{ .t = p.what() };
    var w: Io.Writer = .fixed(out);
    if (r.err) |err| {
        w.print("Couldn't save {f} ({t})", .{ l, err }) catch {};
    } else switch (p.kind) {
        .@"resume" => return .{ .token = p.token, .notice = null },
        .quick => w.writeAll("Quick saved") catch {},
        else => w.print("Saved {f}", .{l}) catch {},
    }
    return .{ .token = p.token, .notice = w.buffered() };
}

/// The notice for a failed `save`.
pub fn saveFailedText(out: *Notice, target: layout.StateArg, err: SaveError) []const u8 {
    if (err == error.Unsupported) return "Can't save: this core doesn't support save states";
    var w: Io.Writer = .fixed(out);
    w.print("Can't save {f}: {s}", .{ Label{ .t = target }, saveFailedReason(err) }) catch {};
    return w.buffered();
}

/// Why a save failed, for a message that names the state itself.
pub fn saveFailedReason(err: SaveError) []const u8 {
    return switch (err) {
        error.Unsupported => "this core doesn't support save states",
        error.SerializeFailed => "the core couldn't save its state",
        error.NoDirectory => "its directory can't be opened",
        error.OutOfMemory => "out of memory",
    };
}

// ---- Loading -----------------------------------------------------------

pub const LoadError = error{
    /// No such file.
    Empty,
    Unsupported,
    BadHeader,
    Truncated,
    OtherRom,
    OtherCore,
    /// `retro_unserialize` refused it.
    UnserializeFailed,
    /// Logged with the cause.
    ReadFailed,
    OutOfMemory,
};

/// A state that was loaded into the core. Its payload stays for
/// `reapply` until `deinit`.
pub const Loaded = struct {
    gpa: std.mem.Allocator,
    buf: []u8,
    payload: []const u8,
    /// Saved by another version of the core (loaded anyway, with a warning).
    version_differs: bool,

    /// Loads the same state again (after a frame was run to show it).
    pub fn reapply(l: *const Loaded) error{UnserializeFailed}!void {
        try host.unserialize(l.payload);
    }

    pub fn deinit(l: *Loaded) void {
        l.gpa.free(l.buf);
        l.* = undefined;
    }
};

/// Waits for pending writes, reads `which`, checks it against the loaded
/// game and unserializes it. Every refusal leaves the core as it was.
pub fn load(s: *States, which: layout.Which) LoadError!Loaded {
    var lb: [names.max_bytes + 16]u8 = undefined;
    const label = std.mem.print(&lb, "{f}", .{which}) catch unreachable;
    if (!supported()) return refuseUnsupported(label);
    s.writer.drain();
    var db: layout.PathBuf = undefined;
    var nb: layout.PathBuf = undefined;
    var pb: layout.PathBuf = undefined;
    const p = layout.join(&pb, s.rom.stateDir(&db, which), layout.stateName(&nb, which));
    return loadFile(s.gpa, s.io, s.root.?.dir, p, s.rom_hash, label);
}

/// `load` for the state file `p` (absolute).
pub fn loadPath(s: *States, p: []const u8) LoadError!Loaded {
    s.writer.drain();
    return loadFile(s.gpa, s.io, .cwd(), p, s.rom_hash, "file");
}

/// Reads the state file `p` (relative to `dir`, or absolute), checks it
/// against the loaded game (`rom_hash`, and the core) and unserializes it.
/// Every refusal leaves the core as it was. `label` names it in the log.
pub fn loadFile(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, p: []const u8, rom_hash: u64, label: []const u8) LoadError!Loaded {
    if (!supported()) return refuseUnsupported(label);
    const buf = dir.readFileAlloc(io, p, gpa, .limited(max_file)) catch |err| switch (err) {
        error.FileNotFound => {
            log.info("load {s}: no {s}", .{ label, p });
            return error.Empty;
        },
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => {
            log.warn("load {s}: {s} is over {d} bytes: refused", .{ label, p, max_file });
            return error.BadHeader;
        },
        else => {
            log.warn("load {s}: could not read {s}: {t}", .{ label, p, err });
            return error.ReadFailed;
        },
    };
    errdefer gpa.free(buf);
    const d = state_file.decodeHeader(buf) catch |err| return refuse(label, p, err);
    state_file.checkLength(d, buf.len) catch |err| return refuse(label, p, err);
    const si = host.systemInfo();
    const c = state_file.check(d.header, .{ .rom_hash = rom_hash, .core_name = si.name, .core_version = si.version });
    switch (c) {
        .ok => {},
        .core_version_differs => log.warn("load {s}: {s} was saved by {s} {s}; this is {s}: loading anyway", .{
            label, p, d.header.core_name, d.header.core_version, si.version,
        }),
        .other_rom => return refuse(label, p, error.OtherRom),
        .other_core => {
            log.warn("load {s}: {s} was saved by {s}, not {s}", .{ label, p, d.header.core_name, si.name });
            return error.OtherCore;
        },
    }
    const payload = buf[d.header_len..];
    host.unserialize(payload) catch {
        log.warn("load {s}: the core couldn't load {s} ({d} bytes)", .{ label, p, payload.len });
        return error.UnserializeFailed;
    };
    log.info("load {s}: loaded {s} ({d} bytes)", .{ label, p, buf.len });
    return .{ .gpa = gpa, .buf = buf, .payload = payload, .version_differs = c == .core_version_differs };
}

fn refuseUnsupported(label: []const u8) LoadError {
    log.info("load {s}: the core doesn't support save states", .{label});
    return error.Unsupported;
}

fn refuse(label: []const u8, p: []const u8, err: LoadError) LoadError {
    log.warn("load {s}: {s} refused: {t}", .{ label, p, err });
    return err;
}

/// The notice for a loaded state.
pub fn loadedText(out: *Notice, target: layout.StateArg, l: *const Loaded) []const u8 {
    var w: Io.Writer = .fixed(out);
    const label: Label = .{ .t = target };
    switch (target) {
        .which => |which| switch (which) {
            .quick => w.writeAll("Quick loaded") catch {},
            .@"resume" => w.writeAll("Resumed") catch {},
            else => w.print("Loaded {f}", .{label}) catch {},
        },
        .path => w.print("Loaded {f}", .{label}) catch {},
    }
    if (l.version_differs) w.writeAll(" (saved by another version of the core)") catch {};
    return w.buffered();
}

/// The notice for a failed `load`.
pub fn loadFailedText(out: *Notice, target: layout.StateArg, err: LoadError) []const u8 {
    var w: Io.Writer = .fixed(out);
    const l: Label = .{ .t = target };
    switch (err) {
        error.Empty => if (target == .which) {
            switch (target.which) {
                .slot => w.print("{f} is empty", .{l}) catch {},
                .quick => w.writeAll("no quick save") catch {},
                .@"resume" => w.writeAll("no resume state") catch {},
                .named => w.print("no state named {f}", .{l}) catch {},
            }
            return w.buffered();
        },
        error.Unsupported => return "Can't load: this core doesn't support save states",
        else => {},
    }
    w.print("Can't load {f}: {s}", .{ l, loadFailedReason(err) }) catch {};
    return w.buffered();
}

/// Why a load failed, for a message that names the state itself.
pub fn loadFailedReason(err: LoadError) []const u8 {
    return switch (err) {
        error.Empty => "there is no such file",
        error.Unsupported => "this core doesn't support save states",
        error.BadHeader => "not a temui save state",
        error.Truncated => "the file is cut short",
        error.OtherRom => "from a different ROM",
        error.OtherCore => "from a different core",
        error.UnserializeFailed => "the core couldn't load it",
        error.ReadFailed => "couldn't read the file (see the log)",
        error.OutOfMemory => "out of memory",
    };
}

/// A state as notices name it: `slot 3`, `the quick save`, `the resume
/// state`, `'boss'`, and a file by its name.
const Label = struct {
    t: layout.StateArg,

    pub fn format(l: Label, out: *Io.Writer) Io.Writer.Error!void {
        switch (l.t) {
            .path => |p| try out.writeAll(Io.Dir.path.basename(p)),
            .which => |w| switch (w) {
                .quick => try out.writeAll("the quick save"),
                .@"resume" => try out.writeAll("the resume state"),
                else => try w.format(out),
            },
        }
    }
};

// ---- Listing -----------------------------------------------------------

/// What the slot menu shows for one slot.
pub const Slot = union(enum) {
    empty,
    /// Unix seconds, from the header.
    saved: i64,
    /// There is a file, but its header can't be read.
    unreadable,
};

/// The nine slots, after the pending writes (so a slot just saved shows).
pub fn slotTimes(s: *States) [9]Slot {
    s.writer.drain();
    var out: [9]Slot = @splat(.empty);
    var db: layout.PathBuf = undefined;
    var dir = (s.root.?.openExisting(s.rom.stateDir(&db, .{ .slot = 1 })) catch |err| {
        log.warn("could not open {s}: {t}", .{ s.rom.stateDir(&db, .{ .slot = 1 }), err });
        return out;
    }) orelse return out;
    defer dir.close(s.io);
    for (&out, 1..) |*o, n| {
        var nb: layout.PathBuf = undefined;
        o.* = readTime(s.io, dir, layout.stateName(&nb, .{ .slot = @intCast(n) }));
    }
    return out;
}

/// The save time in `name`'s header.
fn readTime(io: Io, dir: Io.Dir, name: []const u8) Slot {
    const f = dir.openFile(io, name, .{}) catch |err| return switch (err) {
        error.FileNotFound => .empty,
        else => .unreadable,
    };
    defer f.close(io);
    // Enough for any version-1 header, with room for later fields.
    var buf: [4096]u8 = undefined;
    const n = f.readPositionalAll(io, &buf, 0) catch return .unreadable;
    const d = state_file.decodeHeader(buf[0..n]) catch return .unreadable;
    return .{ .saved = d.header.time };
}

pub const Named = struct {
    /// Owned.
    name: []u8,
    /// Null when the header can't be read.
    time: ?i64,
};

/// This ROM's named states, newest first (unreadable ones last, then by
/// name), after the pending writes. Free with `freeNamed`.
pub fn listNamed(s: *States, gpa: std.mem.Allocator) error{OutOfMemory}![]Named {
    s.writer.drain();
    var list: std.ArrayList(Named) = .empty;
    errdefer {
        for (list.items) |n| gpa.free(n.name);
        list.deinit(gpa);
    }
    var db: layout.PathBuf = undefined;
    const sub = s.rom.namedDir(&db);
    var dir = (s.root.?.openExisting(sub) catch |err| {
        log.warn("could not open {s}: {t}", .{ sub, err });
        return list.toOwnedSlice(gpa);
    }) orelse return list.toOwnedSlice(gpa);
    defer dir.close(s.io);
    var it = dir.iterate();
    while (true) {
        const e = (it.next(s.io) catch |err| {
            log.warn("could not list {s}: {t}", .{ sub, err });
            break;
        }) orelse break;
        if (e.kind != .file) continue;
        if (!std.mem.endsWith(u8, e.name, layout.state_ext)) continue;
        const name = e.name[0 .. e.name.len - layout.state_ext.len];
        if (names.validate(name) != null) continue;
        const t: ?i64 = switch (readTime(s.io, dir, e.name)) {
            .saved => |x| x,
            else => null,
        };
        try list.ensureUnusedCapacity(gpa, 1);
        list.appendAssumeCapacity(.{ .name = try gpa.dupe(u8, name), .time = t });
    }
    std.mem.sort(Named, list.items, {}, newerFirst);
    return list.toOwnedSlice(gpa);
}

fn newerFirst(_: void, a: Named, b: Named) bool {
    const ta = a.time orelse std.math.minInt(i64);
    const tb = b.time orelse std.math.minInt(i64);
    if (ta != tb) return ta > tb;
    return std.mem.lessThan(u8, a.name, b.name);
}

pub fn freeNamed(gpa: std.mem.Allocator, list: []Named) void {
    for (list) |n| gpa.free(n.name);
    gpa.free(list);
}

/// Whether a save under `name` would replace a file, after the pending
/// writes. The filesystem decides: on a case-insensitive one "Boss" finds
/// "boss". An error other than "not found" counts as existing (logged), so
/// the explorer asks rather than overwriting without a word.
pub fn namedExists(s: *States, name: []const u8) bool {
    s.writer.drain();
    var db: layout.PathBuf = undefined;
    const sub = s.rom.namedDir(&db);
    var nb: layout.PathBuf = undefined;
    const file = layout.stateName(&nb, .{ .named = name });
    var dir = (s.root.?.openExisting(sub) catch |err| {
        log.warn("could not open {s}: {t}", .{ sub, err });
        return true;
    }) orelse return false;
    defer dir.close(s.io);
    _ = dir.statFile(s.io, file, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => {
            log.warn("could not check {s}/{s}: {t}", .{ sub, file, err });
            return true;
        },
    };
    return true;
}

/// Deletes a named state by renaming it to `<name>.state.bak` (replacing
/// an older one), so one delete can be undone by hand, as one overwrite
/// can. `error.Empty` when there is none.
pub fn deleteNamed(s: *States, name: []const u8) !void {
    s.writer.drain();
    var db: layout.PathBuf = undefined;
    const sub = s.rom.namedDir(&db);
    var dir = (try s.root.?.openExisting(sub)) orelse return error.Empty;
    defer dir.close(s.io);
    var nb: layout.PathBuf = undefined;
    const file = layout.stateName(&nb, .{ .named = name });
    var bb: [layout.max_path + 4]u8 = undefined;
    const bak = std.mem.print(&bb, "{s}.bak", .{file}) catch unreachable;
    dir.rename(file, dir, bak, s.io) catch |err| switch (err) {
        error.FileNotFound => return error.Empty,
        else => {
            log.warn("delete '{s}': could not rename {s}/{s}: {t}", .{ name, sub, file, err });
            return err;
        },
    };
    log.info("delete '{s}': {s}/{s} is now {s}", .{ name, sub, file, bak });
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;

/// Test-only: a state file of the loaded core's current state. The core's
/// name and version are its own unless given. Caller frees.
pub fn stateBytesForTest(fields: struct { rom_hash: u64, core_name: ?[]const u8 = null, core_version: ?[]const u8 = null, time: i64 = 1 }) ![]u8 {
    const payload = try testing.allocator.alloc(u8, host.serializeSize());
    defer testing.allocator.free(payload);
    try host.serialize(payload);
    const si = host.systemInfo();
    return state_file.encodeAlloc(testing.allocator, .{
        .time = fields.time,
        .rom_hash = fields.rom_hash,
        .payload_len = payload.len,
        .core_name = fields.core_name orelse si.name,
        .core_version = fields.core_version orelse si.version,
    }, payload);
}
const logs = @import("../testing/logs.zig");
const lr = @import("libretro");
const env = @import("../libretro/env.zig");
const testcore = @import("testcore_spec");

const Fixture = struct {
    tmp: testing.TmpDir,
    root: layout.Root,
    rom: layout.Rom,
    w: Writer,
    s: States,
    notice: Notice = undefined,

    /// Loads the test core first.
    fn init(f: *Fixture, options: []const env.Override) !void {
        try host.loadTestCore(options);
        errdefer host.unload();
        f.tmp = testing.tmpDir(.{});
        f.root = .{ .io = testing.io, .dir = f.tmp.dir };
        f.rom = try .init("/r/Game.sfc", .other);
        f.w = .init(testing.allocator, testing.io, f.tmp.dir);
        try f.w.start();
        f.s = try .init(testing.allocator, testing.io, &f.root, &f.rom, &f.w);
    }

    fn deinit(f: *Fixture) void {
        f.w.deinit();
        f.s.deinit();
        f.tmp.cleanup();
        host.unload();
    }

    /// Waits for the writes; returns the last notice.
    fn settle(f: *Fixture) ?[]const u8 {
        f.w.drain();
        var last: ?[]const u8 = null;
        while (f.w.poll()) |r| {
            if (f.s.onResult(&r, &f.notice)) |done| last = done.notice orelse last;
        }
        return last;
    }

    fn run(_: *Fixture, n: usize) !void {
        for (0..n) |_| try host.runFrame();
    }

    fn writeState(f: *Fixture, which: layout.Which, bytes: []const u8) !void {
        var db: layout.PathBuf = undefined;
        var nb: layout.PathBuf = undefined;
        const dir = f.rom.stateDir(&db, which);
        try f.tmp.dir.createDirPath(testing.io, dir);
        var pb: layout.PathBuf = undefined;
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = layout.join(&pb, dir, layout.stateName(&nb, which)), .data = bytes });
    }

    /// A state for the loaded game, with these fields changed.
    fn stateBytes(f: *Fixture, change: struct { rom_hash: ?u64 = null, core_name: ?[]const u8 = null, core_version: ?[]const u8 = null, time: i64 = 1 }) ![]u8 {
        return stateBytesForTest(.{
            .rom_hash = change.rom_hash orelse f.s.rom_hash,
            .core_name = change.core_name,
            .core_version = change.core_version,
            .time = change.time,
        });
    }
};

fn counter() u32 {
    return testcore.sramFrames(host.memory(lr.RETRO_MEMORY_SAVE_RAM).?);
}

test "save and load in every slot, quick, resume and named" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const all = [_]layout.Which{ .{ .slot = 1 }, .{ .slot = 2 }, .{ .slot = 3 }, .{ .slot = 4 }, .{ .slot = 5 }, .{ .slot = 6 }, .{ .slot = 7 }, .{ .slot = 8 }, .{ .slot = 9 }, .quick, .@"resume", .{ .named = "boss fight" } };
    var at: [all.len]u32 = undefined;
    for (all, &at) |which, *a| {
        try f.run(3);
        a.* = counter();
        try f.s.save(which, null);
    }
    _ = f.settle();
    try f.run(5);
    for (all, at) |which, a| {
        var l = try f.s.load(which);
        defer l.deinit();
        try testing.expectEqual(a, counter());
        try testing.expect(!l.version_differs);
    }
    try testing.expectEqual(@as(usize, 0), f.s.pending.items.len);
}

test "the notices for saves and loads" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    try f.s.save(.{ .slot = 3 }, null);
    try testing.expectEqualStrings("Saved slot 3", f.settle().?);
    try f.s.save(.quick, null);
    try testing.expectEqualStrings("Quick saved", f.settle().?);
    try f.s.save(.{ .named = "boss" }, null);
    try testing.expectEqualStrings("Saved 'boss'", f.settle().?);
    try f.s.save(.@"resume", null);
    try testing.expectEqual(@as(?[]const u8, null), f.settle());

    var buf: Notice = undefined;
    var l = try f.s.load(.quick);
    try testing.expectEqualStrings("Quick loaded", loadedText(&buf, .{ .which = .quick }, &l));
    try testing.expectEqualStrings("Resumed", loadedText(&buf, .{ .which = .@"resume" }, &l));
    try testing.expectEqualStrings("Loaded slot 3", loadedText(&buf, .{ .which = .{ .slot = 3 } }, &l));
    l.version_differs = true;
    try testing.expectEqualStrings("Loaded 'boss' (saved by another version of the core)", loadedText(&buf, .{ .which = .{ .named = "boss" } }, &l));
    l.deinit();

    try testing.expectEqualStrings("slot 4 is empty", loadFailedText(&buf, .{ .which = .{ .slot = 4 } }, error.Empty));
    try testing.expectEqualStrings("no quick save", loadFailedText(&buf, .{ .which = .quick }, error.Empty));
    try testing.expectEqualStrings("Can't load the quick save: from a different ROM", loadFailedText(&buf, .{ .which = .quick }, error.OtherRom));
    try testing.expectEqualStrings("Can't load slot 2: not a temui save state", loadFailedText(&buf, .{ .which = .{ .slot = 2 } }, error.BadHeader));
    try testing.expectEqualStrings("Can't save: this core doesn't support save states", saveFailedText(&buf, .{ .which = .quick }, error.Unsupported));
}

test "a failed write's notice names the state" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const lv = logs.quiet();
    defer logs.restore(lv);
    // A file where the states directory goes.
    try f.tmp.dir.createDirPath(testing.io, "states/other");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "states/other/Game", .data = "" });
    try f.s.save(.{ .slot = 1 }, null);
    try testing.expectStringStartsWith(f.settle().?, "Couldn't save slot 1 (");
}

test "an overwrite keeps the old state as .bak" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    try f.run(1);
    try f.s.save(.{ .slot = 1 }, null);
    const first = counter();
    try f.run(4);
    try f.s.save(.{ .slot = 1 }, null);
    _ = f.settle();
    try f.tmp.dir.rename("states/other/Game/slot1.state.bak", f.tmp.dir, "states/other/Game/slot2.state", testing.io);
    var l = try f.s.load(.{ .slot = 2 });
    l.deinit();
    try testing.expectEqual(first, counter());
}

test "refused loads leave the game untouched" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const lv = logs.quiet();
    defer logs.restore(lv);
    try f.run(2);
    const good = try f.stateBytes(.{});
    defer testing.allocator.free(good);
    const other_rom = try f.stateBytes(.{ .rom_hash = f.s.rom_hash +% 1 });
    defer testing.allocator.free(other_rom);
    const other_core = try f.stateBytes(.{ .core_name = "bsnes" });
    defer testing.allocator.free(other_core);
    try f.run(3);
    const now = counter();

    const cases = [_]struct { []const u8, LoadError }{
        .{ "not a state at all", error.BadHeader },
        .{ good[0 .. good.len - 1], error.Truncated },
        .{ good[0..10], error.Truncated },
        .{ other_rom, error.OtherRom },
        .{ other_core, error.OtherCore },
    };
    for (cases) |c| {
        try f.writeState(.{ .slot = 5 }, c[0]);
        try testing.expectError(c[1], f.s.load(.{ .slot = 5 }));
        try testing.expectEqual(now, counter());
    }
    try testing.expectError(error.Empty, f.s.load(.{ .slot = 6 }));
    // A payload the core refuses (the right header, a wrong-size payload).
    var short = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(short);
    const d = try state_file.decodeHeader(short);
    // The payload length, after magic, version, header length, time, hash.
    std.mem.writeInt(u64, short[32..40], 4, .little);
    try f.writeState(.{ .slot = 7 }, short[0 .. d.header_len + 4]);
    try testing.expectError(error.UnserializeFailed, f.s.load(.{ .slot = 7 }));
}

test "a state from another core version loads, flagged" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const lv = logs.quiet();
    defer logs.restore(lv);
    try f.run(2);
    const at = counter();
    const bytes = try f.stateBytes(.{ .core_version = "0.9" });
    defer testing.allocator.free(bytes);
    try f.writeState(.quick, bytes);
    try f.run(2);
    var l = try f.s.load(.quick);
    defer l.deinit();
    try testing.expect(l.version_differs);
    try testing.expectEqual(at, counter());
}

test "a core without save states says so" {
    var f: Fixture = undefined;
    try f.init(&.{.{ .key = testcore.serialize_key, .value = "off" }});
    defer f.deinit();
    try testing.expect(!supported());
    try testing.expectError(error.Unsupported, f.s.save(.quick, null));
    try testing.expectError(error.Unsupported, f.s.load(.quick));
    try testing.expectEqual(@as(?[]const u8, null), f.settle());
}

test "slot times come from the headers" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    var times = f.s.slotTimes();
    for (times) |t| try testing.expectEqual(Slot.empty, t);
    const bytes = try f.stateBytes(.{ .time = 1_765_375_320 });
    defer testing.allocator.free(bytes);
    try f.writeState(.{ .slot = 2 }, bytes);
    try f.writeState(.{ .slot = 9 }, "garbage");
    try f.s.save(.{ .slot = 4 }, null);
    // No settle: slotTimes waits for the write itself.
    times = f.s.slotTimes();
    try testing.expectEqual(Slot{ .saved = 1_765_375_320 }, times[1]);
    try testing.expect(times[3] == .saved);
    try testing.expectEqual(Slot.unreadable, times[8]);
    try testing.expectEqual(Slot.empty, times[0]);
}

test "named states list newest first; delete keeps a .bak" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    for ([_]struct { []const u8, i64 }{ .{ "old", 100 }, .{ "new", 300 }, .{ "mid", 200 }, .{ "also mid", 200 } }) |c| {
        const bytes = try f.stateBytes(.{ .time = c[1] });
        defer testing.allocator.free(bytes);
        try f.writeState(.{ .named = c[0] }, bytes);
    }
    try f.writeState(.{ .named = "broken" }, "x");
    // Not listed: a .bak, a temporary file, another extension.
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "states/other/Game/named/old.state.bak", .data = "" });
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "states/other/Game/named/.old.state.tmp", .data = "" });
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "states/other/Game/named/notes.txt", .data = "" });

    const list = try f.s.listNamed(testing.allocator);
    defer freeNamed(testing.allocator, list);
    const want = [_][]const u8{ "new", "also mid", "mid", "old", "broken" };
    try testing.expectEqual(want.len, list.len);
    for (want, list) |w, n| try testing.expectEqualStrings(w, n.name);
    try testing.expectEqual(@as(?i64, null), list[4].time);

    try f.s.deleteNamed("mid");
    try testing.expectError(error.Empty, f.s.deleteNamed("mid"));
    _ = try f.tmp.dir.statFile(testing.io, "states/other/Game/named/mid.state.bak", .{});
    const after = try f.s.listNamed(testing.allocator);
    defer freeNamed(testing.allocator, after);
    try testing.expectEqual(@as(usize, 4), after.len);
}

test "listing with no states yet is empty" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const list = try f.s.listNamed(testing.allocator);
    defer freeNamed(testing.allocator, list);
    try testing.expectEqual(@as(usize, 0), list.len);
    try testing.expectError(error.Empty, f.s.deleteNamed("x"));
}

test "namedExists asks the filesystem, so its case rules decide" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    try testing.expect(!f.s.namedExists("boss")); // no named directory yet
    const bytes = try f.stateBytes(.{});
    defer testing.allocator.free(bytes);
    try f.writeState(.{ .named = "boss" }, bytes);
    try testing.expect(f.s.namedExists("boss"));
    try testing.expect(!f.s.namedExists("other"));
    // "BOSS" is the same file exactly when the filesystem folds case.
    const folds = if (f.tmp.dir.statFile(testing.io, "states/other/Game/named/BOSS.state", .{})) |_| true else |_| false;
    try testing.expectEqual(folds, f.s.namedExists("BOSS"));
}

test "namedExists: a name that can't be checked counts as existing" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const lv = logs.quiet();
    defer logs.restore(lv);
    try f.tmp.dir.createDirPath(testing.io, "states/other/Game");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "states/other/Game/named", .data = "" });
    try testing.expect(f.s.namedExists("boss"));

    if (builtin.os.tag == .windows) return;
    try f.tmp.dir.deleteFile(testing.io, "states/other/Game/named");
    try f.tmp.dir.createDirPath(testing.io, "states/other/Game/named");
    try f.tmp.dir.symLink(testing.io, "loop.state", "states/other/Game/named/loop.state", .{});
    try testing.expect(f.s.namedExists("loop"));
}

test "a load waits for the writes queued before it" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    for (0..4) |_| {
        const slow = try testing.allocator.alloc(u8, 8 << 20);
        @memset(slow, 'z');
        try f.w.submit(.{ .kind = .sram }, "slow", "a", slow, false);
    }
    const at = counter();
    try f.s.save(.quick, null);
    try f.run(1);
    var l = try f.s.load(.quick);
    defer l.deinit();
    try testing.expectEqual(at, counter());
}
