//! A running game as other programs see it (D5, D6): its entry in the
//! registry, its control socket, and what the socket's commands do to the
//! `Engine`. `run --headless`, `play` and the browser each host one per
//! loaded game.
//!
//! The host calls `service` when its wait reports `Wake.control`, and `tick`
//! in every turn of its loop, after `GameSaves.tick` and `Engine.tick` (also
//! while the game is covered and the engine isn't ticked). All run on the
//! loop's thread, so a command always finds the game between two frames.
//!
//! An `Instance` must not move once started: the engine and the loop's wait
//! point into it.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const lr = @import("libretro");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Pinned = @import("../Pinned.zig");
const host = @import("../libretro/host.zig");
const env = @import("../libretro/env.zig");
const dirs = @import("../fs/dirs.zig");
const fs_path = @import("../fs/path.zig");
const reason = @import("../fs/reason.zig");
const temui_log = @import("../log.zig");
const layout = @import("../saves/layout.zig");
const States = @import("../saves/States.zig");
const Engine = @import("../play/Engine.zig");
const GameSaves = @import("../play/GameSaves.zig");
const rundir = @import("rundir.zig");
const registry = @import("registry.zig");
const proto = @import("proto.zig");
const frame_shm = @import("frame_shm.zig");
const InputQueue = @import("InputQueue.zig");
const Server = @import("Server.zig");
const term_text = @import("../term/text.zig");

const log = std.log.scoped(.control);

const Instance = @This();

/// How long clients get to take their last replies when the game ends.
const farewell_patience: Io.Duration = .fromMilliseconds(500);

pub const Config = struct {
    kind: registry.Kind,
    /// `--name`.
    name: ?[]const u8 = null,
    detached: bool = false,
    system: layout.System,
    /// Where the runtime directory is found.
    env: dirs.Env,
    hooks: Hooks,
};

/// What the host does about commands.
pub const Hooks = struct {
    ctx: *anyopaque,
    /// A command was applied to the engine, also one that changed nothing: a
    /// `pause` while paused still says the game is to stay so.
    statusChangedFn: *const fn (ctx: *anyopaque, change: Change) void,
    /// End the game once the loop is back: the reply isn't sent yet.
    killFn: *const fn (ctx: *anyopaque) void,
};

pub const Change = enum { paused, resumed, stepped, speed };

/// A `step` that is answered once its frames have run.
const Step = struct {
    from: Server.Ref,
    /// The frame it ends with.
    target: u64,
    /// `Pacer.steps_cut` when it was asked for: once that differs, its
    /// frames won't run.
    cut: u64,
};

/// A `save_state` that is answered once its file is written.
const Save = struct {
    from: Server.Ref,
    token: GameSaves.Token,
    /// The file, as the reply gives it; owned.
    path: []const u8,
    /// The last frame run when the state was taken.
    frame: u64,
};

/// Room in a reply line for all but an inline frame's pixels.
const inline_overhead = 1024;

pinned: Pinned = .{},
gpa: Allocator,
io: Io,
engine: *Engine,
saves: *GameSaves,
hooks: Hooks,
/// Holds what `meta` points at.
arena: std.heap.ArenaAllocator,
run: rundir.RunDir,
claim: registry.Claim,
meta: registry.Metadata,
server: Server,
/// Null: it couldn't be created, so frames only go inline.
shm: ?frame_shm.Writer,
queue: InputQueue = .{},
/// By the client's slot.
steps: [Server.max_clients]?Step = @splat(null),
/// By the client's slot.
state_saves: [Server.max_clients]?Save = @splat(null),
last_token: GameSaves.Token = 0,
/// The `Engine.frameSeq` of the last picture attached clients were owed.
shown: u64 = 0,
/// The frame last put into shared memory, by its `Engine.frameSeq`.
published: ?struct { seq: u64, at: proto.ShmFrame } = null,
/// The last frame for an event couldn't be put there (logged).
publish_failed: bool = false,
/// Something is over the game, so it doesn't run (`setCovered`).
covered: bool = false,
/// On the engine's clock.
started_ns: i96,
/// The current `service`'s time.
now: i96,

