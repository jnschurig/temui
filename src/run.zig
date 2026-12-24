//! `temui run --headless`: a game without a display, sound or keyboard. It
//! loads a core, runs frames (as fast as possible, unless told otherwise)
//! until `--frames`, a `kill` or a signal ends it, and serves the control
//! socket meanwhile (`control/Instance.zig`). It can dump frames as PPM, and
//! ends with one summary line.
//!
//! It saves nothing unless it has a persist directory (D11).

const std = @import("std");
const cli = @import("cli.zig");
const dirs = @import("fs/dirs.zig");
const time = @import("time.zig");
const host = @import("libretro/host.zig");
const ppm = @import("ppm.zig");
const proto = @import("control/proto.zig");
const session = @import("term/session.zig");
const States = @import("saves/States.zig");
const Engine = @import("play/Engine.zig");
const Events = @import("play/Events.zig");
const GameSaves = @import("play/GameSaves.zig");
const Instance = @import("control/Instance.zig");
const detach = @import("control/detach.zig");

const log = std.log.scoped(.run);

pub const Error = host.LoadError || std.Io.Writer.Error || error{ DumpFailed, StateLoadFailed, CantPersist, NameTaken, CantServe, CantDetach, WaitFailed, OutOfMemory };

/// How long one turn of the loop runs frames for: what a client waits for
/// an answer, at most, besides the frame under way.
const turn_budget_ns = std.time.ns_per_ms;
/// How often a loop with nothing else to do looks for finished writes.
const writer_poll_ns = 5 * std.time.ns_per_ms;

