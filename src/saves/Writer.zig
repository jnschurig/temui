const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const atomic = @import("../fs/atomic.zig");
const layout = @import("layout.zig");
const Guard = @import("Guard.zig");

const log = std.log.scoped(.saves);

const Writer = @This();

pub const Tag = packed struct(u32) {
    kind: Kind,
    seq: u24 = 0,

    pub const Kind = enum(u8) {
        sram,
        sram_bak,
        sram_by_hand,
        sram_export,
        state,
        @"resume",
        look,
        check,
        adopt,

        pub fn isQuestion(k: Kind) bool {
            return switch (k) {
                .look, .check, .adopt => true,
                .sram, .sram_bak, .sram_by_hand, .sram_export, .state, .@"resume" => false,
            };
        }
    };
};

const Job = struct {
    tag: Tag,
    dir: []u8,
    name: []u8,
    bytes: []u8,
    keep_bak: bool,
    patience: ?Io.Duration,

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
    err: ?anyerror,
    found: Guard.Found = .clear,
    sram_replaced: bool = false,

    pub fn written(r: *const Result) bool {
        return r.err == null and r.found == .clear;
    }

    pub fn path(r: *const Result) []const u8 {
        return r.path_buf[0..r.path_len];
    }
};

gpa: std.mem.Allocator,
io: Io,
root: Io.Dir,
shared: Shared = .{},
work: Io.Condition = .init,
idle: Io.Condition = .init,
thread: ?std.Thread = null,
guard: ?*Guard = null,
patience: ?Io.Duration = .zero,
bak_found: Guard.Found = .clear,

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
    jobs: std.ArrayList(Job) = .empty,
    results: std.ArrayList(Result) = .empty,
    stopping: bool = false,
};

pub fn init(gpa: std.mem.Allocator, io: Io, root: Io.Dir) Writer {
    return .{ .gpa = gpa, .io = io, .root = root };
}

pub fn start(w: *Writer) !void {
    std.debug.assert(w.thread == null);
    w.thread = try std.Thread.spawn(.{}, run, .{w});
}

