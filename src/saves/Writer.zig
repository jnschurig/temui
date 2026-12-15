//! The background writer (D11): every save file (SRAM, states, `.bak`
//! copies) is written here, on one low-priority thread, so play never
//! stutters on a disk write. The loop only copies bytes and hands them over
//! (`submit`); the thread writes each atomically (`atomic_file.zig`), fsync
//! included, logs it with its size and duration, and reports back (`poll`)
//! for the loop's notices. Jobs run in the order submitted.
//!
//! `drain` waits until every submitted job has finished, so a load never
//! reads a file being replaced; `deinit` drains and joins. Without a thread
//! (`start` not called, or it failed), `submit` writes at once.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const atomic_file = @import("../atomic_file.zig");
const layout = @import("layout.zig");

const log = std.log.scoped(.saves);

const Writer = @This();

pub const Job = struct {
    /// The caller's, handed back in the result.
    tag: u32,
    /// Relative to the root, created if missing. Owned.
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
    tag: u32,
    path_buf: layout.PathBuf = undefined,
    path_len: usize = 0,
    size: usize,
    duration_ns: u64,
    /// Null on success.
    err: ?anyerror,

    /// `dir/name`, relative to the root.
    pub fn path(r: *const Result) []const u8 {
        return r.path_buf[0..r.path_len];
    }
};

gpa: std.mem.Allocator,
io: Io,
/// The save directory, borrowed: it must stay open until `deinit`.
root: Io.Dir,
mutex: Io.Mutex = .init,
/// Signalled when a job is queued or `stopping` is set.
work: Io.Condition = .init,
/// Broadcast when the queue empties.
idle: Io.Condition = .init,
/// Pending jobs, the head being written. Guarded by `mutex`.
jobs: std.ArrayList(Job) = .empty,
/// Finished jobs, oldest first. Guarded by `mutex`.
results: std.ArrayList(Result) = .empty,
stopping: bool = false,
thread: ?std.Thread = null,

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
pub fn submit(w: *Writer, tag: u32, dir: []const u8, name: []const u8, bytes: []u8, keep_bak: bool) error{OutOfMemory}!void {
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
            w.mutex.lockUncancelable(w.io);
            defer w.mutex.unlock(w.io);
            try w.results.ensureUnusedCapacity(w.gpa, 1);
        }
        const r = w.perform(job);
        job.deinit(w.gpa);
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        w.results.appendAssumeCapacity(r);
        return;
    }
    w.mutex.lockUncancelable(w.io);
    defer w.mutex.unlock(w.io);
    try w.jobs.ensureUnusedCapacity(w.gpa, 1);
    // Room for its result too, so the thread never fails to report one.
    try w.results.ensureUnusedCapacity(w.gpa, w.jobs.items.len + 1);
    w.jobs.appendAssumeCapacity(job);
    w.work.signal(w.io);
}

/// Takes the oldest finished job's result, if any.
pub fn poll(w: *Writer) ?Result {
    w.mutex.lockUncancelable(w.io);
    defer w.mutex.unlock(w.io);
    if (w.results.items.len == 0) return null;
    return w.results.orderedRemove(0);
}

/// Whether jobs are queued or being written.
pub fn busy(w: *Writer) bool {
    w.mutex.lockUncancelable(w.io);
    defer w.mutex.unlock(w.io);
    return w.jobs.items.len > 0;
}

/// Whether jobs are queued or being written, or results wait for `poll`.
pub fn pending(w: *Writer) bool {
    w.mutex.lockUncancelable(w.io);
    defer w.mutex.unlock(w.io);
    return w.jobs.items.len > 0 or w.results.items.len > 0;
}

/// Blocks until every submitted job has finished.
pub fn drain(w: *Writer) void {
    w.mutex.lockUncancelable(w.io);
    defer w.mutex.unlock(w.io);
    while (w.jobs.items.len > 0) w.idle.waitUncancelable(w.io, &w.mutex);
}

/// Finishes every pending job, stops the thread and frees everything,
/// unpolled results included.
pub fn deinit(w: *Writer) void {
    if (w.thread) |t| {
        w.mutex.lockUncancelable(w.io);
        w.stopping = true;
        w.work.signal(w.io);
        w.mutex.unlock(w.io);
        t.join();
        w.thread = null;
    }
    for (w.jobs.items) |j| j.deinit(w.gpa);
    w.jobs.deinit(w.gpa);
    w.results.deinit(w.gpa);
}

fn run(w: *Writer) void {
    lowerPriority();
    w.mutex.lockUncancelable(w.io);
    defer w.mutex.unlock(w.io);
    while (true) {
        while (w.jobs.items.len == 0 and !w.stopping) w.work.waitUncancelable(w.io, &w.mutex);
        if (w.jobs.items.len == 0) return; // stopping, and drained
        const job = w.jobs.items[0];
        w.mutex.unlock(w.io);
        const r = w.perform(job);
        job.deinit(w.gpa);
        w.mutex.lockUncancelable(w.io);
        _ = w.jobs.orderedRemove(0);
        w.results.appendAssumeCapacity(r);
        if (w.jobs.items.len == 0) w.idle.broadcast(w.io);
    }
}

