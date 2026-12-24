const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Writer = Io.Writer;
const Context = @import("../cores/Context.zig");
const text = @import("../term/text.zig");
const commands = @import("../cores/commands.zig");
const resolve = @import("../cores/resolve.zig");
const catalog = @import("../cores/catalog.zig");
const Fetcher = @import("../cores/Fetcher.zig");
const sig = @import("../cores/sig.zig");

const log = std.log.scoped(.cores);

const Installer = @This();

pub const Config = struct {
    io: Io,
    gpa: Allocator,
    cores_path: []const u8,
    source: Context.Source,
};

cfg: Config,
job: ?*Job = null,
msg_buf: [512]u8 = undefined,

const Result = enum { done, failed, canceled };

const Job = struct {
    cfg: Config,
    core: []u8,
    system: ?catalog.System,
    thread: std.Thread = undefined,
    cancel: std.atomic.Value(bool) = .init(false),
    counters: Fetcher.Counters = .{},
    finished: std.atomic.Value(bool) = .init(false),
    result: Result = .failed,
    err: Writer.Allocating,

    fn run(job: *Job) void {
        job.result = job.install();
        job.finished.store(true, .release);
    }

    fn install(job: *Job) Result {
        const io = job.cfg.io;
        const dir = Io.Dir.cwd().createDirPathOpen(io, job.cfg.cores_path, .{ .open_options = .{ .iterate = true } }) catch |err| {
            var why: resolve.Reason = .{};
            resolve.cannotOpenCores(&why, job.cfg.cores_path, err);
            job.err.writer.print("temui: {s}\n", .{why.message()}) catch {};
            return .failed;
        };
        defer dir.close(io);
        var out: Writer.Allocating = .init(job.cfg.gpa);
        defer out.deinit();
        var source = job.cfg.source;
        source.fetch.cancel = &job.cancel;
        const ctx: Context = .{
            .gpa = job.cfg.gpa,
            .io = io,
            .cores_dir = dir,
            .cores_path = job.cfg.cores_path,
            .source = source,
            .out = &out.writer,
            .err = &job.err.writer,
            .stderr_tty = false,
            .counters = &job.counters,
        };
        commands.installForLaunch(&ctx, job.core, job.system) catch |err| switch (err) {
            error.Canceled => return .canceled,
            error.Reported => return .failed,
            error.OutOfMemory, error.WriteFailed => {
                job.err.writer.print("temui: {s}: {t}\n", .{ job.core, err }) catch {};
                log.warn("install {s}: {t}", .{ job.core, err });
                return .failed;
            },
        };
        return .done;
    }

    fn destroy(job: *Job) void {
        const gpa = job.cfg.gpa;
        job.err.deinit();
        gpa.free(job.core);
        gpa.destroy(job);
    }
};

pub fn init(cfg: Config) Installer {
    return .{ .cfg = cfg };
}

pub const Start = union(enum) {
    started,
    refused: []const u8,
    busy,
};

pub fn start(i: *Installer, core: []const u8, system: ?catalog.System) (Allocator.Error || std.Thread.SpawnError)!Start {
    if (i.cfg.source.platform.buildbotDir() == null) {
        log.info("install {s}: {s}", .{ core, commands.windows_aarch64_msg });
        return .{ .refused = commands.windows_aarch64_msg };
    }
    if (i.job) |job| {
        if (!job.finished.load(.acquire)) return .busy;
        _ = i.poll();
    }
    const gpa = i.cfg.gpa;
    const job = try gpa.create(Job);
    errdefer gpa.destroy(job);
    const owned = try gpa.dupe(u8, core);
    errdefer gpa.free(owned);
    job.* = .{ .cfg = i.cfg, .core = owned, .system = system, .err = .init(gpa) };
    errdefer job.err.deinit();
    job.thread = try std.Thread.spawn(.{}, Job.run, .{job});
    i.job = job;
    log.info("installing {s} on launch", .{core});
    return .started;
}

