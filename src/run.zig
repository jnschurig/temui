//! `temui run --headless`: load a core, run N frames as fast as possible,
//! optionally dump frames as PPM, print one summary line.

const std = @import("std");
const cli = @import("cli.zig");
const host = @import("libretro/host.zig");
const ppm = @import("ppm.zig");
const States = @import("saves/States.zig");

const log = std.log.scoped(.run);

pub const Error = host.LoadError || std.Io.Writer.Error || error{ DumpFailed, StateLoadFailed, OutOfMemory };

/// Runs `opts`. On error, `diag` holds a one-line reason for the user.
/// stdout gets only the summary line (`WriteFailed` if it can't be
/// written); warnings go to `stderr`, best effort, and the log.
pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    opts: *const cli.Run,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    diag: *host.Diagnostic,
) Error!void {
    const rom_dir = std.fs.path.dirname(opts.rom) orelse ".";
    try host.load(gpa, io, .{
        .core_path = opts.core,
        .rom_path = opts.rom,
        .system_dir = opts.system_dir orelse rom_dir,
        .save_dir = opts.save_dir orelse rom_dir,
        .options = opts.options(),
    }, diag);
    defer host.unload();

    // The stderr warnings are best effort: each is in the log too.
    for (host.optionWarnings()) |w| {
        log.warn("{s}", .{w});
        stderr.print("temui: warning: {s}\n", .{w}) catch {};
    }
    if (opts.state_file) |p| try loadState(gpa, io, p, stderr, diag);
    stderr.flush() catch {};

    var dump_dir: ?std.Io.Dir = if (opts.dump_ppm) |path|
        std.Io.Dir.cwd().createDirPathOpen(io, path, .{}) catch |err| {
            diag.set("cannot create {s}: {t}", .{ path, err });
            return error.DumpFailed;
        }
    else
        null;
    defer if (dump_dir) |*d| d.close(io);

    var i: u64 = 1;
    while (i <= opts.frames) : (i += 1) {
        try host.runFrame();
        // Headless: the audio is drained, not played, so memory stays flat.
        _ = host.drainAudio();
        if (dump_dir) |d| {
            if (i % opts.dump_every == 0 or i == opts.frames) try dumpFrame(io, d, opts.dump_ppm.?, i, diag);
        }
    }

    const info = host.systemInfo();
    const f = host.frame();
    log.info("ran {d} frames", .{opts.frames});
    try stdout.print("{s} {s}: {d} frames, {d}x{d}, {s}\n", .{
        info.name, info.version, opts.frames, f.width, f.height, host.pixelFormat().name(),
    });
}

/// `--state`: loads the state file `p` (absolute) before frame 1. Nothing
/// is written, the state included.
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
    const name = std.fmt.bufPrint(&name_buf, "frame-{d:0>6}.ppm", .{i}) catch unreachable;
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

/// A temp dir under the working directory, addressable by path.
const TmpPath = struct {
    tmp: std.testing.TmpDir,
    buf: [128]u8 = undefined,
    path: []const u8 = "",

    fn init() TmpPath {
        return .{ .tmp = std.testing.tmpDir(.{}) };
    }

    fn join(t: *TmpPath, sub: []const u8) []const u8 {
        t.path = std.fmt.bufPrint(&t.buf, ".zig-cache/tmp/{s}/{s}", .{ t.tmp.sub_path, sub }) catch unreachable;
        return t.path;
    }
};

fn testRun(frames: u64) cli.Run {
    const o = @import("test_options");
    return .{ .core = o.test_core_path, .rom = o.testcore_rom, .frames = frames };
}

test "run dumps every K-th frame and the last, and prints a summary" {
    var t: TmpPath = .init();
    defer t.tmp.cleanup();
    const out_dir = t.join("dumps/nested");

    var opts = testRun(5);
    opts.dump_ppm = out_dir;
    opts.dump_every = 2;

    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var diag: host.Diagnostic = .{};
    try run(testing.allocator, testing.io, &opts, &out, &err, &diag);
    try testing.expect(!host.isLoaded());
    try testing.expectEqualStrings("temui test core 1: 5 frames, 256x224, XRGB8888\n", out.buffered());
    try testing.expectEqualStrings("", err.buffered());

    var dir = try t.tmp.dir.openDir(testing.io, "dumps/nested", .{ .iterate = true });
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
    const header = ppm.header(256, 224);
    try testing.expectEqual(header.len + 256 * 224 * 3, data.len);
    try testing.expectEqualStrings(header, data[0..header.len]);
}

test "run reports option warnings on stderr and fails cleanly on a bad core" {
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var diag: host.Diagnostic = .{};

    const prev_level = testing.log_level;
    testing.log_level = .err; // the option warning is expected
    defer testing.log_level = prev_level;
    var opts = testRun(1);
    opts.option_buf[0] = .{ .key = "temui_test_nope", .value = "1" };
    opts.option_len = 1;
    try run(testing.allocator, testing.io, &opts, &out, &err, &diag);
    try testing.expectEqualStrings(
        "temui: warning: option \"temui_test_nope\" is not declared by the core; ignored\n",
        err.buffered(),
    );

    var bad = testRun(1);
    bad.core = bad.rom;
    try testing.expectError(error.CoreOpenFailed, run(testing.allocator, testing.io, &bad, &out, &err, &diag));
    try testing.expect(std.mem.startsWith(u8, diag.message(), "cannot load core "));
    try testing.expect(!host.isLoaded());
}

