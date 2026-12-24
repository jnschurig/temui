//! The background writer (D11): every save file (SRAM, states, `.bak`
//! copies) is written here, on one low-priority thread, so play never
//! stutters on a disk write. The loop only copies bytes and hands them over
//! (`submit`); the thread writes each atomically (`fs/atomic.zig`), fsync
//! included, logs it with its size and duration, and reports back (`poll`)
//! for the loop's notices. Jobs run in the order submitted.
//!
//! `drain` waits until every submitted job has finished, so a load never
//! reads a file being replaced; `deinit` drains and joins. Without a thread
//! (`start` not called, or it failed), `submit` writes at once.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const atomic = @import("../fs/atomic.zig");
const layout = @import("layout.zig");

const log = std.log.scoped(.saves);

const Writer = @This();

/// What a job writes, handed back in its result.
pub const Tag = packed struct(u32) {
    kind: Kind,
    seq: u24 = 0,

    pub const Kind = enum(u8) { sram, sram_bak, state };
};

const Job = struct {
    /// The caller's, handed back in the result.
    tag: Tag,
    /// Relative to the root, or absolute; created if missing. Owned.
    dir: []u8,
    /// The final file name. Owned.
    name: []u8,
    /// Owned.
    bytes: []u8,
    /// Keep the file being replaced as `<name>.bak`.
    keep_bak: bool,

    fn deinit(j: Job, gpa: std.mem.Allocator) void {
        gpa.free(j.dir);
        gpa.free(j.name);
        gpa.free(j.bytes);
    }
};

pub const Result = struct {
    tag: Tag,
    path_buf: layout.PathBuf = undefined,
    path_len: usize = 0,
    size: usize,
    duration_ns: u64,
    /// Null on success.
    err: ?anyerror,

    /// `dir/name`, for logs: cut if it is very long.
    pub fn path(r: *const Result) []const u8 {
        return r.path_buf[0..r.path_len];
    }
};

gpa: std.mem.Allocator,
io: Io,
/// The save directory, borrowed: it must stay open until `deinit`.
root: Io.Dir,
shared: Shared = .{},
/// Signalled when a job is queued or `stopping` is set.
work: Io.Condition = .init,
/// Broadcast when the queue empties.
idle: Io.Condition = .init,
thread: ?std.Thread = null,

const Shared = struct {
    mutex: Io.Mutex = .init,
    only_through_lock: Queue = .{},

    fn lock(s: *Shared, io: Io) *Queue {
        s.mutex.lockUncancelable(io);
        return &s.only_through_lock;
    }

    fn unlock(s: *Shared, io: Io) void {
        s.mutex.unlock(io);
    }
};

const Queue = struct {
    /// Pending jobs, the head being written.
    jobs: std.ArrayList(Job) = .empty,
    /// Finished jobs, oldest first.
    results: std.ArrayList(Result) = .empty,
    stopping: bool = false,
};

pub fn init(gpa: std.mem.Allocator, io: Io, root: Io.Dir) Writer {
    return .{ .gpa = gpa, .io = io, .root = root };
}

/// Starts the thread. `w` must not move afterwards. On failure the writer
/// still works, writing on the caller's thread.
pub fn start(w: *Writer) !void {
    std.debug.assert(w.thread == null);
    w.thread = try std.Thread.spawn(.{}, run, .{w});
}

/// Queues a write of `bytes` to `dir/name`, taking ownership of all three
/// (freed even on failure).
pub fn submit(w: *Writer, tag: Tag, dir: []const u8, name: []const u8, bytes: []u8, keep_bak: bool) error{OutOfMemory}!void {
    errdefer w.gpa.free(bytes);
    const d = try w.gpa.dupe(u8, dir);
    errdefer w.gpa.free(d);
    const n = try w.gpa.dupe(u8, name);
    errdefer w.gpa.free(n);
    const job: Job = .{ .tag = tag, .dir = d, .name = n, .bytes = bytes, .keep_bak = keep_bak };
    if (w.thread == null) {
        // Room for the result first: once `job.deinit` runs, nothing here
        // may fail (the errdefers above would free its buffers again).
        {
            const q = w.shared.lock(w.io);
            defer w.shared.unlock(w.io);
            try q.results.ensureUnusedCapacity(w.gpa, 1);
        }
        const r = w.perform(job);
        job.deinit(w.gpa);
        const q = w.shared.lock(w.io);
        defer w.shared.unlock(w.io);
        q.results.appendAssumeCapacity(r);
        return;
    }
    const q = w.shared.lock(w.io);
    defer w.shared.unlock(w.io);
    try q.jobs.ensureUnusedCapacity(w.gpa, 1);
    // Room for its result too, so the thread never fails to report one.
    try q.results.ensureUnusedCapacity(w.gpa, q.jobs.items.len + 1);
    q.jobs.appendAssumeCapacity(job);
    w.work.signal(w.io);
}