/// Runs `opts`. On error, `diag` holds a one-line reason for the user.
/// `env` says where the runtime directory is. `detached`: this is the run
/// that `--detach` started, which is told once it listens. stdout gets only the summary
/// line (`WriteFailed` if it can't be written); warnings go to `stderr`,
/// best effort, and the log.
///
/// A termination signal ends it gracefully; the caller then calls
/// `session.reraiseTermination`.
pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    opts: *const cli.Run,
    env: dirs.Env,
    detached: ?*detach.Child,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    diag: *host.Diagnostic,
) Error!void {
    // First, and so until everything is written: a signal must not cut the
    // teardown short.
    var events = Events.init(io, .{ .in = null, .out = undefined }) catch |err| {
        diag.set("cannot set up the wait for events: {t}", .{err});
        return error.WaitFailed;
    };
    defer events.deinit();
    session.enableHeadlessTermination(events.wakeFd());
    defer session.disableHeadlessTermination();

    var notice: GameSaves.Notice = .{};
    var saves: GameSaves = .init(gpa, io, &notice);
    const core_saves = try saves.open(.{
        .dir = opts.persist_dir orelse opts.saves_dir,
        .system = opts.save_system,
        .load_resume = false,
        .read_only = opts.persist_dir == null,
    }, opts.rom);
    defer if (core_saves) |d| gpa.free(d);
    defer saves.close();
    if (opts.persist_dir) |d| if (saves.saving == null) {
        diag.set("cannot save to {s} (the log says why)", .{d});
        return error.CantPersist;
    };

    try host.load(gpa, io, .{
        .core_path = opts.core,
        .rom_path = opts.rom,
        .system_dir = opts.system_dir orelse std.Io.Dir.path.dirname(opts.rom) orelse ".",
        .save_dir = GameSaves.coreSaveDir(opts.save_dir, core_saves, opts.rom),
        .options = opts.options(),
    }, diag);
    defer host.unload();
    for (host.optionWarnings()) |w| {
        log.warn("{s}", .{w});
        warn(stderr, "{s}", .{w});
    }

    const clock = time.awake(io);
    var r: Run = .{
        .clock = clock,
        .events = &events,
        .engine = .init(clock, .{ .speed = opts.speed, .paused = opts.paused }),
        .saves = &saves,
        .diag = diag,
    };
    r.engine.frame_limit = opts.frames;
    try saves.start(clock.now());
    if (opts.state_file) |p| try loadState(gpa, io, p, stderr, diag);
    // About its SRAM.
    if (opts.persist_dir != null) if (notice.take()) |n| warn(stderr, "{s}", .{n});

    if (opts.dump_ppm) |path| r.dump = .{
        .io = io,
        .path = path,
        .every = opts.dump_every,
        .dir = std.Io.Dir.cwd().createDirPathOpen(io, path, .{}) catch |err| {
            diag.set("cannot create {s}: {t}", .{ path, err });
            return error.DumpFailed;
        },
    };
    defer if (r.dump) |*d| d.dir.close(io);

    var instance: Instance = undefined;
    if (opts.server) {
        var why: host.Diagnostic = .{};
        if (instance.start(gpa, io, &r.engine, &saves, .{
            .kind = .run,
            .name = opts.name,
            .detached = detached != null,
            .system = opts.save_system,
            .env = env,
            .hooks = .{ .ctx = &r, .statusChangedFn = Run.statusChanged, .killFn = Run.kill },
        }, clock.now(), &why)) {
            r.instance = &instance;
            events.opts.control = &instance.server;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NameTaken => {
                diag.set("{s}", .{why.message()});
                return error.NameTaken;
            },
            error.CantServe => {
                // Nothing could ever reach it.
                if (detached != null) {
                    diag.set("no control socket: {s}", .{why.message()});
                    return error.CantServe;
                }
                log.warn("no control socket: {s}", .{why.message()});
                warn(stderr, "no control socket: {s}", .{why.message()});
            },
        }
    }
    stderr.flush() catch {};
    if (detached) |d| d.announce(instance.meta.id) catch |err| {
        diag.set("cannot detach: {t}", .{err});
        r.finish(.@"error");
        return error.CantDetach;
    };

    const reason = r.loop() catch |err| {
        r.finish(.@"error");
        return err;
    };
    // Before `finish`: once a client sees the end, all of it is written.
    saves.writeResume();
    const dumped = if (r.dump) |*d| d.last(&r.engine, diag) else {};
    r.finish(reason);
    try dumped;

    const info = host.systemInfo();
    const f = host.frame();
    log.info("ran {d} frames ({t})", .{ r.engine.frame_number, reason });
    try stdout.print("{s} {s}: {d} frames, {d}x{d}, {s}\n", .{
        info.name, info.version, r.engine.frame_number, f.width, f.height, host.pixelFormat().name(),
    });
}

/// A warning for the user, best effort: each is in the log too.
fn warn(stderr: *std.Io.Writer, comptime fmt: []const u8, args: anytype) void {
    stderr.print("temui: warning: " ++ fmt ++ "\n", args) catch {};
}