test "frame 60 matches the committed golden for each pixel format" {
    inline for (.{ "xrgb8888", "rgb565", "0rgb1555" }) |format| {
        const golden_path = @field(@import("test_options"), "golden_" ++ format);
        var t: TmpPath = .init();
        defer t.tmp.cleanup();
        var opts = testRun(60);
        opts.dump_ppm = t.join("out");
        opts.dump_every = 60;
        opts.option_buf[0] = .{ .key = "temui_test_pixel_format", .value = format };
        opts.option_len = 1;

        var out_buf: [256]u8 = undefined;
        var out: std.Io.Writer = .fixed(&out_buf);
        var err_buf: [256]u8 = undefined;
        var err: std.Io.Writer = .fixed(&err_buf);
        var diag: host.Diagnostic = .{};
        try run(testing.allocator, testing.io, &opts, &out, &err, &diag);

        const got = try t.tmp.dir.readFileAlloc(testing.io, "out/frame-000060.ppm", testing.allocator, .limited(1 << 20));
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
    const o = @import("test_options");
    const rom_dir = std.fs.path.dirname(o.testcore_rom) orelse ".";
    var diag: host.Diagnostic = .{};
    try host.load(testing.allocator, testing.io, .{ .core_path = o.test_core_path, .rom_path = o.testcore_rom, .system_dir = rom_dir, .save_dir = rom_dir }, &diag);
    defer host.unload();
    for (0..frames) |_| try host.runFrame();
    const payload = try testing.allocator.alloc(u8, host.serializeSize());
    defer testing.allocator.free(payload);
    try host.serialize(payload);
    const si = host.systemInfo();
    const bytes = try @import("saves/state_file.zig").encodeAlloc(testing.allocator, .{
        .time = 1,
        .rom_hash = (try States.romHash(testing.io)) +% hash_delta,
        .payload_len = payload.len,
        .core_name = si.name,
        .core_version = si.version,
    }, payload);
    defer testing.allocator.free(bytes);
    try dir.writeFile(testing.io, .{ .sub_path = sub, .data = bytes });
}

/// Runs `opts`, dumping only the last frame into `t`'s `sub`; returns it.
fn lastFrame(t: *TmpPath, opts: *cli.Run, sub: []const u8) ![]u8 {
    opts.dump_ppm = t.join(sub);
    opts.dump_every = opts.frames;
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var diag: host.Diagnostic = .{};
    try run(testing.allocator, testing.io, opts, &out, &err, &diag);
    var pb: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&pb, "{s}/frame-{d:0>6}.ppm", .{ sub, opts.frames });
    return t.tmp.dir.readFileAlloc(testing.io, name, testing.allocator, .limited(1 << 20));
}

test "run --state starts from the state: its frames follow the saved one" {
    var t: TmpPath = .init();
    defer t.tmp.cleanup();
    try writeTestState(t.tmp.dir, "at10.state", 10, 0);
    const file = try t.tmp.dir.realPathFileAlloc(testing.io, "at10.state", testing.allocator);
    defer testing.allocator.free(file);

    var with = testRun(5);
    with.state_file = file;
    const got = try lastFrame(&t, &with, "with");
    defer testing.allocator.free(got);
    var straight = testRun(15);
    const want = try lastFrame(&t, &straight, "straight");
    defer testing.allocator.free(want);
    try testing.expectEqualSlices(u8, want, got);
    // Not where a fresh run of 5 frames ends.
    var fresh = testRun(5);
    const other = try lastFrame(&t, &fresh, "fresh");
    defer testing.allocator.free(other);
    try testing.expect(!std.mem.eql(u8, want, other));
    // Nothing was written beside the state.
    var dir = try t.tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    var files: usize = 0;
    while (try it.next(testing.io)) |e| {
        if (e.kind == .file) files += 1;
    }
    try testing.expectEqual(1, files);
}

test "run --state: a missing or refused state fails with the reason" {
    const prev = testing.log_level;
    testing.log_level = .err; // refusals are logged as warnings
    defer testing.log_level = prev;
    var t: TmpPath = .init();
    defer t.tmp.cleanup();
    try writeTestState(t.tmp.dir, "other.state", 3, 1);
    const dir = try t.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    for ([_]struct { []const u8, []const u8 }{
        .{ "other.state", "other.state: from a different ROM" },
        .{ "gone.state", "gone.state: there is no such file" },
    }) |c| {
        const file = try std.fs.path.join(testing.allocator, &.{ dir, c[0] });
        defer testing.allocator.free(file);
        var opts = testRun(1);
        opts.state_file = file;
        var diag: host.Diagnostic = .{};
        try testing.expectError(error.StateLoadFailed, run(testing.allocator, testing.io, &opts, &out, &err, &diag));
        try testing.expectStringStartsWith(diag.message(), "cannot load the state ");
        try testing.expectStringEndsWith(diag.message(), c[1]);
        try testing.expect(!host.isLoaded());
    }
}
