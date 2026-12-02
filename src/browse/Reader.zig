//! Reads directories off the main loop, so a slow or stuck mount never
//! freezes keys, resizes or Ctrl-C. The main loop alone calls a `Reader`;
//! each read runs on its own detached thread and hands its result back
//! through an atomic state, which `poll` checks.
//!
//! There are two slots: the **current** read, and one **abandoned** read
//! (Esc, or the startup fallback), left to finish in the background. A new
//! read of the abandoned path re-adopts it instead of starting another. If
//! a read is abandoned while the abandoned slot is taken, it is orphaned:
//! its thread frees it when it ends, and `start` says `busy` until either
//! stuck read finishes. So at most two stuck reads linger.
//!
//! These are `std.Thread`s rather than `io.concurrent` futures because a
//! future must be awaited or cancelled, and an abandoned read is neither: a
//! read stuck in the kernel (a hard NFS mount) can't be interrupted, and
//! quitting must not wait for it. For the same reason reads allocate from
//! their own thread-safe allocator (`std.heap.smp_allocator` in the app),
//! never from `main`'s `gpa`, which `main` tears down on exit while a stuck
//! thread may still hold memory. The app exits the process instead of
//! returning while `pending()` (see `app.zig`).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Listing = @import("Listing.zig");

const Reader = @This();

pub const ReadFn = *const fn (
    io: Io,
    gpa: Allocator,
    path: []const u8,
    opts: Listing.Options,
    progress: *std.atomic.Value(u32),
    cancel: *const std.atomic.Value(bool),
) Listing.Outcome;

io: Io,
/// Thread-safe, and outlives every read thread.
gpa: Allocator,
readFn: ReadFn = Listing.read,
current: ?*Job = null,
abandoned: ?*Job = null,

/// Orphaned reads still running, process-wide: an orphan's thread outlives
/// its `Reader`, so the count can't live in one.
var orphans_alive: std.atomic.Value(u32) = .init(0);

const State = enum(u8) {
    /// The thread owns `outcome`.
    running,
    /// `outcome` is set; the `Reader` frees the job.
    finished,
    /// No `Reader` holds the job; its thread frees it.
    orphaned,
};

const Job = struct {
    gpa: Allocator,
    io: Io,
    readFn: ReadFn,
    path: []u8,
    opts: Listing.Options,
    started: Io.Timestamp,
    progress: std.atomic.Value(u32) = .init(0),
    cancel: std.atomic.Value(bool) = .init(false),
    state: std.atomic.Value(State) = .init(.running),
    outcome: Listing.Outcome = undefined,

    fn run(job: *Job) void {
        job.outcome = job.readFn(job.io, job.gpa, job.path, job.opts, &job.progress, &job.cancel);
        if (job.state.cmpxchgStrong(.running, .finished, .acq_rel, .acquire) == null) return;
        // Orphaned: nobody will read the result.
        job.destroy();
        _ = orphans_alive.fetchSub(1, .release);
    }

    fn destroy(job: *Job) void {
        switch (job.outcome) {
            .done => |*l| l.deinit(),
            .failed, .canceled => {},
        }
        const gpa = job.gpa;
        gpa.free(job.path);
        gpa.destroy(job);
    }

    fn isFinished(job: *const Job) bool {
        return job.state.load(.acquire) == .finished;
    }

    fn matches(job: *const Job, path: []const u8, opts: Listing.Options) bool {
        return std.mem.eql(u8, job.path, path) and std.meta.eql(job.opts, opts);
    }
};

pub fn init(io: Io, gpa: Allocator) Reader {
    return .{ .io = io, .gpa = gpa };
}

pub const Start = enum {
    /// A thread is reading.
    started,
    /// The abandoned read of the same path is current again.
    readopted,
    /// A read is current, or two are stuck: try again once one finishes.
    busy,
};

/// Starts reading `path` (absolute) with `opts`.
pub fn start(r: *Reader, path: []const u8, opts: Listing.Options, now: Io.Timestamp) (Allocator.Error || std.Thread.SpawnError)!Start {
    if (r.current != null) return .busy;
    if (r.abandoned) |a| {
        if (a.matches(path, opts)) {
            a.cancel.store(false, .release);
            r.current = a;
            r.abandoned = null;
            return .readopted;
        }
        if (orphans_alive.load(.acquire) > 0) return .busy;
    }
    r.current = try r.spawn(path, opts, now);
    return .started;
}

fn spawn(r: *Reader, path: []const u8, opts: Listing.Options, now: Io.Timestamp) !*Job {
    const job = try r.gpa.create(Job);
    errdefer r.gpa.destroy(job);
    const owned = try r.gpa.dupe(u8, path);
    errdefer r.gpa.free(owned);
    job.* = .{ .gpa = r.gpa, .io = r.io, .readFn = r.readFn, .path = owned, .opts = opts, .started = now };
    const t = try std.Thread.spawn(.{}, Job.run, .{job});
    t.detach();
    return job;
}

