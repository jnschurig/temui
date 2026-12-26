const std = @import("std");
const host = @import("../libretro/host.zig");
const text = @import("../term/text.zig");
const time = @import("../time.zig");
const Engine = @import("Engine.zig");
const atomic = @import("../fs/atomic.zig");
const layout = @import("../saves/layout.zig");
const Sram = @import("../saves/Sram.zig");
const Writer = @import("../saves/Writer.zig");
const States = @import("../saves/States.zig");
const AutoSave = @import("../saves/AutoSave.zig");
const Guard = @import("../saves/Guard.zig");

const GameSaves = @This();

const log = std.log.scoped(.play);
const ns_per_s = std.time.ns_per_s;

const look_period_attached = 2 * ns_per_s;
const look_period_detached = 10 * ns_per_s;
const last_write_patience: std.Io.Duration = .fromSeconds(10);

gpa: std.mem.Allocator,
io: std.Io,
notice: *Notice,
saving: ?Saving = null,
slot_times: [9]States.Slot = @splat(.empty),
results: std.ArrayList(Result) = .empty,
exports: std.ArrayList(Export) = .empty,

pub const Config = struct {
    dir: ?[]const u8,
    system: layout.System,
    autosave_interval: u32 = 10,
    load_resume: bool = true,
    write_resume: bool = true,
    read_only: bool = false,
};

pub const Token = u64;

pub const Result = struct {
    token: Token,
    err: ?anyerror,
};

pub const SaveError = States.SaveError || error{
    NoSaveDir,
    SavingOff,
};
pub const LoadError = States.LoadError || error{ NoSaveDir, SavingOff };

pub const ListError = error{ OutOfMemory, NoSaveDir, SavingOff };

pub const ExportError = error{ OutOfMemory, NoSram, Exists, IsDirectory, NoDirectory };

pub fn exportFailedReason(err: ExportError) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.NoSram => no_sram_text,
        error.Exists => "it exists already",
        error.IsDirectory => "it is a directory",
        error.NoDirectory => "its directory can't be opened",
    };
}

pub const ImportError = error{ OutOfMemory, NoSram, NoFile, EmptyFile, TooBig, ReadFailed };

pub fn importFailedReason(err: ImportError) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.NoSram => no_sram_text,
        error.NoFile => "there is no such file",
        error.EmptyFile => "the file is empty",
        error.TooBig => std.fmt.comptimePrint("over {d} MiB: not an SRAM file", .{Sram.max_file >> 20}),
        error.ReadFailed => "couldn't read the file (see the log)",
    };
}

const no_sram_text = "this game has no SRAM";

pub const Imported = struct { file_size: usize, sram_size: usize };

const Export = struct {
    token: ?Token,
    own: bool,
    name: text.Message(atomic.max_name) = .{},
};

pub const StartState = struct {
    path: []const u8,
    arg: layout.StateArg,
};

pub const Notice = struct {
    msg: text.Message(160) = .{},
    pending: bool = false,

    pub fn set(n: *Notice, comptime fmt: []const u8, args: anytype) void {
        n.msg.set(fmt, args);
        n.pending = true;
    }

    pub fn take(n: *Notice) ?[]const u8 {
        if (!n.pending) return null;
        n.pending = false;
        return n.msg.message();
    }
};

const Saving = struct {
    dir: ?[]u8,
    sram_path: ?[]u8 = null,
    root: ?layout.Root,
    rom: layout.Rom,
    writer: Writer,
    sram: ?Sram = null,
    states: ?States = null,
    interval_ns: i96,
    next_check: ?i96 = null,
    load_resume: bool,
    write_resume: bool,
    can_state: bool = false,
    auto: ?AutoSave = null,
    guard: Guard = undefined,
    next_look: i96 = 0,

    fn saysAuto(s: *const Saving) bool {
        return if (s.auto) |a| a.on() else true;
    }

    fn lookDue(s: *const Saving) ?i96 {
        const a = s.auto orelse return null;
        return if (a.blocked == null or a.asked_back) s.next_look else null;
    }
};

pub fn init(gpa: std.mem.Allocator, io: std.Io, notice: *Notice) GameSaves {
    return .{ .gpa = gpa, .io = io, .notice = notice };
}

pub fn open(gs: *GameSaves, sc: Config, rom_path: []const u8) error{OutOfMemory}!?[]u8 {
    const rom = layout.Rom.init(rom_path, sc.system) catch |err| {
        gs.off("the ROM's file name can't be used ({t})", .{err});
        return null;
    };
    if (sc.read_only) {
        gs.saving = .{
            .dir = if (sc.dir) |d| try gs.gpa.dupe(u8, d) else null,
            .root = null,
            .rom = rom,
            .writer = .init(gs.gpa, gs.io, .cwd()),
            .interval_ns = 0,
            .load_resume = false,
            .write_resume = false,
        };
        log.info("saves: none (states are read from {s} as {t}/{s})", .{ sc.dir orelse "nowhere", sc.system, rom.stem() });
        return null;
    }
    const dir = sc.dir orelse {
        gs.off("there is no data directory (no home directory) and saves.dir isn't set", .{});
        return null;
    };
    var root = layout.Root.open(gs.io, dir) catch |err| {
        gs.off("cannot open the save directory {s}: {t}", .{ dir, err });
        return null;
    };
    var pb: layout.PathBuf = undefined;
    const sub = rom.sramDir(&pb);
    var d = root.openDir(sub) catch |err| {
        root.close();
        gs.off("cannot create {s} in {s}: {t}", .{ sub, dir, err });
        return null;
    };
    defer d.close(gs.io);
    errdefer root.close();
    const abs = try std.Io.Dir.path.join(gs.gpa, &.{ dir, sub });
    errdefer gs.gpa.free(abs);
    const sram_path = try gs.resolveSram(d, abs, &rom);
    errdefer gs.gpa.free(sram_path);
    gs.saving = .{
        .dir = try gs.gpa.dupe(u8, dir),
        .sram_path = sram_path,
        .root = root,
        .rom = rom,
        .writer = .init(gs.gpa, gs.io, root.dir),
        .interval_ns = @as(i96, sc.autosave_interval) * ns_per_s,
        .load_resume = sc.load_resume,
        .write_resume = sc.write_resume,
    };
    log.info("saves: in {s} as {t}/{s}", .{ dir, sc.system, rom.stem() });
    return abs;
}

