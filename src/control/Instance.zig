const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const lr = @import("libretro");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Pinned = @import("../Pinned.zig");
const host = @import("../libretro/host.zig");
const env = @import("../libretro/env.zig");
const Memory = @import("../memory/Memory.zig");
const dirs = @import("../fs/dirs.zig");
const fs_path = @import("../fs/path.zig");
const reason = @import("../fs/reason.zig");
const temui_log = @import("../log.zig");
const layout = @import("../saves/layout.zig");
const States = @import("../saves/States.zig");
const Engine = @import("../play/Engine.zig");
const Output = @import("../audio/Output.zig");
const GameSaves = @import("../play/GameSaves.zig");
const rundir = @import("rundir.zig");
const registry = @import("registry.zig");
const proto = @import("proto.zig");
const frame_shm = @import("frame_shm.zig");
const InputQueue = @import("InputQueue.zig");
const Players = @import("Players.zig");
const SameSaves = @import("SameSaves.zig");
const Server = @import("Server.zig");
const Watch = @import("Watch.zig");
const term_text = @import("../term/text.zig");

const log = std.log.scoped(.control);

const Instance = @This();

pub const Config = struct {
    kind: registry.Kind,
    name: ?[]const u8 = null,
    detached: bool = false,
    playable: bool = false,
    takes_clients: bool = true,
    system: layout.System,
    env: dirs.Env,
    hooks: Hooks,
};

pub const Hooks = struct {
    ctx: *anyopaque,
    statusChangedFn: *const fn (ctx: *anyopaque, change: Change) void,
    endFn: *const fn (ctx: *anyopaque, why: proto.ExitReason) void,
};

pub const Change = enum { paused, resumed, stepped, speed };

const Step = struct {
    from: Server.Ref,
    target: u64,
    cut: u64,
};

const Save = struct {
    what: enum { state, sram },
    from: Server.Ref,
    token: GameSaves.Token,
    path: []const u8,
    frame: u64,
};

const Watching = struct {
    from: Server.Ref,
    watch: Watch,
};

const Told = struct {
    from: Server.Ref,
    status: ?proto.Status = null,
    stats_at: i96 = 0,
    notices: u32,
};

const stats_period_ns = 250 * std.time.ns_per_ms;
const inline_overhead = 1024;
const max_sound_waiting_s = 0.25;
const ending_patience: Io.Duration = .fromSeconds(10);

pinned: Pinned = .{},
gpa: Allocator,
io: Io,
engine: *Engine,
saves: *GameSaves,
hooks: Hooks,
memory: Memory,
arena: std.heap.ArenaAllocator,
run: rundir.RunDir,
claim: registry.Claim,
meta: registry.Metadata,
server: Server,
shm: ?frame_shm.Writer,
queue: InputQueue = .{},
players: Players,
takes_clients: bool,
steps: [Server.max_clients]?Step = @splat(null),
file_saves: [Server.max_clients]?Save = @splat(null),
watches: [Server.max_clients]?Watching = @splat(null),
told: [Server.max_clients]?Told = @splat(null),
sound: std.ArrayList(i16) = .empty,
sound_at: u64 = 0,
notice: term_text.Message(256) = .{},
notices: u32 = 0,
last_token: GameSaves.Token = 0,
shown: u64 = 0,
published: ?struct { seq: u64, at: proto.ShmFrame } = null,
publish_failed: bool = false,
farewell_patience: Io.Duration = .fromMilliseconds(500),
covered: bool = false,
same_saves: SameSaves = undefined,
started_ns: i96,
now: i96,

pub fn start(i: *Instance, gpa: Allocator, io: Io, engine: *Engine, saves: *GameSaves, cfg: Config, now: i96, diag: *host.Diagnostic) error{ OutOfMemory, CantServe, NameTaken }!void {
    i.* = .{
        .gpa = gpa,
        .io = io,
        .engine = engine,
        .saves = saves,
        .hooks = cfg.hooks,
        .memory = .{ .system = cfg.system },
        .arena = .init(gpa),
        .run = undefined,
        .claim = undefined,
        .meta = undefined,
        .server = undefined,
        .shm = null,
        .players = .init(.{ .playable = cfg.playable, .paused = engine.paused() }),
        .takes_clients = cfg.takes_clients,
        .started_ns = now,
        .now = now,
    };
    errdefer i.arena.deinit();
    const arena = i.arena.allocator();

    i.run = switch (try rundir.open(gpa, io, cfg.env)) {
        .ok => |r| r,
        .err => |f| {
            defer f.deinit(gpa);
            diag.set("{f}", .{f});
            return error.CantServe;
        },
    };
    errdefer i.run.deinit(gpa, io);

    i.claim = registry.claim(gpa, io, i.run.dir, cfg.name) catch |err| return i.cantServe(cfg.name, err, diag);
    errdefer i.claim.release();

    const socket = try fs_path.join(arena, i.run.path, &i.claim.fileName(.sock), builtin.os.tag);
    i.server = Server.init(gpa, socket) catch |err| return i.cantServe(cfg.name, err, diag);
    errdefer i.server.deinit();

    const g = host.avInfo().geometry;
    i.shm = frame_shm.Writer.create(io, i.run.dir, i.claim.fileName(.frame), g.max_width, g.max_height) catch |err| shm: {
        log.warn("no shared-memory frames: {s}", .{reason.of(err)});
        break :shm null;
    };
    errdefer if (i.shm) |*s| s.close();

    i.meta = .{
        .id = try arena.dupe(u8, &i.claim.id),
        .name = if (cfg.name) |n| try arena.dupe(u8, n) else null,
        .pid = temui_log.pid(),
        .kind = cfg.kind,
        .detached = cfg.detached,
        .playable = cfg.playable,
        .saves = if (saves.sramPath()) |p| try utf8(arena, p) else null,
        .frame_limit = engine.frame_limit,
        .protocol = proto.version,
        .temui = build_options.version,
        .rom = try romPath(arena, io),
        .core = try utf8(arena, host.systemInfo().name),
        .system = if (cfg.system == .other) null else @tagName(cfg.system),
        .started = Io.Clock.real.now(io).toSeconds(),
        .socket = socket,
    };
    i.claim.publish(gpa, i.meta) catch |err| return i.cantServe(cfg.name, err, diag);
    engine.queue = &i.queue;
    i.pinned.pin();
    log.info("instance {s}: listening on {s}", .{ i.meta.id, socket });
}

fn cantServe(i: *const Instance, name: ?[]const u8, err: anyerror, diag: *host.Diagnostic) error{ OutOfMemory, CantServe, NameTaken } {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NameTaken => {
            diag.set("another instance is already named '{s}'", .{name.?});
            return error.NameTaken;
        },
        error.InvalidName => diag.set("'{s}' can't be an instance's name: use at most {d} of a-z, 0-9, _ and -", .{ name.?, registry.max_name }),
        error.RegistryBusy => diag.set("the runtime directory {s} stays locked by another temui", .{i.run.path}),
        else => diag.set("cannot register in the runtime directory {s}: {s}", .{ i.run.path, reason.of(err) }),
    }
    return error.CantServe;
}

fn romPath(arena: Allocator, io: Io) Allocator.Error![]const u8 {
    const p = host.romPath();
    if (fs_path.isAbsolute(p, builtin.os.tag)) return utf8(arena, p);
    const cwd = std.process.currentPathAlloc(io, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return utf8(arena, p),
    };
    return utf8(arena, try fs_path.join(arena, cwd, p, builtin.os.tag));
}

fn utf8(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    return arena.print("{f}", .{std.unicode.fmtUtf8(s)});
}

pub fn governSaves(i: *Instance, interrupted: *const fn () bool) void {
    i.pinned.assertNotMoved();
    i.same_saves = .{
        .gpa = i.gpa,
        .io = i.io,
        .dir = i.run.dir,
        .id = i.claim.id,
        .saves = i.meta.saves orelse return,
        .rom = i.meta.rom,
    };
    i.saves.govern(i.same_saves.others(), i.same_saves.waitForEnding(ending_patience, interrupted));
}

pub fn beginEnding(i: *Instance) void {
    if (i.meta.ending) return;
    i.server.flushAll();
    i.saves.beforeEnding();
    i.meta.ending = true;
    i.claim.republish(i.gpa, i.meta) catch |err| log.warn("instance {s}: can't mark its entry as ending: {s}", .{ i.meta.id, reason.of(err) });
}

pub fn stop(i: *Instance, why: proto.ExitReason) void {
    i.pinned.assertNotMoved();
    i.settleSteps(.exiting);
    i.saves.settle();
    i.settleSaves();
    for (0..i.watches.len) |slot| {
        if (i.watches[slot]) |*w| if (w.watch.skipped > 0) i.server.queueLastRam(w.from, .{ .ram = i.sampled(&w.watch) });
        i.endWatch(slot);
    }
    i.server.farewell(i.io, .{ .reason = why, .frame = i.engine.frame_number }, i.farewell_patience);
    i.engine.queue = null;
    i.engine.after_frame = null;
    i.engine.socket_input = @splat(@splat(false));
    i.engine.client_input = @splat(@splat(false));
    if (i.shm) |*s| s.close();
    log.info("instance {s}: gone ({t}, frame {d})", .{ i.meta.id, why, i.engine.frame_number });
    i.claim.release();
    i.server.deinit();
    i.queue.deinit(i.gpa);
    i.sound.deinit(i.gpa);
    i.run.deinit(i.gpa, i.io);
    i.arena.deinit();
    i.* = undefined;
}

pub fn service(i: *Instance, now: i96) void {
    i.pinned.assertNotMoved();
    i.now = now;
    i.server.service(now, .{ .ctx = i, .handleFn = handle, .goneFn = clientGone });
}

pub fn tick(i: *Instance, now: i96) void {
    i.pinned.assertNotMoved();
    i.sendFrames(now);
    i.sendSound();
    i.settleSteps(.running);
    i.settleSaves();
    i.settleWatches();
    i.server.flushRam();
    i.tellClients(now);
}

pub fn nextDeadline(i: *const Instance) ?i96 {
    const e = i.engine;
    var at_ns: ?i96 = null;
    for (i.told) |slot| if (slot) |t| {
        const old = t.status orelse continue;
        if (!i.server.takesStatus(t.from)) continue;
        if (e.paused() and old.stats.frame == e.frame_number and old.stats.fps == 0) continue;
        at_ns = @min(at_ns orelse t.stats_at, t.stats_at);
    };
    return at_ns;
}

fn tellClients(i: *Instance, now: i96) void {
    if (!i.takes_clients) return;
    if (i.saves.notice.take()) |n| {
        i.notice.set("{f}", .{std.unicode.fmtUtf8(n)});
        i.notices +%= 1;
    }
    for (&i.told) |*slot| if (slot.*) |*t| {
        if (!i.players.has(t.from)) {
            slot.* = null;
            continue;
        }
        if (!i.server.takesStatus(t.from)) continue;
        var new = i.status(t.from, now);
        const noticed = t.notices != i.notices;
        if (t.status) |old| {
            var but_stats = new;
            but_stats.stats = old.stats;
            const stats_due = now >= t.stats_at and !std.meta.eql(new.stats, old.stats);
            if (!noticed and !stats_due and std.meta.eql(but_stats, old)) continue;
        }
        t.* = .{ .from = t.from, .status = new, .stats_at = now + stats_period_ns, .notices = i.notices };
        if (noticed) new.notice = i.notice.message();
        i.server.sendStatus(t.from, new);
    };
}

fn status(i: *const Instance, to: Server.Ref, now: i96) proto.Status {
    const e = i.engine;
    const p = &i.players;
    return .{
        .mode = i.mode(),
        .paused = e.paused(),
        .paused_by = if (!e.paused()) null else if (i.covered) .panel else p.pausedBy() orelse .pause,
        .speed = .{ .value = e.speed() },
        .aspect_ratio = e.aspect(),
        .core_fps = e.pacer.fps,
        .clients = p.count(),
        .panel_elsewhere = p.panelElsewhere(to),
        .sound = if (p.soundOwner()) |owner| if (std.meta.eql(owner, to)) .here else .elsewhere else null,
        .saving = if (i.saves.automatic()) |a| .{ .sram = a.sram, .state = a.state, .off = a.off } else null,
        .stats = .{ .frame = e.frame_number, .fps = e.stats().rates(now).emulated_fps, .rebases = e.stats().rebases },
    };
}

fn mode(i: *const Instance) ?proto.Mode {
    return if (i.players.playable) i.players.mode else null;
}

pub fn setCovered(i: *Instance, covered: bool, now: i96) void {
    i.covered = covered;
    if (!covered) return;
    if (i.engine.paused()) i.engine.apply(.pause, now);
    i.settleSteps(.running);
}

fn isCovered(i: *const Instance) bool {
    return i.covered or i.players.covered();
}

fn followPlayers(i: *Instance) void {
    const e = i.engine;
    e.client_input = i.players.input();
    i.followHook();
    const paused = i.players.paused();
    const cuts_step = i.players.covered() and e.pacer.step_credit > 0;
    if (paused == e.paused() and !cuts_step) return;
    e.apply(if (paused) .pause else .@"resume", i.now);
    i.settleSteps(.running);
    i.changed(if (paused) .paused else .resumed);
}

fn clientGone(ctx: *anyopaque, who: Server.Ref) void {
    const i: *Instance = @ptrCast(@alignCast(ctx));
    const left = i.players.drop(who);
    if (left == .not_joined) return;
    log.info("client {d} is gone without leaving; {d} left", .{ who.number, i.players.count() });
    if (left == .last_detached) i.saves.detach();
    i.followPlayers();
}

fn settleSteps(i: *Instance, end: enum { running, exiting }) void {
    const e = i.engine;
    for (&i.steps) |*slot| {
        const s = slot.* orelse continue;
        const cut = s.cut != e.pacer.steps_cut;
        if (!cut and e.frame_number >= s.target) {
            i.server.finish(s.from, .{ .ok = .{ .step = .{ .frame = e.frame_number } } });
        } else if (cut or end == .exiting) {
            i.server.finish(s.from, .{ .failed = .{
                .code = .invalid_state,
                .message = if (end == .exiting)
                    "the instance exits before the step's last frame"
                else if (i.isCovered())
                    "the game was covered before the step's last frame"
                else if (e.paused())
                    "the game was paused again before the step's last frame"
                else
                    "the game was resumed before the step's last frame",
                .frame = e.frame_number,
            } });
        } else continue;
        slot.* = null;
    }
}

fn settleSaves(i: *Instance) void {
    while (i.saves.takeResult()) |r| {
        const slot = for (&i.file_saves) |*slot| {
            if (slot.*) |s| if (s.token == r.token) break slot;
        } else continue;
        const s = slot.*.?;
        defer {
            i.gpa.free(s.path);
            slot.* = null;
        }
        if (r.err) |err| {
            var buf: [256]u8 = undefined;
            const message = std.mem.print(&buf, "the file couldn't be written: {s}", .{reason.of(err)}) catch "the file couldn't be written";
            i.server.finish(s.from, refuse(.io_error, message));
        } else i.server.finish(s.from, .{ .ok = switch (s.what) {
            .state => .{ .save_state = .{ .path = s.path, .frame = s.frame } },
            .sram => .{ .export_sram = .{ .path = s.path, .frame = s.frame } },
        } });
    }
}

fn followHook(i: *Instance) void {
    const wanted = i.players.soundOwner() != null or for (i.watches) |w| {
        if (w != null) break true;
    } else false;
    i.engine.after_frame = if (wanted) .{ .ctx = i, .run = afterFrame } else null;
}

fn afterFrame(ctx: *anyopaque, ran: Engine.Ran) void {
    const i: *Instance = @ptrCast(@alignCast(ctx));
    i.keepSound(ran);
    for (&i.watches, 0..) |*slot, n| if (slot.*) |*w| {
        const event = i.sampled(&w.watch);
        if (w.watch.due() and i.queueRam(n, event) == .dropped) w.watch.skipped += 1;
    };
}

fn keepSound(i: *Instance, ran: Engine.Ran) void {
    const e = i.engine;
    if (e.paused() or !e.speed().eql(.normal) or ran.samples.len == 0) return;
    if (i.players.soundOwner() == null) return;
    if (i.sound.items.len == 0) i.sound_at = ran.position;
    i.sound.appendSlice(i.gpa, ran.samples) catch {
        log.warn("out of memory: {d} samples of sound are lost", .{(i.sound.items.len + ran.samples.len) / 2});
        i.sound.clearRetainingCapacity();
    };
}

fn sendSound(i: *Instance) void {
    if (i.sound.items.len == 0) return;
    defer i.sound.clearRetainingCapacity();
    const owner = i.players.soundOwner() orelse return;
    const rate = soundRate() orelse return;
    i.server.sendSound(owner, .{
        .frame = i.engine.frame_number,
        .position = i.sound_at,
        .sample_rate = rate,
        .data = .{ .bytes = std.mem.sliceAsBytes(i.sound.items) },
    }, maxSoundWaiting(rate));
}

fn maxSoundWaiting(rate: f64) usize {
    const samples: usize = @trunc(@min(rate, std.math.maxInt(u32)) * max_sound_waiting_s);
    return std.base64.standard.Encoder.calcSize(samples * 2 * @sizeOf(i16));
}

fn soundRate() ?f64 {
    const hz = host.avInfo().timing.sample_rate;
    return if (Output.usableRate(hz)) hz else null;
}

fn settleWatches(i: *Instance) void {
    const e = i.engine;
    const idle = e.limitReached() or (e.paused() and e.pacer.step_credit == 0);
    for (&i.watches, 0..) |*slot, n| if (slot.*) |*w| {
        if (!i.server.watching(w.from)) {
            i.endWatch(n);
        } else if (idle and w.watch.skipped > 0) _ = i.queueRam(n, i.sampled(&w.watch));
    };
}

fn queueRam(i: *Instance, slot: usize, event: proto.Ram) Server.Queued {
    const w = &i.watches[slot].?;
    const queued = i.server.queueRam(w.from, .{ .ram = event });
    switch (queued) {
        .queued => w.watch.sent(),
        .dropped => {},
        .not_watching => i.endWatch(slot),
    }
    return queued;
}