pub const Poll = union(enum) {
    idle,
    running: struct {
        received: u64,
        total: ?u64,
        canceled: bool,
    },
    done,
    failed: []const u8,
    canceled,
};

pub fn poll(i: *Installer) Poll {
    const job = i.job orelse return .idle;
    if (!job.finished.load(.acquire)) {
        const total = job.counters.total.load(.acquire);
        return .{ .running = .{
            .received = job.counters.received.load(.acquire),
            .total = if (total == 0) null else total,
            .canceled = job.cancel.load(.acquire),
        } };
    }
    job.thread.join();
    i.job = null;
    defer job.destroy();
    return switch (job.result) {
        .done => .done,
        .canceled => .canceled,
        .failed => .{ .failed = i.keepMessage(job.err.written()) },
    };
}

fn keepMessage(i: *Installer, lines: []const u8) []const u8 {
    const prefix = "temui: ";
    var last: []const u8 = "the install failed";
    var it = std.mem.splitScalar(u8, lines, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, prefix) and !std.mem.startsWith(u8, line, prefix ++ "note: "))
            last = line[prefix.len..];
    }
    const cut = text.utf8Cut(last, i.msg_buf.len);
    @memcpy(i.msg_buf[0..cut.len], cut);
    return i.msg_buf[0..cut.len];
}

pub fn cancel(i: *Installer) void {
    if (i.job) |job| job.cancel.store(true, .release);
}

pub fn join(i: *Installer) void {
    const job = i.job orelse return;
    job.thread.join();
    i.job = null;
    job.destroy();
}

const testing = std.testing;
const tmp_mod = @import("../testing/tmp.zig");
const logs = @import("../testing/logs.zig");
const builtin = @import("builtin");
const TestServer = @import("../testing/HttpServer.zig");
const ServedCore = @import("../testing/ServedCore.zig");
const Store = @import("../cores/store.zig").Store;
const test_wait = @import("../testing/wait.zig");
const Deadline = test_wait.Deadline;

const test_platform: catalog.Platform = if (builtin.os.tag == .windows) .windows_x86_64 else .linux_x86_64;
const test_core = "temui_test";

const build_time: u64 = 1795737600;

const Harness = struct {
    tmp: testing.TmpDir,
    cores_path: [:0]u8,
    keys: [1]sig.Key,
    served: ServedCore,
    zip: []const u8,
    installer: Installer = undefined,
    log_level: std.log.Level = undefined,

    fn init(h: *Harness, platform: catalog.Platform) !void {
        const gpa = testing.allocator;
        h.log_level = logs.quiet();
        h.tmp = testing.tmpDir(.{ .iterate = true });
        h.cores_path = try h.tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
        h.keys = .{sig.testKey()};
        h.served = try .init(gpa, test_platform);
        try h.served.addCore(test_core, build_time);
        try h.served.start();
        h.zip = h.served.route(test_core, "zip").response.ok.body;
        h.installer = .init(.{
            .io = testing.io,
            .gpa = gpa,
            .cores_path = h.cores_path,
            .source = .{
                .platform = platform,
                .base_url = h.served.url(),
                .keys = &h.keys,
                .fetch = .{ .connect_timeout = .fromSeconds(5), .stall_timeout = .fromSeconds(30) },
            },
        });
    }

    fn deinit(h: *Harness) void {
        h.installer.join();
        h.served.deinit();
        testing.allocator.free(h.cores_path);
        h.tmp.cleanup();
        logs.restore(h.log_level);
    }

    fn wait(h: *Harness) !Poll {
        const d: Deadline = .start(testing.io, "the install to end");
        while (true) switch (h.installer.poll()) {
            .running => try d.tick(),
            else => |p| return p,
        };
    }

    fn store(h: *Harness) Store {
        return .{ .io = testing.io, .dir = h.tmp.dir, .path = h.cores_path, .platform = test_platform };
    }

    fn files(h: *Harness) !usize {
        return tmp_mod.countEntries(h.tmp.dir);
    }

    fn zipRoute(h: *Harness) *TestServer.Route {
        return h.served.route(test_core, "zip");
    }
};

