//! The sync menu's work (D15): one key pressed in this temui acts on every
//! running one, found in the registry and driven over their sockets.
//!
//! Asking the others can take a while, so each operation runs on a thread of
//! its own, one at a time and in the order pressed: a step after a pause
//! finds everything paused. This temui's own game isn't asked over its
//! socket, which it may not have: the loop does its part when it takes the
//! result, before the next operation starts.
//!
//! The loop calls `start` before each wait and `take` after it, and wakes
//! every `poll_ns` while `working`. A `Sync` must not move while it is.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Pinned = @import("../Pinned.zig");
const dirs = @import("../fs/dirs.zig");
const client = @import("client.zig");
const proto = @import("proto.zig");
const registry = @import("registry.zig");
const rundir = @import("rundir.zig");

const log = std.log.scoped(.control);

const Sync = @This();

pub const poll_ns: i96 = 5 * std.time.ns_per_ms;

/// Operations waiting for the one under way. More are dropped: only an
/// instance that hangs lets them pile up.
const max_queued = 16;

pub const Op = enum { normal_speed, faster, slower, toggle_pause, step };

/// What one operation comes to, once the others are known.
pub const Act = union(enum) {
    normal_speed,
    faster,
    slower,
    pause,
    @"resume",
    /// That many frames, on the paused ones.
    step: u32,
};

pub const Result = struct {
    act: Act,
    changed: u32 = 0,
    /// Running, for a step; covered, for a step or resuming.
    skipped: u32 = 0,
    failed: u32 = 0,
    /// The other instances couldn't be found (logged).
    alone: bool = false,

    /// `Sync: paused 3 instances, 1 failed`.
    pub fn format(r: Result, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("Sync: {s} {d} instance{s}", .{
            switch (r.act) {
                .normal_speed => "normal speed on",
                .faster => "faster on",
                .slower => "slower on",
                .pause => "paused",
                .@"resume" => "resumed",
                .step => "stepped",
            },
            r.changed,
            if (r.changed == 1) "" else "s",
        });
        if (r.skipped > 0) try w.print(", {d} skipped", .{r.skipped});
        if (r.failed > 0) try w.print(", {d} failed", .{r.failed});
        if (r.alone) try w.writeAll("; can't find the others (see the log)");
    }
};

const Queued = struct { op: Op, n: u32 = 1 };

gpa: Allocator,
io: Io,
/// Where the runtime directory is found; null: this game is on its own.
env: ?dirs.Env,
/// For each step of asking or driving an instance: one that hangs holds up
/// the keys pressed after it, and quitting.
timeout: Io.Duration = .fromSeconds(1),
/// This process's own instance, if it has one: left out.
own: ?registry.Id = null,
queue: [max_queued]Queued = undefined,
queued: usize = 0,
/// Under way, or finished and not yet taken, while `busy`.
job: Job = undefined,
busy: bool = false,
pinned_while_busy: Pinned = .{},
/// Null while `busy`: there was no thread to be had, and the job is done.
thread: ?std.Thread = null,

pub fn init(gpa: Allocator, io: Io, env: ?dirs.Env) Sync {
    return .{ .gpa = gpa, .io = io, .env = env };
}

/// Waits for the operation under way, which stops at the next instance.
pub fn deinit(s: *Sync) void {
    if (s.busy) s.pinned_while_busy.assertNotMoved();
    if (s.thread) |t| {
        s.job.cancelled.store(true, .monotonic);
        t.join();
    }
    s.* = undefined;
}

pub fn push(s: *Sync, op: Op) void {
    // Steps in a row are one: a held key mustn't leave a backlog.
    if (op == .step and s.queued > 0 and s.queue[s.queued - 1].op == .step) {
        const n = &s.queue[s.queued - 1].n;
        n.* = @min(n.* + 1, proto.max_step);
        return;
    }
    if (s.queued == max_queued) return log.warn("sync: {d} operations are waiting; {t} dropped", .{ max_queued, op });
    s.queue[s.queued] = .{ .op = op };
    s.queued += 1;
}

/// Something is under way, or waits to be.
pub fn working(s: *const Sync) bool {
    return s.busy or s.queued > 0;
}

/// Starts the next operation, unless one is under way. `running`: this
/// temui's own game is.
pub fn start(s: *Sync, running: bool) void {
    if (s.busy or s.queued == 0) return;
    const next = s.queue[0];
    s.queued -= 1;
    @memmove(s.queue[0..s.queued], s.queue[1..][0..s.queued]);
    s.job = .{ .gpa = s.gpa, .io = s.io, .env = s.env, .timeout = s.timeout, .own = s.own, .todo = next, .running = running };
    s.busy = true;
    s.pinned_while_busy.pin();
    s.thread = std.Thread.spawn(.{}, Job.run, .{&s.job}) catch |err| failed: {
        log.warn("sync: can't start a thread: {t}", .{err});
        s.job.result = .{ .act = s.job.act(running), .alone = true };
        s.job.done.store(true, .release);
        break :failed null;
    };
}