fn resolveSram(gs: *const GameSaves, dir: std.Io.Dir, path: []const u8, rom: *const layout.Rom) error{OutOfMemory}![]u8 {
    var nb: layout.PathBuf = undefined;
    const name = rom.sramName(&nb);
    const real = dir.realPathFileAlloc(gs.io, ".", gs.gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.warn("saves: cannot resolve {s}: {t}", .{ path, err });
            return std.Io.Dir.path.join(gs.gpa, &.{ path, name });
        },
    };
    defer gs.gpa.free(real);
    return std.Io.Dir.path.join(gs.gpa, &.{ real, name });
}

fn off(gs: *GameSaves, comptime fmt: []const u8, args: anytype) void {
    log.warn("saves: off: " ++ fmt, args);
    gs.notice.set("Saving is off: the save directory can't be used (see the log)", .{});
}

pub fn coreSaveDir(explicit: ?[]const u8, opened: ?[]const u8, rom_path: []const u8) []const u8 {
    return explicit orelse opened orelse std.Io.Dir.path.dirname(rom_path) orelse ".";
}

pub fn govern(gs: *GameSaves, others: Guard.Others, around: Guard.Around) void {
    const s = if (gs.saving) |*x| x else return;
    const root = if (s.root) |*r| r else return;
    std.debug.assert(s.writer.thread == null and s.sram == null);
    s.guard = .{ .io = gs.io, .root = root.dir, .rom = &s.rom, .others = others };
    s.writer.guard = &s.guard;
    s.auto = .{};
    if (around == .others) gs.heard(s, .other_session);
}

pub fn attach(gs: *GameSaves, now: i96) void {
    const s = if (gs.saving) |*x| x else return;
    const a = if (s.auto) |*x| x else return;
    if (a.attached) return;
    a.attached = true;
    if (a.off()) |why| return gs.saysOff(why);
    gs.ask(s, .check);
    s.next_look = now + look_period_attached;
}

pub fn detach(gs: *GameSaves) void {
    const s = if (gs.saving) |*x| x else return;
    const a = if (s.auto) |*x| x else return;
    if (!a.attached) return;
    if (a.on()) {
        s.writer.patience = last_write_patience;
        gs.writeResume();
        gs.writeSram();
        s.writer.patience = .zero;
    }
    a.attached = false;
    log.info("saves: nobody is attached: nothing is saved automatically", .{});
}

pub fn beforeEnding(gs: *GameSaves) void {
    const s = if (gs.saving) |*x| x else return;
    if (s.auto == null) return;
    s.writer.patience = last_write_patience;
    gs.settle();
    if (s.auto.?.on()) {
        gs.ask(s, .look);
        gs.settle();
    }
    s.writer.patience = null;
}

fn ask(_: *GameSaves, s: *Saving, what: Writer.Tag.Kind) void {
    s.writer.ask(what) catch |err| log.warn("saves: could not queue a look at the other sessions: {t}", .{err});
}

fn heard(gs: *GameSaves, s: *Saving, f: Guard.Found) void {
    const a = if (s.auto) |*x| x else return;
    if (!a.found(f)) return;
    const why = a.off().?;
    log.warn("saves: automatic saving is off: {s}", .{why.text()});
    if (a.attached) gs.saysOff(why);
}

fn saysOff(gs: *GameSaves, why: AutoSave.Reason) void {
    gs.notice.set("Automatic saving is off: {s}", .{why.text()});
}

pub fn start(gs: *GameSaves, now: i96) error{OutOfMemory}!void {
    const s = if (gs.saving) |*x| x else return;
    if (s.auto != null) s.guard.learn();
    if (s.root) |*root| {
        if (Sram.memory() != null) {
            if (Sram.load(gs.gpa, root, &s.rom)) |sr| {
                s.sram = sr;
                if (s.auto != null) s.guard.known.set(.sram, .of(sr.original));
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => gs.notice.set("The game's save couldn't be read ({t}); it won't be saved", .{err}),
            }
        } else log.info("saves: the core has no SRAM", .{});
    }
    s.writer.start() catch |err| log.warn("saves: no writer thread ({t}); writing on the loop", .{err});
    if (States.init(gs.gpa, gs.io, if (s.root) |*r| r else null, &s.rom, &s.writer)) |st| {
        s.states = st;
        s.can_state = States.supported();
        if (!s.can_state) log.info("saves: the core doesn't support save states", .{});
    } else |err| log.warn("saves: no save states: the ROM couldn't be hashed ({t})", .{err});
    if (s.sram != null and s.interval_ns > 0) s.next_check = now + s.interval_ns;
    s.next_look = now;
}

pub fn close(gs: *GameSaves) void {
    gs.results.clearAndFree(gs.gpa);
    gs.exports.clearAndFree(gs.gpa);
    const s = if (gs.saving) |*x| x else return;
    s.writer.deinit();
    if (s.sram) |*sr| sr.deinit();
    if (s.states) |*st| st.deinit();
    if (s.root) |*r| r.close();
    if (s.dir) |d| gs.gpa.free(d);
    if (s.sram_path) |p| gs.gpa.free(p);
    gs.saving = null;
}

pub fn writeSram(gs: *GameSaves) void {
    const s = if (gs.saving) |*x| x else return;
    if (!s.saysAuto()) return;
    const sr = if (s.sram) |*x| x else return;
    _ = sr.writeIfChanged(&s.writer) catch |err| {
        log.warn("saves: could not queue the SRAM write: {t}", .{err});
        gs.notice.set("Couldn't save SRAM ({t})", .{err});
    };
}

pub fn tick(gs: *GameSaves, now: i96) void {
    const s = if (gs.saving) |*x| x else return;
    gs.takeIn(s);
    if (s.lookDue()) |at| if (now >= at) {
        const a = &s.auto.?;
        gs.ask(s, if (a.asked_back) .adopt else .look);
        s.next_look = now + @as(i96, if (a.attached) look_period_attached else look_period_detached);
    };
    const due = s.next_check orelse return;
    if (now < due) return;
    gs.writeSram();
    s.next_check = now + s.interval_ns;
}

pub fn settle(gs: *GameSaves) void {
    const s = if (gs.saving) |*x| x else return;
    while (s.writer.pending()) {
        s.writer.drain();
        gs.takeIn(s);
    }
}