fn sampled(i: *const Instance, w: *Watch) proto.Ram {
    return .{ .frame = i.engine.frame_number, .skipped = w.skipped, .data = w.sample(i.memory) };
}

fn startWatch(i: *Instance, arena: Allocator, from: Server.Ref, a: proto.WatchRam) Allocator.Error!Server.Answer {
    const places = try arena.alloc(Watch.Place, a.reads.len);
    for (places, a.reads, 0..) |*p, x, n| {
        if (try i.ramProblem(arena, x.space, x.addr, x.len, .read)) |f| return refuseEntry(arena, "reads", n, f);
        p.* = .{ .space = spaceOf(x.space).?, .addr = x.addr, .len = @intCast(x.len) };
    }
    var new: Watch = try .init(i.gpa, places, a.on_change);
    errdefer new.deinit(i.gpa);
    const data = try arena.dupe(?proto.Bytes, new.sample(i.memory));
    new.sent();
    new.skipped = i.endWatchOf(from);
    i.watches[from.slot] = .{ .from = from, .watch = new };
    i.server.watch(from);
    i.followHook();
    return .{ .ok = .{ .watch_ram = .{ .frame = i.engine.frame_number, .data = data } } };
}

fn endWatchOf(i: *Instance, from: Server.Ref) u64 {
    const w = if (i.watches[from.slot]) |*w| w else return 0;
    const skipped = if (w.from.number == from.number) w.watch.skipped else 0;
    i.endWatch(from.slot);
    return skipped;
}

fn endWatch(i: *Instance, slot: usize) void {
    if (i.watches[slot]) |*w| w.watch.deinit(i.gpa) else return;
    i.watches[slot] = null;
    i.followHook();
}

fn sendFrames(i: *Instance, now: i96) void {
    const seq = i.engine.frameSeq();
    if (seq != i.shown and i.engine.frame().rgb.len > 0) {
        i.shown = seq;
        i.server.newPicture();
    }
    i.server.game_fps = i.engine.pacer.runningRate();
    if (!i.server.frameDue(now)) return;
    const at_slot: ?proto.ShmFrame = i.publish() catch |err| failed: {
        if (!i.publish_failed) log.warn("no frame events: can't put the frame into shared memory: {s}", .{reason.of(err)});
        break :failed null;
    };
    i.publish_failed = at_slot == null;
    i.server.sendFrame(now, at_slot);
}

fn publish(i: *Instance) !proto.ShmFrame {
    const shm = if (i.shm) |*s| s else return error.NoFrameFile;
    const seq = i.engine.frameSeq();
    if (i.published) |p| if (p.seq == seq) return p.at;
    const new = try shm.publish(i.engine.frame(), i.engine.frame_number);
    i.published = .{ .seq = seq, .at = new };
    return new;
}

fn handle(ctx: *anyopaque, arena: Allocator, from: Server.Ref, args: proto.Args) Allocator.Error!Server.Answer {
    const i: *Instance = @ptrCast(@alignCast(ctx));
    const e = i.engine;
    switch (args) {
        .hello => return .{ .ok = .{ .hello = .{ .temui = build_options.version, .instance = i.meta } } },
        .info => return .{ .ok = .{ .info = try i.info(arena, from) } },
        .pause => {
            i.players.pause();
            e.apply(.pause, i.now);
            i.settleSteps(.running);
            i.changed(.paused);
            return .{ .ok = .{ .pause = i.at() } };
        },
        .@"resume" => {
            if (i.covered) return refuse(.invalid_state, covered_text);
            i.players.unpause() catch return refuse(.invalid_state, covered_text);
            e.apply(.@"resume", i.now);
            i.settleSteps(.running);
            i.changed(.resumed);
            return .{ .ok = .{ .@"resume" = i.at() } };
        },
        .step => |a| return i.step(from, a.n),
        .set_speed => |a| {
            e.apply(.{ .set_speed = a.target(e.speed()) }, i.now);
            i.changed(.speed);
            return .{ .ok = .{ .set_speed = .{ .speed = .{ .value = e.speed() } } } };
        },
        .set_input => |a| {
            i.queue.put(i.gpa, e.frame_number, @intCast(a.port), a.buttons.down, a.frame) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FrameInPast => return refuse(.frame_in_past, try arena.print("frame {d} isn't ahead: the last frame run is {d}", .{ a.frame.?, e.frame_number })),
                error.QueueFull => return refuse(.queue_full, std.fmt.comptimePrint("{d} inputs are waiting already", .{InputQueue.cap})),
            };
            return .{ .ok = .{ .set_input = .{ .frame = a.frame orelse e.frame_number + 1 } } };
        },
        .kill => |a| return i.kill(arena, from, a.force),
        .save_state => |a| return i.saveState(arena, from, a.target()),
        .load_state => |a| return i.loadState(arena, a.target()),
        .list_states => return i.listStates(arena),
        .delete_state => |a| return i.deleteState(arena, a.target()),
        .reset => {
            i.saves.writeSram();
            e.apply(.reset, i.now);
            return .{ .ok = .{ .reset = i.at() } };
        },
        .export_sram => |a| return i.exportSram(arena, from, a.path, a.replace),
        .import_sram => |a| return i.importSram(arena, a.path),
        .memory => return .{ .ok = .{ .memory = .{ .spaces = try i.listSpaces(arena) } } },
        .read_ram => |a| {
            if (try i.ramProblem(arena, a.space, a.addr, a.len, .read)) |f| return .{ .failed = f };
            return .{ .ok = .{ .read_ram = .{ .frame = e.frame_number, .data = try i.readChecked(arena, a) } } };
        },
        .write_ram => |a| {
            if (try i.ramProblem(arena, a.space, a.addr, a.data.bytes.len, .write)) |f| return .{ .failed = f };
            i.writeChecked(a);
            return .{ .ok = .{ .write_ram = i.at() } };
        },
        .batch_ram => |a| return i.batch(arena, a),
        .watch_ram => |a| return i.startWatch(arena, from, a),
        .unwatch_ram => {
            i.server.unwatch(from);
            return .{ .ok = .{ .unwatch_ram = .{ .frame = e.frame_number, .skipped = i.endWatchOf(from) } } };
        },
        .grab_frame => |a| return i.grab(arena, a.transport),
        .attach => |a| {
            if (i.shm == null) return refuse(.unsupported, no_shm_text);
            i.server.attach(from, a.fps, i.now);
            return .{ .ok = .{ .attach = .{ .fps = a.fps, .viewers = i.server.viewers() } } };
        },
        .set_viewer_fps => |a| {
            if (!i.server.setFps(from, a.fps, i.now)) return refuse(.invalid_state, "this connection isn't attached");
            return .{ .ok = .{ .set_viewer_fps = .{ .fps = a.fps, .viewers = i.server.viewers() } } };
        },
        .detach => {
            i.server.detach(from);
            return .{ .ok = .{ .detach = .{ .viewers = i.server.viewers() } } };
        },
        .join => |a| {
            if (!i.takes_clients) return refuse(.unsupported, "this game runs in its player's terminal, so it can't be joined");
            i.players.join(from, a.can_play) catch return refuse(.invalid_state, "the instance is ending");
            log.info("client {d} joined; {d} now", .{ from.number, i.players.count() });
            i.server.setJoined(from, true);
            i.saves.attach(i.now);
            const known = if (i.told[from.slot]) |t| t.from.number == from.number else false;
            if (!known) i.told[from.slot] = .{ .from = from, .notices = i.notices };
            i.followPlayers();
            return .{ .ok = .{ .join = .{
                .mode = i.mode(),
                .paused = e.paused(),
                .clients = i.players.count(),
                .aspect_ratio = e.aspect(),
                .core_fps = e.pacer.fps,
            } } };
        },
        .leave => |a| {
            const left = i.players.leave(from, a.end);
            if (left == .not_joined) return refusePlay(error.NotJoined);
            log.info("client {d} left; {d} still here", .{ from.number, i.players.count() });
            if (left == .last_detached) i.saves.detach();
            i.followPlayers();
            if (left == .session_ends) i.hooks.endFn(i.hooks.ctx, .quit) else i.server.setJoined(from, false);
            return .{ .ok = .{ .leave = .{ .ended = left == .session_ends, .clients = i.players.count() } } };
        },
        .set_mode => |a| {
            _ = i.players.setMode(from, a.mode) catch |err| return refusePlay(err);
            if (a.stay_paused) |stay| i.players.setStaysPaused(stay) catch
                return refuse(.invalid_state, "the game was resumed in TUI mode, so there is no pause to keep");
            i.followPlayers();
            return .{ .ok = .{ .set_mode = .{ .mode = i.players.mode, .paused = e.paused() } } };
        },
        .hold => |a| {
            i.players.hold(from, @intCast(a.port), a.buttons.down) catch |err| return refusePlay(err);
            i.followPlayers();
            return .{ .ok = .{ .hold = .{ .frame = e.frame_number + 1 } } };
        },
        .panel => |a| {
            i.players.setPanel(from, a.open) catch |err| return refusePlay(err);
            i.followPlayers();
            return .{ .ok = .{ .panel = .{ .open = a.open, .paused = e.paused() } } };
        },
        .listen => |a| {
            const rate = soundRate();
            if (a.on and rate == null and i.players.has(from)) return refuse(.unsupported, "the core has no usable sample rate, so there is no sound");
            i.players.listen(from, a.on) catch |err| return refusePlay(err);
            i.followPlayers();
            return .{ .ok = .{ .listen = .{ .on = a.on, .sample_rate = rate } } };
        },
    }
}

const covered_text = "the game is covered by another screen, so it can't run";
const no_shm_text = "the instance has no shared-memory frame file; use grab_frame with \"inline\"";

fn refuse(code: proto.ErrorCode, message: []const u8) Server.Answer {
    return .{ .failed = .{ .code = code, .message = message } };
}

fn refusePlay(err: (Players.PlayError || error{NotInGameMode})) Server.Answer {
    return refuse(.invalid_state, switch (err) {
        error.NotJoined => "this connection hasn't joined",
        error.WatchOnly => "this instance is watch-only: it takes no player's input and has no modes",
        error.CantPlay => "this client joined with \"can_play\": false",
        error.NotInGameMode => "buttons can be held only in game mode",
    });
}

fn at(i: *const Instance) proto.At {
    return .{ .frame = i.engine.frame_number };
}

fn changed(i: *Instance, change: Change) void {
    i.hooks.statusChangedFn(i.hooks.ctx, change);
}

fn step(i: *Instance, from: Server.Ref, n: u64) Server.Answer {
    const e = i.engine;
    if (i.isCovered()) return refuse(.invalid_state, covered_text);
    if (!e.paused()) return refuse(.invalid_state, "the game is running; pause it first");
    const begin = e.frame_number + e.pacer.step_credit;
    const target = @min(begin + n, e.frame_limit orelse std.math.maxInt(u64));
    if (target > begin) e.apply(.{ .step_n = target - begin }, i.now);
    i.changed(.stepped);
    if (target <= e.frame_number) return .{ .ok = .{ .step = i.at() } };
    i.steps[from.slot] = .{ .from = from, .target = target, .cut = e.pacer.steps_cut };
    return .later;
}

fn saveState(i: *Instance, arena: Allocator, from: Server.Ref, target: layout.StateArg) Allocator.Error!Server.Answer {
    const file = i.saves.statePath(arena, target) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoSaveDir, error.SavingOff => |e| nowhere(e),
    };
    const shown_path = try utf8(i.gpa, file);
    var kept = false;
    defer if (!kept) i.gpa.free(shown_path);
    i.last_token += 1;
    i.saves.saveTo(target, i.last_token) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoSaveDir, error.SavingOff => |e| nowhere(e),
        error.Unsupported => |e| refuse(.unsupported, States.saveFailedReason(e)),
        error.SerializeFailed, error.NoDirectory => |e| fileFailed(arena, shown_path, States.saveFailedReason(e)),
    };
    kept = true;
    return i.answerOnceWritten(from, .state, shown_path);
}

fn answerOnceWritten(i: *Instance, from: Server.Ref, what: @FieldType(Save, "what"), owned_path: []const u8) Server.Answer {
    const slot = &i.file_saves[from.slot];
    if (slot.*) |old| i.gpa.free(old.path);
    slot.* = .{ .what = what, .from = from, .token = i.last_token, .path = owned_path, .frame = i.engine.frame_number };
    return .later;
}

fn listStates(i: *Instance, arena: Allocator) Allocator.Error!Server.Answer {
    const l = i.saves.listStates(arena) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoSaveDir => refuse(.no_save_dir, no_state_dir_text),
        error.SavingOff => |e| nowhere(e),
    };
    var slots: std.ArrayList(proto.StateList.InSlot) = .empty;
    for (States.unnamed, l.times) |which, t| try slots.append(arena, .{ .slot = proto.Slot.of(which).?, .time = switch (t) {
        .empty => continue,
        .saved => |at_s| at_s,
        .unreadable => null,
    } });
    const named = try arena.alloc(proto.StateList.Named, l.named.len);
    for (named, l.named) |*out, n| out.* = .{ .name = n.name, .time = n.time };
    return .{ .ok = .{ .list_states = .{ .slots = slots.items, .named = named } } };
}

fn deleteState(i: *Instance, arena: Allocator, target: layout.StateArg) Allocator.Error!Server.Answer {
    const file = i.saves.statePath(arena, target) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoSaveDir => refuse(.no_save_dir, no_state_dir_text),
        error.SavingOff => |e| nowhere(e),
    };
    const shown_path = try utf8(arena, file);
    i.saves.deleteState(target.which) catch |err| return switch (err) {
        error.NoSaveDir => refuse(.no_save_dir, no_state_dir_text),
        error.SavingOff => nowhere(error.SavingOff),
        error.Empty => fileFailed(arena, shown_path, States.loadFailedReason(error.Empty)),
        else => fileFailed(arena, shown_path, reason.of(err)),
    };
    return .{ .ok = .{ .delete_state = .{ .path = shown_path } } };
}

const no_state_dir_text = "this run has no save directory: start it with --persist";

fn exportSram(i: *Instance, arena: Allocator, from: Server.Ref, path: []const u8, replace: bool) Allocator.Error!Server.Answer {
    const owned_path = try i.gpa.dupe(u8, path);
    var kept = false;
    defer if (!kept) i.gpa.free(owned_path);
    i.last_token += 1;
    i.saves.exportSram(path, replace, i.last_token) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoSram => |e| refuse(.unsupported, GameSaves.exportFailedReason(e)),
        error.Exists => refuse(.exists, try arena.print("{s} exists already; send \"replace\": true to replace it", .{path})),
        error.IsDirectory, error.NoDirectory => |e| fileFailed(arena, path, GameSaves.exportFailedReason(e)),
    };
    kept = true;
    return i.answerOnceWritten(from, .sram, owned_path);
}

fn importSram(i: *Instance, arena: Allocator, path: []const u8) Allocator.Error!Server.Answer {
    const got = i.saves.importSram(path, i.engine, i.now) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoSram => |e| refuse(.unsupported, GameSaves.importFailedReason(e)),
        else => |e| fileFailed(arena, path, GameSaves.importFailedReason(e)),
    };
    return .{ .ok = .{ .import_sram = .{ .path = path, .frame = i.engine.frame_number, .file_size = got.file_size, .sram_size = got.sram_size } } };
}

fn loadState(i: *Instance, arena: Allocator, target: layout.StateArg) Allocator.Error!Server.Answer {
    const file = i.saves.statePath(arena, target) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoSaveDir, error.SavingOff => |e| nowhere(e),
    };
    const shown_path = try utf8(arena, file);
    i.saves.loadFrom(target, i.engine) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoSaveDir, error.SavingOff => |e| nowhere(e),
        error.Unsupported => |e| refuse(.unsupported, States.loadFailedReason(e)),
        else => |e| fileFailed(arena, shown_path, States.loadFailedReason(e)),
    };
    return .{ .ok = .{ .load_state = .{ .path = shown_path, .frame = i.engine.frame_number } } };
}

fn nowhere(err: error{ NoSaveDir, SavingOff }) Server.Answer {
    return switch (err) {
        error.NoSaveDir => refuse(.no_save_dir, "this run has no save directory: give a 'path', or start it with --persist"),
        error.SavingOff => refuse(.io_error, "saving is off for this game; the instance's log says why"),
    };
}

fn fileFailed(arena: Allocator, path: []const u8, why: []const u8) Allocator.Error!Server.Answer {
    return refuse(.io_error, try arena.print("{s}: {s}", .{ path, why }));
}

fn ramProblem(i: *const Instance, arena: Allocator, space: []const u8, addr: u64, len: u64, access: Memory.Access) Allocator.Error!?proto.Failure {
    const p = (if (spaceOf(space)) |s| i.memory.check(s, addr, len, access) else Memory.Problem.no_such_space) orelse return null;
    return switch (p) {
        .no_such_space => .{ .code = .unsupported, .message = try arena.print("there is no memory space '{s}' here", .{term_text.utf8Cut(space, 64)}) },
        .out_of_range => |r| .{ .code = .out_of_range, .message = try arena.print("{s} has {d} bytes; {d} at {d} go past its end", .{ space, r.size, len, addr }) },
        .unmapped => |a| .{ .code = .unmapped, .message = try arena.print("nothing is mapped at 0x{X} in {s}", .{ a, space }) },
        .read_only => |a| .{ .code = .read_only, .message = try arena.print("{s} is read-only at 0x{X}", .{ space, a }) },
    };
}

fn readChecked(i: *const Instance, arena: Allocator, a: proto.RamRead) Allocator.Error!proto.Bytes {
    const out = try arena.alloc(u8, @intCast(a.len));
    if (i.memory.read(spaceOf(a.space).?, a.addr, out)) |_| unreachable;
    return .{ .bytes = out };
}

fn writeChecked(i: *const Instance, a: proto.RamBytes) void {
    if (i.memory.write(spaceOf(a.space).?, a.addr, a.data.bytes)) |_| unreachable;
}

fn spaceOf(name: []const u8) ?Memory.Space {
    return std.meta.stringToEnum(Memory.Space, name);
}