/// Writes one job and logs it.
fn perform(w: *Writer, job: Job) Result {
    const t0 = Io.Clock.awake.now(w.io);
    var r: Result = .{ .tag = job.tag, .size = job.bytes.len, .duration_ns = 0, .err = null };
    r.path_len = layout.join(&r.path_buf, job.dir, job.name).len;
    if (writeJob(w.io, w.root, job)) {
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

fn writeJob(io: Io, root: Io.Dir, job: Job) !void {
    return writeFile(io, root, job.dir, job.name, job.bytes, job.keep_bak);
}

/// What a job does, on the calling thread: writes `bytes` to `dir/name`
/// under `root` atomically (creating `dir`), first keeping the file it
/// replaces as `<name>.bak` when `keep_bak`. `saves import` uses it
/// directly.
pub fn writeFile(io: Io, root: Io.Dir, dir_path: []const u8, name: []const u8, bytes: []const u8, keep_bak: bool) !void {
    var dir = try root.createDirPathOpen(io, dir_path, .{});
    defer dir.close(io);
    var t = try atomic_file.createTemp(io, dir, name);
    errdefer t.discard();
    var buf: [64 * 1024]u8 = undefined;
    var fw = t.file.writer(io, &buf);
    fw.interface.writeAll(bytes) catch return fw.err.?;
    fw.interface.flush() catch return fw.err.?;
    try t.close();
    var bak_buf: [atomic_file.max_name + 4]u8 = undefined;
    const bak = std.fmt.bufPrint(&bak_buf, "{s}.bak", .{name}) catch unreachable;
    var moved = false;
    if (keep_bak) {
        // Old → .bak, then temp → final: a crash in between leaves the
        // state under .bak, never nothing.
        if (dir.rename(name, dir, bak, io)) |_| {
            moved = true;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return atomic_file.inUse(Io.Dir.RenameError, err),
        }
    }
    t.commit() catch |err| {
        // The new bytes are lost (the temp is discarded); put the old file
        // back under its name rather than leave only the .bak.
        if (moved) dir.rename(bak, dir, name, io) catch |e|
            log.err("could not restore {s} from {s}: {t}", .{ name, bak, e });
        return err;
    };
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

fn dupe(s: []const u8) ![]u8 {
    return testing.allocator.dupe(u8, s);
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
    try w.submit(1, "states/snes/G", "slot1.state", try dupe("one"), true);
    try w.submit(2, "states/snes/G", "slot1.state", try dupe("two"), true);
    try w.submit(3, "saves/snes", "G.srm", try dupe("sram"), false);
    var rs: [3]Result = undefined;
    try collect(&w, &rs);
    for (rs, [_]u32{ 1, 2, 3 }) |r, tag| {
        try testing.expectEqual(tag, r.tag);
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
    const prev = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = prev;
    // A file where a directory is needed.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "blocked", .data = "" });
    var w: Writer = .init(testing.allocator, testing.io, tmp.dir);
    try w.start();
    defer w.deinit();
    try w.submit(1, "blocked/sub", "a.state", try dupe("x"), false);
    try w.submit(2, "ok", "b.state", try dupe("y"), false);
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
        try w.submit(@intCast(i), "s", try std.fmt.bufPrint(&nb, "f{d}", .{i}), try dupe("data"), false);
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
    try w.submit(7, "s", "big.state", big, true);
    w.drain();
    try testing.expect(!w.busy());
    const st = try tmp.dir.statFile(testing.io, "s/big.state", .{});
    try testing.expectEqual(@as(u64, 4 << 20), st.size);
    try testing.expectEqual(@as(u32, 7), w.poll().?.tag);
}

test "without a thread, submit writes at once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var w: Writer = .init(testing.allocator, testing.io, tmp.dir);
    defer w.deinit();
    try w.submit(5, "s", "a", try dupe("now"), false);
    try expectFile(tmp.dir, "s/a", "now");
    try testing.expectEqual(@as(u32, 5), w.poll().?.tag);
}

fn submitWithoutThread(gpa: std.mem.Allocator, root: Io.Dir) !void {
    var w: Writer = .init(gpa, testing.io, root);
    defer w.deinit();
    try w.submit(1, "s", "oom", try gpa.dupe(u8, "x"), false);
}

test "without a thread, running out of memory frees each buffer once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Fails each allocation in turn, the result slot's included; a double
    // free or a leak fails the test.
    try testing.checkAllAllocationFailures(testing.allocator, submitWithoutThread, .{tmp.dir});
}