fn takeIn(gs: *GameSaves, s: *Saving) void {
    while (s.writer.poll()) |r| {
        if (s.sram) |*sr| sr.onResult(&r);
        if (r.tag.kind != .adopt) gs.heard(s, r.found);
        switch (r.tag.kind) {
            .look, .check => {},
            .adopt => gs.adopted(s, &r),
            .state, .@"resume" => if (s.states) |*st| {
                var nb: States.Notice = undefined;
                if (st.onResult(&r, &nb)) |done| {
                    if (done.notice) |n| gs.notice.set("{s}", .{n});
                    if (done.token) |t| gs.results.appendAssumeCapacity(.{ .token = t, .err = r.err });
                }
                if (r.tag.kind == .state and r.written()) gs.savedByHand(s);
            },
            .sram => if (r.err) |err| gs.notice.set("Couldn't save SRAM ({t}); retrying", .{err}),
            .sram_bak => if (r.err) |err| gs.notice.set("Couldn't keep the old SRAM as .srm.bak ({t})", .{err}),
            .sram_by_hand, .sram_export => {
                gs.exported(&r);
                if (r.written()) gs.savedByHand(s);
            },
        }
    }
}

fn savedByHand(gs: *GameSaves, s: *Saving) void {
    const a = if (s.auto) |*x| x else return;
    a.savedByHand();
    if (a.asked_back) gs.ask(s, .adopt);
}

fn adopted(_: *GameSaves, s: *Saving, r: *const Writer.Result) void {
    const a = &s.auto.?;
    a.adopted(r.found);
    if (r.found != .clear) return;
    if (r.sram_replaced) if (s.sram) |*sr| sr.fileReplaced();
    log.info("saves: automatic saving is on again, after a save by hand", .{});
}

pub fn nextCheck(gs: *const GameSaves) ?i96 {
    const s = if (gs.saving) |*x| x else return null;
    const check = if (s.saysAuto()) s.next_check else null;
    return time.earliest(check, s.lookDue());
}

pub fn writerPending(gs: *const GameSaves) bool {
    const s = if (gs.saving) |*x| x else return false;
    return @constCast(&s.writer).pending();
}

pub fn quitResumes(gs: *const GameSaves) bool {
    const s = gs.saving orelse return false;
    return s.write_resume and s.states != null and States.supported();
}

pub const Automatic = struct {
    sram: ?bool,
    state: bool,
    off: ?AutoSave.Reason = null,
};

pub fn automatic(gs: *const GameSaves) ?Automatic {
    const s = if (gs.saving) |*x| x else return .{ .sram = if (Sram.memory() == null) null else false, .state = false };
    if (s.root == null) return null;
    const on = s.saysAuto();
    return .{
        .sram = if (Sram.memory() == null) null else on and s.sram != null,
        .state = on and s.write_resume and s.can_state,
        .off = if (s.auto) |a| a.off() else null,
    };
}

fn startResumes(gs: *const GameSaves) bool {
    const s = gs.saving orelse return false;
    return s.load_resume and s.states != null and States.supported();
}

pub fn writeResume(gs: *GameSaves) void {
    if (!gs.quitResumes() or !gs.saving.?.saysAuto()) return;
    gs.saving.?.states.?.save(.@"resume", null) catch |err| {
        var nb: States.Notice = undefined;
        log.warn("saves: no resume state: {s}", .{States.saveFailedText(&nb, resume_target, err)});
    };
}

const resume_target: layout.StateArg = .{ .which = .@"resume" };

pub fn loadResume(gs: *GameSaves) void {
    if (!gs.startResumes()) return;
    var nb: States.Notice = undefined;
    var l = gs.saving.?.states.?.load(.@"resume") catch |err| switch (err) {
        error.Empty => return,
        else => return gs.notice.set("{s}; starting fresh", .{States.loadFailedText(&nb, resume_target, err)}),
    };
    defer l.deinit();
    gs.notice.set("{s}", .{States.loadedText(&nb, resume_target, &l)});
}

pub fn loadStartState(gs: *GameSaves, st: StartState, diag: *host.Diagnostic) error{StateLoadFailed}!void {
    const known: ?u64 = if (gs.saving) |s| if (s.states) |x| x.rom_hash else null else null;
    const hash = known orelse States.romHash(gs.io) catch |err| {
        log.warn("saves: --state: the ROM couldn't be hashed: {t}", .{err});
        diag.set("cannot load the state {s}: the ROM couldn't be read ({t})", .{ st.path, err });
        return error.StateLoadFailed;
    };
    var l = States.loadFile(gs.gpa, gs.io, std.Io.Dir.cwd(), st.path, hash, "--state") catch |err| {
        diag.set("cannot load the state {s}: {s}", .{ st.path, States.loadFailedReason(err) });
        return error.StateLoadFailed;
    };
    defer l.deinit();
    if (gs.startResumes()) log.info("saves: --state given, so the resume state isn't loaded (it stays until the next quit)", .{});
    var nb: States.Notice = undefined;
    gs.notice.set("{s}", .{States.loadedText(&nb, st.arg, &l)});
}

pub fn statesOrNotice(gs: *GameSaves, verb: []const u8) ?*States {
    if (gs.saving) |*s| if (s.states) |*st| return st;
    gs.notice.set("Can't {s}: saving is off (see the log)", .{verb});
    return null;
}

pub fn save(gs: *GameSaves, which: layout.Which) void {
    gs.saveTo(.{ .which = which }, null) catch {};
}

pub fn saveTo(gs: *GameSaves, target: layout.StateArg, token: ?Token) SaveError!void {
    const st = gs.statesOrNotice("save") orelse return error.SavingOff;
    if (target == .which and st.root == null) {
        gs.notice.set("Can't save: this run has no save directory", .{});
        return error.NoSaveDir;
    }
    try gs.makeRoomForResult();
    const res = switch (target) {
        .which => |w| st.save(w, token),
        .path => |p| st.saveFile(p, token),
    };
    res catch |err| {
        var nb: States.Notice = undefined;
        gs.notice.set("{s}", .{States.saveFailedText(&nb, target, err)});
        return err;
    };
}