pub fn submit(w: *Writer, tag: Tag, dir: []const u8, name: []const u8, bytes: []u8, keep_bak: bool) error{OutOfMemory}!void {
    errdefer w.gpa.free(bytes);
    const d = try w.gpa.dupe(u8, dir);
    errdefer w.gpa.free(d);
    const n = try w.gpa.dupe(u8, name);
    errdefer w.gpa.free(n);
    const job: Job = .{ .tag = tag, .dir = d, .name = n, .bytes = bytes, .keep_bak = keep_bak, .patience = w.patience };
    if (w.thread == null) {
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
    try q.results.ensureUnusedCapacity(w.gpa, q.jobs.items.len + 1);
    q.jobs.appendAssumeCapacity(job);
    w.work.signal(w.io);
}

pub fn ask(w: *Writer, kind: Tag.Kind) error{OutOfMemory}!void {
    std.debug.assert(kind.isQuestion() and w.guard != null);
    return w.submit(.{ .kind = kind }, "", "", &.{}, false);
}

pub fn poll(w: *Writer) ?Result {
    const q = w.shared.lock(w.io);
    defer w.shared.unlock(w.io);
    if (q.results.items.len == 0) return null;
    return q.results.orderedRemove(0);
}

pub fn pending(w: *Writer) bool {
    const q = w.shared.lock(w.io);
    defer w.shared.unlock(w.io);
    return q.jobs.items.len > 0 or q.results.items.len > 0;
}

pub fn drain(w: *Writer) void {
    const q = w.shared.lock(w.io);
    defer w.shared.unlock(w.io);
    while (q.jobs.items.len > 0) w.idle.waitUncancelable(w.io, &w.shared.mutex);
}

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

pub var before_write_in_tests: ?*const fn () void = null;

fn perform(w: *Writer, job: Job) Result {
    if (job.tag.kind.isQuestion()) return w.answer(job);
    if (builtin.is_test) if (before_write_in_tests) |wait| wait();
    const t0 = Io.Clock.awake.now(w.io);
    var r: Result = .{ .tag = job.tag, .size = job.bytes.len, .duration_ns = 0, .err = null };
    var pw: Io.Writer = .fixed(&r.path_buf);
    pw.print("{s}/{s}", .{ job.dir, job.name }) catch {};
    r.path_len = pw.end;
    r.found = w.refusal(job);
    if (r.found != .clear) {
        log.info("not writing {s}: {t}", .{ r.path(), r.found });
        return r;
    }
    const replaces_unknown = if (w.guard) |g| job.tag.kind == .sram_by_hand and !g.isKnown(.sram) else false;
    if (atomic.writeAtomicIn(w.io, w.root, job.dir, job.name, job.bytes, .{ .keep_bak = job.keep_bak or replaces_unknown })) {
        r.duration_ns = elapsed(w.io, t0);
        if (w.guard) |g| switch (job.tag.kind) {
            .sram, .sram_by_hand => g.wrote(.sram, job.bytes),
            .@"resume" => g.wrote(.@"resume", job.bytes),
            else => {},
        };
        log.info("wrote {s} ({d} bytes) in {d:.1} ms", .{ r.path(), r.size, @as(f64, @floatFromInt(r.duration_ns)) / std.time.ns_per_ms });
    } else |err| {
        r.duration_ns = elapsed(w.io, t0);
        r.err = err;
        log.warn("could not write {s} ({d} bytes): {t}", .{ r.path(), r.size, err });
    }
    return r;
}

fn answer(w: *Writer, job: Job) Result {
    const g = w.guard.?;
    var r: Result = .{ .tag = job.tag, .size = 0, .duration_ns = 0, .err = null };
    switch (job.tag.kind) {
        .look => r.found = g.look(job.patience),
        .check => r.found = g.check(job.patience),
        .adopt => {
            const a = g.adopt(w.gpa, job.patience);
            r.found = a.found;
            r.sram_replaced = a.sram_replaced;
        },
        else => unreachable,
    }
    return r;
}

fn refusal(w: *Writer, job: Job) Guard.Found {
    const g = w.guard orelse return .clear;
    switch (job.tag.kind) {
        .sram_bak => {
            w.bak_found = g.check(job.patience);
            return w.bak_found;
        },
        .sram => {
            defer w.bak_found = .clear;
            return if (w.bak_found != .clear) w.bak_found else g.check(job.patience);
        },
        .@"resume" => return g.check(job.patience),
        else => return .clear,
    }
}

fn elapsed(io: Io, t0: Io.Timestamp) u64 {
    return @intCast(@max(0, t0.durationTo(Io.Clock.awake.now(io)).nanoseconds));
}

extern "kernel32" fn SetThreadPriority(thread: std.os.windows.HANDLE, priority: c_int) callconv(.winapi) std.os.windows.BOOL;
extern "kernel32" fn GetCurrentThread() callconv(.winapi) std.os.windows.HANDLE;
const THREAD_PRIORITY_BELOW_NORMAL = -1;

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
    const lv = logs.quiet();
    defer logs.restore(lv);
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

test "a guard holds back automatic writes only, and an SRAM write whose .srm.bak was held back" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const rom: layout.Rom = try .init("/r/G.sfc", .snes);
    var fake: Guard.FakeOthers = .{};
    var g: Guard = .{ .io = testing.io, .root = tmp.dir, .rom = &rom, .others = fake.others() };
    var w: Writer = .init(testing.allocator, testing.io, tmp.dir);
    w.guard = &g;
    defer w.deinit();
    const Once = struct {
        var f: *Guard.FakeOthers = undefined;
        fn look(_: *anyopaque, _: Io.Duration) Guard.Around {
            return if (f.looks.fetchAdd(1, .acq_rel) == 0) .busy else .alone;
        }
    };
    Once.f = &fake;
    g.others.lookFn = Once.look;
    try w.submit(.{ .kind = .sram_bak }, "saves/snes", "G.srm.bak", try dupe("old"), false);
    try w.submit(.{ .kind = .sram }, "saves/snes", "G.srm", try dupe("new"), false);
    try testing.expectEqual(.busy, w.poll().?.found);
    try testing.expectEqual(.busy, w.poll().?.found);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "saves", .{}));

    try w.submit(.{ .kind = .sram }, "saves/snes", "G.srm", try dupe("new"), false);
    try testing.expect(w.poll().?.written());
    try w.submit(.{ .kind = .@"resume" }, "states/snes/G", "resume.state", try dupe("at"), true);
    try testing.expect(w.poll().?.written());
    try w.ask(.check);
    try testing.expectEqual(.clear, w.poll().?.found);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "saves/snes/G.srm", .data = "theirs" });
    try w.submit(.{ .kind = .@"resume" }, "states/snes/G", "resume.state", try dupe("later"), true);
    try testing.expectEqual(.files_changed, w.poll().?.found);
    try w.submit(testTag(1), "states/snes/G", "slot1.state", try dupe("mine"), true);
    try testing.expect(w.poll().?.written());
    try expectFile(tmp.dir, "states/snes/G/resume.state", "at");
    try w.ask(.adopt);
    const adopted = w.poll().?;
    try testing.expect(adopted.found == .clear and adopted.sram_replaced);
    try expectFile(tmp.dir, "saves/snes/G.srm.bak", "theirs");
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
    try testing.checkAllAllocationFailures(testing.allocator, submitWithoutThread, .{tmp.dir});
}