fn batch(i: *const Instance, arena: Allocator, a: proto.BatchRam) Allocator.Error!Server.Answer {
    const expect = a.expect orelse &.{};
    const reads = a.reads orelse &.{};
    const writes = a.writes orelse &.{};
    for (expect, 0..) |x, n| if (try i.ramProblem(arena, x.space, x.addr, x.data.bytes.len, .read)) |f| return refuseEntry(arena, "expect", n, f);
    for (reads, 0..) |x, n| if (try i.ramProblem(arena, x.space, x.addr, x.len, .read)) |f| return refuseEntry(arena, "reads", n, f);
    for (writes, 0..) |x, n| if (try i.ramProblem(arena, x.space, x.addr, x.data.bytes.len, .write)) |f| return refuseEntry(arena, "writes", n, f);

    const frame = i.engine.frame_number;
    for (expect) |x| if (!i.memory.equal(spaceOf(x.space).?, x.addr, x.data.bytes))
        return .{ .ok = .{ .batch_ram = .{ .frame = frame, .matched = false } } };
    const data = try arena.alloc(proto.Bytes, reads.len);
    for (data, reads) |*d, x| d.* = try i.readChecked(arena, x);
    for (writes) |x| i.writeChecked(x);
    return .{ .ok = .{ .batch_ram = .{ .frame = frame, .matched = true, .data = data } } };
}

fn refuseEntry(arena: Allocator, list: []const u8, index: usize, f: proto.Failure) Allocator.Error!Server.Answer {
    return refuse(f.code, try arena.print("'{s}'[{d}]: {s}", .{ list, index, f.message }));
}

fn grab(i: *Instance, arena: Allocator, transport: proto.Transport) Allocator.Error!Server.Answer {
    const f = i.engine.frame();
    if (f.rgb.len == 0) return refuse(.invalid_state, "the game hasn't shown a frame yet");
    switch (transport) {
        .@"inline" => return inlineFrame(f, i.engine.frame_number),
        .shm => {
            if (i.shm == null) return refuse(.unsupported, no_shm_text);
            const new = i.publish() catch |err|
                return refuse(.io_error, try arena.print("can't put the frame into shared memory: {s}", .{reason.of(err)}));
            return .{ .ok = .{ .grab_frame = .{ .shm = new } } };
        },
    }
}

fn inlineFrame(f: host.Frame, number: u64) Server.Answer {
    if (std.base64.standard.Encoder.calcSize(f.rgb.len) > proto.max_output - inline_overhead)
        return refuse(.unsupported, "the frame is too big for an inline reply; use \"shm\"");
    return .{ .ok = .{ .grab_frame = .{ .@"inline" = .{
        .frame = number,
        .width = @intCast(f.width),
        .height = @intCast(f.height),
        .data = .{ .bytes = f.rgb },
    } } } };
}

fn kill(i: *Instance, arena: Allocator, from: Server.Ref, force: bool) Allocator.Error!Server.Answer {
    var others: u32 = 0;
    for (0..Server.max_clients) |slot| {
        if (slot != from.slot and (i.server.viewing(slot) or i.players.clients[slot] != null)) others += 1;
    }
    if (others > 0 and !force) return .{ .failed = .{
        .code = .in_use,
        .message = try arena.print("{d} other client{s} watching it; send \"force\": true to end it anyway", .{ others, if (others == 1) " is" else "s are" }),
        .viewers = others,
    } };
    log.info("instance {s}: killed by client {d}", .{ i.meta.id, from.number });
    i.hooks.endFn(i.hooks.ctx, .kill);
    return .{ .ok = .{ .kill = i.at() } };
}

fn info(i: *Instance, arena: Allocator, from: Server.Ref) Allocator.Error!proto.Info {
    const e = i.engine;
    const m = &i.meta;
    return .{
        .id = m.id,
        .name = m.name,
        .pid = m.pid,
        .kind = m.kind,
        .detached = m.detached,
        .playable = m.playable,
        .rom = m.rom,
        .core = m.core,
        .system = m.system,
        .frame = e.frame_number,
        .frame_limit = e.frame_limit,
        .progress = if (e.frame_limit) |n| progress(e.frame_number, n) else null,
        .paused = e.paused(),
        .covered = i.isCovered(),
        .speed = .{ .value = e.speed() },
        .fps = e.stats().rates(i.now).emulated_fps,
        .uptime = @as(f64, @floatFromInt(@max(i.now - i.started_ns, 0))) / std.time.ns_per_s,
        .viewers = i.server.viewers(),
        .you_attached = i.server.attached(from),
        .persist = if (i.saves.saveDir()) |d| try utf8(arena, d) else null,
        .spaces = try i.spaceSizes(arena),
        .transports = if (i.shm != null) &.{ "shm", "inline" } else &.{"inline"},
        .aspect_ratio = e.aspect(),
        .core_fps = e.pacer.fps,
    };
}

fn progress(frame: u64, limit: u64) f64 {
    if (frame >= limit) return 1;
    return @as(f64, @floatFromInt(frame)) / @as(f64, @floatFromInt(limit));
}

fn spaceSizes(i: *const Instance, arena: Allocator) Allocator.Error![]const proto.SpaceInfo {
    var list: std.ArrayList(proto.SpaceInfo) = .empty;
    for (std.enums.values(Memory.Space)) |s| {
        try list.append(arena, .{ .space = @tagName(s), .size = i.memory.size(s) orelse continue });
    }
    return list.items;
}

fn listSpaces(i: *const Instance, arena: Allocator) Allocator.Error![]const proto.SpaceInfo {
    const all = try i.memory.list(arena);
    const out = try arena.alloc(proto.SpaceInfo, all.len);
    for (out, all) |*o, s| o.* = .{
        .space = @tagName(s.space),
        .size = s.size,
        .read_only = if (s.read_only) true else null,
        .source = if (s.bus) |b| @tagName(b.source) else null,
        .ranges = if (s.bus) |b| b.ranges else null,
    };
    return out;
}

const testing = std.testing;
const time = @import("../time.zig");
const logs = @import("../testing/logs.zig");
const tmp_mod = @import("../testing/tmp.zig");
const testcore = @import("testcore_spec");
const wait = @import("../testing/wait.zig");
const rep = @import("../testing/strings.zig").rep;
const Client = @import("../testing/ControlClient.zig");
const ms = std.time.ns_per_ms;

const Fixture = struct {
    tmp: testing.TmpDir,
    dir: []u8,
    fc: time.FakeClock = .{ .per_read = ms },
    engine: Engine = undefined,
    notice: GameSaves.Notice = .{},
    saves: GameSaves = undefined,
    i: Instance = undefined,
    loop: Client.Loop = undefined,
    diag: host.Diagnostic = .{},
    changes: std.ArrayList(Change) = .empty,
    kills: u32 = 0,
    quits: u32 = 0,
    ticking: bool = true,
    budget: u64 = 4 * ms,
    system: layout.System = undefined,
    playable: bool = false,
    takes_clients: bool = true,

    const Options = struct {
        name: ?[]const u8 = null,
        paused: bool = true,
        frame_limit: ?u64 = null,
        system: layout.System = .snes,
        saves: enum { off, on, read_only } = .off,
        playable: bool = false,
        takes_clients: bool = true,
        core: []const env.Override = &.{},
    };

    fn init(f: *Fixture, o: Options) !void {
        f.* = .{ .tmp = testing.tmpDir(.{}), .dir = undefined, .system = o.system };
        errdefer f.tmp.cleanup();
        const root = try f.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(root);
        f.dir = try Io.Dir.path.join(testing.allocator, &.{ root, "r" });
        errdefer testing.allocator.free(f.dir);
        try host.loadTestCore(o.core);
        errdefer host.unload();
        f.engine = .init(f.fc.clock(), .{ .paused = o.paused });
        f.engine.frame_limit = o.frame_limit;
        f.saves = .init(testing.allocator, testing.io, &f.notice);
        errdefer f.saves.close();
        if (o.saves != .off) {
            const dir = try Io.Dir.path.join(testing.allocator, &.{ root, "saves" });
            defer testing.allocator.free(dir);
            const core_dir = try f.saves.open(.{ .dir = dir, .system = .snes, .read_only = o.saves == .read_only }, "/r/Game.sfc");
            if (core_dir) |d| testing.allocator.free(d);
            try f.saves.start(f.fc.t);
        }
        f.playable = o.playable;
        f.takes_clients = o.takes_clients;
        try f.begin(o.name);
    }

    fn begin(f: *Fixture, name: ?[]const u8) !void {
        try f.i.start(testing.allocator, testing.io, &f.engine, &f.saves, .{
            .kind = .run,
            .name = name,
            .playable = f.playable,
            .takes_clients = f.takes_clients,
            .system = f.system,
            .env = .{ .temui_runtime_dir = f.dir },
            .hooks = .{ .ctx = f, .statusChangedFn = noteChange, .endFn = noteEnd },
        }, f.fc.t, &f.diag);
        f.loop = .{ .server = &f.i.server, .ctx = f, .turnFn = turn };
    }

    fn stop(f: *Fixture, why: proto.ExitReason) void {
        f.i.stop(why);
        f.loop.server = null;
    }

    fn deinit(f: *Fixture) void {
        if (f.loop.server != null) f.stop(.kill);
        f.saves.close();
        host.unload();
        f.changes.deinit(testing.allocator);
        testing.allocator.free(f.dir);
        f.tmp.cleanup();
    }

    fn noteChange(ctx: *anyopaque, change: Change) void {
        const f: *Fixture = @ptrCast(@alignCast(ctx));
        f.changes.append(testing.allocator, change) catch @panic("out of memory");
    }

    fn noteEnd(ctx: *anyopaque, why: proto.ExitReason) void {
        const f: *Fixture = @ptrCast(@alignCast(ctx));
        switch (why) {
            .kill => f.kills += 1,
            .quit => f.quits += 1,
            else => unreachable,
        }
    }

    fn turn(ctx: *anyopaque) anyerror!void {
        const f: *Fixture = @ptrCast(@alignCast(ctx));
        f.i.service(f.fc.t);
        f.saves.tick(f.fc.t);
        if (f.ticking) _ = try f.engine.tick(f.fc.t, f.budget);
        f.i.tick(f.fc.t);
    }

    fn jsonPath(f: *Fixture, sub: []const u8) ![]u8 {
        const root = Io.Dir.path.dirname(f.dir).?;
        const p = try fs_path.join(testing.allocator, root, sub, builtin.os.tag);
        defer testing.allocator.free(p);
        return std.json.Stringify.valueAlloc(testing.allocator, p, .{});
    }

    fn askf(_: *Fixture, c: *Client, comptime fmt: []const u8, args: anytype, part: []const u8) !void {
        const r = try testing.allocator.print(fmt ++ "\n", args);
        defer testing.allocator.free(r);
        try c.send(r);
        try c.expect(part);
    }

    fn client(f: *Fixture) !Client {
        return .open(&f.loop, f.i.meta.socket);
    }

    fn beginStep(f: *Fixture, c: *Client, request: []const u8) !void {
        const before = f.engine.frame_number;
        try c.send(request);
        try c.send("\n");
        const d: wait.Deadline = .start(testing.io, "the step to begin");
        while (f.engine.frame_number == before) {
            try turn(f);
            if (f.engine.frame_number == before) try d.tick();
        }
    }

    fn listed(f: *Fixture) !usize {
        const dir = try Io.Dir.cwd().openDir(testing.io, f.dir, .{ .iterate = true });
        defer dir.close(testing.io);
        var l = try registry.list(testing.allocator, testing.io, dir);
        defer l.deinit();
        return l.entries.len;
    }

    fn files(f: *Fixture) !usize {
        const dir = try Io.Dir.cwd().openDir(testing.io, f.dir, .{ .iterate = true });
        defer dir.close(testing.io);
        return tmp_mod.countEntries(dir);
    }
};

test "registered from start to stop, and hello says as what" {
    var f: Fixture = undefined;
    try f.init(.{ .name = "bot", .frame_limit = 600 });
    defer f.deinit();
    try testing.expectEqual(1, try f.listed());
    try testing.expectEqual(5, try f.files());

    var c = try Client.connect(&f.loop, f.i.meta.socket);
    defer c.close();
    try c.send(Client.hello);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const m = try proto.parseMessage(arena.allocator(), (try c.line()).?);
    const h = try proto.parseResult(.hello, arena.allocator(), m.reply.outcome.ok);
    try testing.expectEqualDeep(f.i.meta, h.instance);
    try testing.expectEqual(@typeInfo(proto.Command).@"enum".field_names.len, h.commands.len);
    try testing.expectEqualStrings("bot", h.instance.name.?);
    try testing.expectEqualStrings("snes", h.instance.system.?);
    try testing.expectEqualStrings("temui test core", h.instance.core);
    try testing.expectEqual(600, h.instance.frame_limit.?);
    try testing.expect(Io.Dir.path.isAbsolute(h.instance.rom));

    f.stop(.signal);
    try c.expectClosed();
    try testing.expectEqual(1, try f.files());
    try testing.expectEqual(null, f.engine.queue);
}

test "info" {
    var f: Fixture = undefined;
    try f.init(.{ .frame_limit = 8 });
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    try c.ask("{\"id\":1,\"cmd\":\"step\",\"n\":2}", "{\"id\":1,\"ok\":true,\"result\":{\"frame\":2}}");
    f.fc.t += 1500 * ms;
    try c.ask("{\"id\":9,\"cmd\":\"attach\",\"fps\":60}", "{\"id\":9,\"ok\":true,\"result\":{\"fps\":60,\"viewers\":1}}");
    try c.expect("{\"event\":\"frame\"");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try c.send("{\"id\":2,\"cmd\":\"info\"}\n");
    const m = try proto.parseMessage(arena.allocator(), (try c.line()).?);
    const got = try proto.parseResult(.info, arena.allocator(), m.reply.outcome.ok);
    try testing.expect(got.uptime >= 1.5);
    var want: proto.Info = .{
        .id = f.i.meta.id,
        .name = null,
        .pid = temui_log.pid(),
        .kind = .run,
        .detached = false,
        .rom = f.i.meta.rom,
        .core = "temui test core",
        .system = "snes",
        .frame = 2,
        .frame_limit = 8,
        .progress = 0.25,
        .paused = true,
        .covered = false,
        .speed = .{ .value = .normal },
        .fps = got.fps,
        .uptime = got.uptime,
        .viewers = 1,
        .you_attached = true,
        .persist = null,
        .spaces = &.{ .{ .space = "save_ram", .size = testcore.sram_size }, .{ .space = "system_ram", .size = testcore.ram_size }, .{ .space = "rom", .size = host.rom().?.len }, .{ .space = "bus", .size = 0x1000000 } },
        .transports = &.{ "shm", "inline" },
        .core_fps = testcore.fps,
    };
    try testing.expectEqualDeep(want, got);

    var other = try f.client();
    defer other.close();
    try other.send("{\"id\":3,\"cmd\":\"info\"}\n");
    const m2 = try proto.parseMessage(arena.allocator(), (try other.line()).?);
    const got2 = try proto.parseResult(.info, arena.allocator(), m2.reply.outcome.ok);
    want.you_attached = false;
    want.fps = got2.fps;
    want.uptime = got2.uptime;
    try testing.expectEqualDeep(want, got2);
    try testing.expectEqual(1, progress(0, 0));
}

test "pause, resume, step and speed" {
    var f: Fixture = undefined;
    try f.init(.{ .paused = false });
    defer f.deinit();
    f.ticking = false;
    var c = try f.client();
    defer c.close();
    try c.ask("{\"id\":1,\"cmd\":\"step\",\"n\":1}", "{\"id\":1,\"ok\":false,\"error\":{\"code\":\"invalid_state\",\"message\":\"the game is running; pause it first\"}}");
    try testing.expectEqual(0, f.changes.items.len);
    try c.ask("{\"id\":2,\"cmd\":\"pause\"}", "{\"id\":2,\"ok\":true,\"result\":{\"frame\":0}}");
    try testing.expect(f.engine.paused());
    f.ticking = true;
    try c.ask("{\"id\":3,\"cmd\":\"step\",\"n\":10}", "{\"id\":3,\"ok\":true,\"result\":{\"frame\":10}}");
    try testing.expectEqual(10, testcore.sramFrames(host.memory(lr.RETRO_MEMORY_SAVE_RAM).?));
    try c.ask("{\"id\":4,\"cmd\":\"set_speed\",\"speed\":\"max\"}", "{\"id\":4,\"ok\":true,\"result\":{\"speed\":\"max\"}}");
    try c.ask("{\"id\":5,\"cmd\":\"set_speed\",\"step\":\"slower\"}", "{\"id\":5,\"ok\":true,\"result\":{\"speed\":8}}");
    try testing.expect(f.engine.speed().eql(.{ .x = 8 }));
    f.ticking = false;
    try c.ask("{\"id\":6,\"cmd\":\"resume\"}", "{\"id\":6,\"ok\":true,\"result\":{\"frame\":10}}");
    try testing.expect(!f.engine.paused());
    try testing.expectEqualSlices(Change, &.{ .paused, .stepped, .speed, .speed, .resumed }, f.changes.items);
}

test "input: for the next frame or a later one, not a past one" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    try c.ask("{\"id\":1,\"cmd\":\"set_input\",\"port\":0,\"buttons\":[\"a\"]}", "{\"id\":1,\"ok\":true,\"result\":{\"frame\":1}}");
    try c.ask("{\"id\":2,\"cmd\":\"set_input\",\"port\":0,\"buttons\":[],\"frame\":3}", "{\"id\":2,\"ok\":true,\"result\":{\"frame\":3}}");
    const a = @as(u16, 1) << lr.RETRO_DEVICE_ID_JOYPAD_A;
    for ([_]u16{ a, a, 0 }) |want| {
        try c.send("{\"id\":3,\"cmd\":\"step\",\"n\":1}\n");
        try c.expect("\"ok\":true");
        try testing.expectEqual(want, Engine.coreButtons(0));
    }
    try c.ask("{\"id\":4,\"cmd\":\"set_input\",\"port\":0,\"buttons\":[],\"frame\":3}", "{\"id\":4,\"ok\":false,\"error\":{\"code\":\"frame_in_past\",\"message\":\"frame 3 isn't ahead: the last frame run is 3\"}}");
    for (0..InputQueue.cap) |n| try f.i.queue.put(testing.allocator, 3, 0, @splat(false), 10 + n);
    try c.ask("{\"id\":5,\"cmd\":\"set_input\",\"port\":0,\"buttons\":[]}", "{\"id\":5,\"ok\":false,\"error\":{\"code\":\"queue_full\",\"message\":\"4096 inputs are waiting already\"}}");
}