fn makeRoomForResult(gs: *GameSaves) error{OutOfMemory}!void {
    const states = if (gs.saving) |*s| if (s.states) |*st| st.pending.items.len else 0 else 0;
    try gs.results.ensureUnusedCapacity(gs.gpa, states + gs.exports.items.len + 1);
}

pub fn listStates(gs: *GameSaves, gpa: std.mem.Allocator) ListError!States.Listing {
    const s = if (gs.saving) |*x| x else return error.SavingOff;
    const st = if (s.states) |*x| x else return error.SavingOff;
    if (st.root) |root| return st.list(gpa, root);
    const dir = s.dir orelse return error.NoSaveDir;
    var root: layout.Root = .{ .io = gs.io, .dir = std.Io.Dir.cwd().openDir(gs.io, dir, .{}) catch |err| {
        if (err != error.FileNotFound) log.warn("saves: cannot open {s}: {t}", .{ dir, err });
        return .{};
    } };
    defer root.close();
    return st.list(gpa, &root);
}

pub fn deleteState(gs: *GameSaves, which: layout.Which) !void {
    const s = if (gs.saving) |*x| x else return error.SavingOff;
    const st = if (s.states) |*x| x else return error.SavingOff;
    if (st.root == null) return error.NoSaveDir;
    return st.delete(which);
}

pub fn exportSram(gs: *GameSaves, path: []const u8, replace: bool, token: ?Token) ExportError!void {
    const mem = Sram.memory() orelse return error.NoSram;
    const cwd = std.Io.Dir.cwd();
    const dir = std.Io.Dir.path.dirname(path) orelse return error.NoDirectory;
    const name = std.Io.Dir.path.basename(path);
    var d = cwd.openDir(gs.io, dir, .{}) catch |err| {
        log.warn("export SRAM to {s}: could not open its directory: {t}", .{ path, err });
        return error.NoDirectory;
    };
    d.close(gs.io);
    const own = try gs.isOwnSram(path);
    if (cwd.statFile(gs.io, path, .{})) |st| {
        if (st.kind == .directory) return error.IsDirectory;
        if (!own and !replace) return error.Exists;
    } else |err| if (err != error.FileNotFound) {
        log.warn("export SRAM to {s}: could not check whether it exists: {t}", .{ path, err });
        if (!own and !replace) return error.Exists;
    }

    if (own) gs.settle();
    try gs.makeRoomForResult();
    try gs.exports.ensureUnusedCapacity(gs.gpa, 1);
    var e: Export = .{ .token = token, .own = own };
    e.name.set("{s}", .{name});

    const s = if (gs.saving) |*x| x else {
        var w: Writer = .init(gs.gpa, gs.io, cwd);
        defer w.deinit();
        try w.submit(.{ .kind = .sram_export }, dir, name, try gs.gpa.dupe(u8, mem), false);
        gs.exports.appendAssumeCapacity(e);
        return gs.exported(&w.poll().?);
    };
    if (!own) {
        try s.writer.submit(.{ .kind = .sram_export }, dir, name, try gs.gpa.dupe(u8, mem), false);
    } else if (s.sram) |*sr| {
        try sr.writeByHand(&s.writer);
    } else {
        var db: layout.PathBuf = undefined;
        var nb: layout.PathBuf = undefined;
        try s.writer.submit(.{ .kind = .sram_by_hand }, s.rom.sramDir(&db), s.rom.sramName(&nb), try gs.gpa.dupe(u8, mem), true);
    }
    gs.exports.appendAssumeCapacity(e);
}

fn exported(gs: *GameSaves, r: *const Writer.Result) void {
    const e = gs.exports.orderedRemove(0);
    if (e.token) |t| gs.results.appendAssumeCapacity(.{ .token = t, .err = r.err });
    const name = e.name.message();
    if (r.err) |err| {
        gs.notice.set("Couldn't export SRAM to {s} ({t})", .{ name, err });
    } else if (e.own) {
        gs.notice.set("Saved SRAM", .{});
    } else gs.notice.set("Exported SRAM to {s}", .{name});
}

fn isOwnSram(gs: *const GameSaves, path: []const u8) error{OutOfMemory}!bool {
    const own = gs.sramPath() orelse return false;
    const dir = try gs.realPath(std.Io.Dir.path.dirname(path).?) orelse return false;
    defer gs.gpa.free(dir);
    const in_dir = try std.Io.Dir.path.join(gs.gpa, &.{ dir, std.Io.Dir.path.basename(path) });
    defer gs.gpa.free(in_dir);
    if (std.mem.eql(u8, in_dir, own)) return true;
    const file = try gs.realPath(path) orelse return false;
    defer gs.gpa.free(file);
    const own_file = try gs.realPath(own) orelse return false;
    defer gs.gpa.free(own_file);
    return std.mem.eql(u8, file, own_file);
}

fn realPath(gs: *const GameSaves, path: []const u8) error{OutOfMemory}!?[:0]u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(gs.io, path, gs.gpa) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

pub fn importSram(gs: *GameSaves, path: []const u8, engine: *Engine, now: i96) ImportError!Imported {
    const mem = Sram.memory() orelse return error.NoSram;
    if (gs.saving) |*s| s.writer.drain();
    const bytes = std.Io.Dir.cwd().readFileAlloc(gs.io, path, gs.gpa, .limited(Sram.max_file)) catch |err| {
        log.warn("import SRAM from {s}: {t}", .{ path, err });
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.FileNotFound => error.NoFile,
            error.StreamTooLong => error.TooBig,
            else => error.ReadFailed,
        };
    };
    defer gs.gpa.free(bytes);
    if (bytes.len == 0) return error.EmptyFile;
    const n = @min(bytes.len, mem.len);
    @memcpy(mem[0..n], bytes[0..n]);
    @memset(mem[n..], 0);
    engine.apply(.reset, now);
    const name = std.Io.Dir.path.basename(path);
    if (bytes.len != mem.len) {
        log.warn("imported SRAM from {s}: {d} bytes, but the core's SRAM is {d}; copied {d}", .{ path, bytes.len, mem.len, n });
        gs.notice.set("Imported SRAM and reset, but the file has {d} bytes, not {d}: {s}", .{ bytes.len, mem.len, name });
    } else {
        log.info("imported SRAM from {s} ({d} bytes)", .{ path, bytes.len });
        gs.notice.set("Imported SRAM from {s} and reset", .{name});
    }
    return .{ .file_size = bytes.len, .sram_size = mem.len };
}