/// The loaded game and its loop.
const Run = struct {
    clock: time.Clock,
    events: *Events,
    engine: Engine,
    saves: *GameSaves,
    /// Null: it has no control socket.
    instance: ?*Instance = null,
    dump: ?Dump = null,
    killed: bool = false,
    diag: *host.Diagnostic,

    fn loop(r: *Run) Error!proto.ExitReason {
        const e = &r.engine;
        while (true) {
            const wake = r.wait() catch |err| {
                r.diag.set("waiting for events failed: {t}", .{err});
                return error.WaitFailed;
            };
            if (wake.terminate) return .signal;
            const now = r.clock.now();
            if (r.instance) |i| if (wake.control) i.service(now);
            r.saves.tick(now);
            // One frame a turn to dump: each may be one to write.
            const ran = try e.tick(now, if (r.dump == null) turn_budget_ns else 0);
            if (r.instance) |i| i.tick(r.clock.now());
            if (ran > 0) if (r.dump) |*d| try d.ran(e, r.diag);
            if (r.killed) return .kill;
            if (e.limitReached()) return .frame_limit;
        }
    }

    /// Waits until there is something to do. Unthrottled there always is:
    /// then it only looks at the sockets, and not more than once per ms.
    /// Not with a wait that returns at once: on macOS that gives up the CPU
    /// for some 10 us, 1 % of the run, where `service` takes 1 us to find
    /// nothing (docs/bench/12-control.md).
    fn wait(r: *Run) !Events.Wake {
        const e = &r.engine;
        const now = r.clock.now();
        if (e.speed() == .max and !e.paused()) {
            return .{
                .control = if (r.instance) |i| i.server.dueForPoll(now) else false,
                .terminate = session.terminationRequested(),
            };
        }
        var d = time.earliest(e.nextDeadline(now), r.saves.nextCheck());
        // A client may be waiting for its state to be written.
        if (r.saves.writerPending()) d = time.earliest(d, now + writer_poll_ns);
        return r.events.wait(d);
    }

    /// Writes what is left to save, and ends the instance.
    fn finish(r: *Run, why: proto.ExitReason) void {
        r.saves.writeSram();
        r.saves.settle();
        r.events.opts.control = null;
        if (r.instance) |i| i.stop(why);
        r.instance = null;
    }

    fn statusChanged(_: *anyopaque, _: Instance.Change) void {}

    fn kill(ctx: *anyopaque) void {
        const r: *Run = @ptrCast(@alignCast(ctx));
        r.killed = true;
    }
};

/// `--dump-ppm`.
const Dump = struct {
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    every: u64,
    /// The last frame written.
    written: u64 = 0,

    /// A frame has run: writes it if it is a K-th.
    fn ran(d: *Dump, e: *const Engine, diag: *host.Diagnostic) error{DumpFailed}!void {
        if (e.frame_number % d.every == 0) try d.write(e, diag);
    }

    /// The run has ended: writes its last frame, unless that is done.
    fn last(d: *Dump, e: *const Engine, diag: *host.Diagnostic) error{DumpFailed}!void {
        if (e.frame_number != d.written) try d.write(e, diag);
    }

    fn write(d: *Dump, e: *const Engine, diag: *host.Diagnostic) error{DumpFailed}!void {
        d.written = e.frame_number;
        try dumpFrame(d.io, d.dir, d.path, e.frame_number, diag);
    }
};

/// `--state`: loads the state file `p` (absolute) before frame 1.
fn loadState(gpa: std.mem.Allocator, io: std.Io, p: []const u8, stderr: *std.Io.Writer, diag: *host.Diagnostic) error{StateLoadFailed}!void {
    const hash = States.romHash(io) catch |err| {
        diag.set("cannot load the state {s}: the ROM couldn't be read ({t})", .{ p, err });
        return error.StateLoadFailed;
    };
    var l = States.loadFile(gpa, io, std.Io.Dir.cwd(), p, hash, "--state") catch |err| {
        diag.set("cannot load the state {s}: {s}", .{ p, States.loadFailedReason(err) });
        return error.StateLoadFailed;
    };
    defer l.deinit();
    // Best effort, as `run`'s warnings: the log has it too.
    if (l.version_differs) stderr.print("temui: warning: {s} was saved by another version of the core; loaded anyway\n", .{p}) catch {};
}

fn dumpFrame(io: std.Io, dir: std.Io.Dir, dir_path: []const u8, i: u64, diag: *host.Diagnostic) error{DumpFailed}!void {
    var name_buf: [32]u8 = undefined;
    const name = std.mem.print(&name_buf, "frame-{d:0>6}.ppm", .{i}) catch unreachable;
    if (host.frame().width == 0) {
        // The core has not sent a frame yet; a 0x0 PPM helps nobody.
        log.warn("frame {d}: no video from the core yet; not writing {s}", .{ i, name });
        return;
    }
    writePpm(io, dir, name) catch |err| {
        diag.set("cannot write {s}/{s}: {t}", .{ dir_path, name, err });
        return error.DumpFailed;
    };
}