test "a step stops at the frame limit" {
    var f: Fixture = undefined;
    try f.init(.{ .frame_limit = 5 });
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    try c.ask("{\"id\":1,\"cmd\":\"step\",\"n\":100}", "{\"id\":1,\"ok\":true,\"result\":{\"frame\":5}}");
    try testing.expect(f.engine.limitReached());
    try c.ask("{\"id\":2,\"cmd\":\"step\",\"n\":1}", "{\"id\":2,\"ok\":true,\"result\":{\"frame\":5}}");
}

test "steps of two clients follow each other" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var a = try f.client();
    defer a.close();
    var b = try f.client();
    defer b.close();
    try f.beginStep(&a, "{\"id\":1,\"cmd\":\"step\",\"n\":10}");
    try b.ask("{\"id\":2,\"cmd\":\"step\",\"n\":3}", "{\"id\":2,\"ok\":true,\"result\":{\"frame\":13}}");
    try a.expect("{\"id\":1,\"ok\":true,\"result\":{\"frame\":1");
}

test "a step cut short says so: by a pause, a resume, a cover, the end" {
    const long = "{\"id\":1,\"cmd\":\"step\",\"n\":1000000}";
    const Cut = enum { pause, resumed, player, covered, stopped };
    for (std.enums.values(Cut)) |how| {
        var f: Fixture = undefined;
        try f.init(.{});
        defer f.deinit();
        var a = try f.client();
        defer a.close();
        var b = try f.client();
        defer b.close();
        try f.beginStep(&a, long);
        const why = switch (how) {
            .pause => why: {
                try b.send("{\"id\":2,\"cmd\":\"pause\"}\n");
                try b.expect("\"ok\":true");
                break :why "the game was paused again";
            },
            .resumed => why: {
                try b.send("{\"id\":2,\"cmd\":\"resume\"}\n");
                try b.expect("\"ok\":true");
                break :why "the game was resumed";
            },
            .player => why: {
                f.engine.apply(.pause, f.fc.t);
                f.engine.apply(.step, f.fc.t);
                break :why "the game was paused again";
            },
            .covered => why: {
                f.i.setCovered(true, f.fc.t);
                f.ticking = false;
                try testing.expectEqual(null, f.engine.nextDeadline(f.fc.t));
                break :why "the game was covered";
            },
            .stopped => why: {
                f.stop(.kill);
                break :why "the instance exits";
            },
        };
        const l = (try a.line()).?;
        errdefer std.debug.print("{t}: {s}\n", .{ how, l });
        try testing.expect(std.mem.startsWith(u8, l, "{\"id\":1,\"ok\":false,\"error\":{\"code\":\"invalid_state\""));
        try testing.expect(std.mem.find(u8, l, why) != null);
        try testing.expect(std.mem.find(u8, l, "\"frame\":") != null);
    }
}

test "a client that leaves during its step takes nobody's answer along" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var a = try f.client();
    try f.beginStep(&a, "{\"id\":1,\"cmd\":\"step\",\"n\":40}");
    a.close();
    var b = try f.client();
    defer b.close();
    try b.ask("{\"id\":2,\"cmd\":\"step\",\"n\":100}", "{\"id\":2,\"ok\":true,\"result\":{\"frame\":140}}");
}

test "covered: nothing runs, everything else answers" {
    var f: Fixture = undefined;
    try f.init(.{ .saves = .on });
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    f.i.setCovered(true, f.fc.t);
    f.ticking = false;
    const refused = "\"ok\":false,\"error\":{\"code\":\"invalid_state\",\"message\":\"" ++ covered_text ++ "\"}}";
    try c.ask("{\"id\":1,\"cmd\":\"step\",\"n\":1}", "{\"id\":1," ++ refused);
    try c.ask("{\"id\":2,\"cmd\":\"resume\"}", "{\"id\":2," ++ refused);
    try testing.expect(f.engine.paused());
    try c.send("{\"id\":3,\"cmd\":\"info\"}\n");
    try c.expect("\"covered\":true");
    try c.ask("{\"id\":4,\"cmd\":\"pause\"}", "{\"id\":4,\"ok\":true,\"result\":{\"frame\":0}}");
    try c.ask("{\"id\":5,\"cmd\":\"set_speed\",\"speed\":2}", "{\"id\":5,\"ok\":true,\"result\":{\"speed\":2}}");
    try c.ask("{\"id\":6,\"cmd\":\"set_input\",\"port\":0,\"buttons\":[]}", "{\"id\":6,\"ok\":true,\"result\":{\"frame\":1}}");
    try f.askf(&c, "{{\"id\":8,\"cmd\":\"save_state\",\"slot\":1}}", .{}, "\"ok\":true");
    f.i.setCovered(false, f.fc.t);
    f.ticking = true;
    try c.ask("{\"id\":7,\"cmd\":\"step\",\"n\":1}", "{\"id\":7,\"ok\":true,\"result\":{\"frame\":1}}");
}

test "kill: refused while another client watches, unless forced" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var a = try f.client();
    defer a.close();
    var b = try f.client();
    defer b.close();
    try a.ask("{\"id\":1,\"cmd\":\"step\",\"n\":3}", "{\"id\":1,\"ok\":true,\"result\":{\"frame\":3}}");
    try b.ask("{\"id\":1,\"cmd\":\"attach\",\"fps\":60}", "{\"id\":1,\"ok\":true,\"result\":{\"fps\":60,\"viewers\":1}}");
    try b.expect("{\"event\":\"frame\",\"transport\":\"shm\",\"frame\":3,");
    try a.ask("{\"id\":2,\"cmd\":\"kill\"}", "{\"id\":2,\"ok\":false,\"error\":{\"code\":\"in_use\",\"message\":\"1 other client is watching it; send \\\"force\\\": true to end it anyway\",\"viewers\":1}}");
    try testing.expectEqual(0, f.kills);
    try b.ask("{\"id\":3,\"cmd\":\"kill\"}", "{\"id\":3,\"ok\":true,\"result\":{\"frame\":3}}");
    try testing.expectEqual(1, f.kills);
    try a.ask("{\"id\":4,\"cmd\":\"kill\",\"force\":true}", "{\"id\":4,\"ok\":true,\"result\":{\"frame\":3}}");
    try testing.expectEqual(2, f.kills);

    f.stop(.kill);
    try b.expect("{\"event\":\"exit\",\"reason\":\"kill\",\"frame\":3}");
    try b.expectClosed();
    try a.expectClosed();
}

fn joined(f: *Fixture) !Client {
    var c = try f.client();
    errdefer c.close();
    try c.send("{\"id\":\"j\",\"cmd\":\"join\"}\n");
    try c.expect("{\"id\":\"j\",\"ok\":true");
    return c;
}

fn waitForPlayers(f: *Fixture, n: u32) !void {
    const d: wait.Deadline = .start(testing.io, "a client's end to be noticed");
    while (f.i.players.count() != n) {
        try Fixture.turn(f);
        if (f.i.players.count() != n) try d.tick();
    }
}

const not_joined = "\"ok\":false,\"error\":{\"code\":\"invalid_state\",\"message\":\"this connection hasn't joined\"}}";

test "join and leave: the count, and the last one that leaves for good ends the session" {
    var f: Fixture = undefined;
    try f.init(.{ .playable = true });
    defer f.deinit();
    var a = try f.client();
    defer a.close();
    var b = try f.client();
    defer b.close();
    try a.ask("{\"id\":1,\"cmd\":\"leave\",\"end\":true}", "{\"id\":1," ++ not_joined);
    try a.ask("{\"id\":2,\"cmd\":\"join\"}", "{\"id\":2,\"ok\":true,\"result\":{\"mode\":\"game\",\"paused\":true,\"clients\":1,\"aspect_ratio\":null,\"core_fps\":60}}");
    try b.ask("{\"id\":1,\"cmd\":\"join\",\"can_play\":false}", "{\"id\":1,\"ok\":true,\"result\":{\"mode\":\"game\",\"paused\":true,\"clients\":2,\"aspect_ratio\":null,\"core_fps\":60}}");
    try a.ask("{\"id\":3,\"cmd\":\"leave\",\"end\":true}", "{\"id\":3,\"ok\":true,\"result\":{\"ended\":false,\"clients\":1}}");
    try b.ask("{\"id\":2,\"cmd\":\"leave\"}", "{\"id\":2,\"ok\":true,\"result\":{\"ended\":false,\"clients\":0}}");
    try testing.expectEqual(0, f.quits);
    try a.ask("{\"id\":4,\"cmd\":\"join\"}", "{\"id\":4,\"ok\":true,\"result\":{\"mode\":\"game\",\"paused\":true,\"clients\":1,\"aspect_ratio\":null,\"core_fps\":60}}");
    try a.ask("{\"id\":5,\"cmd\":\"leave\",\"end\":true}", "{\"id\":5,\"ok\":true,\"result\":{\"ended\":true,\"clients\":0}}");
    try testing.expectEqual(1, f.quits);
    try testing.expectEqual(0, f.kills);
    try b.ask("{\"id\":3,\"cmd\":\"join\"}", "{\"id\":3,\"ok\":false,\"error\":{\"code\":\"invalid_state\",\"message\":\"the instance is ending\"}}");
}

test "a client that says leave and closes at once ends the session, one that only closes doesn't" {
    var f: Fixture = undefined;
    try f.init(.{ .playable = true });
    defer f.deinit();
    var a = try joined(&f);
    a.close();
    try waitForPlayers(&f, 0);
    try testing.expectEqual(0, f.quits);
    var b = try joined(&f);
    try b.send("{\"id\":1,\"cmd\":\"leave\",\"end\":true}\n");
    b.close();
    try waitForPlayers(&f, 0);
    try testing.expectEqual(1, f.quits);
}

test "set_mode: TUI mode pauses, game mode resumes what it paused, for every client" {
    var f: Fixture = undefined;
    try f.init(.{ .playable = true, .paused = false });
    defer f.deinit();
    f.ticking = false;
    var a = try joined(&f);
    defer a.close();
    var b = try joined(&f);
    defer b.close();
    const tui = "\"ok\":true,\"result\":{\"mode\":\"tui\",\"paused\":true}}";
    try a.ask("{\"id\":1,\"cmd\":\"set_mode\",\"mode\":\"tui\"}", "{\"id\":1," ++ tui);
    try testing.expect(f.engine.paused());
    try b.ask("{\"id\":1,\"cmd\":\"set_mode\",\"mode\":\"game\"}", "{\"id\":1,\"ok\":true,\"result\":{\"mode\":\"game\",\"paused\":false}}");
    try testing.expect(!f.engine.paused());
    try a.ask("{\"id\":2,\"cmd\":\"set_mode\",\"mode\":\"tui\",\"stay_paused\":true}", "{\"id\":2," ++ tui);
    try a.ask("{\"id\":3,\"cmd\":\"set_mode\",\"mode\":\"game\"}", "{\"id\":3,\"ok\":true,\"result\":{\"mode\":\"game\",\"paused\":true}}");
    try testing.expectEqualSlices(Change, &.{ .paused, .resumed, .paused }, f.changes.items);

    var script = try f.client();
    defer script.close();
    try script.ask("{\"id\":1,\"cmd\":\"set_mode\",\"mode\":\"tui\"}", "{\"id\":1," ++ not_joined);
    try script.ask("{\"id\":2,\"cmd\":\"resume\"}", "{\"id\":2,\"ok\":true,\"result\":{\"frame\":0}}");
    try a.ask("{\"id\":4,\"cmd\":\"set_mode\",\"mode\":\"tui\"}", "{\"id\":4," ++ tui);
    try script.ask("{\"id\":3,\"cmd\":\"resume\"}", "{\"id\":3,\"ok\":true,\"result\":{\"frame\":0}}");
    try a.send("{\"id\":5,\"cmd\":\"set_mode\",\"mode\":\"tui\",\"stay_paused\":true}\n");
    try a.expect("the game was resumed in TUI mode");
    try testing.expect(!f.engine.paused());
    try script.ask("{\"id\":4,\"cmd\":\"pause\"}", "{\"id\":4,\"ok\":true,\"result\":{\"frame\":0}}");
    try a.ask("{\"id\":6,\"cmd\":\"set_mode\",\"mode\":\"game\"}", "{\"id\":6,\"ok\":true,\"result\":{\"mode\":\"game\",\"paused\":true}}");
}

test "hold: clients' and a script's buttons are combined, and a client's go with it" {
    var f: Fixture = undefined;
    try f.init(.{ .playable = true });
    defer f.deinit();
    var a = try joined(&f);
    defer a.close();
    var b = try joined(&f);
    var script = try f.client();
    defer script.close();
    const up = @as(u16, 1) << lr.RETRO_DEVICE_ID_JOYPAD_UP;
    const left = @as(u16, 1) << lr.RETRO_DEVICE_ID_JOYPAD_LEFT;
    const start_btn = @as(u16, 1) << lr.RETRO_DEVICE_ID_JOYPAD_START;
    const one = "{\"id\":\"s\",\"cmd\":\"step\",\"n\":1}\n";
    try script.ask("{\"id\":0,\"cmd\":\"hold\",\"port\":0,\"buttons\":[\"b\"]}", "{\"id\":0," ++ not_joined);
    try a.ask("{\"id\":1,\"cmd\":\"hold\",\"port\":0,\"buttons\":[\"up\"]}", "{\"id\":1,\"ok\":true,\"result\":{\"frame\":1}}");
    try b.ask("{\"id\":1,\"cmd\":\"hold\",\"port\":0,\"buttons\":[\"up\",\"left\"]}", "{\"id\":1,\"ok\":true,\"result\":{\"frame\":1}}");
    try script.ask("{\"id\":1,\"cmd\":\"set_input\",\"port\":0,\"buttons\":[\"start\"]}", "{\"id\":1,\"ok\":true,\"result\":{\"frame\":1}}");
    try script.send(one);
    try script.expect("\"ok\":true");
    try testing.expectEqual(up | left | start_btn, Engine.coreButtons(0));

    b.close();
    try waitForPlayers(&f, 1);
    try script.send(one);
    try script.expect("\"ok\":true");
    try testing.expectEqual(up | start_btn, Engine.coreButtons(0));

    try a.send("{\"id\":2,\"cmd\":\"set_mode\",\"mode\":\"tui\"}\n");
    try a.expect("\"ok\":true");
    try script.send(one);
    try script.expect("\"ok\":true");
    try testing.expectEqual(start_btn, Engine.coreButtons(0));
    try a.ask("{\"id\":3,\"cmd\":\"hold\",\"port\":0,\"buttons\":[\"up\"]}", "{\"id\":3,\"ok\":false,\"error\":{\"code\":\"invalid_state\",\"message\":\"buttons can be held only in game mode\"}}");
}

test "a client gone during its own step gives its buttons back before the step ends" {
    var f: Fixture = undefined;
    try f.init(.{ .playable = true });
    defer f.deinit();
    var a = try joined(&f);
    try a.send("{\"id\":1,\"cmd\":\"hold\",\"port\":0,\"buttons\":[\"a\"]}\n");
    try a.expect("\"ok\":true");
    try f.beginStep(&a, "{\"id\":2,\"cmd\":\"step\",\"n\":1000000}");
    try testing.expect(Engine.coreButtons(0) != 0);
    a.close();
    try waitForPlayers(&f, 0);
    const at_frame = f.engine.frame_number;
    const d: wait.Deadline = .start(testing.io, "another frame");
    while (f.engine.frame_number == at_frame) {
        try Fixture.turn(&f);
        if (f.engine.frame_number == at_frame) try d.tick();
    }
    try testing.expectEqual(0, Engine.coreButtons(0));
    try testing.expect(f.engine.pacer.step_credit > 0);
}

test "panel: covers the game until it closes or its client is gone" {
    var f: Fixture = undefined;
    try f.init(.{ .playable = true });
    defer f.deinit();
    var a = try joined(&f);
    var b = try joined(&f);
    defer b.close();
    try f.beginStep(&b, "{\"id\":1,\"cmd\":\"step\",\"n\":1000000}");
    try a.ask("{\"id\":1,\"cmd\":\"panel\",\"open\":true}", "{\"id\":1,\"ok\":true,\"result\":{\"open\":true,\"paused\":true}}");
    try b.expect("covered before the step's last frame");
    const refused = "\"ok\":false,\"error\":{\"code\":\"invalid_state\",\"message\":\"" ++ covered_text ++ "\"}}";
    try b.ask("{\"id\":2,\"cmd\":\"resume\"}", "{\"id\":2," ++ refused);
    try b.ask("{\"id\":3,\"cmd\":\"step\",\"n\":1}", "{\"id\":3," ++ refused);
    try b.send("{\"id\":4,\"cmd\":\"info\"}\n");
    try b.expect("\"covered\":true");
    try a.ask("{\"id\":2,\"cmd\":\"panel\",\"open\":false}", "{\"id\":2,\"ok\":true,\"result\":{\"open\":false,\"paused\":true}}");

    f.ticking = false;
    try b.send("{\"id\":5,\"cmd\":\"resume\"}\n");
    try b.expect("\"ok\":true");
    try testing.expect(!f.engine.paused());
    try a.send("{\"id\":3,\"cmd\":\"panel\",\"open\":true}\n");
    try a.expect("\"paused\":true");
    try testing.expect(f.engine.paused());
    a.close();
    try waitForPlayers(&f, 1);
    try testing.expect(!f.engine.paused() and !f.i.isCovered());
}

const event_start = "{\"event\":\"status\",";
const told_paused = event_start ++ "\"mode\":\"game\",\"paused\":true,\"paused_by\":\"pause\",\"speed\":1,\"aspect_ratio\":null,\"core_fps\":60,\"clients\":1,\"panel_elsewhere\":false,\"sound\":null,\"saving\":{\"sram\":false,\"state\":false,\"off\":null},\"notice\":null,\"stats\":{\"frame\":0,\"fps\":0,\"rebases\":0}}";