pub fn takeResult(gs: *GameSaves) ?Result {
    if (gs.results.items.len == 0) return null;
    return gs.results.orderedRemove(0);
}

pub fn load(gs: *GameSaves, which: layout.Which, engine: *Engine) void {
    gs.loadFrom(.{ .which = which }, engine) catch {};
}

pub fn loadFrom(gs: *GameSaves, target: layout.StateArg, engine: *Engine) LoadError!void {
    const st = gs.statesOrNotice("load") orelse return error.SavingOff;
    var nb: States.Notice = undefined;
    var l = gs.readState(st, target) catch |err| {
        switch (err) {
            error.NoSaveDir => gs.notice.set("Can't load: there is no save directory", .{}),
            else => |e| gs.notice.set("{s}", .{States.loadFailedText(&nb, target, e)}),
        }
        return err;
    };
    defer l.deinit();
    if (engine.paused()) {
        engine.preview() catch |err| log.warn("saves: could not draw the loaded state: {t}", .{err});
        l.reapply() catch |err| {
            gs.notice.set("{s}", .{States.loadFailedText(&nb, target, err)});
            return err;
        };
    }
    gs.notice.set("{s}", .{States.loadedText(&nb, target, &l)});
}

fn readState(gs: *GameSaves, st: *States, target: layout.StateArg) (States.LoadError || error{NoSaveDir})!States.Loaded {
    if (target == .which and st.root != null) return st.load(target.which);
    const p = gs.statePath(gs.gpa, target) catch |err| switch (err) {
        error.SavingOff => unreachable,
        else => |e| return e,
    };
    defer gs.gpa.free(p);
    return st.loadPath(p);
}

pub fn statePath(gs: *const GameSaves, gpa: std.mem.Allocator, target: layout.StateArg) error{ OutOfMemory, NoSaveDir, SavingOff }![]u8 {
    switch (target) {
        .path => |p| return gpa.dupe(u8, p),
        .which => |w| {
            const s = if (gs.saving) |*x| x else return error.SavingOff;
            return layout.statePath(gpa, s.dir orelse return error.NoSaveDir, &s.rom, w);
        },
    }
}

pub fn saveDir(gs: *const GameSaves) ?[]const u8 {
    const s = if (gs.saving) |*x| x else return null;
    return if (s.root != null) s.dir else null;
}

pub fn sramPath(gs: *const GameSaves) ?[]const u8 {
    const s = if (gs.saving) |*x| x else return null;
    return s.sram_path;
}

pub fn readSlots(gs: *GameSaves) void {
    gs.slot_times = @splat(.empty);
    const s = if (gs.saving) |*x| x else return;
    const st = if (s.states) |*x| x else return;
    gs.slot_times = st.slotTimes();
}

const testing = std.testing;
const lr = @import("libretro");
const logs = @import("../testing/logs.zig");
const testcore = @import("testcore_spec");

const test_rom = "/r/Game.sfc";
const test_sram = "saves/other/Game.srm";
const test_states = "states/other/Game/";

const Harness = struct {
    tmp: testing.TmpDir,
    dir: []u8,
    notice: Notice = .{},
    gs: GameSaves = undefined,
    engine: Engine = undefined,
    fake: Guard.FakeOthers = .{},
    around: ?Guard.Around = null,

    fn init(h: *Harness) !void {
        h.* = .{ .tmp = testing.tmpDir(.{}), .dir = undefined };
        errdefer h.tmp.cleanup();
        const root = try h.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(root);
        h.dir = try std.Io.Dir.path.join(testing.allocator, &.{ root, "d" });
        errdefer testing.allocator.free(h.dir);
        try host.loadTestCore(&.{});
        h.gs = .init(testing.allocator, testing.io, &h.notice);
        h.engine = .init(time.awake(testing.io), .{ .speed = .normal, .paused = false });
    }

    fn deinit(h: *Harness) void {
        h.gs.close();
        host.unload();
        testing.allocator.free(h.dir);
        h.tmp.cleanup();
    }

    fn start(h: *Harness, sc: Config) !void {
        host.unload();
        try host.loadTestCore(&.{});
        var in_dir = sc;
        in_dir.dir = h.dir;
        const core_dir = try h.gs.open(in_dir, test_rom);
        if (core_dir) |d| testing.allocator.free(d);
        if (h.around) |a| h.gs.govern(h.fake.others(), a);
        try h.gs.start(0);
    }

    fn startGoverned(h: *Harness, around: Guard.Around) !void {
        h.around = around;
        try h.start(.{ .dir = null, .system = .other });
        h.gs.loadResume();
        h.gs.settle();
        _ = h.notice.take();
    }

    fn turn(h: *Harness, now: i96) void {
        h.gs.tick(now);
        h.gs.settle();
    }

    fn sramOnDisk(h: *Harness) !?u32 {
        const b = h.tmp.dir.readFileAlloc(testing.io, "d/" ++ test_sram, testing.allocator, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => |e| return e,
        };
        defer testing.allocator.free(b);
        return testcore.sramFrames(b);
    }

    fn putSram(h: *Harness, frames: u32) !void {
        var bytes: [testcore.sram_size]u8 = @splat(0);
        testcore.setSramFrames(&bytes, frames);
        try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "d/" ++ test_sram, .data = &bytes });
    }

    fn hasResume(h: *Harness) bool {
        h.tmp.dir.access(testing.io, "d/" ++ test_states ++ "resume.state", .{}) catch return false;
        return true;
    }

    fn end(h: *Harness) void {
        h.gs.beforeEnding();
        h.gs.writeResume();
        h.gs.writeSram();
        h.gs.settle();
    }

    fn writeUserSaves(h: *Harness) !void {
        try h.start(.{ .dir = null, .system = .other });
        try run(3);
        h.gs.save(.{ .slot = 1 });
        h.gs.writeResume();
        h.gs.close();
        var bytes: [testcore.sram_size]u8 = @splat(0);
        testcore.setSramFrames(&bytes, 500);
        try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "d/" ++ test_sram, .data = &bytes });
        _ = h.notice.take();
    }

    fn path(h: *Harness, sub: []const u8) ![]u8 {
        return std.Io.Dir.path.join(testing.allocator, &.{ std.Io.Dir.path.dirname(h.dir).?, sub });
    }

    fn files(h: *Harness) !usize {
        var d = try h.tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
        defer d.close(testing.io);
        var w = try d.walk(testing.allocator);
        defer w.deinit();
        var n: usize = 0;
        while (try w.next(testing.io)) |e| {
            if (e.kind == .file) n += 1;
        }
        return n;
    }
};