pub const Poll = union(enum) {
    idle,
    reading: struct {
        /// Valid until the next call on the `Reader`.
        path: []const u8,
        entries: u32,
        elapsed: Io.Duration,
    },
    /// The caller owns the listing.
    done: Listing,
    failed: anyerror,
};

/// Checks on the current read, and frees the abandoned one if it ended.
pub fn poll(r: *Reader, now: Io.Timestamp) Poll {
    if (r.abandoned) |a| if (a.isFinished()) {
        a.destroy();
        r.abandoned = null;
    };
    const job = r.current orelse return .idle;
    if (!job.isFinished()) return .{ .reading = .{
        .path = job.path,
        .entries = job.progress.load(.monotonic),
        .elapsed = job.started.durationTo(now),
    } };
    const outcome = job.outcome;
    job.outcome = .canceled; // moved out
    switch (outcome) {
        .done, .failed => {
            job.destroy();
            r.current = null;
            return switch (outcome) {
                .done => |l| .{ .done = l },
                .failed => |e| .{ .failed = e },
                .canceled => unreachable,
            };
        },
        .canceled => {
            // Re-adopted after it saw the cancel flag: read again.
            const started = job.started;
            r.current = null;
            const again = r.spawn(job.path, job.opts, started);
            job.destroy();
            r.current = again catch |err| return .{ .failed = err };
            return r.poll(now);
        },
    }
}

/// Abandons the current read: it is cancelled and its result discarded.
pub fn abandon(r: *Reader) void {
    const job = r.current orelse return;
    r.current = null;
    job.cancel.store(true, .release);
    if (r.abandoned == null) {
        r.abandoned = job;
        return;
    }
    orphan(job);
}

fn orphan(job: *Job) void {
    _ = orphans_alive.fetchAdd(1, .acq_rel);
    if (job.state.cmpxchgStrong(.running, .orphaned, .acq_rel, .acquire) != null) {
        // Already finished: its thread is done with it.
        _ = orphans_alive.fetchSub(1, .acq_rel);
        job.destroy();
    }
}

/// Whether any read, current, abandoned or orphaned, is still running. The
/// app exits the process rather than return while one is.
pub fn pending(r: *const Reader) bool {
    if (r.current) |c| if (!c.isFinished()) return true;
    if (r.abandoned) |a| if (!a.isFinished()) return true;
    return orphans_alive.load(.acquire) > 0;
}