test "status: sent to a client that joins, and then on every change, to clients only" {
    var f: Fixture = undefined;
    try f.init(.{ .playable = true });
    defer f.deinit();
    var script = try f.client();
    defer script.close();
    script.statuses = true;
    try script.send("{\"id\":1,\"cmd\":\"attach\",\"fps\":60}\n");
    try script.expect("\"ok\":true");
    var a = try joined(&f);
    a.statuses = true;
    try testing.expectEqualStrings(told_paused, (try a.line()).?);
    try a.ask("{\"id\":1,\"cmd\":\"join\"}", "{\"id\":1,\"ok\":true,\"result\":{\"mode\":\"game\",\"paused\":true,\"clients\":1,\"aspect_ratio\":null,\"core_fps\":60}}");

    var b = try joined(&f);
    b.statuses = true;
    try b.expect("\"clients\":2,\"panel_elsewhere\":false");
    try a.expect("\"clients\":2,\"panel_elsewhere\":false");
    try b.send("{\"id\":1,\"cmd\":\"panel\",\"open\":true}\n");
    try b.expect("\"ok\":true");
    try b.expect("\"paused_by\":\"panel\",\"speed\":1,\"aspect_ratio\":null,\"core_fps\":60,\"clients\":2,\"panel_elsewhere\":false");
    try a.expect("\"paused_by\":\"panel\",\"speed\":1,\"aspect_ratio\":null,\"core_fps\":60,\"clients\":2,\"panel_elsewhere\":true");
    b.close();
    try a.expect("\"paused_by\":\"pause\",\"speed\":1,\"aspect_ratio\":null,\"core_fps\":60,\"clients\":1,\"panel_elsewhere\":false");

    f.ticking = false;
    try script.send("{\"id\":2,\"cmd\":\"set_speed\",\"speed\":\"max\"}\n");
    try script.expect("\"ok\":true");
    try a.expect("\"speed\":\"max\"");
    try script.send("{\"id\":3,\"cmd\":\"resume\"}\n");
    try script.expect("\"ok\":true");
    try a.expect("\"paused\":false,\"paused_by\":null");
    try a.send("{\"id\":2,\"cmd\":\"set_mode\",\"mode\":\"tui\"}\n");
    try a.expect("\"ok\":true");
    try a.expect("\"mode\":\"tui\",\"paused\":true,\"paused_by\":\"mode\"");
    try a.send("{\"id\":3,\"cmd\":\"leave\"}\n{\"id\":4,\"cmd\":\"set_speed\",\"speed\":1}\n");
    try a.expect("\"ended\":false");
    try a.expect("{\"id\":4,");
    a.close();
}

test "status: a notice reaches every client once, and not one that joins later" {
    var f: Fixture = undefined;
    try f.init(.{ .playable = true, .saves = .on });
    defer f.deinit();
    f.notice.set("old news", .{});
    f.i.tick(f.fc.t);
    var a = try joined(&f);
    defer a.close();
    var b = try joined(&f);
    defer b.close();
    a.statuses = true;
    b.statuses = true;
    try a.expect("\"saving\":{\"sram\":true,\"state\":true,\"off\":null},\"notice\":null");
    try a.expect("\"clients\":2");
    try b.expect("\"clients\":2");
    f.notice.set("a\xffb", .{});
    for ([_]*Client{ &a, &b }) |c| try c.expect("\"notice\":\"a\u{FFFD}b\"");
    var late = try joined(&f);
    defer late.close();
    late.statuses = true;
    try late.expect("\"notice\":null");
    try a.expect("\"clients\":3,\"panel_elsewhere\":false,\"sound\":null,\"saving\":{\"sram\":true,\"state\":true,\"off\":null},\"notice\":null");
}

test "status: statistics alone come at most 4 times a second, and stop with a paused game" {
    var f: Fixture = undefined;
    try f.init(.{ .playable = true, .paused = false });
    defer f.deinit();
    f.fc.per_read = 0;
    var c = try joined(&f);
    defer c.close();
    const told = &f.i.told[0].?;
    const begin = f.fc.t;
    var sent: usize = 0;
    var last = told.stats_at;
    while (f.fc.t < begin + 2 * std.time.ns_per_s) {
        f.fc.t += 10 * ms;
        try Fixture.turn(&f);
        if (told.stats_at == last) continue;
        try testing.expect(told.stats_at >= last + stats_period_ns);
        last = told.stats_at;
        sent += 1;
    }
    try testing.expectEqual(8, sent);
    try testing.expectEqual(told.stats_at, f.i.nextDeadline().?);

    try c.send("{\"id\":1,\"cmd\":\"pause\"}\n");
    try c.expect("\"ok\":true");
    while (f.i.nextDeadline()) |t| {
        try testing.expect(t < f.fc.t + 2 * std.time.ns_per_s);
        f.fc.t = @max(f.fc.t, t);
        try Fixture.turn(&f);
        try testing.expect(f.fc.t < begin + 60 * std.time.ns_per_s);
    }
    try testing.expectEqual(0, told.status.?.stats.fps);
    try testing.expectEqual(f.engine.frame_number, told.status.?.stats.frame);
}

test "status: a client that doesn't read is told only how things are once it does" {
    var f: Fixture = undefined;
    try f.init(.{ .playable = true });
    defer f.deinit();
    var a = try joined(&f);
    defer a.close();
    const waiting = &f.i.server.clients[0].?;
    try waiting.out.appendSlice(testing.allocator, "{\"event\":\"later\"}\n");
    for (0..20) |n| {
        f.engine.apply(.{ .set_speed = .{ .x = @floatFromInt(n + 1) } }, f.fc.t);
        f.i.tick(f.fc.t);
    }
    try testing.expectEqualStrings("{\"event\":\"later\"}\n", waiting.out.items[waiting.out_start..]);
    try testing.expectEqual(null, f.i.nextDeadline());
    try a.expect("\"later\"");
    a.statuses = true;
    try a.expect("\"speed\":20,");
}

test "the end: clients get the exit event without taking frames, also the one that ended it" {
    var f: Fixture = undefined;
    try f.init(.{ .playable = true });
    defer f.deinit();
    var a = try joined(&f);
    defer a.close();
    var b = try joined(&f);
    defer b.close();
    try a.send("{\"id\":1,\"cmd\":\"leave\",\"end\":true}\n");
    try a.expect("\"ended\":false");
    try b.send("{\"id\":1,\"cmd\":\"leave\",\"end\":true}\n");
    try b.expect("\"ended\":true");
    f.i.beginEnding();
    var l = l: {
        const dir = try Io.Dir.cwd().openDir(testing.io, f.dir, .{ .iterate = true });
        defer dir.close(testing.io);
        break :l try registry.list(testing.allocator, testing.io, dir);
    };
    defer l.deinit();
    try testing.expect(l.entries[0].meta.ending);
    f.stop(.quit);
    try b.expect("{\"event\":\"exit\",\"reason\":\"quit\"");
    try b.expectClosed();
    try a.expectClosed();
}

fn coreSamples(frames: usize) ![]i16 {
    try host.loadTestCore(&.{});
    defer host.unload();
    var all: std.ArrayList(i16) = .empty;
    errdefer all.deinit(testing.allocator);
    for (0..frames) |_| {
        try host.runFrame();
        try all.appendSlice(testing.allocator, host.drainAudio());
    }
    return all.toOwnedSlice(testing.allocator);
}

fn listening(f: *Fixture) !Client {
    var c = try joined(f);
    errdefer c.close();
    try c.ask("{\"id\":\"l\",\"cmd\":\"listen\",\"on\":true}", "{\"id\":\"l\",\"ok\":true,\"result\":{\"on\":true,\"sample_rate\":48000}}");
    return c;
}

fn runDue(f: *Fixture) !void {
    f.fc.t = @max(f.fc.t, f.engine.nextDeadline(f.fc.t).?);
    f.ticking = true;
    defer f.ticking = false;
    const before = f.engine.frame_number;
    try Fixture.turn(f);
    try testing.expect(f.engine.frame_number > before);
}

test "listen: every sample the core made, after the frame's own event, next to a watch" {
    const frames = 40;
    const want = try coreSamples(frames);
    defer testing.allocator.free(want);
    try testing.expect(std.mem.findNone(i16, want, &.{0}) != null);

    var f: Fixture = undefined;
    try f.init(.{ .playable = true, .paused = false });
    defer f.deinit();
    f.ticking = false;
    var c = try listening(&f);
    defer c.close();
    try f.askf(&c, "{{\"id\":1,\"cmd\":\"attach\",\"fps\":60}}", .{}, "\"ok\":true");
    try f.askf(&c, "{{\"id\":2,{s}}}", .{small_watch}, "\"ok\":true");
    try testing.expectEqual(0, f.engine.frame_number);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    while (f.engine.frame_number < frames) {
        try runDue(&f);
        const n = f.engine.frame_number;
        var seen: std.EnumSet(proto.EventKind) = .empty;
        while (!seen.contains(.audio) or !seen.contains(.ram)) {
            const e = (try proto.parseMessage(arena.allocator(), (try c.line()).?)).event;
            switch (e) {
                .frame => |x| try testing.expectEqual(n, x.frame),
                .audio => |x| {
                    try testing.expect(seen.contains(.frame));
                    try testing.expectEqual(n, x.frame);
                    try testing.expectEqual(48000, x.sample_rate);
                    try testing.expectEqual(got.items.len / 4, x.position);
                    try got.appendSlice(testing.allocator, x.data.bytes);
                },
                .ram => |x| if (x.frame != n) continue,
                else => return error.TestUnexpectedResult,
            }
            seen.insert(e);
        }
    }
    const all = std.mem.sliceAsBytes(want);
    try testing.expect(got.items.len >= all.len);
    try testing.expectEqualSlices(u8, all, got.items[0..all.len]);
}

const AudioReader = struct {
    c: *Client,
    arena: std.heap.ArenaAllocator = .init(testing.allocator),

    fn deinit(r: *AudioReader) void {
        r.arena.deinit();
    }

    fn next(r: *AudioReader) !proto.Audio {
        _ = r.arena.reset(.retain_capacity);
        const l = try r.c.line() orelse return error.Disconnected;
        const m = try proto.parseMessage(r.arena.allocator(), try r.arena.allocator().dupe(u8, l));
        if (m != .event or m.event != .audio) {
            std.debug.print("not sound: {s}\n", .{l[0..@min(l.len, 200)]});
            return error.NotAudio;
        }
        return m.event.audio;
    }

    fn end(a: proto.Audio) u64 {
        return a.position + a.data.bytes.len / 4;
    }
};

test "listen: only at 1x and unpaused, and the position tells what is missing" {
    var f: Fixture = undefined;
    try f.init(.{ .playable = true, .paused = false });
    defer f.deinit();
    f.ticking = false;
    var c = try listening(&f);
    defer c.close();
    var r: AudioReader = .{ .c = &c };
    defer r.deinit();
    try runDue(&f);
    const first = AudioReader.end(try r.next());

    f.engine.apply(.pause, f.fc.t);
    f.engine.apply(.{ .step_n = 3 }, f.fc.t);
    f.ticking = true;
    while (f.engine.pacer.step_credit > 0) try Fixture.turn(&f);
    f.ticking = false;
    const stepped = f.engine.sound_position;
    try testing.expectEqual(first + 3 * testcore.audio_frames, stepped);
    f.engine.apply(.@"resume", f.fc.t);
    try runDue(&f);
    const resumed = try r.next();
    try testing.expectEqual(stepped, resumed.position);

    f.engine.apply(.{ .set_speed = .{ .x = 2 } }, f.fc.t);
    try runDue(&f);
    f.engine.apply(.{ .set_speed = .normal }, f.fc.t);
    const back = f.engine.sound_position;
    try testing.expect(back > AudioReader.end(resumed));
    try runDue(&f);
    try testing.expectEqual(back, (try r.next()).position);

    try c.ask("{\"id\":1,\"cmd\":\"listen\",\"on\":false}", "{\"id\":1,\"ok\":true,\"result\":{\"on\":false,\"sample_rate\":48000}}");
    try testing.expectEqual(null, f.engine.after_frame);
    try runDue(&f);
    try testing.expect(f.engine.sound_position > back + testcore.audio_frames);
    try c.ask("{\"id\":2,\"cmd\":\"listen\",\"on\":false}", "{\"id\":2,\"ok\":true,\"result\":{\"on\":false,\"sample_rate\":48000}}");
}

test "listen: a client that never reads loses sound, and the game goes on" {
    var f: Fixture = undefined;
    try f.init(.{ .playable = true, .paused = false });
    defer f.deinit();
    f.ticking = false;
    var c = try listening(&f);
    defer c.close();
    const cl = &f.i.server.clients[0].?;
    const max = maxSoundWaiting(48000);
    while (cl.sound.waiting <= max) try runDue(&f);
    const full = cl.sent + cl.out.items.len - cl.out_start;
    const at_frame = f.engine.frame_number;
    for (0..600) |_| try runDue(&f);
    try testing.expect(f.engine.frame_number >= at_frame + 600);
    try testing.expectEqual(full, cl.sent + cl.out.items.len - cl.out_start);
    try testing.expect(!cl.dead);

    var r: AudioReader = .{ .c = &c };
    defer r.deinit();
    var at_sample: u64 = 0;
    while (cl.sound.waiting > 0) {
        const a = try r.next();
        try testing.expectEqual(at_sample, a.position);
        at_sample = AudioReader.end(a);
    }
    try runDue(&f);
    while (true) {
        const a = try r.next();
        if (a.position == at_sample) {
            at_sample = AudioReader.end(a);
            continue;
        }
        try testing.expect(a.position >= at_sample + 500 * testcore.audio_frames);
        break;
    }
}

test "listen: the sound goes to the client that joined last, and back when it is gone" {
    var f: Fixture = undefined;
    try f.init(.{ .playable = true, .paused = false });
    defer f.deinit();
    f.ticking = false;
    var script = try f.client();
    defer script.close();
    try script.ask("{\"id\":1,\"cmd\":\"listen\",\"on\":true}", "{\"id\":1," ++ not_joined);
    var a = try listening(&f);
    defer a.close();
    var ra: AudioReader = .{ .c = &a };
    defer ra.deinit();
    try runDue(&f);
    const first = AudioReader.end(try ra.next());

    var b = try listening(&f);
    var rb: AudioReader = .{ .c = &b };
    defer rb.deinit();
    try runDue(&f);
    try testing.expectEqual(first, (try rb.next()).position);
    b.close();
    try waitForPlayers(&f, 1);
    const gone_at = f.engine.sound_position;
    try testing.expect(gone_at > first);
    try runDue(&f);
    try testing.expectEqual(gone_at, (try ra.next()).position);
}

test "a watch-only session can be joined, but not played" {
    var f: Fixture = undefined;
    try f.init(.{ .paused = false });
    defer f.deinit();
    f.ticking = false;
    var c = try f.client();
    defer c.close();
    const refused = "\"ok\":false,\"error\":{\"code\":\"invalid_state\",\"message\":\"this instance is watch-only: it takes no player's input and has no modes\"}}";
    try c.ask("{\"id\":1,\"cmd\":\"join\"}", "{\"id\":1,\"ok\":true,\"result\":{\"mode\":null,\"paused\":false,\"clients\":1,\"aspect_ratio\":null,\"core_fps\":60}}");
    try c.ask("{\"id\":2,\"cmd\":\"hold\",\"port\":0,\"buttons\":[\"a\"]}", "{\"id\":2," ++ refused);
    try c.ask("{\"id\":3,\"cmd\":\"set_mode\",\"mode\":\"tui\"}", "{\"id\":3," ++ refused);
    try c.ask("{\"id\":4,\"cmd\":\"panel\",\"open\":true}", "{\"id\":4,\"ok\":true,\"result\":{\"open\":true,\"paused\":false}}");
    try testing.expect(!f.engine.paused());
    try c.ask("{\"id\":5,\"cmd\":\"pause\"}", "{\"id\":5,\"ok\":true,\"result\":{\"frame\":0}}");
    try c.ask("{\"id\":6,\"cmd\":\"leave\",\"end\":true}", "{\"id\":6,\"ok\":true,\"result\":{\"ended\":true,\"clients\":0}}");
}

test "a game in its player's own terminal can't be joined" {
    var f: Fixture = undefined;
    try f.init(.{ .playable = true, .takes_clients = false });
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    try c.send("{\"id\":1,\"cmd\":\"join\"}\n");
    try c.expect("{\"id\":1,\"ok\":false,\"error\":{\"code\":\"unsupported\"");
}

test "kill: refused for a client that has joined without taking frames, too" {
    var f: Fixture = undefined;
    try f.init(.{ .playable = true });
    defer f.deinit();
    var a = try joined(&f);
    defer a.close();
    var b = try joined(&f);
    defer b.close();
    try b.send("{\"id\":1,\"cmd\":\"attach\",\"fps\":60}\n");
    try b.expect("\"ok\":true");
    try a.send("{\"id\":1,\"cmd\":\"kill\"}\n");
    try a.expect("\"viewers\":1}");
    try b.send("{\"id\":2,\"cmd\":\"kill\"}\n");
    try b.expect("\"viewers\":1}");
    try testing.expectEqual(0, f.kills);
    try b.send("{\"id\":3,\"cmd\":\"leave\"}\n{\"id\":4,\"cmd\":\"detach\"}\n");
    try b.expect("\"ended\":false");
    try b.expect("\"ok\":true");
    try a.ask("{\"id\":2,\"cmd\":\"kill\"}", "{\"id\":2,\"ok\":true,\"result\":{\"frame\":0}}");
    try testing.expectEqual(1, f.kills);
}

