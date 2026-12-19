//! Installs a missing core off the main loop (install on launch), so the
//! TUI keeps redrawing and answering keys during a download. The main loop
//! alone calls an `Installer`; the install runs `temui core install`'s code
//! (`commands.installForLaunch`) on one `std.Thread` and hands its result
//! back through an atomic flag, which `poll` checks.
//!
//! Unlike a directory read, an install is always joined: `cancel` makes it
//! give up at its next check (every 100 ms during a download, and between
//! stages), and a stuck connect ends with fetch's connect timeout. Its
//! temporary files are deleted on the way out, so a cancelled install
//! leaves nothing behind.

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

/// What every install shares; the caller keeps it alive.
pub const Config = struct {
    io: Io,
    /// Thread-safe: the install thread allocates from it.
    gpa: Allocator,
    /// Created if missing.
    cores_path: []const u8,
    platform: catalog.Platform,
    /// The buildbot's nightly root, without a trailing `/`.
    base_url: []const u8,
    keys: []const sig.Key,
    /// Proxies and timeouts. `cancel` is the Installer's own.
    fetch: Fetcher.Options,
    limits: Context.Limits = .{},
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
    /// Set before `finished`; read after it.
    result: Result = .failed,
    /// `temui: ` lines from `cores/commands`.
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
            // Only OOM: `poll` then says "the install failed", and
            // `cannotOpenCores` logged the cause.
            job.err.writer.print("temui: {s}\n", .{why.message()}) catch {};
            return .failed;
        };
        defer dir.close(io);
        var out: Writer.Allocating = .init(job.cfg.gpa);
        defer out.deinit();
        var fetch_opts = job.cfg.fetch;
        fetch_opts.cancel = &job.cancel;
        const ctx: Context = .{
            .gpa = job.cfg.gpa,
            .io = io,
            .cores_dir = dir,
            .cores_path = job.cfg.cores_path,
            .platform = job.cfg.platform,
            .base_url = job.cfg.base_url,
            .keys = job.cfg.keys,
            .fetch = fetch_opts,
            .limits = job.cfg.limits,
            .out = &out.writer,
            .err = &job.err.writer,
            .stderr_tty = false,
            .counters = &job.counters,
        };
        commands.installForLaunch(&ctx, job.core, job.system) catch |err| switch (err) {
            error.Canceled => return .canceled,
            error.Reported => return .failed,
            error.OutOfMemory, error.WriteFailed => {
                // Only OOM: `poll` then says "the install failed", and the
                // cause is logged on the next line.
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
    /// No install is possible here (windows-aarch64): show this instead.
    refused: []const u8,
    /// A cancelled install is still winding down: try again once `poll`
    /// says it ended. One that has ended but wasn't polled yet doesn't
    /// count: `start` reaps it.
    busy,
};

/// Starts installing `core` for `system`.
pub fn start(i: *Installer, core: []const u8, system: ?catalog.System) (Allocator.Error || std.Thread.SpawnError)!Start {
    if (i.cfg.platform.buildbotDir() == null) {
        log.info("install {s}: {s}", .{ core, commands.windows_aarch64_msg });
        return .{ .refused = commands.windows_aarch64_msg };
    }
    if (i.job) |job| {
        if (!job.finished.load(.acquire)) return .busy;
        // Ended between the main loop's polls: discard its result.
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
        /// Null while unknown.
        total: ?u64,
        canceled: bool,
    },
    /// Installed and pinned.
    done,
    /// `cores/commands`' reason, without the `temui: ` prefix. Valid until the next
    /// `start`.
    failed: []const u8,
    canceled,
};

/// Checks on the install, and once it ended joins its thread and returns
/// the result (once).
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

/// Copies the last `temui: ` line of `lines`, without the prefix.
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

/// Asks the install to give up. `poll` says `canceled` once it has (or
/// `done`, if it was already committing).
pub fn cancel(i: *Installer) void {
    if (i.job) |job| job.cancel.store(true, .release);
}

/// Waits for the install to end and discards its result. Bounded by
/// fetch's timeouts; call `cancel` first to make it quick.
pub fn join(i: *Installer) void {
    const job = i.job orelse return;
    job.thread.join();
    i.job = null;
    job.destroy();
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;
const builtin = @import("builtin");
const TestServer = @import("../testing/HttpServer.zig");
const zip_writer = @import("../testing/zip_writer.zig");
const Store = @import("../cores/store.zig").Store;
const Sha256 = std.crypto.hash.sha2.Sha256;
const test_wait = @import("../testing/wait.zig");
const Deadline = test_wait.Deadline;

/// A signed platform whose libraries the host can load: dlopen ignores the
/// extension, and Windows needs `.dll`.
const test_platform: catalog.Platform = if (builtin.os.tag == .windows) .windows_x86_64 else .linux_x86_64;
const test_core = "temui_test";

const Harness = struct {
    tmp: testing.TmpDir,
    cores_path: [:0]u8,
    keys: [1]sig.Key,
    lib: []u8,
    zip: []u8,
    sig_ok: []u8,
    sig_bad: []u8,
    routes: [2]TestServer.Route,
    server: TestServer = undefined,
    base_buf: [64]u8 = undefined,
    installer: Installer = undefined,

    /// `h` must not move after `init`.
    fn init(h: *Harness, platform: catalog.Platform) !void {
        const gpa = testing.allocator;
        testing.log_level = .err;
        h.tmp = testing.tmpDir(.{ .iterate = true });
        h.cores_path = try h.tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
        h.keys = .{sig.testKey()};
        h.lib = try Io.Dir.cwd().readFileAlloc(testing.io, @import("test_options").test_core_path, gpa, .limited(64 << 20));
        var lbuf: catalog.LibNameBuf = undefined;
        const lib_name = catalog.libFileName(&lbuf, test_core, test_platform);
        h.zip = try zip_writer.build(gpa, &.{.{ .name = lib_name, .data = h.lib }});
        var hash: [32]u8 = undefined;
        Sha256.hash(h.lib, &hash, .{});
        h.sig_ok = try sig.sign(gpa, lib_name, hash, 1795737600, sig.testKeyPair());
        Sha256.hash("other bytes", &hash, .{});
        h.sig_bad = try sig.sign(gpa, lib_name, hash, 1795737600, sig.testKeyPair());
        const dir = test_platform.buildbotDir().?;
        h.routes = .{
            .{ .path = try std.fmt.allocPrint(gpa, "/{s}/latest/{s}.zip", .{ dir, lib_name }), .response = .{ .ok = .{ .body = h.zip } } },
            .{ .path = try std.fmt.allocPrint(gpa, "/{s}/latest/{s}.sig", .{ dir, lib_name }), .response = .{ .ok = .{ .body = h.sig_ok } } },
        };
        try h.server.start(testing.io, &h.routes);
        h.installer = .init(.{
            .io = testing.io,
            .gpa = gpa,
            .cores_path = h.cores_path,
            .platform = platform,
            .base_url = h.server.url(&h.base_buf, ""),
            .keys = &h.keys,
            .fetch = .{ .connect_timeout = .fromSeconds(5), .stall_timeout = .fromSeconds(30) },
        });
    }

    fn deinit(h: *Harness) void {
        const gpa = testing.allocator;
        h.installer.join();
        h.server.deinit();
        for (h.routes) |r| gpa.free(r.path);
        for ([_][]u8{ h.lib, h.zip, h.sig_ok, h.sig_bad }) |b| gpa.free(b);
        gpa.free(h.cores_path);
        h.tmp.cleanup();
        testing.log_level = .warn;
    }

    /// Polls until the install ends.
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
        var n: usize = 0;
        var it = h.tmp.dir.iterate();
        while (try it.next(testing.io)) |_| n += 1;
        return n;
    }

    fn hits(h: *Harness) u32 {
        return h.routes[0].hits.load(.acquire) + h.routes[1].hits.load(.acquire);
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
    h.routes[1].response = .{ .ok = .{ .body = h.sig_bad } };
    _ = try h.installer.start(test_core, null);
    const p = try h.wait();
    try testing.expect(std.mem.startsWith(u8, p.failed, test_core ++ ": "));
    try testing.expect(std.mem.indexOf(u8, p.failed, "does not match its signature") != null);
    try testing.expectEqual(0, try h.files());
}

test "counters advance, and cancel mid-download leaves no files" {
    var h: Harness = undefined;
    try h.init(test_platform);
    defer h.deinit();
    const after = h.zip.len / 2;
    h.routes[0].response = .{ .stall = .{ .body = h.zip, .after = after } };
    _ = try h.installer.start(test_core, null);
    // Wait for the first half to show in the counters.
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
    h.routes[0].response = .{ .stall = .{ .body = h.zip, .after = h.zip.len / 2 } };
    _ = try h.installer.start(test_core, null);
    h.installer.cancel();
    try test_wait.untilSet(testing.io, "the canceled install to end", &h.installer.job.?.finished);
    h.routes[0].response = .{ .ok = .{ .body = h.zip } };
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
    try testing.expectEqual(0, h.hits());
}

test "keepMessage takes the last error line, not a note" {
    var i: Installer = .init(undefined);
    try testing.expectEqualStrings("b failed", i.keepMessage("temui: a\ntemui: b failed\ntemui: note: macOS\n"));
    try testing.expectEqualStrings("the install failed", i.keepMessage(""));
}