test "an install pins the core, and the thread is joined" {
    var h: Harness = undefined;
    try h.init(test_platform);
    defer h.deinit();
    try testing.expectEqual(Poll.idle, h.installer.poll());
    try testing.expectEqual(Start.started, try h.installer.start(test_core, null));
    try testing.expectEqual(Start.busy, try h.installer.start(test_core, null));
    try testing.expectEqual(Poll.done, try h.wait());
    try testing.expectEqual(Poll.idle, h.installer.poll());
    const c = try h.store().check(testing.allocator, test_core);
    defer c.deinit();
    try testing.expectEqual(.ok, c.status);
    try testing.expect(c.pin.?.value.verification == .signed);
}

test "a 404 fails with cores/commands' message" {
    var h: Harness = undefined;
    try h.init(test_platform);
    defer h.deinit();
    _ = try h.installer.start("nope", null);
    const p = try h.wait();
    try testing.expectEqualStrings("nope is not available for " ++ comptime test_platform.name() ++ " on the buildbot", p.failed);
    try testing.expectEqual(0, try h.files());
}

test "a bad .sig fails and leaves no files" {
    var h: Harness = undefined;
    try h.init(test_platform);
    defer h.deinit();
    var lbuf: catalog.LibNameBuf = undefined;
    const bad = try h.served.signed(h.served.libName(&lbuf, test_core), "other bytes", build_time);
    h.served.route(test_core, "sig").response = .{ .ok = .{ .body = bad } };
    _ = try h.installer.start(test_core, null);
    const p = try h.wait();
    try testing.expect(std.mem.startsWith(u8, p.failed, test_core ++ ": "));
    try testing.expect(std.mem.find(u8, p.failed, "does not match its signature") != null);
    try testing.expectEqual(0, try h.files());
}

test "counters advance, and cancel mid-download leaves no files" {
    var h: Harness = undefined;
    try h.init(test_platform);
    defer h.deinit();
    const after = h.zip.len / 2;
    h.zipRoute().response = .{ .stall = .{ .body = h.zip, .after = after } };
    _ = try h.installer.start(test_core, null);
    const d: Deadline = .start(testing.io, "the first half of the download");
    while (true) {
        const p = h.installer.poll();
        if (p != .running) return error.TestUnexpectedResult;
        if (p.running.received == after) {
            try testing.expectEqual(@as(?u64, h.zip.len), p.running.total);
            break;
        }
        try d.tick();
    }
    h.installer.cancel();
    try testing.expect(h.installer.poll().running.canceled);
    try testing.expectEqual(Poll.canceled, try h.wait());
    try testing.expectEqual(0, try h.files());
}

test "a cancelled install that ended but wasn't polled doesn't block the next start" {
    var h: Harness = undefined;
    try h.init(test_platform);
    defer h.deinit();
    h.zipRoute().response = .{ .stall = .{ .body = h.zip, .after = h.zip.len / 2 } };
    _ = try h.installer.start(test_core, null);
    h.installer.cancel();
    try test_wait.untilSet(testing.io, "the canceled install to end", &h.installer.job.?.finished);
    h.zipRoute().response = .{ .ok = .{ .body = h.zip } };
    try testing.expectEqual(Start.started, try h.installer.start(test_core, null));
    try testing.expectEqual(Poll.done, try h.wait());
}

test "windows-aarch64 is refused with cores/commands' message, with no network access" {
    var h: Harness = undefined;
    try h.init(.windows_aarch64);
    defer h.deinit();
    const s = try h.installer.start(test_core, null);
    try testing.expectEqualStrings(commands.windows_aarch64_msg, s.refused);
    try testing.expectEqual(Poll.idle, h.installer.poll());
    try testing.expectEqual(0, h.served.totalHits());
}

test "keepMessage takes the last error line, not a note" {
    var i: Installer = .init(undefined);
    try testing.expectEqualStrings("b failed", i.keepMessage("temui: a\ntemui: b failed\ntemui: note: macOS\n"));
    try testing.expectEqualStrings("the install failed", i.keepMessage(""));
}