test "save_state answers once the file is written; load_state goes back to it" {
    var f: Fixture = undefined;
    try f.init(.{ .saves = .on });
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    const slot = try f.jsonPath("saves/states/snes/Game/slot1.state");
    defer testing.allocator.free(slot);
    const by_path = try f.jsonPath("x.state");
    defer testing.allocator.free(by_path);

    try f.askf(&c, "{{\"id\":1,\"cmd\":\"step\",\"n\":3}}", .{}, "\"frame\":3}");
    const want = try testing.allocator.print("{{\"id\":2,\"ok\":true,\"result\":{{\"path\":{s},\"frame\":3}}}}", .{slot});
    defer testing.allocator.free(want);
    try c.ask("{\"id\":2,\"cmd\":\"save_state\",\"slot\":1}", want);
    const parsed = try std.json.parseFromSlice([]const u8, testing.allocator, slot, .{});
    defer parsed.deinit();
    _ = try Io.Dir.cwd().statFile(testing.io, parsed.value, .{});
    try f.askf(&c, "{{\"id\":3,\"cmd\":\"save_state\",\"name\":\"boss\"}}", .{}, "boss.state");
    try f.askf(&c, "{{\"id\":4,\"cmd\":\"step\",\"n\":2}}", .{}, "\"frame\":5}");
    try f.askf(&c, "{{\"id\":5,\"cmd\":\"save_state\",\"path\":{s}}}", .{by_path}, "\"frame\":5}");

    for ([_]struct { []const u8, u32 }{ .{ "\"slot\":1", 3 }, .{ "\"name\":\"boss\"", 3 } }) |case| {
        try f.askf(&c, "{{\"id\":6,\"cmd\":\"load_state\",{s}}}", .{case[0]}, "\"frame\":5}");
        try testing.expectEqual(case[1], testcore.sramFrames(host.memory(lr.RETRO_MEMORY_SAVE_RAM).?));
    }
    try f.askf(&c, "{{\"id\":7,\"cmd\":\"load_state\",\"path\":{s}}}", .{by_path}, "\"frame\":5}");
    try testing.expectEqual(5, testcore.sramFrames(host.memory(lr.RETRO_MEMORY_SAVE_RAM).?));
    try testing.expectEqual(null, f.saves.takeResult());
}

test "states that can't be saved or loaded" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    {
        var f: Fixture = undefined;
        try f.init(.{ .saves = .on });
        defer f.deinit();
        var c = try f.client();
        defer c.close();
        try f.askf(&c, "{{\"id\":1,\"cmd\":\"load_state\",\"slot\":\"quick\"}}", .{}, "quick.state: there is no such file\"");
        const nowhere_path = try f.jsonPath("no/x.state");
        defer testing.allocator.free(nowhere_path);
        try f.askf(&c, "{{\"id\":2,\"cmd\":\"save_state\",\"path\":{s}}}", .{nowhere_path}, "its directory can't be opened");
        const not_state = try f.jsonPath("bad.state");
        defer testing.allocator.free(not_state);
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.state", .data = "no" });
        try f.askf(&c, "{{\"id\":3,\"cmd\":\"load_state\",\"path\":{s}}}", .{not_state}, "\"io_error\"");
        try f.tmp.dir.deleteTree(testing.io, "saves/states");
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "saves/states", .data = "" });
        try f.askf(&c, "{{\"id\":4,\"cmd\":\"save_state\",\"slot\":1}}", .{}, "\"io_error\",\"message\":\"the file couldn't be written: ");
    }
    {
        var f: Fixture = undefined;
        try f.init(.{ .saves = .read_only });
        defer f.deinit();
        var c = try f.client();
        defer c.close();
        for ([_][]const u8{ "\"slot\":1", "\"slot\":\"quick\"", "\"name\":\"a\"" }) |which| {
            try f.askf(&c, "{{\"id\":1,\"cmd\":\"save_state\",{s}}}", .{which}, "\"no_save_dir\"");
        }
        const file = try f.jsonPath("x.state");
        defer testing.allocator.free(file);
        try f.askf(&c, "{{\"id\":2,\"cmd\":\"save_state\",\"path\":{s}}}", .{file}, "\"ok\":true");
        try f.askf(&c, "{{\"id\":3,\"cmd\":\"load_state\",\"path\":{s}}}", .{file}, "\"ok\":true");
        try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(testing.io, "saves", .{}));
    }
    {
        var f: Fixture = undefined;
        try f.init(.{ .saves = .on, .core = &.{.{ .key = testcore.serialize_key, .value = "off" }} });
        defer f.deinit();
        var c = try f.client();
        defer c.close();
        try f.askf(&c, "{{\"id\":1,\"cmd\":\"save_state\",\"slot\":1}}", .{}, "\"unsupported\"");
        try f.askf(&c, "{{\"id\":2,\"cmd\":\"load_state\",\"slot\":1}}", .{}, "\"unsupported\"");
    }
    {
        var f: Fixture = undefined;
        try f.init(.{ .saves = .off });
        defer f.deinit();
        var c = try f.client();
        defer c.close();
        try f.askf(&c, "{{\"id\":1,\"cmd\":\"save_state\",\"slot\":1}}", .{}, "saving is off");
        try f.askf(&c, "{{\"id\":2,\"cmd\":\"load_state\",\"slot\":1}}", .{}, "saving is off");
    }
}

fn sramFrames() u32 {
    return testcore.sramFrames(host.memory(lr.RETRO_MEMORY_SAVE_RAM).?);
}

test "list_states and delete_state: what is there, and a deleted one is kept as .bak" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var f: Fixture = undefined;
    try f.init(.{ .saves = .on });
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    try c.ask("{\"id\":1,\"cmd\":\"list_states\"}", "{\"id\":1,\"ok\":true,\"result\":{\"slots\":[],\"named\":[]}}");
    for ([_][]const u8{ "\"slot\":2", "\"slot\":\"quick\"", "\"name\":\"boss\"" }) |which|
        try f.askf(&c, "{{\"id\":2,\"cmd\":\"save_state\",{s}}}", .{which}, "\"ok\":true");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "saves/states/snes/Game/slot9.state", .data = "no" });

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try c.send("{\"id\":3,\"cmd\":\"list_states\"}\n");
    const m = try proto.parseMessage(arena.allocator(), (try c.line()).?);
    const l = try proto.parseResult(.list_states, arena.allocator(), m.reply.outcome.ok);
    try testing.expectEqual(3, l.slots.len);
    try testing.expectEqual(2, l.slots[0].slot.n);
    try testing.expect(l.slots[0].time.? > 1_700_000_000);
    try testing.expectEqual(9, l.slots[1].slot.n);
    try testing.expectEqual(null, l.slots[1].time);
    try testing.expectEqual(.quick, l.slots[2].slot.named);
    try testing.expectEqual(1, l.named.len);
    try testing.expectEqualStrings("boss", l.named[0].name);
    try testing.expect(l.named[0].time != null);

    for ([_][2][]const u8{ .{ "\"slot\":2", "slot2.state" }, .{ "\"name\":\"boss\"", "named/boss.state" } }) |case| {
        try f.askf(&c, "{{\"id\":4,\"cmd\":\"delete_state\",{s}}}", .{case[0]}, "\"ok\":true,\"result\":{\"path\":");
        try f.askf(&c, "{{\"id\":5,\"cmd\":\"delete_state\",{s}}}", .{case[0]}, "\"io_error\"");
        var buf: [96]u8 = undefined;
        try f.tmp.dir.access(testing.io, try std.mem.print(&buf, "saves/states/snes/Game/{s}.bak", .{case[1]}), .{});
    }
    try f.askf(&c, "{{\"id\":6,\"cmd\":\"list_states\"}}", .{}, "\"named\":[]}");
}

test "a run without a save directory lists the player's states, and can't delete them" {
    var f: Fixture = undefined;
    try f.init(.{ .saves = .read_only });
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    try f.askf(&c, "{{\"id\":1,\"cmd\":\"list_states\"}}", .{}, "\"slots\":[],\"named\":[]");
    try f.tmp.dir.createDirPath(testing.io, "saves/states/snes/Game");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "saves/states/snes/Game/slot1.state", .data = "no" });
    try f.askf(&c, "{{\"id\":2,\"cmd\":\"list_states\"}}", .{}, "\"slots\":[{\"slot\":1,\"time\":null}]");
    try f.askf(&c, "{{\"id\":3,\"cmd\":\"delete_state\",\"slot\":1}}", .{}, "\"no_save_dir\"");
    try f.tmp.dir.access(testing.io, "saves/states/snes/Game/slot1.state", .{});
}

test "reset: the core starts over, the frame number, the pause and SRAM don't" {
    var f: Fixture = undefined;
    try f.init(.{ .saves = .on });
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    try f.askf(&c, "{{\"id\":1,\"cmd\":\"step\",\"n\":3}}", .{}, "\"frame\":3}");
    const first = try testing.allocator.alloc(u8, host.serializeSize());
    defer testing.allocator.free(first);
    try host.serialize(first);
    try c.ask("{\"id\":2,\"cmd\":\"reset\"}", "{\"id\":2,\"ok\":true,\"result\":{\"frame\":3}}");
    const after = try testing.allocator.alloc(u8, first.len);
    defer testing.allocator.free(after);
    try host.serialize(after);
    try testing.expect(!std.mem.eql(u8, first, after));
    try testing.expect(f.engine.paused());
    try testing.expectEqual(3, sramFrames());
    f.saves.settle();
    try f.tmp.dir.access(testing.io, "saves/saves/snes/Game.srm", .{});
    try f.askf(&c, "{{\"id\":3,\"cmd\":\"step\",\"n\":1}}", .{}, "\"frame\":4}");
}

test "export_sram and import_sram: the core sees the exported bytes after the reset, whatever the run saves" {
    for ([_]@FieldType(Fixture.Options, "saves"){ .on, .read_only, .off }) |saves| {
        errdefer std.debug.print("saves {t}\n", .{saves});
        var f: Fixture = undefined;
        try f.init(.{ .saves = saves });
        defer f.deinit();
        var c = try f.client();
        defer c.close();
        const file = try f.jsonPath("my game.sav");
        defer testing.allocator.free(file);
        try f.askf(&c, "{{\"id\":1,\"cmd\":\"step\",\"n\":3}}", .{}, "\"frame\":3}");
        const want = try testing.allocator.print("{{\"id\":2,\"ok\":true,\"result\":{{\"path\":{s},\"frame\":3}}}}", .{file});
        defer testing.allocator.free(want);
        try f.askf(&c, "{{\"id\":2,\"cmd\":\"export_sram\",\"path\":{s}}}", .{file}, want);
        const exported = try testing.allocator.dupe(u8, host.memory(lr.RETRO_MEMORY_SAVE_RAM).?);
        defer testing.allocator.free(exported);
        const on_disk = try f.tmp.dir.readFileAlloc(testing.io, "my game.sav", testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(on_disk);
        try testing.expectEqualSlices(u8, exported, on_disk);

        try f.askf(&c, "{{\"id\":3,\"cmd\":\"step\",\"n\":4}}", .{}, "\"frame\":7}");
        try f.askf(&c, "{{\"id\":4,\"cmd\":\"export_sram\",\"path\":{s}}}", .{file}, "\"code\":\"exists\"");
        try f.askf(&c, "{{\"id\":5,\"cmd\":\"import_sram\",\"path\":{s}}}", .{file}, "\"frame\":7,\"file_size\":8192,\"sram_size\":8192}");
        try testing.expectEqualSlices(u8, exported, host.memory(lr.RETRO_MEMORY_SAVE_RAM).?);
        try f.askf(&c, "{{\"id\":6,\"cmd\":\"step\",\"n\":2}}", .{}, "\"frame\":9}");
        try testing.expectEqual(5, sramFrames());
        try f.askf(&c, "{{\"id\":7,\"cmd\":\"export_sram\",\"path\":{s},\"replace\":true}}", .{file}, "\"frame\":9}");
        try testing.expectEqual(null, f.saves.takeResult());
    }
}

test "export_sram and import_sram: what they refuse, and a file of another size" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var f: Fixture = undefined;
    try f.init(.{ .saves = .on });
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    try f.askf(&c, "{{\"id\":1,\"cmd\":\"step\",\"n\":3}}", .{}, "\"ok\":true");
    try f.tmp.dir.createDirPath(testing.io, "dir");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "empty", .data = "" });
    for ([_][3][]const u8{
        .{ "export_sram", "no/a.srm", "its directory can't be opened" },
        .{ "export_sram", "dir", "it is a directory" },
        .{ "import_sram", "none", "there is no such file" },
        .{ "import_sram", "empty", "the file is empty" },
        .{ "import_sram", "dir", "couldn't read the file" },
    }) |case| {
        const file = try f.jsonPath(case[1]);
        defer testing.allocator.free(file);
        try f.askf(&c, "{{\"id\":2,\"cmd\":\"{s}\",\"path\":{s}}}", .{ case[0], file }, case[2]);
        try testing.expectEqual(3, sramFrames());
    }

    const short = try f.jsonPath("short");
    defer testing.allocator.free(short);
    host.memory(lr.RETRO_MEMORY_SAVE_RAM).?[100] = 7;
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "short", .data = "\x4d\x00\x00\x00" });
    try f.askf(&c, "{{\"id\":3,\"cmd\":\"import_sram\",\"path\":{s}}}", .{short}, "\"file_size\":4,\"sram_size\":8192}");
    try testing.expectEqual(77, sramFrames());
    try testing.expectEqual(0, host.memory(lr.RETRO_MEMORY_SAVE_RAM).?[100]);
}

test "a save's client may leave before it is written, and is answered though the instance stops" {
    var f: Fixture = undefined;
    try f.init(.{ .saves = .on });
    defer f.deinit();
    const Late = struct {
        fn turn(ctx: *anyopaque) anyerror!void {
            const fx: *Fixture = @ptrCast(@alignCast(ctx));
            fx.i.service(fx.fc.t);
        }
    };
    const d: wait.Deadline = .start(testing.io, "the saves to be asked for");
    var a = try f.client();
    f.loop.turnFn = Late.turn;
    try a.send("{\"id\":1,\"cmd\":\"save_state\",\"slot\":1}\n");
    while (f.i.last_token < 1) {
        try f.loop.turn();
        if (f.i.last_token < 1) try d.tick();
    }
    a.close();
    f.saves.settle();
    f.i.tick(f.fc.t);
    for (f.i.file_saves) |s| try testing.expectEqual(null, s);
    var b = try f.client();
    defer b.close();
    try b.send("{\"id\":2,\"cmd\":\"save_state\",\"slot\":2}\n");
    while (f.i.last_token < 2) {
        try f.loop.turn();
        if (f.i.last_token < 2) try d.tick();
    }
    f.stop(.kill);
    try b.expect("{\"id\":2,\"ok\":true,\"result\":{\"path\":");
    try b.expectClosed();
}

test "a save's result is not taken for that of the client that has its slot now" {
    var f: Fixture = undefined;
    try f.init(.{ .saves = .on });
    defer f.deinit();
    const Late = struct {
        fn turn(ctx: *anyopaque) anyerror!void {
            const fx: *Fixture = @ptrCast(@alignCast(ctx));
            fx.i.service(fx.fc.t);
        }

        fn untilAsked(fx: *Fixture, token: GameSaves.Token) !void {
            const d: wait.Deadline = .start(testing.io, "the save to be asked for");
            while (fx.i.last_token < token) {
                try fx.loop.turn();
                if (fx.i.last_token < token) try d.tick();
            }
        }
    };
    var a = try f.client();
    f.loop.turnFn = Late.turn;
    try a.send("{\"id\":1,\"cmd\":\"save_state\",\"slot\":1}\n");
    try Late.untilAsked(&f, 1);
    f.saves.settle();
    f.i.server.clients[0].?.dead = true;
    try f.loop.turn();
    try testing.expectEqual(null, f.i.server.clients[0]);
    a.close();

    var b = try f.client();
    defer b.close();
    try b.send("{\"id\":2,\"cmd\":\"save_state\",\"slot\":2}\n");
    try Late.untilAsked(&f, 2);
    f.i.tick(f.fc.t);
    try testing.expectEqual(2, f.i.file_saves[0].?.token);
    f.saves.settle();
    f.i.tick(f.fc.t);
    try testing.expectEqual(null, f.i.file_saves[0]);
    try b.expect("{\"id\":2,\"ok\":true,\"result\":{\"path\":");
}

test "memory: listed, read and written, within its bounds" {
    var f: Fixture = undefined;
    try f.init(.{ .system = .other });
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    const listing = try testing.allocator.print(
        "{{\"id\":1,\"ok\":true,\"result\":{{\"spaces\":[{{\"space\":\"save_ram\",\"size\":{d}}},{{\"space\":\"system_ram\",\"size\":{d}}},{{\"space\":\"rom\",\"size\":{d},\"read_only\":true}}]}}}}",
        .{ testcore.sram_size, testcore.ram_size, host.rom().?.len },
    );
    defer testing.allocator.free(listing);
    try c.ask("{\"id\":1,\"cmd\":\"memory\"}", listing);
    try c.ask("{\"id\":2,\"cmd\":\"write_ram\",\"space\":\"system_ram\",\"addr\":0,\"data\":\"/wEC\"}", "{\"id\":2,\"ok\":true,\"result\":{\"frame\":0}}");
    try c.ask("{\"id\":3,\"cmd\":\"read_ram\",\"space\":\"system_ram\",\"addr\":0,\"len\":4}", "{\"id\":3,\"ok\":true,\"result\":{\"frame\":0,\"data\":\"/wECAA==\"}}");
    try f.askf(&c, "{{\"id\":4,\"cmd\":\"step\",\"n\":1}}", .{}, "\"ok\":true");
    const row = f.engine.frame().rgb[testcore.ram_row * testcore.width * 3 ..][0..3];
    try testing.expect(!std.mem.allEqual(u8, row, 0));

    const size = testcore.ram_size;
    for ([_]struct { []const u8, u64, u64, []const u8 }{
        .{ "system_ram", size - 1, 1, "\"ok\":true" },
        .{ "system_ram", size, 0, "\"data\":\"\"" },
        .{ "system_ram", size, 1, "\"out_of_range\"" },
        .{ "system_ram", size - 1, 2, "\"out_of_range\"" },
        .{ "system_ram", size + 1, 0, "\"out_of_range\"" },
        .{ "system_ram", std.math.maxInt(u64), 2, "\"out_of_range\"" },
        .{ "system_ram", 0, proto.max_ram, "\"out_of_range\"" },
        .{ "system_ram", 0, proto.max_ram + 1, "\"invalid_request\"" },
        .{ "video_ram", 0, 1, "\"unsupported\"" },
        .{ "bus", 0, 1, "\"unsupported\"" },
    }) |case| {
        errdefer std.debug.print("{s} {d} {d}\n", .{ case[0], case[1], case[2] });
        try f.askf(&c, "{{\"id\":5,\"cmd\":\"read_ram\",\"space\":\"{s}\",\"addr\":{d},\"len\":{d}}}", .{ case[0], case[1], case[2] }, case[3]);
    }
    try f.askf(&c, "{{\"id\":6,\"cmd\":\"write_ram\",\"space\":\"system_ram\",\"addr\":{d},\"data\":\"AQI=\"}}", .{size - 1}, "\"out_of_range\"");
    try testing.expectEqual(0, host.memory(lr.RETRO_MEMORY_SYSTEM_RAM).?[size - 1]);
    try f.askf(&c, "{{\"id\":7,\"cmd\":\"write_ram\",\"space\":\"rtc\",\"addr\":0,\"data\":\"AQI=\"}}", .{}, "\"unsupported\"");
}