/// Registers the loaded game and listens, in place. On error.CantServe
/// `diag` says why; the game can run on without. On error.NameTaken too, but
/// whoever chose the name would then reach the other instance by it.
pub fn start(i: *Instance, gpa: Allocator, io: Io, engine: *Engine, saves: *GameSaves, cfg: Config, now: i96, diag: *host.Diagnostic) error{ OutOfMemory, CantServe, NameTaken }!void {
    i.* = .{
        .gpa = gpa,
        .io = io,
        .engine = engine,
        .saves = saves,
        .hooks = cfg.hooks,
        .arena = .init(gpa),
        .run = undefined,
        .claim = undefined,
        .meta = undefined,
        .server = undefined,
        .shm = null,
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
    // Before the claim goes: Windows can't delete the file of a socket in use.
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

/// The ROM's path, absolute: whoever lists the instance is somewhere else.
fn romPath(arena: Allocator, io: Io) Allocator.Error![]const u8 {
    const p = host.romPath();
    if (fs_path.isAbsolute(p, builtin.os.tag)) return utf8(arena, p);
    const cwd = std.process.currentPathAlloc(io, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return utf8(arena, p),
    };
    return utf8(arena, try fs_path.join(arena, cwd, p, builtin.os.tag));
}

/// A copy that JSON can hold: a path or a core's name may be any bytes.
fn utf8(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    return arena.print("{f}", .{std.unicode.fmtUtf8(s)});
}

/// Tells the clients the game has ended, disconnects them, and removes the
/// entry: a client that sees the end finds it gone. Waits for saves under
/// way, to answer them, so `GameSaves` must still be open. The engine stays
/// usable.
pub fn stop(i: *Instance, why: proto.ExitReason) void {
    i.pinned.assertNotMoved();
    i.settleSteps(.exiting);
    i.saves.settle();
    i.settleSaves();
    i.server.farewell(i.io, .{ .reason = why, .frame = i.engine.frame_number }, farewell_patience);
    i.engine.queue = null;
    i.engine.socket_input = @splat(@splat(false));
    if (i.shm) |*s| s.close();
    log.info("instance {s}: gone ({t}, frame {d})", .{ i.meta.id, why, i.engine.frame_number });
    i.claim.release();
    i.server.deinit();
    i.queue.deinit(i.gpa);
    i.run.deinit(i.gpa, i.io);
    i.arena.deinit();
    i.* = undefined;
}

// ---- The loop's side -----------------------------------------------------

/// Runs the commands that have arrived.
pub fn service(i: *Instance, now: i96) void {
    i.pinned.assertNotMoved();
    i.now = now;
    i.server.service(now, .{ .ctx = i, .handleFn = handle });
}

/// Every turn of the loop: answers what has finished since the last one, and
/// sends attached clients the frames they are due.
pub fn tick(i: *Instance, now: i96) void {
    i.pinned.assertNotMoved();
    i.settleSteps(.running);
    i.settleSaves();
    i.sendFrames(now);
}

/// Something covers the game (the browser, say) or no longer does. The host
/// stops ticking the engine meanwhile; a step under way ends.
pub fn setCovered(i: *Instance, covered: bool, now: i96) void {
    i.covered = covered;
    if (!covered) return;
    // Drops what a step has left, or it would run once uncovered.
    if (i.engine.paused()) i.engine.apply(.pause, now);
    i.settleSteps(.running);
}

/// Answers the steps that have run, or won't.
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
                else if (i.covered)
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

/// Answers the saves whose files are written, or couldn't be.
fn settleSaves(i: *Instance) void {
    while (i.saves.takeResult()) |r| {
        const slot = for (&i.state_saves) |*slot| {
            if (slot.*) |s| if (s.token == r.token) break slot;
        } else continue; // its client left, and another took the slot
        const s = slot.*.?;
        defer {
            i.gpa.free(s.path);
            slot.* = null;
        }
        if (r.err) |err| {
            var buf: [256]u8 = undefined;
            const message = std.mem.print(&buf, "the file couldn't be written: {s}", .{reason.of(err)}) catch "the file couldn't be written";
            i.server.finish(s.from, refuse(.io_error, message));
        } else i.server.finish(s.from, .{ .ok = .{ .save_state = .{ .path = s.path, .frame = s.frame } } });
    }
}

/// A frame is copied only here, when a client is due one, and for
/// `grab_frame`.
fn sendFrames(i: *Instance, now: i96) void {
    const seq = i.engine.frameSeq();
    if (seq != i.shown and i.engine.frame().rgb.len > 0) {
        i.shown = seq;
        i.server.newPicture();
    }
    if (!i.server.frameDue(now)) return;
    const at_slot: ?proto.ShmFrame = i.publish() catch |err| failed: {
        // Once, not for every frame.
        if (!i.publish_failed) log.warn("no frame events: can't put the frame into shared memory: {s}", .{reason.of(err)});
        break :failed null;
    };
    i.publish_failed = at_slot == null;
    i.server.sendFrame(now, at_slot);
}

/// Puts the latest frame into shared memory, unless it is there already.
fn publish(i: *Instance) !proto.ShmFrame {
    const shm = if (i.shm) |*s| s else return error.NoFrameFile;
    const seq = i.engine.frameSeq();
    if (i.published) |p| if (p.seq == seq) return p.at;
    const new = try shm.publish(i.engine.frame(), i.engine.frame_number);
    i.published = .{ .seq = seq, .at = new };
    return new;
}

// ---- Commands ------------------------------------------------------------

fn handle(ctx: *anyopaque, arena: Allocator, from: Server.Ref, args: proto.Args) Allocator.Error!Server.Answer {
    const i: *Instance = @ptrCast(@alignCast(ctx));
    const e = i.engine;
    switch (args) {
        .hello => return .{ .ok = .{ .hello = .{ .temui = build_options.version, .instance = i.meta } } },
        .info => return .{ .ok = .{ .info = try i.info(arena, from) } },
        .pause => {
            e.apply(.pause, i.now);
            i.settleSteps(.running);
            i.changed(.paused);
            return .{ .ok = .{ .pause = i.at() } };
        },
        .@"resume" => {
            if (i.covered) return refuse(.invalid_state, covered_text);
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
        .memory => return .{ .ok = .{ .memory = .{ .spaces = try spaces(arena) } } },
        .read_ram => |a| switch (try region(arena, a.space, a.addr, a.len)) {
            .refused => |r| return r,
            // Written out before the next frame runs.
            .bytes => |b| return .{ .ok = .{ .read_ram = .{ .frame = e.frame_number, .data = .{ .bytes = b } } } },
        },
        .write_ram => |a| switch (try region(arena, a.space, a.addr, a.data.bytes.len)) {
            .refused => |r| return r,
            .bytes => |b| {
                @memcpy(b, a.data.bytes);
                return .{ .ok = .{ .write_ram = i.at() } };
            },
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
    }
}

const covered_text = "the game is covered by another screen, so it can't run";
const no_shm_text = "the instance has no shared-memory frame file; use grab_frame with \"inline\"";

fn refuse(code: proto.ErrorCode, message: []const u8) Server.Answer {
    return .{ .failed = .{ .code = code, .message = message } };
}

fn at(i: *const Instance) proto.At {
    return .{ .frame = i.engine.frame_number };
}

fn changed(i: *Instance, change: Change) void {
    i.hooks.statusChangedFn(i.hooks.ctx, change);
}

fn step(i: *Instance, from: Server.Ref, n: u64) Server.Answer {
    const e = i.engine;
    if (i.covered) return refuse(.invalid_state, covered_text);
    if (!e.paused()) return refuse(.invalid_state, "the game is running; pause it first");
    // After the frames that others' steps still have to run.
    const begin = e.frame_number + e.pacer.step_credit;
    const target = @min(begin + n, e.frame_limit orelse std.math.maxInt(u64));
    if (target > begin) e.apply(.{ .step_n = target - begin }, i.now);
    i.changed(.stepped);
    // Already at the frame limit.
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
        error.SerializeFailed, error.NoDirectory => |e| stateFailed(arena, shown_path, States.saveFailedReason(e)),
    };
    const slot = &i.state_saves[from.slot];
    // One whose client has left.
    if (slot.*) |old| i.gpa.free(old.path);
    slot.* = .{ .from = from, .token = i.last_token, .path = shown_path, .frame = i.engine.frame_number };
    kept = true;
    return .later;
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
        else => |e| stateFailed(arena, shown_path, States.loadFailedReason(e)),
    };
    return .{ .ok = .{ .load_state = .{ .path = shown_path, .frame = i.engine.frame_number } } };
}

fn nowhere(err: error{ NoSaveDir, SavingOff }) Server.Answer {
    return switch (err) {
        error.NoSaveDir => refuse(.no_save_dir, "this run has no save directory: give a 'path', or start it with --persist"),
        error.SavingOff => refuse(.io_error, "saving is off for this game; the instance's log says why"),
    };
}

fn stateFailed(arena: Allocator, path: []const u8, why: []const u8) Allocator.Error!Server.Answer {
    return refuse(.io_error, try arena.print("{s}: {s}", .{ path, why }));
}

/// `len` bytes at `addr` of the core's memory `space`.
fn region(arena: Allocator, space: []const u8, addr: u64, len: u64) Allocator.Error!union(enum) { bytes: []u8, refused: Server.Answer } {
    const m = (if (std.meta.stringToEnum(proto.Space, space)) |s| memoryOf(s) else null) orelse
        return .{ .refused = refuse(.unsupported, try arena.print("there is no memory space '{s}' here", .{term_text.utf8Cut(space, 64)})) };
    if (addr > m.len or len > m.len - addr)
        return .{ .refused = refuse(.out_of_range, try arena.print("{s} has {d} bytes; {d} at {d} go past its end", .{ space, m.len, len, addr })) };
    return .{ .bytes = m[@intCast(addr)..][0..@intCast(len)] };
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

/// The reply with the pixels in it, unless that is more than a client may
/// be owed: it would be disconnected.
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
    const others = i.server.viewers() - @intFromBool(i.server.attached(from));
    if (others > 0 and !force) return .{ .failed = .{
        .code = .in_use,
        .message = try arena.print("{d} other client{s} watching it; send \"force\": true to end it anyway", .{ others, if (others == 1) " is" else "s are" }),
        .viewers = others,
    } };
    log.info("instance {s}: killed by client {d}", .{ i.meta.id, from.number });
    i.hooks.killFn(i.hooks.ctx);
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
        .rom = m.rom,
        .core = m.core,
        .system = m.system,
        .frame = e.frame_number,
        .frame_limit = e.frame_limit,
        .progress = if (e.frame_limit) |n| progress(e.frame_number, n) else null,
        .paused = e.paused(),
        .covered = i.covered,
        .speed = .{ .value = e.speed() },
        .fps = e.stats().rates(i.now).emulated_fps,
        .uptime = @as(f64, @floatFromInt(@max(i.now - i.started_ns, 0))) / std.time.ns_per_s,
        .viewers = i.server.viewers(),
        .you_attached = i.server.attached(from),
        .persist = if (i.saves.saveDir()) |d| try utf8(arena, d) else null,
        .spaces = try spaces(arena),
        .transports = if (i.shm != null) &.{ "shm", "inline" } else &.{"inline"},
    };
}

fn progress(frame: u64, limit: u64) f64 {
    if (frame >= limit) return 1;
    return @as(f64, @floatFromInt(frame)) / @as(f64, @floatFromInt(limit));
}

/// The memory spaces the core has.
fn spaces(arena: Allocator) Allocator.Error![]const proto.SpaceInfo {
    var list: std.ArrayList(proto.SpaceInfo) = .empty;
    for (std.enums.values(proto.Space)) |s| {
        const m = memoryOf(s) orelse continue;
        try list.append(arena, .{ .space = @tagName(s), .size = m.len });
    }
    return list.items;
}

fn memoryOf(s: proto.Space) ?[]u8 {
    return host.memory(switch (s) {
        .save_ram => lr.RETRO_MEMORY_SAVE_RAM,
        .rtc => lr.RETRO_MEMORY_RTC,
        .system_ram => lr.RETRO_MEMORY_SYSTEM_RAM,
        .video_ram => lr.RETRO_MEMORY_VIDEO_RAM,
    });
}

// ---- Tests ---------------------------------------------------------------

const testing = std.testing;
const time = @import("../time.zig");
const logs = @import("../testing/logs.zig");
const tmp_mod = @import("../testing/tmp.zig");
const testcore = @import("testcore_spec");
const Client = @import("../testing/ControlClient.zig");
const ms = std.time.ns_per_ms;

/// The test core served from a runtime directory of its own, on a fake
/// clock where every frame takes 1 ms.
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
    /// What the hooks were told.
    changes: std.ArrayList(Change) = .empty,
    kills: u32 = 0,
    /// The host's loop runs the engine.
    ticking: bool = true,

    const Options = struct {
        name: ?[]const u8 = null,
        paused: bool = true,
        frame_limit: ?u64 = null,
        /// Saving to `saves` in the temporary directory, or only reading it.
        saves: enum { off, on, read_only } = .off,
        core: []const env.Override = &.{},
    };

    fn init(f: *Fixture, o: Options) !void {
        f.* = .{ .tmp = testing.tmpDir(.{}), .dir = undefined };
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
        try f.begin(o.name);
    }

    fn begin(f: *Fixture, name: ?[]const u8) !void {
        try f.i.start(testing.allocator, testing.io, &f.engine, &f.saves, .{
            .kind = .run,
            .name = name,
            .system = .snes,
            .env = .{ .temui_runtime_dir = f.dir },
            .hooks = .{ .ctx = f, .statusChangedFn = noteChange, .killFn = noteKill },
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

    fn noteKill(ctx: *anyopaque) void {
        const f: *Fixture = @ptrCast(@alignCast(ctx));
        f.kills += 1;
    }

    /// One turn of a host's loop: at most 4 frames.
    fn turn(ctx: *anyopaque) anyerror!void {
        const f: *Fixture = @ptrCast(@alignCast(ctx));
        f.i.service(f.fc.t);
        f.saves.tick(f.fc.t);
        if (f.ticking) _ = try f.engine.tick(f.fc.t, 4 * ms);
        f.i.tick(f.fc.t);
    }

    /// `sub` in the temporary directory, as JSON text; free it.
    fn jsonPath(f: *Fixture, sub: []const u8) ![]u8 {
        const root = Io.Dir.path.dirname(f.dir).?;
        const p = try fs_path.join(testing.allocator, root, sub, builtin.os.tag);
        defer testing.allocator.free(p);
        return std.json.Stringify.valueAlloc(testing.allocator, p, .{});
    }

    /// Sends a printed request and checks for `part` in the reply.
    fn askf(_: *Fixture, c: *Client, comptime fmt: []const u8, args: anytype, part: []const u8) !void {
        const r = try testing.allocator.print(fmt ++ "\n", args);
        defer testing.allocator.free(r);
        try c.send(r);
        try c.expect(part);
    }

    fn client(f: *Fixture) !Client {
        return .open(&f.loop, f.i.meta.socket);
    }

    /// Sends a long `step` and turns the loop until it is under way.
    fn beginStep(f: *Fixture, c: *Client, request: []const u8) !void {
        const before = f.engine.frame_number;
        try c.send(request);
        try c.send("\n");
        const d: @import("../testing/wait.zig").Deadline = .start(testing.io, "the step to begin");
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
    // Lock, socket, metadata, frame file, and the registry's own lock.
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
        .spaces = &.{ .{ .space = "save_ram", .size = testcore.sram_size }, .{ .space = "system_ram", .size = testcore.ram_size } },
        .transports = &.{ "shm", "inline" },
    };
    try testing.expectEqualDeep(want, got);

    // Another client isn't the one attached.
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
    // More than a turn of the loop runs.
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
    // The host hasn't ended the run yet.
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
    // It was answered at the end of the turn that ran frame 10.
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
                // Pauses and steps on with the keyboard, before the next tick.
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
    // It may get the same slot.
    var b = try f.client();
    defer b.close();
    // Its frames still run, before the next step's.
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
    // Its own watching doesn't count.
    try b.ask("{\"id\":3,\"cmd\":\"kill\"}", "{\"id\":3,\"ok\":true,\"result\":{\"frame\":3}}");
    try testing.expectEqual(1, f.kills);
    try a.ask("{\"id\":4,\"cmd\":\"kill\",\"force\":true}", "{\"id\":4,\"ok\":true,\"result\":{\"frame\":3}}");
    try testing.expectEqual(2, f.kills);

    f.stop(.kill);
    try b.expect("{\"event\":\"exit\",\"reason\":\"kill\",\"frame\":3}");
    try b.expectClosed();
    try a.expectClosed();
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
    // It is there already.
    const parsed = try std.json.parseFromSlice([]const u8, testing.allocator, slot, .{});
    defer parsed.deinit();
    _ = try Io.Dir.cwd().statFile(testing.io, parsed.value, .{});
    try f.askf(&c, "{{\"id\":3,\"cmd\":\"save_state\",\"name\":\"boss\"}}", .{}, "boss.state");
    try f.askf(&c, "{{\"id\":4,\"cmd\":\"step\",\"n\":2}}", .{}, "\"frame\":5}");
    try f.askf(&c, "{{\"id\":5,\"cmd\":\"save_state\",\"path\":{s}}}", .{by_path}, "\"frame\":5}");

    // The core goes back; the frame number doesn't.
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
        // Only the writer finds this one: a file where the directory goes.
        try f.tmp.dir.deleteTree(testing.io, "saves/states");
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "saves/states", .data = "" });
        try f.askf(&c, "{{\"id\":4,\"cmd\":\"save_state\",\"slot\":1}}", .{}, "\"io_error\",\"message\":\"the file couldn't be written: ");
    }
    {
        // Without a save directory of its own, by path only.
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

test "a save's client may leave before it is written, and is answered though the instance stops" {
    var f: Fixture = undefined;
    try f.init(.{ .saves = .on });
    defer f.deinit();
    // Its results aren't taken in while this turns.
    const Late = struct {
        fn turn(ctx: *anyopaque) anyerror!void {
            const fx: *Fixture = @ptrCast(@alignCast(ctx));
            fx.i.service(fx.fc.t);
        }
    };
    const d: @import("../testing/wait.zig").Deadline = .start(testing.io, "the saves to be asked for");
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
    for (f.i.state_saves) |s| try testing.expectEqual(null, s);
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
            const d: @import("../testing/wait.zig").Deadline = .start(testing.io, "the save to be asked for");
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
    try testing.expectEqual(2, f.i.state_saves[0].?.token);
    f.saves.settle();
    f.i.tick(f.fc.t);
    try testing.expectEqual(null, f.i.state_saves[0]);
    try b.expect("{\"id\":2,\"ok\":true,\"result\":{\"path\":");
}

test "memory: listed, read and written, within its bounds" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var c = try f.client();
    defer c.close();
    try c.ask("{\"id\":1,\"cmd\":\"memory\"}", std.fmt.comptimePrint(
        "{{\"id\":1,\"ok\":true,\"result\":{{\"spaces\":[{{\"space\":\"save_ram\",\"size\":{d}}},{{\"space\":\"system_ram\",\"size\":{d}}}]}}}}",
        .{ testcore.sram_size, testcore.ram_size },
    ));
    try c.ask("{\"id\":2,\"cmd\":\"write_ram\",\"space\":\"system_ram\",\"addr\":0,\"data\":\"/wEC\"}", "{\"id\":2,\"ok\":true,\"result\":{\"frame\":0}}");
    try c.ask("{\"id\":3,\"cmd\":\"read_ram\",\"space\":\"system_ram\",\"addr\":0,\"len\":4}", "{\"id\":3,\"ok\":true,\"result\":{\"frame\":0,\"data\":\"/wECAA==\"}}");
    // The game sees it: the row the core draws from byte 0 is no longer black.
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
    // Refused whole: nothing of it is written.
    try f.askf(&c, "{{\"id\":6,\"cmd\":\"write_ram\",\"space\":\"system_ram\",\"addr\":{d},\"data\":\"AQI=\"}}", .{size - 1}, "\"out_of_range\"");
    try testing.expectEqual(0, host.memory(lr.RETRO_MEMORY_SYSTEM_RAM).?[size - 1]);
    try f.askf(&c, "{{\"id\":7,\"cmd\":\"write_ram\",\"space\":\"rtc\",\"addr\":0,\"data\":\"AQI=\"}}", .{}, "\"unsupported\"");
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

    // The same frame isn't copied again; the next one is.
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
    // Nothing to show yet, and nothing to wake the loop for.
    try c.ask("{\"id\":2,\"cmd\":\"attach\",\"fps\":240}", "{\"id\":2,\"ok\":true,\"result\":{\"fps\":240,\"viewers\":1}}");
    try testing.expectEqual(null, f.i.server.nextDeadline());

    // The reply comes before its last frame's event.
    try c.ask("{\"id\":3,\"cmd\":\"step\",\"n\":1}", "{\"id\":3,\"ok\":true,\"result\":{\"frame\":1}}");
    try c.expect("{\"event\":\"frame\",\"transport\":\"shm\",\"frame\":1,\"width\":256,\"height\":224,\"slot\":0,\"seq\":2}");
    // While nothing changes, nothing is sent.
    f.fc.t += 1000 * ms;
    try Fixture.turn(&f);
    try testing.expectEqual(null, f.i.server.nextDeadline());

    try c.ask("{\"id\":4,\"cmd\":\"set_viewer_fps\",\"fps\":0.5}", "{\"id\":4,\"ok\":true,\"result\":{\"fps\":0.5,\"viewers\":1}}");
    try c.ask("{\"id\":5,\"cmd\":\"detach\"}", "{\"id\":5,\"ok\":true,\"result\":{\"viewers\":0}}");
    try c.ask("{\"id\":6,\"cmd\":\"step\",\"n\":1}", "{\"id\":6,\"ok\":true,\"result\":{\"frame\":2}}");
    // No event in between.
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
    // 1 s of 1 ms frames, as the engine's clock counts them.
    const start_t = f.fc.t;
    while (f.fc.t < start_t + 1000 * ms) try Fixture.turn(&f);
    try testing.expect(f.engine.frame_number >= 900);
    // Two slots in turn, each one's `seq` 2 more every time.
    const last = f.i.published.?.at;
    const copies = (last.seq / 2 - 1) * 2 + last.slot + 1;
    try testing.expect(copies <= 11);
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
    // Its event couldn't be sent, and isn't tried again and again.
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