/// Takes the oldest finished job's result, if any.
pub fn poll(w: *Writer) ?Result {
    const q = w.shared.lock(w.io);
    defer w.shared.unlock(w.io);
    if (q.results.items.len == 0) return null;
    return q.results.orderedRemove(0);
}

/// Whether jobs are queued or being written, or results wait for `poll`.
pub fn pending(w: *Writer) bool {
    const q = w.shared.lock(w.io);
    defer w.shared.unlock(w.io);
    return q.jobs.items.len > 0 or q.results.items.len > 0;
}

/// Blocks until every submitted job has finished.
pub fn drain(w: *Writer) void {
    const q = w.shared.lock(w.io);
    defer w.shared.unlock(w.io);
    while (q.jobs.items.len > 0) w.idle.waitUncancelable(w.io, &w.shared.mutex);
}

/// Finishes every pending job, stops the thread and frees everything,
/// unpolled results included.
pub fn deinit(w: *Writer) void {
    if (w.thread) |t| {
        w.shared.lock(w.io).stopping = true;
        w.work.signal(w.io);
        w.shared.unlock(w.io);
        t.join();
        w.thread = null;
    }
    const q = w.shared.lock(w.io);
    defer w.shared.unlock(w.io);
    for (q.jobs.items) |j| j.deinit(w.gpa);
    q.jobs.deinit(w.gpa);
    q.results.deinit(w.gpa);
}

fn run(w: *Writer) void {
    lowerPriority();
    while (w.waitForHead()) |job| {
        const r = w.perform(job);
        job.deinit(w.gpa);
        w.replaceHeadWithResult(r);
    }
}

fn waitForHead(w: *Writer) ?Job {
    const q = w.shared.lock(w.io);
    defer w.shared.unlock(w.io);
    while (q.jobs.items.len == 0) {
        if (q.stopping) return null;
        w.work.waitUncancelable(w.io, &w.shared.mutex);
    }
    return q.jobs.items[0];
}

fn replaceHeadWithResult(w: *Writer, r: Result) void {
    const q = w.shared.lock(w.io);
    defer w.shared.unlock(w.io);
    _ = q.jobs.orderedRemove(0);
    q.results.appendAssumeCapacity(r);
    if (q.jobs.items.len == 0) w.idle.broadcast(w.io);
}

/// Writes one job and logs it.
fn perform(w: *Writer, job: Job) Result {
    const t0 = Io.Clock.awake.now(w.io);
    var r: Result = .{ .tag = job.tag, .size = job.bytes.len, .duration_ns = 0, .err = null };
    var pw: Io.Writer = .fixed(&r.path_buf);
    pw.print("{s}/{s}", .{ job.dir, job.name }) catch {};
    r.path_len = pw.end;
    if (atomic.writeAtomicIn(w.io, w.root, job.dir, job.name, job.bytes, .{ .keep_bak = job.keep_bak })) {
        r.duration_ns = elapsed(w.io, t0);
        log.info("wrote {s} ({d} bytes) in {d:.1} ms", .{ r.path(), r.size, @as(f64, @floatFromInt(r.duration_ns)) / std.time.ns_per_ms });
    } else |err| {
        r.duration_ns = elapsed(w.io, t0);
        r.err = err;
        log.warn("could not write {s} ({d} bytes): {t}", .{ r.path(), r.size, err });
    }
    return r;
}

fn elapsed(io: Io, t0: Io.Timestamp) u64 {
    return @intCast(@max(0, t0.durationTo(Io.Clock.awake.now(io)).nanoseconds));
}

// ---- Thread priority -----------------------------------------------------

extern "kernel32" fn SetThreadPriority(thread: std.os.windows.HANDLE, priority: c_int) callconv(.winapi) std.os.windows.BOOL;
extern "kernel32" fn GetCurrentThread() callconv(.winapi) std.os.windows.HANDLE;
const THREAD_PRIORITY_BELOW_NORMAL = -1;

/// Lowers the calling thread's priority: `nice` 10 on Linux, QoS utility on
/// macOS (not background, which throttles disk I/O enough to slow
/// quitting), below normal on Windows. Best effort.
fn lowerPriority() void {
    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            const rc = linux.syscall3(.setpriority, 0, @as(usize, @intCast(linux.gettid())), 10);
            if (linux.errno(rc) != .SUCCESS) log.debug("writer: setpriority failed: {t}", .{linux.errno(rc)});
        },
        .macos => {
            const rc = std.c.pthread_set_qos_class_self_np(.UTILITY, 0);
            if (rc != 0) log.debug("writer: QoS not set: {d}", .{rc});
        },
        .windows => {
            if (SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_BELOW_NORMAL) == .FALSE) log.debug("writer: priority not set", .{});
        },
        else => {},
    }
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;
const logs = @import("../testing/logs.zig");