/// Orphans any running read and frees finished ones.
pub fn deinit(r: *Reader) void {
    inline for (.{ &r.current, &r.abandoned }) |slot| {
        if (slot.*) |job| {
            job.cancel.store(true, .release);
            orphan(job);
            slot.* = null;
        }
    }
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;

/// A fake read for path `/N[x]`: it counts three entries, then blocks on
/// `gates[N]`. `x` makes it fail. Once released it honors the cancel flag,
/// as `Listing.read` does between entries.
const Fake = struct {
    var gates: [3]Io.Event = @splat(.unset);

    fn reset() void {
        gates = @splat(.unset);
    }

    fn read(io: Io, gpa: Allocator, path: []const u8, _: Listing.Options, progress: *std.atomic.Value(u32), cancel: *const std.atomic.Value(bool)) Listing.Outcome {
        _ = progress.fetchAdd(3, .monotonic);
        gates[path[1] - '0'].waitUncancelable(io);
        if (cancel.load(.acquire)) return .canceled;
        if (std.mem.endsWith(u8, path, "x")) return .{ .failed = error.FileNotFound };
        var arena: std.heap.ArenaAllocator = .init(gpa);
        const entries = arena.allocator().alloc(Listing.Entry, 1) catch return .{ .failed = error.OutOfMemory };
        entries[0] = .{ .name = arena.allocator().dupe(u8, path) catch return .{ .failed = error.OutOfMemory }, .system = null };
        return .{ .done = .{ .arena = arena, .entries = entries, .dir_count = 1, .truncated = false } };
    }

    fn release(n: usize) void {
        gates[n].set(testing.io);
    }
};

fn testReader() Reader {
    Fake.reset();
    var r: Reader = .init(testing.io, testing.allocator);
    r.readFn = Fake.read;
    return r;
}

fn tnow() Io.Timestamp {
    return Io.Timestamp.now(testing.io, .awake);
}

/// Polls until the read ends.
fn waitResult(r: *Reader) !Poll {
    for (0..5000) |_| {
        const p = r.poll(tnow());
        if (p != .reading) return p;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.Timeout;
}

/// Waits until nothing is pending (so `testing.allocator` sees no leak).
fn waitQuiet(r: *Reader) !void {
    for (0..5000) |_| {
        _ = r.poll(tnow());
        if (!r.pending() and r.abandoned == null) return;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.Timeout;
}

fn expectDone(p: Poll, name: []const u8) !void {
    var l = switch (p) {
        .done => |l| l,
        else => return error.TestExpectedDone,
    };
    defer l.deinit();
    try testing.expectEqualStrings(name, l.entries[0].name);
}

test "done and failed results" {
    var r = testReader();
    defer r.deinit();
    try testing.expect(r.poll(tnow()) == .idle);
    try testing.expectEqual(Start.started, try r.start("/0", .{}, tnow()));
    try testing.expect(r.pending());
    Fake.release(0);
    try expectDone(try waitResult(&r), "/0");
    try testing.expect(!r.pending());

    try testing.expectEqual(Start.started, try r.start("/1x", .{}, tnow()));
    Fake.release(1);
    try testing.expectEqual(error.FileNotFound, (try waitResult(&r)).failed);
}

test "reading reports the path, progress and elapsed time" {
    var r = testReader();
    defer r.deinit();
    const t0 = tnow();
    _ = try r.start("/0", .{}, t0);
    for (0..5000) |_| {
        if (r.poll(tnow()).reading.entries == 3) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    const p = r.poll(t0.addDuration(.fromMilliseconds(300))).reading;
    try testing.expectEqualStrings("/0", p.path);
    try testing.expectEqual(@as(u32, 3), p.entries);
    try testing.expectEqual(@as(i64, 300), p.elapsed.toMilliseconds());
    try testing.expectEqual(Start.busy, try r.start("/1", .{}, tnow()));
    Fake.release(0);
    try expectDone(try waitResult(&r), "/0");
}

test "an abandoned read doesn't block a read of another path" {
    var r = testReader();
    defer r.deinit();
    _ = try r.start("/0", .{}, tnow());
    r.abandon();
    try testing.expect(r.poll(tnow()) == .idle);
    try testing.expect(r.pending());
    try testing.expectEqual(Start.started, try r.start("/1", .{}, tnow()));
    Fake.release(1);
    try expectDone(try waitResult(&r), "/1");
    // The abandoned read is still stuck, then ends and is discarded.
    try testing.expect(r.pending());
    Fake.release(0);
    try waitQuiet(&r);
    try testing.expect(r.poll(tnow()) == .idle);
}

test "reading the abandoned path again re-adopts it" {
    var r = testReader();
    defer r.deinit();
    _ = try r.start("/0", .{}, tnow());
    r.abandon();
    try testing.expectEqual(Start.readopted, try r.start("/0", .{}, tnow()));
    try testing.expectEqual(@as(?*Job, null), r.abandoned);
    Fake.release(0);
    try expectDone(try waitResult(&r), "/0");
}

test "options are part of the path: a completion read doesn't re-adopt" {
    var r = testReader();
    defer r.deinit();
    _ = try r.start("/0", .{}, tnow());
    r.abandon();
    try testing.expectEqual(Start.started, try r.start("/0", .{ .include_hidden = true }, tnow()));
    Fake.release(0);
    try expectDone(try waitResult(&r), "/0");
    try waitQuiet(&r);
}

test "two stuck reads make the reader busy until one ends" {
    var r = testReader();
    defer r.deinit();
    _ = try r.start("/0", .{}, tnow());
    r.abandon();
    _ = try r.start("/1", .{}, tnow());
    r.abandon(); // orphaned
    try testing.expectEqual(Start.busy, try r.start("/2", .{}, tnow()));
    // Re-adopting the abandoned one is still allowed.
    try testing.expectEqual(Start.readopted, try r.start("/0", .{}, tnow()));
    r.abandon();
    // The orphan ends and frees itself.
    Fake.release(1);
    for (0..5000) |_| {
        if (orphans_alive.load(.acquire) == 0) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(Start.started, try r.start("/2", .{}, tnow()));
    Fake.release(2);
    try expectDone(try waitResult(&r), "/2");
    Fake.release(0);
    try waitQuiet(&r);
}

test "a read re-adopted after it saw the cancel flag is read again" {
    var r = testReader();
    defer r.deinit();
    _ = try r.start("/0", .{}, tnow());
    r.abandon();
    Fake.release(0);
    // Let the read end as canceled while abandoned...
    for (0..5000) |_| {
        if (r.abandoned.?.isFinished()) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    // ...then re-adopt it before a poll discards it.
    try testing.expectEqual(Start.readopted, try r.start("/0", .{}, tnow()));
    try expectDone(try waitResult(&r), "/0");
}

test "deinit with reads running leaves them to free themselves" {
    var r = testReader();
    _ = try r.start("/0", .{}, tnow());
    r.abandon();
    _ = try r.start("/1", .{}, tnow());
    r.deinit();
    try testing.expect(orphans_alive.load(.acquire) == 2);
    Fake.release(0);
    Fake.release(1);
    for (0..5000) |_| {
        if (orphans_alive.load(.acquire) == 0) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(u32, 0), orphans_alive.load(.acquire));
}