fn run(n: usize) !void {
    for (0..n) |_| try host.runFrame();
}

fn counter() u32 {
    return testcore.sramFrames(host.memory(lr.RETRO_MEMORY_SAVE_RAM).?);
}

test "read-only: starts without the user's SRAM, reads their states, writes nothing" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.writeUserSaves();
    const before = try h.files();

    try h.start(.{ .dir = null, .system = .other, .read_only = true });
    h.gs.loadResume();
    try run(1);
    try testing.expectEqual(@as(u32, 1), counter());
    try h.gs.loadFrom(.{ .which = .{ .slot = 1 } }, &h.engine);
    try testing.expectEqual(@as(u32, 3), counter());
    try testing.expectEqualStrings("Loaded slot 1", h.notice.take().?);
    try h.gs.loadFrom(.{ .which = .@"resume" }, &h.engine);
    try testing.expectError(error.Empty, h.gs.loadFrom(.{ .which = .quick }, &h.engine));

    try testing.expectError(error.NoSaveDir, h.gs.saveTo(.{ .which = .{ .slot = 1 } }, 1));
    try testing.expectError(error.NoSaveDir, h.gs.saveTo(.{ .which = .{ .named = "a" } }, 1));
    try testing.expect(!h.gs.quitResumes());
    h.gs.writeResume();
    h.gs.writeSram();
    h.gs.settle();
    try testing.expectEqual(@as(?Result, null), h.gs.takeResult());
    h.gs.close();
    try testing.expectEqual(before, try h.files());
}

test "read-only: the user's save directory needn't exist, and isn't made" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .dir = null, .system = .other, .read_only = true });
    try testing.expectError(error.Empty, h.gs.loadFrom(.{ .which = .quick }, &h.engine));
    h.gs.close();
    try testing.expectError(error.FileNotFound, h.tmp.dir.statFile(testing.io, "d", .{}));

    try testing.expectEqual(@as(?[]u8, null), try h.gs.open(.{ .dir = null, .system = .other, .read_only = true }, test_rom));
    try h.gs.start(0);
    try testing.expectError(error.NoSaveDir, h.gs.loadFrom(.{ .which = .quick }, &h.engine));
}

test "read-only: a state saved by path is that file alone, and loads" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .dir = null, .system = .other, .read_only = true });
    const file = try h.path("x.state");
    defer testing.allocator.free(file);
    for ([_]Token{ 7, 8 }) |t| {
        try run(2);
        try h.gs.saveTo(.{ .path = file }, t);
        h.gs.settle();
        try testing.expectEqual(Result{ .token = t, .err = null }, h.gs.takeResult().?);
        try testing.expectEqualStrings("Saved x.state", h.notice.take().?);
    }
    try testing.expectEqual(@as(usize, 1), try h.files());
    try run(3);
    try h.gs.loadFrom(.{ .path = file }, &h.engine);
    try testing.expectEqual(@as(u32, 4), counter());
    try testing.expectEqualStrings("Loaded x.state", h.notice.take().?);

    const lv = logs.quiet();
    defer logs.restore(lv);
    const nowhere = try h.path("no/such/x.state");
    defer testing.allocator.free(nowhere);
    try testing.expectError(error.NoDirectory, h.gs.saveTo(.{ .path = nowhere }, 9));
    try testing.expectError(error.Empty, h.gs.loadFrom(.{ .path = nowhere }, &h.engine));
    try testing.expectError(error.FileNotFound, h.tmp.dir.statFile(testing.io, "no", .{}));
}

test "the resume state is written but loaded only when asked for" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.writeUserSaves();
    try h.start(.{ .dir = null, .system = .other, .load_resume = false });
    h.gs.loadResume();
    try testing.expectEqual(@as(u32, 500), counter());
    try testing.expectEqual(@as(?[]const u8, null), h.notice.take());
    try h.gs.loadFrom(.{ .which = .@"resume" }, &h.engine);
    try testing.expectEqual(@as(u32, 3), counter());
    try run(4);
    try testing.expect(h.gs.quitResumes());
    h.gs.writeResume();
    h.gs.close();
    _ = try h.tmp.dir.statFile(testing.io, "d/" ++ test_states ++ "resume.state.bak", .{});

    try h.start(.{ .dir = null, .system = .other });
    h.gs.loadResume();
    try testing.expectEqual(@as(u32, 7), counter());
}

test "a save's token comes back once it is written, or has failed" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .dir = null, .system = .other });
    try h.gs.saveTo(.{ .which = .{ .slot = 2 } }, 41);
    h.gs.save(.quick);
    try h.gs.saveTo(.{ .which = .{ .named = "boss" } }, 42);
    try testing.expectEqual(@as(?Result, null), h.gs.takeResult());
    h.gs.settle();
    try testing.expectEqual(Result{ .token = 41, .err = null }, h.gs.takeResult().?);
    try testing.expectEqual(Result{ .token = 42, .err = null }, h.gs.takeResult().?);
    try testing.expectEqual(@as(?Result, null), h.gs.takeResult());
    const p = try h.gs.statePath(testing.allocator, .{ .which = .{ .slot = 2 } });
    defer testing.allocator.free(p);
    _ = try std.Io.Dir.cwd().statFile(testing.io, p, .{});

    const lv = logs.quiet();
    defer logs.restore(lv);
    try h.tmp.dir.deleteTree(testing.io, "d/states");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "d/states", .data = "" });
    try h.gs.saveTo(.{ .which = .quick }, 43);
    h.gs.settle();
    const r = h.gs.takeResult().?;
    try testing.expectEqual(@as(Token, 43), r.token);
    try testing.expect(r.err != null);
}