/// The operation that has finished, if one has, for the loop to do on its
/// own game and count.
pub fn take(s: *Sync) ?Result {
    if (!s.busy) return null;
    s.pinned_while_busy.assertNotMoved();
    if (!s.job.done.load(.acquire)) return null;
    if (s.thread) |t| t.join();
    s.thread = null;
    s.busy = false;
    return s.job.result;
}

const Job = struct {
    gpa: Allocator,
    io: Io,
    env: ?dirs.Env,
    timeout: Io.Duration,
    own: ?registry.Id,
    todo: Queued,
    /// This temui's own game was running at the start.
    running: bool,
    cancelled: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    /// Once `done`.
    result: Result = undefined,

    fn run(j: *Job) void {
        j.result = j.work() catch |err| failed: {
            log.warn("sync: can't list the instances: {t}", .{err});
            break :failed .{ .act = j.act(j.running), .alone = true };
        };
        j.done.store(true, .release);
    }

    /// Pausing and resuming is one key: anything running is paused first.
    fn act(j: *const Job, any_running: bool) Act {
        return switch (j.todo.op) {
            .normal_speed => .normal_speed,
            .faster => .faster,
            .slower => .slower,
            .toggle_pause => if (any_running) .pause else .@"resume",
            .step => .{ .step = j.todo.n },
        };
    }

    fn work(j: *Job) !Result {
        const env = j.env orelse return .{ .act = j.act(j.running) };
        var dir = switch (try rundir.open(j.gpa, j.io, env)) {
            .ok => |d| d,
            .err => |f| {
                defer f.deinit(j.gpa);
                log.warn("sync: {f}", .{f});
                return .{ .act = j.act(j.running), .alone = true };
            },
        };
        defer dir.deinit(j.gpa, j.io);
        var l = try client.list(j.gpa, j.io, dir.dir, j.timeout, j.own);
        defer l.deinit();

        const any_running = j.running or for (l.items) |item| {
            if (item.state == .info and !item.state.info.paused) break true;
        } else false;
        var r: Result = .{ .act = j.act(any_running) };
        for (l.items) |item| {
            if (j.cancelled.load(.monotonic)) break;
            const info = switch (item.state) {
                .info => |i| i,
                else => |s| {
                    log.warn("sync: instance {s} left out: {t}", .{ item.meta.id, s });
                    r.failed += 1;
                    continue;
                },
            };
            if (r.act == .step and !info.paused) {
                r.skipped += 1;
                continue;
            }
            switch (try j.drive(item.meta, r.act)) {
                .changed => r.changed += 1,
                .skipped => r.skipped += 1,
                .failed => r.failed += 1,
                .gone => {},
            }
        }
        return r;
    }

    fn drive(j: *const Job, meta: *const registry.Metadata, a: Act) Allocator.Error!enum { changed, skipped, failed, gone } {
        var arena: std.heap.ArenaAllocator = .init(j.gpa);
        defer arena.deinit();
        const reply = j.ask(arena.allocator(), meta, switch (a) {
            .normal_speed => .{ .set_speed = .{ .speed = .{ .value = .normal } } },
            .faster => .{ .set_speed = .{ .step = .faster } },
            .slower => .{ .set_speed = .{ .step = .slower } },
            .pause => .{ .pause = .{} },
            .@"resume" => .{ .@"resume" = .{} },
            .step => |n| .{ .step = .{ .n = n } },
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // It has ended since it was listed.
            error.Disconnected, error.ConnectionRefused, error.FileNotFound => return .gone,
            else => {
                log.warn("sync: instance {s} doesn't answer: {t}", .{ meta.id, err });
                return .failed;
            },
        };
        const refusal = reply orelse return .changed;
        // Covered, or no longer paused.
        if (refusal.known() == .invalid_state) return .skipped;
        log.warn("sync: instance {s} refused: {s}", .{ meta.id, refusal.message });
        return .failed;
    }

    /// Null: done.
    fn ask(j: *const Job, arena: Allocator, meta: *const registry.Metadata, args: proto.Args) client.Conn.OpenError!?proto.Refusal {
        var c: client.Conn = try .open(j.gpa, meta, j.timeout);
        defer c.close();
        return switch ((try c.request(arena, args)).outcome) {
            .ok => null,
            .failed => |f| f,
        };
    }
};

// ---- Tests -----------------------------------------------------------------

const testing = std.testing;
const Instances = @import("../testing/Instances.zig");
const logs = @import("../testing/logs.zig");
const wait = @import("../testing/wait.zig");
const rom = @import("test_options").testcore_rom;

test "steps in a row are one operation, and only so many wait" {
    const lv = logs.quiet(); // the dropped one is logged
    defer logs.restore(lv);
    var s: Sync = .init(testing.allocator, testing.io, null);
    defer s.deinit();
    for ([_]Op{ .step, .step, .toggle_pause, .step }) |op| s.push(op);
    try testing.expectEqualSlices(Queued, &.{ .{ .op = .step, .n = 2 }, .{ .op = .toggle_pause }, .{ .op = .step } }, s.queue[0..s.queued]);
    for (0..max_queued) |_| s.push(.faster);
    try testing.expectEqual(max_queued, s.queued);
}

test "what a result says" {
    var buf: [128]u8 = undefined;
    for ([_]struct { Result, []const u8 }{
        .{ .{ .act = .normal_speed, .changed = 3 }, "Sync: normal speed on 3 instances" },
        .{ .{ .act = .{ .step = 4 }, .changed = 1, .skipped = 2, .failed = 1 }, "Sync: stepped 1 instance, 2 skipped, 1 failed" },
        .{ .{ .act = .pause, .changed = 1, .alone = true }, "Sync: paused 1 instance; can't find the others (see the log)" },
    }) |c| try testing.expectEqualStrings(c[1], try std.mem.print(&buf, "{f}", .{c[0]}));
}

/// `ops` in turn, as a loop does them; the last one's result.
fn doAll(s: *Sync, running: bool, ops: []const Op) !Result {
    for (ops) |op| s.push(op);
    var last: ?Result = null;
    const d: wait.Deadline = .start(testing.io, "the sync to finish");
    while (s.working()) {
        s.start(running);
        if (s.take()) |r| last = r else try d.tick();
    }
    return last.?;
}

test "on its own, with no way to find the others" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var s: Sync = .init(testing.allocator, testing.io, .{ .temui_runtime_dir = "relative" });
    defer s.deinit();
    try testing.expectEqual(Result{ .act = .pause, .alone = true }, try doAll(&s, true, &.{.toggle_pause}));
    try testing.expectEqual(Result{ .act = .@"resume", .alone = true }, try doAll(&s, false, &.{.toggle_pause}));
}