test "rom: read as the file, never written" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const want = try arena.allocator().dupe(u8, host.rom().?);
    try f.askf(&c, "{{\"id\":1,\"cmd\":\"write_ram\",\"space\":\"rom\",\"addr\":1,\"data\":\"AQI=\"}}", .{}, "\"code\":\"read_only\",\"message\":\"rom is read-only at 0x1\"");
    try f.askf(&c, "{{\"id\":2,\"cmd\":\"write_ram\",\"space\":\"rom\",\"addr\":{d},\"data\":\"AQI=\"}}", .{want.len}, "\"out_of_range\"");
    try f.askf(&c, "{{\"id\":3,\"cmd\":\"read_ram\",\"space\":\"rom\",\"addr\":0,\"len\":{d}}}", .{want.len + 1}, "\"out_of_range\"");
    try c.send(try arena.allocator().print("{{\"id\":4,\"cmd\":\"read_ram\",\"space\":\"rom\",\"addr\":0,\"len\":{d}}}\n", .{want.len}));
    const m = try proto.parseMessage(arena.allocator(), (try c.line()).?);
    try testing.expectEqualSlices(u8, want, (try proto.parseResult(.read_ram, arena.allocator(), m.reply.outcome.ok)).data.bytes);
}

test "bus: over the core's map" {
    var f: Fixture = undefined;
    try f.init(.{ .system = .other, .core = &.{.{ .key = testcore.memory_map_key, .value = "on" }} });
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    const b = testcore.bus;
    const ram = host.memory(lr.RETRO_MEMORY_SYSTEM_RAM).?;
    const sram = host.memory(lr.RETRO_MEMORY_SAVE_RAM).?;
    try f.askf(&c, "{{\"id\":1,\"cmd\":\"memory\"}}", .{}, comptime std.fmt.comptimePrint(
        ",{{\"space\":\"bus\",\"size\":4294967296,\"source\":\"core\",\"ranges\":[" ++
            "{{\"start\":0,\"len\":{d},\"read_only\":false}}," ++
            "{{\"start\":{d},\"len\":{d},\"read_only\":false}}," ++
            "{{\"start\":{d},\"len\":{d},\"read_only\":false}}," ++
            "{{\"start\":{d},\"len\":{d},\"read_only\":true}}]}}]}}}}",
        .{ b.mirror.len, b.split.start, b.split.disconnect, b.sram_page.start, b.sram_page.len + b.ram_page.len, b.fixed.start, b.fixed.len },
    ));

    try f.askf(&c, "{{\"id\":2,\"cmd\":\"write_ram\",\"space\":\"bus\",\"addr\":{d},\"data\":\"AQI=\"}}", .{b.ram_page.start - 1}, "\"ok\":true");
    try testing.expectEqual(1, sram[b.sram_page.offset + b.sram_page.len - 1]);
    try testing.expectEqual(2, ram[b.ram_page.offset]);
    try f.askf(&c, "{{\"id\":3,\"cmd\":\"read_ram\",\"space\":\"bus\",\"addr\":{d},\"len\":2}}", .{b.ram_page.start - 1}, "\"data\":\"AQI=\"");

    const last = b.fixed.start - 1;
    const before = ram[b.ram_page.offset + b.ram_page.len - 1];
    try f.askf(&c, "{{\"id\":4,\"cmd\":\"write_ram\",\"space\":\"bus\",\"addr\":{d},\"data\":\"AQI=\"}}", .{last}, "\"code\":\"read_only\",\"message\":\"bus is read-only at 0x6200\"");
    try testing.expectEqual(before, ram[b.ram_page.offset + b.ram_page.len - 1]);
    try f.askf(&c, "{{\"id\":5,\"cmd\":\"read_ram\",\"space\":\"bus\",\"addr\":{d},\"len\":{d}}}", .{ last, b.fixed.len + 2 }, "\"code\":\"unmapped\",\"message\":\"nothing is mapped at 0x6300 in bus\"");
    try f.askf(&c, "{{\"id\":6,\"cmd\":\"read_ram\",\"space\":\"bus\",\"addr\":{d},\"len\":2}}", .{@as(u64, std.math.maxInt(u64))}, "\"unmapped\"");
    try f.askf(&c, "{{\"id\":7,\"cmd\":\"read_ram\",\"space\":\"bus\",\"addr\":{d},\"len\":0}}", .{b.hole.start}, "\"data\":\"\"");
}

test "bus: over the system's layout" {
    var f: Fixture = undefined;
    try f.init(.{ .system = .nes });
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    try f.askf(&c, "{{\"id\":1,\"cmd\":\"memory\"}}", .{}, ",{\"space\":\"bus\",\"size\":65536,\"source\":\"fallback\",\"ranges\":[" ++
        "{\"start\":0,\"len\":2048,\"read_only\":false},{\"start\":24576,\"len\":8192,\"read_only\":false}]}]}}");
    try f.askf(&c, "{{\"id\":2,\"cmd\":\"write_ram\",\"space\":\"bus\",\"addr\":{d},\"data\":\"AQI=\"}}", .{0x0810}, "\"ok\":true");
    try f.askf(&c, "{{\"id\":3,\"cmd\":\"read_ram\",\"space\":\"system_ram\",\"addr\":16,\"len\":2}}", .{}, "\"data\":\"AQI=\"");
    try f.askf(&c, "{{\"id\":4,\"cmd\":\"read_ram\",\"space\":\"bus\",\"addr\":{d},\"len\":2}}", .{0x1FFF}, "\"message\":\"nothing is mapped at 0x2000 in bus\"");
}

test "batch_ram: compares, then reads, then writes, or does nothing" {
    var f: Fixture = undefined;
    try f.init(.{ .system = .nes });
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    const ram = host.memory(lr.RETRO_MEMORY_SYSTEM_RAM).?;
    const batch_cmd = "{\"id\":1,\"cmd\":\"batch_ram\",";
    @memcpy(ram[0..4], "\x01\x02\x03\x04");

    try c.ask(batch_cmd ++
        "\"expect\":[{\"space\":\"bus\",\"addr\":2048,\"data\":\"AQ==\"},{\"space\":\"system_ram\",\"addr\":2048,\"data\":\"\"}]," ++
        "\"reads\":[{\"space\":\"system_ram\",\"addr\":0,\"len\":2},{\"space\":\"bus\",\"addr\":1,\"len\":3},{\"space\":\"bus\",\"addr\":0,\"len\":0}]," ++
        "\"writes\":[{\"space\":\"bus\",\"addr\":1,\"data\":\"CQk=\"},{\"space\":\"system_ram\",\"addr\":2,\"data\":\"CA==\"}]}", "{\"id\":1,\"ok\":true,\"result\":{\"frame\":0,\"matched\":true,\"data\":[\"AQI=\",\"AgME\",\"\"]}}");
    try testing.expectEqualSlices(u8, "\x01\x09\x08\x04", ram[0..4]);

    try c.ask(batch_cmd ++
        "\"expect\":[{\"space\":\"bus\",\"addr\":0,\"data\":\"AQ==\"},{\"space\":\"bus\",\"addr\":0,\"data\":\"AQI=\"}]," ++
        "\"reads\":[{\"space\":\"bus\",\"addr\":0,\"len\":1}],\"writes\":[{\"space\":\"bus\",\"addr\":0,\"data\":\"/w==\"}]}", "{\"id\":1,\"ok\":true,\"result\":{\"frame\":0,\"matched\":false}}");
    try f.askf(&c, "{s}\"writes\":[{{\"space\":\"bus\",\"addr\":3,\"data\":\"BQ==\"}}]}}", .{batch_cmd}, "\"matched\":true,\"data\":[]}}");
    try testing.expectEqualSlices(u8, "\x01\x09\x08\x05", ram[0..4]);

    const good = "{\"space\":\"bus\",\"addr\":0,\"data\":\"/w==\"}";
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "\"writes\":[" ++ good ++ ",{\"space\":\"rom\",\"addr\":0,\"data\":\"/w==\"}]", "\"code\":\"read_only\",\"message\":\"'writes'[1]: rom is read-only at 0x0\"" },
        .{ "\"writes\":[" ++ good ++ "," ++ good ++ ",{\"space\":\"bus\",\"addr\":8191,\"data\":\"//8=\"}]", "\"code\":\"unmapped\",\"message\":\"'writes'[2]: nothing is mapped at 0x2000 in bus\"" },
        .{ "\"reads\":[{\"space\":\"system_ram\",\"addr\":2048,\"len\":1}],\"writes\":[" ++ good ++ "]", "\"code\":\"out_of_range\",\"message\":\"'reads'[0]: " },
        .{ "\"expect\":[" ++ good ++ ",{\"space\":\"rtc\",\"addr\":0,\"data\":\"\"}]", "\"code\":\"unsupported\",\"message\":\"'expect'[1]: there is no memory space 'rtc' here\"" },
    }) |case| try f.askf(&c, "{s}{s}}}", .{ batch_cmd, case[0] }, case[1]);
    try testing.expectEqualSlices(u8, "\x01\x09\x08\x05", ram[0..4]);
}

const small_watch = "\"cmd\":\"watch_ram\",\"reads\":[{\"space\":\"save_ram\",\"addr\":0,\"len\":4},{\"space\":\"system_ram\",\"addr\":0,\"len\":1}]";
const big_watch = "\"cmd\":\"watch_ram\",\"reads\":[{\"space\":\"save_ram\",\"addr\":0,\"len\":4}" ++
    rep(",{\"space\":\"system_ram\",\"addr\":0,\"len\":2048}", 30) ++ "]";

const RamReader = struct {
    c: *Client,
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    frame: u64 = 0,

    fn deinit(r: *RamReader) void {
        r.arena.deinit();
    }

    fn message(r: *RamReader) !proto.Message {
        _ = r.arena.reset(.retain_capacity);
        const l = try r.c.line() orelse return error.Disconnected;
        return proto.parseMessage(r.arena.allocator(), try r.arena.allocator().dupe(u8, l));
    }

    fn event(r: *RamReader) !proto.Ram {
        const m = try r.message();
        if (m != .event or m.event != .ram) return error.NotRam;
        return m.event.ram;
    }

    fn next(r: *RamReader) !proto.Ram {
        const e = try r.event();
        r.frame += 1 + e.skipped;
        try testing.expectEqual(r.frame, e.frame);
        try testing.expectEqual(e.frame, testcore.sramFrames(e.data[0].?.bytes));
        return e;
    }

    fn untilSkipped(r: *RamReader) !proto.Ram {
        while (true) {
            const e = try r.event();
            if (e.skipped > 0) return e;
            r.frame += 1;
            try testing.expectEqual(r.frame, e.frame);
        }
    }
};

fn watchOf(f: *Fixture) *Watch {
    return &f.i.watches[0].?.watch;
}

fn runIntoGap(f: *Fixture) !void {
    const d: wait.Deadline = .start(testing.io, "a dropped event");
    while (watchOf(f).skipped < 5) {
        if (f.engine.paused()) f.engine.apply(.step, f.fc.t);
        try Fixture.turn(f);
        if (d.expired()) return error.TestTimeout;
    }
}

test "watch_ram: the values now, then those of every frame, before the step's reply" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    f.budget = Engine.no_budget;
    var c = try f.client();
    defer c.close();
    try c.ask("{\"id\":1,\"cmd\":\"step\",\"n\":2}", "{\"id\":1,\"ok\":true,\"result\":{\"frame\":2}}");
    try c.ask("{\"id\":2," ++ small_watch ++ "}", "{\"id\":2,\"ok\":true,\"result\":{\"frame\":2,\"data\":[\"AgAAAA==\",\"AA==\"]}}");
    try testing.expectEqual(0, f.i.server.viewers());

    var r: RamReader = .{ .c = &c, .frame = 2 };
    defer r.deinit();
    try c.send("{\"id\":3,\"cmd\":\"step\",\"n\":300}\n");
    for (0..300) |_| try testing.expectEqual(0, (try r.next()).skipped);
    try c.expect("{\"id\":3,\"ok\":true,\"result\":{\"frame\":302}}");

    try f.askf(&c, "{{\"id\":4,\"cmd\":\"write_ram\",\"space\":\"system_ram\",\"addr\":0,\"data\":\"Bw==\"}}", .{}, "{\"id\":4,\"ok\":true");
    try c.send("{\"id\":5,\"cmd\":\"step\",\"n\":1}\n");
    try testing.expectEqualStrings("\x07", (try r.next()).data[1].?.bytes);
    try c.expect("{\"id\":5,");

    f.budget = 16 * ms;
    f.engine.apply(.{ .set_speed = .max }, f.fc.t);
    f.engine.apply(.@"resume", f.fc.t);
    for (0..500) |_| try testing.expectEqual(0, (try r.next()).skipped);
}

test "watch_ram: a client that is behind misses events, never silently, while the game runs" {
    var f: Fixture = undefined;
    try f.init(.{ .paused = false });
    defer f.deinit();
    f.engine.apply(.{ .set_speed = .max }, f.fc.t);
    f.ticking = false;
    var c = try f.client();
    defer c.close();
    try f.askf(&c, "{{\"id\":1,{s}}}", .{big_watch}, "\"ok\":true,\"result\":{\"frame\":0,");
    f.ticking = true;
    try runIntoGap(&f);
    var r: RamReader = .{ .c = &c };
    defer r.deinit();
    while ((try r.next()).skipped == 0) {}
}

test "watch_ram: a gap that no frame follows ends with one more event" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    try f.askf(&c, "{{\"id\":1,{s}}}", .{big_watch}, "\"ok\":true");
    var r: RamReader = .{ .c = &c };
    defer r.deinit();

    try runIntoGap(&f);
    const ram = host.memory(lr.RETRO_MEMORY_SYSTEM_RAM).?;
    ram[0] = 0x55;
    const paused_at = f.engine.frame_number;
    var last = try r.untilSkipped();
    try testing.expectEqual(paused_at, last.frame);
    try testing.expectEqual(paused_at, r.frame + last.skipped);
    try testing.expectEqual(0x55, last.data[1].?.bytes[0]);
    try testing.expectEqual(0, watchOf(&f).skipped);

    r.frame = paused_at;
    try c.send("{\"id\":2,\"cmd\":\"step\",\"n\":100}\n");
    const d: wait.Deadline = .start(testing.io, "the step to end");
    while (f.engine.frame_number < paused_at + 100) {
        try Fixture.turn(&f);
        if (d.expired()) return error.TestTimeout;
    }
    try testing.expect(watchOf(&f).skipped > 0);
    while (true) switch (try r.message()) {
        .reply => |reply| {
            try testing.expect(reply.outcome == .ok);
            break;
        },
        .event => |e| {
            r.frame += 1;
            try testing.expectEqual(r.frame, e.ram.frame);
            try testing.expectEqual(0, e.ram.skipped);
        },
        .unknown_event => return error.UnknownEvent,
    };
    last = try r.event();
    try testing.expectEqual(paused_at + 100, last.frame);
    try testing.expectEqual(last.frame, r.frame + last.skipped);
    try testing.expectEqual(0, watchOf(&f).skipped);
}

test "watch_ram: a gap at exit ends before the exit event" {
    const Rest = struct {
        r: *RamReader,
        last: u64 = 0,
        skipped: u64 = 0,
        exited: ?proto.Exit = null,
        err: ?anyerror = null,

        fn run(x: *@This()) void {
            x.read() catch |err| {
                x.err = err;
            };
        }

        fn read(x: *@This()) !void {
            const e = try x.r.untilSkipped();
            x.last = e.frame;
            x.skipped = e.skipped;
            x.exited = (try x.r.message()).event.exit;
            try x.r.c.expectClosed();
        }
    };
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    f.i.farewell_patience = wait.default_timeout;
    var c = try f.client();
    defer c.close();
    try f.askf(&c, "{{\"id\":1,{s}}}", .{big_watch}, "\"ok\":true");
    try runIntoGap(&f);
    const end = f.engine.frame_number;

    var r: RamReader = .{ .c = &c };
    defer r.deinit();
    const gone: Client.Loop = .{ .server = null, .ctx = undefined, .turnFn = undefined };
    c.loop = &gone;
    var rest: Rest = .{ .r = &r };
    const thread: std.Thread = try .spawn(.{}, Rest.run, .{&rest});
    f.stop(.kill);
    thread.join();
    if (rest.err) |err| return err;
    try testing.expectEqual(end, rest.last);
    try testing.expectEqual(end, r.frame + rest.skipped);
    try testing.expectEqual(proto.Exit{ .reason = .kill, .frame = end }, rest.exited.?);
    try testing.expectEqual(null, f.engine.after_frame);
}

test "watch_ram: a large reply on the connection drops nothing" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    try f.askf(&c, "{{\"id\":1,{s}}}", .{small_watch}, "\"ok\":true");
    try c.send("{\"id\":2,\"cmd\":\"batch_ram\",\"reads\":[" ++ comptime rep("{\"space\":\"save_ram\",\"addr\":0,\"len\":8192},", 127) ++
        "{\"space\":\"save_ram\",\"addr\":0,\"len\":8192}]}\n");
    const d: wait.Deadline = .start(testing.io, "the batch to be answered");
    while (true) {
        const cl = &f.i.server.clients[0].?;
        if (cl.sent + cl.out.items.len - cl.out_start > Server.max_ram_waiting) break;
        try Fixture.turn(&f);
        if (d.expired()) return error.TestTimeout;
    }
    f.engine.apply(.{ .step_n = 200 }, f.fc.t);
    while (f.engine.frame_number < 200) try Fixture.turn(&f);
    try c.expect("{\"id\":2,\"ok\":true");
    var r: RamReader = .{ .c = &c };
    defer r.deinit();
    for (0..200) |_| try testing.expectEqual(0, (try r.next()).skipped);
}