fn writePpm(io: std.Io, dir: std.Io.Dir, name: []const u8) !void {
    const file = try dir.createFile(io, name, .{});
    defer file.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var fw = file.writer(io, &buf);
    const f = host.frame();
    ppm.write(&fw.interface, f.width, f.height, f.rgb) catch return fw.err.?;
    fw.interface.flush() catch return fw.err.?;
}

const testing = std.testing;
const logs = @import("testing/logs.zig");
const testcore = @import("testcore_spec");
const tmp_mod = @import("testing/tmp.zig");
const tmpPath = tmp_mod.tmpPath;
const PathBuf = tmp_mod.PathBuf;
const Instances = @import("testing/Instances.zig");
const Client = @import("testing/ControlClient.zig");

fn testRun(frames: u64) cli.Run {
    const o = @import("test_options");
    return .{ .core = o.test_core_path, .rom = o.testcore_rom, .frames = frames };
}

/// `run`, by a name that `Captured.run` doesn't hide.
const run_fn = run;

/// What a run printed, and its diagnostic.
const Captured = struct {
    out_buf: [512]u8 = undefined,
    err_buf: [512]u8 = undefined,
    out: []const u8 = "",
    err: []const u8 = "",
    diag: host.Diagnostic = .{},

    /// Runs `opts` with a runtime directory of its own, keeping what this
    /// run printed.
    fn run(c: *Captured, opts: *const cli.Run) !void {
        var in: Instances = try .init();
        defer in.deinit();
        return c.runIn(&in, opts);
    }

    fn runIn(c: *Captured, in: *const Instances, opts: *const cli.Run) Error!void {
        var out: std.Io.Writer = .fixed(&c.out_buf);
        var err: std.Io.Writer = .fixed(&c.err_buf);
        defer {
            c.out = out.buffered();
            c.err = err.buffered();
        }
        c.diag = .{};
        return run_fn(testing.allocator, testing.io, opts, in.env(), null, &out, &err, &c.diag);
    }
};