fn dupe(s: []const u8) ![]u8 {
    return testing.allocator.dupe(u8, s);
}

fn testTag(seq: u24) Tag {
    return .{ .kind = .state, .seq = seq };
}

fn expectFile(dir: Io.Dir, path: []const u8, want: []const u8) !void {
    const got = try dir.readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

fn collect(w: *Writer, out: []Result) !void {
    w.drain();
    for (out) |*r| r.* = w.poll() orelse return error.MissingResult;
    try testing.expectEqual(@as(?Result, null), w.poll());
}

test "jobs are written in order and reported" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var w: Writer = .init(testing.allocator, testing.io, tmp.dir);
    try w.start();
    defer w.deinit();
    try w.submit(testTag(1), "states/snes/G", "slot1.state", try dupe("one"), true);
    try w.submit(testTag(2), "states/snes/G", "slot1.state", try dupe("two"), true);
    try w.submit(testTag(3), "saves/snes", "G.srm", try dupe("sram"), false);
    var rs: [3]Result = undefined;
    try collect(&w, &rs);
    for (rs, [_]u24{ 1, 2, 3 }) |r, seq| {
        try testing.expectEqual(testTag(seq), r.tag);
        try testing.expectEqual(@as(?anyerror, null), r.err);
    }
    try testing.expectEqualStrings("states/snes/G/slot1.state", rs[0].path());
    try testing.expectEqual(@as(usize, 4), rs[2].size);
    try expectFile(tmp.dir, "states/snes/G/slot1.state", "two");
    try expectFile(tmp.dir, "states/snes/G/slot1.state.bak", "one");
    try expectFile(tmp.dir, "saves/snes/G.srm", "sram");
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "saves/snes/G.srm.bak", .{}));
}

test "a failing job reports its error and the next one still runs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The failure's warning is expected.
    const lv = logs.quiet();
    defer logs.restore(lv);
    // A file where a directory is needed.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "blocked", .data = "" });
    var w: Writer = .init(testing.allocator, testing.io, tmp.dir);
    try w.start();
    defer w.deinit();
    try w.submit(testTag(1), "blocked/sub", "a.state", try dupe("x"), false);
    try w.submit(testTag(2), "ok", "b.state", try dupe("y"), false);
    var rs: [2]Result = undefined;
    try collect(&w, &rs);
    try testing.expect(rs[0].err != null);
    try testing.expectEqual(@as(?anyerror, null), rs[1].err);
    try expectFile(tmp.dir, "ok/b.state", "y");
}

test "deinit finishes pending jobs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var w: Writer = .init(testing.allocator, testing.io, tmp.dir);
    try w.start();
    for (0..20) |i| {
        var nb: [16]u8 = undefined;
        try w.submit(testTag(@intCast(i)), "s", try std.mem.print(&nb, "f{d}", .{i}), try dupe("data"), false);
    }
    w.deinit();
    try expectFile(tmp.dir, "s/f0", "data");
    try expectFile(tmp.dir, "s/f19", "data");
}

test "drain waits for pending jobs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var w: Writer = .init(testing.allocator, testing.io, tmp.dir);
    try w.start();
    defer w.deinit();
    const big = try testing.allocator.alloc(u8, 4 << 20);
    @memset(big, 'z');
    try w.submit(testTag(7), "s", "big.state", big, true);
    w.drain();
    const st = try tmp.dir.statFile(testing.io, "s/big.state", .{});
    try testing.expectEqual(@as(u64, 4 << 20), st.size);
    try testing.expectEqual(testTag(7), w.poll().?.tag);
}

test "without a thread, submit writes at once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var w: Writer = .init(testing.allocator, testing.io, tmp.dir);
    defer w.deinit();
    try w.submit(testTag(5), "s", "a", try dupe("now"), false);
    try expectFile(tmp.dir, "s/a", "now");
    try testing.expectEqual(testTag(5), w.poll().?.tag);
}

fn submitWithoutThread(gpa: std.mem.Allocator, root: Io.Dir) !void {
    var w: Writer = .init(gpa, testing.io, root);
    defer w.deinit();
    try w.submit(testTag(1), "s", "oom", try gpa.dupe(u8, "x"), false);
}

test "without a thread, running out of memory frees each buffer once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Fails each allocation in turn, the result slot's included; a double
    // free or a leak fails the test.
    try testing.checkAllAllocationFailures(testing.allocator, submitWithoutThread, .{tmp.dir});
}