test "watch_ram on_change: only frames that change something, and the one after a gap" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    const ram = host.memory(lr.RETRO_MEMORY_SYSTEM_RAM).?;
    const reads = comptime rep("{\"space\":\"system_ram\",\"addr\":0,\"len\":2048},", 30) ++ "{\"space\":\"system_ram\",\"addr\":0,\"len\":1}";
    try f.askf(&c, "{{\"id\":1,\"cmd\":\"watch_ram\",\"reads\":[{s}],\"on_change\":true}}", .{reads}, "\"ok\":true");
    try f.askf(&c, "{{\"id\":2,\"cmd\":\"step\",\"n\":5}}", .{}, "{\"id\":2,\"ok\":true,\"result\":{\"frame\":5}}");

    var r: RamReader = .{ .c = &c, .frame = 5 };
    defer r.deinit();
    const d: wait.Deadline = .start(testing.io, "a dropped event");
    while (watchOf(&f).skipped == 0) {
        ram[0] +%= 1;
        f.engine.apply(.step, f.fc.t);
        try Fixture.turn(&f);
        if (d.expired()) return error.TestTimeout;
    }
    ram[0] -%= 1;
    const sent_last = ram[0];
    try testing.expectEqual(sent_last, watchOf(&f).last.bytes[0]);
    f.engine.apply(.{ .set_speed = .max }, f.fc.t);
    f.engine.apply(.@"resume", f.fc.t);
    const after = try r.untilSkipped();
    try testing.expectEqual(r.frame + 1 + after.skipped, after.frame);
    try testing.expectEqual(sent_last, after.data[30].?.bytes[0]);

    f.engine.apply(.pause, f.fc.t);
    try testing.expectEqual(0, watchOf(&f).skipped);
    try f.askf(&c, "{{\"id\":3,\"cmd\":\"step\",\"n\":5}}", .{}, "{\"id\":3,\"ok\":true");
    ram[0] +%= 1;
    try f.askf(&c, "{{\"id\":4,\"cmd\":\"step\",\"n\":5}}", .{}, "{\"event\":\"ram\"");
    try c.expect("{\"id\":4,\"ok\":true");
}

test "watch_ram: replaced by a good one only, and ended" {
    var f: Fixture = undefined;
    try f.init(.{ .system = .nes });
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    const watch_ram = "{{\"id\":1,\"cmd\":\"watch_ram\",\"reads\":[{{\"space\":\"save_ram\",\"addr\":0,\"len\":1}},{s}]}}";
    const step_one = "{\"id\":2,\"cmd\":\"step\",\"n\":1}";
    try f.askf(&c, watch_ram, .{"{\"space\":\"system_ram\",\"addr\":0,\"len\":1}"}, "\"ok\":true");
    for ([_][2][]const u8{
        .{ "{\"space\":\"bus\",\"addr\":8191,\"len\":2}", "\"code\":\"unmapped\",\"message\":\"'reads'[1]: nothing is mapped at 0x2000 in bus\"" },
        .{ "{\"space\":\"system_ram\",\"addr\":2048,\"len\":1}", "\"code\":\"out_of_range\",\"message\":\"'reads'[1]: " },
        .{ "{\"space\":\"rtc\",\"addr\":0,\"len\":1}", "\"code\":\"unsupported\",\"message\":\"'reads'[1]: " },
        .{ "{\"space\":\"bus\",\"addr\":0,\"len\":0}", "\"code\":\"invalid_request\",\"message\":\"'reads'[1]: " },
    }) |bad| try f.askf(&c, watch_ram, .{bad[0]}, bad[1]);
    try c.ask(step_one, "{\"event\":\"ram\",\"frame\":1,\"skipped\":0,\"data\":[\"AQ==\",\"AA==\"]}");
    try c.expect("{\"id\":2,");

    try f.askf(&c, watch_ram, .{"{\"space\":\"rom\",\"addr\":0,\"len\":3}"}, "\"ok\":true");
    try c.send(step_one ++ "\n");
    var r: RamReader = .{ .c = &c, .frame = 1 };
    defer r.deinit();
    const e = try r.event();
    try testing.expectEqual(2, e.data.len);
    try testing.expectEqualStrings(host.rom().?[0..3], e.data[1].?.bytes);
    try c.expect("{\"id\":2,");

    for (0..2) |_| try c.ask("{\"id\":3,\"cmd\":\"unwatch_ram\"}", "{\"id\":3,\"ok\":true,\"result\":{\"frame\":2,\"skipped\":0}}");
    try testing.expectEqual(null, f.engine.after_frame);
    try c.ask(step_one, "{\"id\":2,\"ok\":true,\"result\":{\"frame\":3}}");
}

test "watch_ram: the count of dropped events outlives a replaced watch, and unwatch_ram says it" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    const d: wait.Deadline = .start(testing.io, "the requests to be handled");
    for ([_]bool{ true, false }) |replace| {
        try f.askf(&c, "{{\"id\":1,{s}}}", .{big_watch}, "\"ok\":true");
        const from = f.engine.frame_number;
        try runIntoGap(&f);
        const gap = watchOf(&f).skipped;
        if (replace) {
            try c.send("{\"id\":2," ++ small_watch ++ "}\n");
            while (watchOf(&f).places.len != 2) {
                try Fixture.turn(&f);
                if (d.expired()) return error.TestTimeout;
            }
        } else {
            try c.send("{\"id\":2,\"cmd\":\"unwatch_ram\"}\n");
            while (f.engine.after_frame != null) {
                try Fixture.turn(&f);
                if (d.expired()) return error.TestTimeout;
            }
        }
        for (from..f.engine.frame_number - gap) |_| try c.expect("\"skipped\":0,");
        if (replace) {
            try c.expect("{\"id\":2,\"ok\":true");
            var r: RamReader = .{ .c = &c };
            defer r.deinit();
            const e = try r.event();
            try testing.expectEqual(gap, e.skipped);
            try testing.expectEqual(2, e.data.len);
        } else {
            var buf: [64]u8 = undefined;
            try c.expect(try std.mem.print(&buf, "\"skipped\":{d}}}}}", .{gap}));
        }
    }
}

test "watch_ram: a place that is gone is null, and the others go on" {
    var f: Fixture = undefined;
    try f.init(.{ .system = .other, .core = &.{.{ .key = testcore.memory_map_key, .value = "on" }} });
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    try f.askf(&c, "{{\"id\":1,\"cmd\":\"watch_ram\",\"reads\":[{{\"space\":\"bus\",\"addr\":0,\"len\":1}},{{\"space\":\"system_ram\",\"addr\":0,\"len\":1}}],\"on_change\":true}}", .{}, "\"data\":[\"AA==\",\"AA==\"]");
    const ram = host.memory(lr.RETRO_MEMORY_SYSTEM_RAM).?;
    const step_two = "{\"id\":2,\"cmd\":\"step\",\"n\":2}";
    try host.sendTestMap(&.{.{ .ptr = ram.ptr, .start = 0x100, .len = 0x100 }});
    try c.ask(step_two, "{\"event\":\"ram\",\"frame\":1,\"skipped\":0,\"data\":[null,\"AA==\"]}");
    try c.expect("{\"id\":2,");
    try host.sendTestMap(&.{.{ .ptr = ram.ptr, .len = 0x100 }});
    try c.ask(step_two, "{\"event\":\"ram\",\"frame\":3,\"skipped\":0,\"data\":[\"AA==\",\"AA==\"]}");
    try c.expect("{\"id\":2,");
}

test "watch_ram: no viewer, but told of the exit; a client that leaves takes its watch along" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var a = try f.client();
    try f.askf(&a, "{{\"id\":1,{s}}}", .{small_watch}, "\"ok\":true");
    var b = try f.client();
    defer b.close();
    try f.askf(&b, "{{\"id\":1,{s}}}", .{small_watch}, "\"ok\":true");
    a.close();
    const d: wait.Deadline = .start(testing.io, "the watch to end");
    while (f.i.watches[0] != null) {
        try Fixture.turn(&f);
        if (f.i.watches[0] != null) try d.tick();
    }
    try b.send("{\"id\":2,\"cmd\":\"step\",\"n\":1}\n");
    try b.expect("{\"event\":\"ram\",\"frame\":1,");
    try b.expect("{\"id\":2,");

    var k = try f.client();
    defer k.close();
    try testing.expectEqual(0, f.i.watches[1].?.watch.skipped);
    try k.ask("{\"id\":3,\"cmd\":\"kill\"}", "{\"id\":3,\"ok\":true,\"result\":{\"frame\":1}}");
    f.stop(.kill);
    try b.expect("{\"event\":\"exit\",\"reason\":\"kill\",\"frame\":1}");
    try b.expectClosed();
}

test "grab_frame: the latest frame, the same over both transports" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    for ([_][]const u8{ "shm", "inline" }) |t| {
        try f.askf(&c, "{{\"id\":1,\"cmd\":\"grab_frame\",\"transport\":\"{s}\"}}", .{t}, "\"invalid_state\",\"message\":\"the game hasn't shown a frame yet\"");
    }
    try f.askf(&c, "{{\"id\":2,\"cmd\":\"step\",\"n\":5}}", .{}, "\"ok\":true");

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const want = f.engine.frame();
    try c.send("{\"id\":3,\"cmd\":\"grab_frame\",\"transport\":\"inline\"}\n");
    const in = (try grabbed(&c, arena.allocator())).@"inline";
    try testing.expectEqual(5, in.frame);
    try testing.expectEqual(want.width, in.width);
    try testing.expectEqual(want.height, in.height);
    try testing.expectEqualSlices(u8, want.rgb, in.data.bytes);

    try c.send("{\"id\":4,\"cmd\":\"grab_frame\"}\n");
    const at_slot = (try grabbed(&c, arena.allocator())).shm;
    var dir = try Io.Dir.cwd().openDir(testing.io, f.dir, .{});
    defer dir.close(testing.io);
    var r: frame_shm.Reader = try .open(testing.io, dir, &f.i.claim.fileName(.frame));
    defer r.close();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    const got = try r.read(testing.allocator, &buf, at_slot.slot, at_slot.seq);
    try testing.expectEqual(5, got.number);
    try testing.expectEqualSlices(u8, want.rgb, got.image.rgb);

    try c.send("{\"id\":5,\"cmd\":\"grab_frame\"}\n");
    try testing.expectEqual(at_slot, (try grabbed(&c, arena.allocator())).shm);
    try f.askf(&c, "{{\"id\":6,\"cmd\":\"step\",\"n\":1}}", .{}, "\"ok\":true");
    try c.send("{\"id\":7,\"cmd\":\"grab_frame\"}\n");
    const next = (try grabbed(&c, arena.allocator())).shm;
    try testing.expectEqual(6, next.frame);
    try testing.expect(next.slot != at_slot.slot);
}

fn grabbed(c: *Client, arena: Allocator) !proto.Grab {
    const m = try proto.parseMessage(arena, try arena.dupe(u8, (try c.line()).?));
    return proto.parseResult(.grab_frame, arena, m.reply.outcome.ok);
}

test "an inline frame too big for the output cap is refused, the biggest that isn't fits" {
    const room = std.base64.standard.Decoder.calcSizeUpperBound(proto.max_output - inline_overhead) catch unreachable;
    const width = room / 3;
    const rgb = try testing.allocator.alloc(u8, (width + 1) * 3);
    defer testing.allocator.free(rgb);
    @memset(rgb, 0xff);
    try testing.expectEqual(.unsupported, inlineFrame(.{ .width = width + 1, .height = 1, .rgb = rgb }, 1).failed.code);
    const fits = inlineFrame(.{ .width = width, .height = 1, .rgb = rgb[0 .. width * 3] }, std.math.maxInt(u64));
    var line: Io.Writer.Discarding = .init(&.{});
    try proto.writeReply(&line.writer, .{ .integer = std.math.minInt(i64) }, fits.ok);
    try testing.expect(line.fullCount() <= proto.max_output);
}

test "attach: frame events until detached, then the rate can't be set" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    const not_attached = "\"invalid_state\",\"message\":\"this connection isn't attached\"";
    try f.askf(&c, "{{\"id\":1,\"cmd\":\"set_viewer_fps\",\"fps\":5}}", .{}, not_attached);
    try c.ask("{\"id\":2,\"cmd\":\"attach\",\"fps\":240}", "{\"id\":2,\"ok\":true,\"result\":{\"fps\":240,\"viewers\":1}}");
    try testing.expectEqual(null, f.i.server.nextDeadline());

    try c.ask("{\"id\":3,\"cmd\":\"step\",\"n\":1}", "{\"event\":\"frame\",\"transport\":\"shm\",\"frame\":1,\"width\":256,\"height\":224,\"slot\":0,\"seq\":2}");
    try c.expect("{\"id\":3,\"ok\":true,\"result\":{\"frame\":1}}");
    f.fc.t += 1000 * ms;
    try Fixture.turn(&f);
    try testing.expectEqual(null, f.i.server.nextDeadline());

    try c.ask("{\"id\":4,\"cmd\":\"set_viewer_fps\",\"fps\":0.5}", "{\"id\":4,\"ok\":true,\"result\":{\"fps\":0.5,\"viewers\":1}}");
    try c.ask("{\"id\":5,\"cmd\":\"detach\"}", "{\"id\":5,\"ok\":true,\"result\":{\"viewers\":0}}");
    try c.ask("{\"id\":6,\"cmd\":\"step\",\"n\":1}", "{\"id\":6,\"ok\":true,\"result\":{\"frame\":2}}");
    try c.ask("{\"id\":7,\"cmd\":\"detach\"}", "{\"id\":7,\"ok\":true,\"result\":{\"viewers\":0}}");
    try f.askf(&c, "{{\"id\":8,\"cmd\":\"set_viewer_fps\",\"fps\":5}}", .{}, not_attached);
}

test "attach: a running game's events keep to the rate, and copy no other frame" {
    var f: Fixture = undefined;
    try f.init(.{ .paused = false });
    defer f.deinit();
    f.engine.apply(.{ .set_speed = .max }, f.fc.t);
    var c = try f.client();
    defer c.close();
    try f.askf(&c, "{{\"id\":1,\"cmd\":\"attach\",\"fps\":10}}", .{}, "\"ok\":true");
    const start_t = f.fc.t;
    while (f.fc.t < start_t + 1000 * ms) try Fixture.turn(&f);
    try testing.expect(f.engine.frame_number >= 900);
    const last = f.i.published.?.at;
    const copies = (last.seq / 2 - 1) * 2 + last.slot + 1;
    try testing.expect(copies <= 11);
}

test "attach: at the game's rate every frame is announced in the turn that ran it" {
    var f: Fixture = undefined;
    try f.init(.{ .paused = false });
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    f.ticking = false;
    try f.askf(&c, "{{\"id\":1,\"cmd\":\"attach\",\"fps\":59.5}}", .{}, "\"ok\":true");
    if (f.engine.frame_number > 0) try c.expect("\"event\":\"frame\"");
    for (0..60) |_| {
        f.fc.t = @max(f.fc.t, f.engine.nextDeadline(f.fc.t).?);
        f.ticking = true;
        try Fixture.turn(&f);
        f.ticking = false;
        var want: [32]u8 = undefined;
        try testing.expectEqual(f.engine.frame_number, f.i.published.?.at.frame);
        try c.expect(try std.mem.print(&want, "\"frame\":{d},", .{f.engine.frame_number}));
    }
    try testing.expect(f.engine.frame_number >= 60);
}

test "without a frame file only inline frames work" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    try f.askf(&c, "{{\"id\":0,\"cmd\":\"attach\",\"fps\":60}}", .{}, "\"ok\":true");
    f.i.shm.?.close();
    f.i.shm = null;
    try f.askf(&c, "{{\"id\":1,\"cmd\":\"step\",\"n\":1}}", .{}, "\"ok\":true");
    try testing.expect(f.i.publish_failed);
    f.fc.t += 1000 * ms;
    try Fixture.turn(&f);
    try testing.expectEqual(null, f.i.server.nextDeadline());
    try f.askf(&c, "{{\"id\":2,\"cmd\":\"info\"}}", .{}, "\"transports\":[\"inline\"]");
    try f.askf(&c, "{{\"id\":3,\"cmd\":\"grab_frame\"}}", .{}, "\"unsupported\"");
    try f.askf(&c, "{{\"id\":4,\"cmd\":\"attach\",\"fps\":60}}", .{}, "\"unsupported\"");
    try f.askf(&c, "{{\"id\":5,\"cmd\":\"grab_frame\",\"transport\":\"inline\"}}", .{}, "\"ok\":true");
}

test "what keeps an instance from starting is said, and leaves nothing behind" {
    var f: Fixture = undefined;
    try f.init(.{ .name = "bot" });
    defer f.deinit();
    const before = try f.files();
    for ([_]struct { ?[]const u8, []const u8, []const u8, anyerror }{
        .{ "bot", f.dir, "another instance is already named 'bot'", error.NameTaken },
        .{ "Bot", f.dir, "'Bot' can't be an instance's name: use at most 32 of a-z, 0-9, _ and -", error.CantServe },
        .{ null, "r", "TEMUI_RUNTIME_DIR must be an absolute path, not r", error.CantServe },
    }) |case| {
        var second: Instance = undefined;
        try testing.expectError(case[3], second.start(testing.allocator, testing.io, &f.engine, &f.saves, .{
            .kind = .run,
            .name = case[0],
            .system = .other,
            .env = .{ .temui_runtime_dir = case[1] },
            .hooks = f.i.hooks,
        }, 0, &f.diag));
        try testing.expectEqualStrings(case[2], f.diag.message());
    }
    try testing.expectEqual(before, try f.files());
    try testing.expectEqual(&f.i.queue, f.engine.queue.?);
}