test "two ways to the same save directory give one SRAM path; read-only gives none" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .dir = null, .system = .other });
    const direct = try testing.allocator.dupe(u8, h.gs.sramPath().?);
    defer testing.allocator.free(direct);
    try testing.expect(std.Io.Dir.path.isAbsolute(direct));
    try testing.expectStringEndsWith(direct, "/d/" ++ test_sram);
    h.gs.close();
    try testing.expectEqual(@as(?[]const u8, null), h.gs.sramPath());

    try h.tmp.dir.symLink(testing.io, "d", "link", .{ .is_directory = true });
    const link = try h.path("link");
    defer testing.allocator.free(link);
    const core_dir = (try h.gs.open(.{ .dir = link, .system = .other }, test_rom)).?;
    defer testing.allocator.free(core_dir);
    try testing.expectEqualStrings(direct, h.gs.sramPath().?);
    h.gs.close();

    try h.start(.{ .dir = null, .system = .other, .read_only = true });
    try testing.expectEqual(@as(?[]const u8, null), h.gs.sramPath());
}

const s_ns = ns_per_s;

test "automatic saving: only while attached, and once at the last detach" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.startGoverned(.alone);
    try testing.expectEqual(.detached, h.gs.automatic().?.off.?);
    try run(2);
    h.turn(11 * s_ns);
    try testing.expectEqual(null, try h.sramOnDisk());

    h.gs.attach(20 * s_ns);
    try testing.expectEqualDeep(Automatic{ .sram = true, .state = true }, h.gs.automatic().?);
    h.turn(22 * s_ns);
    try testing.expectEqual(2, try h.sramOnDisk());
    try testing.expect(!h.hasResume());

    try run(1);
    h.gs.detach();
    h.gs.settle();
    try testing.expectEqual(3, try h.sramOnDisk());
    try testing.expect(h.hasResume());
    try run(1);
    h.turn(60 * s_ns);
    h.end();
    try testing.expectEqual(3, try h.sramOnDisk());
    try testing.expectEqual(null, h.notice.take());
}

test "automatic saving: attached at the end saves both, and the next session has them" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.startGoverned(.alone);
    h.gs.attach(0);
    try run(5);
    h.end();
    h.gs.close();
    try h.startGoverned(.alone);
    try testing.expectEqual(5, counter());
    h.gs.attach(0);
    h.gs.settle();
    try testing.expectEqual(null, h.gs.automatic().?.off);
}

test "automatic saving: another session turns it off until a save by hand after that one is gone" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.startGoverned(.alone);
    h.gs.attach(0);
    h.gs.settle();
    h.fake.around.store(.others, .release);
    try run(1);
    h.turn(3 * s_ns);
    try testing.expectEqual(.other_session, h.gs.automatic().?.off.?);
    try testing.expect(!h.gs.automatic().?.sram.? and !h.gs.automatic().?.state);
    try testing.expectEqualStrings("Automatic saving is off: another session of this game is running", h.notice.take().?);
    h.gs.save(.quick);
    h.gs.settle();
    try testing.expectEqual(.other_session, h.gs.automatic().?.off.?);

    h.fake.around.store(.alone, .release);
    h.turn(30 * s_ns);
    h.gs.detach();
    h.gs.settle();
    try testing.expectEqual(null, try h.sramOnDisk());
    try testing.expect(!h.hasResume());
    _ = h.notice.take();
    h.gs.attach(31 * s_ns);
    try testing.expectEqualStrings("Automatic saving is off: another session of this game is running", h.notice.take().?);

    h.gs.save(.{ .slot = 1 });
    h.gs.settle();
    try testing.expectEqual(null, h.gs.automatic().?.off);
    h.turn(60 * s_ns);
    try testing.expectEqual(1, try h.sramOnDisk());
}

test "automatic saving: started beside a live session, it is off from the start" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.startGoverned(.others);
    try testing.expectEqual(.other_session, h.gs.automatic().?.off.?);
    h.gs.attach(0);
    try run(1);
    h.end();
    try testing.expectEqual(null, try h.sramOnDisk());
}

test "automatic saving: files changed while detached are left alone, and kept as .bak when taken over" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.startGoverned(.alone);
    h.gs.attach(0);
    try run(3);
    h.gs.detach();
    h.gs.settle();
    try h.putSram(500);
    h.gs.attach(s_ns);
    h.gs.settle();
    try testing.expectEqual(.files_changed, h.gs.automatic().?.off.?);
    try testing.expectEqualStrings("Automatic saving is off: the save files aren't the ones this session knows", h.notice.take().?);
    try run(1);
    h.turn(30 * s_ns);
    h.gs.detach();
    h.gs.settle();
    try testing.expectEqual(500, try h.sramOnDisk());

    h.gs.attach(31 * s_ns);
    h.gs.save(.quick);
    h.gs.settle();
    try testing.expectEqual(null, h.gs.automatic().?.off);
    h.turn(60 * s_ns);
    try testing.expectEqual(4, try h.sramOnDisk());
    const bak = try h.tmp.dir.readFileAlloc(testing.io, "d/" ++ test_sram ++ ".bak", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bak);
    try testing.expectEqual(500, testcore.sramFrames(bak));
}

test "automatic saving: changed just before a write at the end, the file is still left alone" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.startGoverned(.alone);
    h.gs.attach(0);
    h.gs.settle();
    try run(1);
    try h.putSram(500);
    h.end();
    try testing.expectEqual(500, try h.sramOnDisk());
    try testing.expect(!h.hasResume());
}

test "automatic saving: a busy registry puts a write off, and the next check makes up for it" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.startGoverned(.alone);
    h.gs.attach(0);
    h.gs.settle();
    try run(1);
    h.fake.around.store(.busy, .release);
    h.turn(11 * s_ns);
    try testing.expectEqual(null, try h.sramOnDisk());
    try testing.expectEqual(null, h.gs.automatic().?.off);
    h.fake.around.store(.alone, .release);
    h.turn(22 * s_ns);
    try testing.expectEqual(1, try h.sramOnDisk());
}