test "run dumps every K-th frame and the last, and prints a summary" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: PathBuf = undefined;
    const out_dir = tmpPath(&pb, &tmp, "dumps/nested");

    var opts = testRun(5);
    opts.dump_ppm = out_dir;
    opts.dump_every = 2;

    var cap: Captured = .{};
    try cap.run(&opts);
    try testing.expect(!host.isLoaded());
    try testing.expectEqualStrings("temui test core 1: 5 frames, 256x224, XRGB8888\n", cap.out);
    try testing.expectEqualStrings("", cap.err);

    var dir = try tmp.dir.openDir(testing.io, "dumps/nested", .{ .iterate = true });
    defer dir.close(testing.io);
    var names: [8][]const u8 = undefined;
    var n: usize = 0;
    var it = dir.iterate();
    var name_store: [8][32]u8 = undefined;
    while (try it.next(testing.io)) |e| {
        @memcpy(name_store[n][0..e.name.len], e.name);
        names[n] = name_store[n][0..e.name.len];
        n += 1;
    }
    std.mem.sort([]const u8, names[0..n], {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    try testing.expectEqual(3, n);
    try testing.expectEqualStrings("frame-000002.ppm", names[0]);
    try testing.expectEqualStrings("frame-000004.ppm", names[1]);
    try testing.expectEqualStrings("frame-000005.ppm", names[2]);

    const data = try dir.readFileAlloc(testing.io, "frame-000005.ppm", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(data);
    const header = ppm.header(testcore.width, testcore.height);
    try testing.expectEqual(header.len + testcore.width * testcore.height * 3, data.len);
    try testing.expectEqualStrings(header, data[0..header.len]);
}

test "run reports option warnings on stderr and fails cleanly on a bad core" {
    var cap: Captured = .{};

    const lv = logs.quiet(); // the option warning is expected

    defer logs.restore(lv);
    var opts = testRun(1);
    opts.option_buf[0] = .{ .key = "temui_test_nope", .value = "1" };
    opts.option_len = 1;
    try cap.run(&opts);
    try testing.expectEqualStrings(
        "temui: warning: option \"temui_test_nope\" is not declared by the core; ignored\n",
        cap.err,
    );

    var bad = testRun(1);
    bad.core = bad.rom;
    try testing.expectError(error.CoreOpenFailed, cap.run(&bad));
    try testing.expect(std.mem.startsWith(u8, cap.diag.message(), "cannot load core "));
    try testing.expect(!host.isLoaded());
}

test "frame 60 matches the committed golden for each pixel format" {
    inline for (.{ "xrgb8888", "rgb565", "0rgb1555" }) |format| {
        const golden_path = @field(@import("test_options"), "golden_" ++ format);
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var pb: PathBuf = undefined;
        var opts = testRun(60);
        opts.dump_ppm = tmpPath(&pb, &tmp, "out");
        opts.dump_every = 60;
        opts.option_buf[0] = .{ .key = testcore.pixel_format_key, .value = format };
        opts.option_len = 1;

        var cap: Captured = .{};
        try cap.run(&opts);

        const got = try tmp.dir.readFileAlloc(testing.io, "out/frame-000060.ppm", testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(got);
        const want = try std.Io.Dir.cwd().readFileAlloc(testing.io, golden_path, testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(want);
        if (!std.mem.eql(u8, want, got)) {
            std.debug.print("{s}: frame 60 differs from the golden; see testdata/golden/README.md\n", .{format});
            return error.TestExpectedEqual;
        }
    }
}

/// Writes a state of the test core after `frames` frames to `sub` in
/// `dir`, with the ROM hash changed by `hash_delta`.
fn writeTestState(dir: std.Io.Dir, sub: []const u8, frames: u64, hash_delta: u64) !void {
    try host.loadTestCore(&.{});
    defer host.unload();
    for (0..frames) |_| try host.runFrame();
    const bytes = try States.stateBytesForTest(.{ .rom_hash = (try States.romHash(testing.io)) +% hash_delta });
    defer testing.allocator.free(bytes);
    try dir.writeFile(testing.io, .{ .sub_path = sub, .data = bytes });
}

/// Runs `opts`, dumping only the last frame into `tmp`'s `sub`; returns it.
fn lastFrame(tmp: *const testing.TmpDir, opts: *cli.Run, sub: []const u8) ![]u8 {
    var dump: PathBuf = undefined;
    opts.dump_ppm = tmpPath(&dump, tmp, sub);
    opts.dump_every = opts.frames.?;
    var cap: Captured = .{};
    try cap.run(opts);
    var pb: [64]u8 = undefined;
    const name = try std.mem.print(&pb, "{s}/frame-{d:0>6}.ppm", .{ sub, opts.frames.? });
    return tmp.dir.readFileAlloc(testing.io, name, testing.allocator, .limited(1 << 20));
}

test "run --state starts from the state: its frames follow the saved one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestState(tmp.dir, "at10.state", 10, 0);
    const file = try tmp.dir.realPathFileAlloc(testing.io, "at10.state", testing.allocator);
    defer testing.allocator.free(file);

    var with = testRun(5);
    with.state_file = file;
    const got = try lastFrame(&tmp, &with, "with");
    defer testing.allocator.free(got);
    var straight = testRun(15);
    const want = try lastFrame(&tmp, &straight, "straight");
    defer testing.allocator.free(want);
    try testing.expectEqualSlices(u8, want, got);
    // Not where a fresh run of 5 frames ends.
    var fresh = testRun(5);
    const other = try lastFrame(&tmp, &fresh, "fresh");
    defer testing.allocator.free(other);
    try testing.expect(!std.mem.eql(u8, want, other));
    // Nothing was written beside the state.
    var dir = try tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    var files: usize = 0;
    while (try it.next(testing.io)) |e| {
        if (e.kind == .file) files += 1;
    }
    try testing.expectEqual(1, files);
}

test "run --state: a missing or refused state fails with the reason" {
    const lv = logs.quiet(); // refusals are logged as warnings
    defer logs.restore(lv);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestState(tmp.dir, "other.state", 3, 1);
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    var cap: Captured = .{};
    for ([_]struct { []const u8, []const u8 }{
        .{ "other.state", "other.state: from a different ROM" },
        .{ "gone.state", "gone.state: there is no such file" },
    }) |c| {
        const file = try std.Io.Dir.path.join(testing.allocator, &.{ dir, c[0] });
        defer testing.allocator.free(file);
        var opts = testRun(1);
        opts.state_file = file;
        try testing.expectError(error.StateLoadFailed, cap.run(&opts));
        try testing.expectStringStartsWith(cap.diag.message(), "cannot load the state ");
        try testing.expectStringEndsWith(cap.diag.message(), c[1]);
        try testing.expect(!host.isLoaded());
    }
}

/// A directory holding a copy of the test core's ROM, for runs whose files
/// are looked at.
const RomDir = struct {
    tmp: testing.TmpDir,
    root: []u8,
    rom: []u8,

    fn init() !RomDir {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const o = @import("test_options");
        try std.Io.Dir.cwd().copyFile(o.testcore_rom, tmp.dir, "game.rom", testing.io, .{});
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(root);
        const own = try testing.allocator.dupe(u8, root);
        errdefer testing.allocator.free(own);
        return .{ .tmp = tmp, .root = own, .rom = try std.Io.Dir.path.join(testing.allocator, &.{ own, "game.rom" }) };
    }

    fn deinit(d: *RomDir) void {
        testing.allocator.free(d.rom);
        testing.allocator.free(d.root);
        d.tmp.cleanup();
    }

    fn sram(d: *const RomDir) ![]u8 {
        return d.tmp.dir.readFileAlloc(testing.io, "p/saves/other/game.srm", testing.allocator, .limited(1 << 20));
    }
};

test "run saves only with a persist directory: SRAM and the resume state, which it doesn't load by itself" {
    var d: RomDir = try .init();
    defer d.deinit();
    var cap: Captured = .{};
    var opts = testRun(5);
    opts.rom = d.rom;
    // The user's directory is only read, and needn't exist.
    const user = try std.Io.Dir.path.join(testing.allocator, &.{ d.root, "user" });
    defer testing.allocator.free(user);
    opts.saves_dir = user;
    try cap.run(&opts);
    try testing.expectEqual(1, try tmp_mod.countEntries(d.tmp.dir)); // the ROM

    const persist = try std.Io.Dir.path.join(testing.allocator, &.{ d.root, "p" });
    defer testing.allocator.free(persist);
    opts.persist_dir = persist;
    try cap.run(&opts);
    const first = try d.sram();
    defer testing.allocator.free(first);
    try testing.expectEqual(5, testcore.sramFrames(first));
    try d.tmp.dir.access(testing.io, "p/states/other/game/resume.state", .{});

    // The test core counts on from its SRAM, or from a state's.
    var again = opts;
    again.frames = 3;
    try cap.run(&again);
    const second = try d.sram();
    defer testing.allocator.free(second);
    try testing.expectEqual(8, testcore.sramFrames(second));
    try testing.expectEqual(2, try tmp_mod.countEntries(d.tmp.dir)); // and `p`
}

test "run --persist fails when it can't save there" {
    const lv = logs.quiet(); // the reason is logged
    defer logs.restore(lv);
    var d: RomDir = try .init();
    defer d.deinit();
    var cap: Captured = .{};
    var opts = testRun(1);
    opts.persist_dir = d.rom; // a file
    try testing.expectError(error.CantPersist, cap.run(&opts));
    try testing.expectStringStartsWith(cap.diag.message(), "cannot save to ");
    try testing.expect(!host.isLoaded());
}

/// What a client on another thread does to a run in this one.
const Remote = struct {
    in: *const Instances,
    script: *const fn (c: *Client) anyerror!void,
    err: ?anyerror = null,

    fn main(r: *Remote) void {
        r.talk() catch |err| {
            r.err = err;
        };
    }

    fn talk(r: *Remote) !void {
        const path = try r.in.waitForOne();
        defer testing.allocator.free(path);
        var c: Client = try .remote(path);
        defer c.close();
        // Whatever happens, the run must end.
        errdefer c.send("{\"id\":99,\"cmd\":\"kill\",\"force\":true}\n") catch {};
        try r.script(&c);
    }
};

/// Runs `opts` until `script`, on a client's connection, has ended it.
fn runWith(cap: *Captured, opts: *const cli.Run, script: *const fn (c: *Client) anyerror!void) !void {
    var in: Instances = try .init();
    defer in.deinit();
    var remote: Remote = .{ .in = &in, .script = script };
    const t = try std.Thread.spawn(.{}, Remote.main, .{&remote});
    const res = cap.runIn(&in, opts);
    t.join();
    if (remote.err) |err| return err;
    try res;
    try in.expectNone();
}

test "run without --frames goes on until it is killed" {
    var opts = testRun(1);
    opts.frames = null;
    var cap: Captured = .{};
    try runWith(&cap, &opts, struct {
        fn script(c: *Client) !void {
            try c.waitForFrame(100);
            try c.ask("{\"id\":1,\"cmd\":\"attach\",\"fps\":1}", "{\"id\":1,\"ok\":true,\"result\":{\"fps\":1,\"viewers\":1}}");
            try c.send("{\"id\":2,\"cmd\":\"kill\"}\n");
            try c.expectLast("\"event\":\"exit\",\"reason\":\"kill\"");
        }
    }.script);
    try testing.expectStringStartsWith(cap.out, "temui test core 1: ");
    try testing.expectEqualStrings("", cap.err);
}

test "run --paused --frames: steps end at the limit, and so does the run" {
    var opts = testRun(10);
    opts.paused = true;
    opts.speed = .{ .x = 1 };
    var cap: Captured = .{};
    try runWith(&cap, &opts, struct {
        fn script(c: *Client) !void {
            try c.ask("{\"id\":1,\"cmd\":\"step\",\"n\":4}", "{\"id\":1,\"ok\":true,\"result\":{\"frame\":4}}");
            try c.send("{\"id\":2,\"cmd\":\"attach\",\"fps\":240}\n{\"id\":3,\"cmd\":\"step\",\"n\":100}\n");
            try c.expectLast("\"event\":\"exit\",\"reason\":\"frame_limit\",\"frame\":10");
        }
    }.script);
    try testing.expectEqualStrings("temui test core 1: 10 frames, 256x224, XRGB8888\n", cap.out);
}

test "run without a usable runtime directory warns and runs; --no-server doesn't look for one" {
    const lv = logs.quiet(); // the warning is expected
    defer logs.restore(lv);
    var in: Instances = try .init();
    defer in.deinit();
    // A file in its place.
    try in.tmp.dir.writeFile(testing.io, .{ .sub_path = "r", .data = "" });
    var cap: Captured = .{};
    var opts = testRun(2);
    try cap.runIn(&in, &opts);
    try testing.expectStringStartsWith(cap.err, "temui: warning: no control socket: ");
    try testing.expectEqualStrings("temui test core 1: 2 frames, 256x224, XRGB8888\n", cap.out);
    opts.server = false;
    try cap.runIn(&in, &opts);
    try testing.expectEqualStrings("", cap.err);
}

test "run --name fails when a live instance has the name" {
    var in: Instances = try .init();
    defer in.deinit();
    const o = @import("test_options");
    var child = try in.spawn(&.{ "run", "--headless", "--rom", o.testcore_rom, "--paused", "--name", "bot" });
    defer child.kill(testing.io);
    testing.allocator.free(try in.waitForOne());
    var cap: Captured = .{};
    var opts = testRun(1);
    opts.name = "bot";
    try testing.expectError(error.NameTaken, cap.runIn(&in, &opts));
    try testing.expectEqualStrings("another instance is already named 'bot'", cap.diag.message());
    try testing.expectEqualStrings("", cap.out);
    try testing.expect(!host.isLoaded());
    // The other one is untouched, and another name is free.
    opts.name = "bot2";
    try cap.runIn(&in, &opts);
    try testing.expectEqualStrings("", cap.err);
}

test "SIGINT and SIGTERM end a run gracefully: saved, unregistered, and the status names the signal" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    for ([_]std.posix.SIG{ .INT, .TERM }) |sig| {
        var d: RomDir = try .init();
        defer d.deinit();
        var in: Instances = try .init();
        defer in.deinit();
        const persist = try std.Io.Dir.path.join(testing.allocator, &.{ d.root, "p" });
        defer testing.allocator.free(persist);
        var child = try in.spawn(&.{ "run", "--headless", "--rom", d.rom, "--persist", persist });
        defer child.kill(testing.io);
        const path = try in.waitForOne();
        defer testing.allocator.free(path);
        {
            var c: Client = try .remote(path);
            defer c.close();
            try c.waitForFrame(1);
        }
        try testing.expectEqual(0, std.c.kill(child.id.?, sig));
        try testing.expectEqual(std.process.Child.Term{ .signal = sig }, try child.wait(testing.io));
        const sram = try d.sram();
        defer testing.allocator.free(sram);
        try testing.expect(testcore.sramFrames(sram) >= 1);
        try d.tmp.dir.access(testing.io, "p/states/other/game/resume.state", .{});
        // Gone by its own hand, not by a sweep.
        try in.expectNoFiles();
    }
}

test "a client that sees the end of a run finds its saves written" {
    var d: RomDir = try .init();
    defer d.deinit();
    const persist = try std.Io.Dir.path.join(testing.allocator, &.{ d.root, "p" });
    defer testing.allocator.free(persist);
    var opts = testRun(3);
    opts.rom = d.rom;
    opts.persist_dir = persist;
    opts.paused = true;
    const S = struct {
        var dir: std.Io.Dir = undefined;
        fn script(c: *Client) !void {
            try c.ask("{\"id\":1,\"cmd\":\"attach\",\"fps\":1}", "{\"id\":1,\"ok\":true,\"result\":{\"fps\":1,\"viewers\":1}}");
            try c.send("{\"id\":2,\"cmd\":\"step\",\"n\":3}\n");
            try c.expectLast("\"event\":\"exit\",\"reason\":\"frame_limit\"");
            try dir.access(testing.io, "p/states/other/game/resume.state", .{});
            try dir.access(testing.io, "p/saves/other/game.srm", .{});
        }
    };
    S.dir = d.tmp.dir;
    var cap: Captured = .{};
    try runWith(&cap, &opts, S.script);
}

test "a signal that comes while a run saves at its end doesn't cut the saving short" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var d: RomDir = try .init();
    defer d.deinit();
    var in: Instances = try .init();
    defer in.deinit();
    const persist = try std.Io.Dir.path.join(testing.allocator, &.{ d.root, "p" });
    defer testing.allocator.free(persist);
    var child = try in.spawn(&.{ "run", "--headless", "--rom", d.rom, "--persist", persist, "--frames", "5", "--option", testcore.serialize_key ++ "=sigterm" });
    defer child.kill(testing.io);
    try testing.expectEqual(std.process.Child.Term{ .signal = .TERM }, try child.wait(testing.io));
    const sram = try d.sram();
    defer testing.allocator.free(sram);
    try testing.expectEqual(5, testcore.sramFrames(sram));
    try d.tmp.dir.access(testing.io, "p/states/other/game/resume.state", .{});
    try in.expectNoFiles();
}