test "each instance moves from its own speed; anything running is paused first; only the paused step" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    var err: Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const slow = (try in.detached(&.{ "--rom", rom, "--speed", "1", "--name", "slow" }, &err.writer)).id;
    const fast = (try in.detached(&.{ "--rom", rom, "--speed", "max", "--name", "fast", "--paused" }, &err.writer)).id;
    var s: Sync = .init(testing.allocator, testing.io, in.env());
    defer s.deinit();
    s.timeout = wait.default_timeout;

    try testing.expectEqual(Result{ .act = .slower, .changed = 2 }, try doAll(&s, false, &.{.slower}));
    try expectInfo(&in, slow, .{ .speed = .{ .x = 0.5 }, .paused = false });
    try expectInfo(&in, fast, .{ .speed = .{ .x = 8 }, .paused = true });
    try testing.expectEqual(Result{ .act = .faster, .changed = 2 }, try doAll(&s, false, &.{.faster}));
    try expectInfo(&in, fast, .{ .speed = .max, .paused = true });
    try testing.expectEqual(Result{ .act = .normal_speed, .changed = 2 }, try doAll(&s, false, &.{.normal_speed}));
    try expectInfo(&in, fast, .{ .speed = .normal, .paused = true });

    // One runs, though not this temui's own.
    try testing.expectEqual(Result{ .act = .{ .step = 1 }, .changed = 1, .skipped = 1 }, try doAll(&s, false, &.{.step}));
    try expectInfo(&in, fast, .{ .speed = .normal, .paused = true, .frame = 1 });
    try testing.expectEqual(Result{ .act = .pause, .changed = 2 }, try doAll(&s, false, &.{.toggle_pause}));
    try expectInfo(&in, slow, .{ .speed = .normal, .paused = true });
    // In order: resumed, paused, stepped.
    try testing.expectEqual(Result{ .act = .{ .step = 3 }, .changed = 2 }, try doAll(&s, false, &.{ .toggle_pause, .toggle_pause, .step, .step, .step }));
    try expectInfo(&in, slow, .{ .speed = .normal, .paused = true });

    // Its own entry is left out.
    s.own = slow;
    try testing.expectEqual(Result{ .act = .{ .step = 1 }, .changed = 1 }, try doAll(&s, false, &.{.step}));
}

fn expectInfo(in: *const Instances, id: registry.Id, want: struct { speed: @import("../play/Pacer.zig").Speed, paused: bool, frame: ?u64 = null }) !void {
    var dir = try Io.Dir.cwd().openDir(testing.io, in.path, .{ .iterate = true });
    defer dir.close(testing.io);
    var l = try client.list(testing.allocator, testing.io, dir, wait.default_timeout, null);
    defer l.deinit();
    const info = for (l.items) |i| {
        if (std.mem.eql(u8, i.meta.id, &id)) break i.state.info;
    } else return error.NotListed;
    try testing.expect(info.speed.value.eql(want.speed));
    try testing.expectEqual(want.paused, info.paused);
    if (want.frame) |f| try testing.expectEqual(f, info.frame);
}