fn sramBak(h: *Harness) !u32 {
    const b = try h.tmp.dir.readFileAlloc(testing.io, "d/" ++ test_sram ++ ".bak", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(b);
    return testcore.sramFrames(b);
}

test "an export to the normal save needs no replace, and keeps the save from before the session as .bak" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.tmp.dir.createDirPath(testing.io, "d/saves/other");
    try h.putSram(100);
    try h.startGoverned(.alone);
    const normal = h.gs.sramPath().?;
    try run(1);
    try h.gs.exportSram(normal, false, 1);
    h.gs.settle();
    try testing.expectEqual(Result{ .token = 1, .err = null }, h.gs.takeResult().?);
    try testing.expectEqualStrings("Saved SRAM", h.notice.take().?);
    try testing.expectEqual(101, try h.sramOnDisk());
    try testing.expectEqual(100, try sramBak(&h));

    h.gs.attach(0);
    try run(1);
    h.turn(11 * s_ns);
    try testing.expectEqual(null, h.gs.automatic().?.off);
    try testing.expectEqual(102, try h.sramOnDisk());
    try run(1);
    try h.gs.exportSram(normal, false, null);
    h.gs.settle();
    try testing.expectEqual(103, try h.sramOnDisk());
    try testing.expectEqual(100, try sramBak(&h));
}

test "an export to the normal save over another session's keeps that one as .bak, and turns automatic saving back on" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.tmp.dir.createDirPath(testing.io, "d/saves/other");
    try h.putSram(100);
    try h.startGoverned(.alone);
    try h.putSram(500);
    h.gs.attach(0);
    h.gs.settle();
    try testing.expectEqual(.files_changed, h.gs.automatic().?.off.?);
    try run(1);
    try h.gs.exportSram(h.gs.sramPath().?, false, null);
    h.gs.settle();
    try testing.expectEqual(null, h.gs.automatic().?.off);
    try run(1);
    h.turn(60 * s_ns);
    try testing.expectEqual(102, try h.sramOnDisk());
    try testing.expectEqual(500, try sramBak(&h));
}

test "an export elsewhere counts as a save by hand too, and leaves the normal save alone" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.startGoverned(.others);
    h.gs.attach(0);
    h.gs.settle();
    _ = h.notice.take();
    h.fake.around.store(.alone, .release);
    const file = try h.path("x.srm");
    defer testing.allocator.free(file);
    try run(2);
    try h.gs.exportSram(file, false, null);
    h.gs.settle();
    try testing.expectEqualStrings("Exported SRAM to x.srm", h.notice.take().?);
    try testing.expectEqual(null, h.gs.automatic().?.off);
    try testing.expectEqual(null, try h.sramOnDisk());
}

test "the normal save by another way to it is still the normal save" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.startGoverned(.alone);
    try h.tmp.dir.symLink(testing.io, "d", "link", .{ .is_directory = true });
    try h.tmp.dir.symLink(testing.io, "d/" ++ test_sram, "file.srm", .{});
    for ([_][]const u8{ "link/" ++ test_sram, "d/saves/../" ++ test_sram, "file.srm" }) |sub| {
        errdefer std.debug.print("by {s}\n", .{sub});
        const p = try h.path(sub);
        defer testing.allocator.free(p);
        try run(1);
        try h.gs.exportSram(p, false, null);
        h.gs.settle();
        try testing.expectEqualStrings("Saved SRAM", h.notice.take().?);
        try testing.expectEqual(counter(), try h.sramOnDisk());
        h.gs.attach(0);
        h.gs.settle();
        try testing.expectEqual(null, h.gs.automatic().?.off);
    }
}

const Slow = struct {
    var let: std.atomic.Value(bool) = .init(false);
    fn wait() void {
        @import("../testing/wait.zig").untilSet(testing.io, "the write to be let through", &let) catch {};
    }
};

test "automatic saving: the session's own unfinished write doesn't turn it off" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.startGoverned(.alone);
    h.gs.attach(0);
    h.gs.settle();
    Slow.let.store(false, .release);
    Writer.before_write_in_tests = Slow.wait;
    defer Writer.before_write_in_tests = null;
    defer Slow.let.store(true, .release);
    try run(1);
    h.gs.tick(11 * s_ns);
    h.gs.detach();
    h.gs.attach(12 * s_ns);
    h.gs.tick(15 * s_ns);
    try run(1);
    h.gs.tick(22 * s_ns);
    Slow.let.store(true, .release);
    h.gs.settle();
    try testing.expectEqual(null, h.gs.automatic().?.off);
    try testing.expectEqual(2, try h.sramOnDisk());
    try testing.expect(h.hasResume());
}

test "an autosave queued behind an export to the normal save doesn't replace its .bak" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.tmp.dir.createDirPath(testing.io, "d/saves/other");
    try h.putSram(100);
    try h.startGoverned(.alone);
    h.gs.attach(0);
    h.gs.settle();
    try h.putSram(500);
    Slow.let.store(false, .release);
    Writer.before_write_in_tests = Slow.wait;
    defer Writer.before_write_in_tests = null;
    defer Slow.let.store(true, .release);
    try run(1);
    try h.gs.exportSram(h.gs.sramPath().?, false, null);
    try run(1);
    h.gs.tick(11 * s_ns);
    Slow.let.store(true, .release);
    h.gs.settle();
    try testing.expectEqual(102, try h.sramOnDisk());
    try testing.expectEqual(500, try sramBak(&h));
}

test "every save under way has room for its result" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.start(.{ .dir = null, .system = .other });
    var name: [8]u8 = undefined;
    for (0..40) |i| {
        try h.gs.saveTo(.{ .which = .{ .named = try std.mem.print(&name, "n{d}", .{i}) } }, i);
    }
    h.gs.settle();
    for (0..40) |i| try testing.expectEqual(Result{ .token = i, .err = null }, h.gs.takeResult().?);
}

test "the core's own files: --save-dir, else under the save directory, else beside the ROM" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const opened = (try h.gs.open(.{ .dir = h.dir, .system = .snes }, test_rom)).?;
    defer testing.allocator.free(opened);
    const want = try h.path("d/saves/snes");
    defer testing.allocator.free(want);
    var pb: [2][std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = std.Io.Dir.cwd();
    try testing.expectEqualStrings(
        pb[0][0..try cwd.realPathFile(testing.io, want, &pb[0])],
        pb[1][0..try cwd.realPathFile(testing.io, opened, &pb[1])],
    );
    try testing.expectEqualStrings(opened, coreSaveDir(null, opened, test_rom));
    try testing.expectEqualStrings("/mine", coreSaveDir("/mine", opened, test_rom));
    h.gs.close();
    const none = try h.gs.open(.{ .dir = h.dir, .system = .snes, .read_only = true }, test_rom);
    try testing.expectEqualStrings("/r", coreSaveDir(null, none, test_rom));
}
