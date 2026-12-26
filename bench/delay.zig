const std = @import("std");
const builtin = @import("builtin");
const temui = @import("temui");
const bench_options = @import("bench_options");
const testcore = @import("testcore_spec");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const c = std.c;
const ms = std.time.ns_per_ms;

const press_a = "\x1b[108u";
const release_a = "\x1b[108;1:3u";
const frame_ns = std.time.ns_per_s / testcore.fps;
const settle_ns = 3 * frame_ns;
const start_timeout_ns = 30 * std.time.ns_per_s;
const press_timeout_ns = 5 * std.time.ns_per_s;
const retry_ns = 500 * ms;
const warmup = 10;

pub const Through = enum { play, attach };

pub const Options = struct {
    through: Through = .play,
    temui: ?[:0]const u8 = null,
    rounds: u32 = 5,
    presses: u32 = 100,
};

pub const Result = struct {
    type: []const u8 = "delay",
    optimize: []const u8 = bench_options.optimize,
    through: Through,
    audio: bool,
    device_opened: bool,
    rounds: u32,
    presses: usize,
    min_ms: f64,
    median_ms: f64,
    p95_ms: f64,
    max_ms: f64,
    round_median_min_ms: f64,
    round_median_max_ms: f64,
};

const flash_text = std.fmt.comptimePrint("\x1b[38;2;{d};{d};{d}m", .{ testcore.flash_rgb[0], testcore.flash_rgb[1], testcore.flash_rgb[2] });

const Scanner = struct {
    matched: usize = 0,

    fn feed(s: *Scanner, bytes: []const u8) bool {
        var found = false;
        for (bytes) |b| {
            if (b != flash_text[s.matched]) s.matched = 0;
            if (b == flash_text[s.matched]) s.matched += 1;
            if (s.matched == flash_text.len) {
                s.matched = 0;
                found = true;
            }
        }
        return found;
    }
};

pub fn run(gpa: Allocator, io: Io, o: Options, out: *Io.Writer, jw: ?*Io.Writer) !void {
    if (builtin.os.tag == .windows) return error.Unsupported;
    const exe = try Io.Dir.cwd().realPathFileAlloc(io, o.temui orelse bench_options.temui_exe, gpa);
    defer gpa.free(exe);
    const root = try gpa.print("{s}/temui-bench-{d}", .{ temui.term.kitty_objects.defaultTmpDir(), temui.log.pid() });
    defer gpa.free(root);
    try Io.Dir.cwd().createDirPath(io, root);
    defer Io.Dir.cwd().deleteTree(io, root) catch |err| std.log.warn("cannot remove {s}: {t}", .{ root, err });

    try out.print("temui-bench delay ({s}): key press to drawn frame through '{t}', test core at {d} fps, ascii on a pty, {d} rounds of {d} presses\n\n", .{
        bench_options.optimize, o.through, testcore.fps, o.rounds, o.presses,
    });
    try out.print("{s:<10} {s:>8} {s:>8} {s:>8} {s:>8}   {s}\n", .{ "ms", "min", "median", "p95", "max", "medians of the rounds" });
    try out.flush();

    const total = @as(usize, o.rounds) * o.presses;
    var samples: [2][]i96 = undefined;
    samples[0] = try gpa.alloc(i96, 2 * total);
    defer gpa.free(samples[0].ptr[0 .. 2 * total]);
    samples[1] = samples[0][total..];
    samples[0] = samples[0][0..total];
    const medians = try gpa.alloc([2]f64, o.rounds);
    defer gpa.free(medians);
    var opened = [2]bool{ true, true };

    for (0..o.rounds) |round| {
        for (0..2) |k| {
            const audio = (round + k) % 2 == 1;
            const i = @intFromBool(audio);
            const mine = samples[i][round * o.presses ..][0..o.presses];
            opened[i] = try measure(gpa, io, .{ .exe = exe, .root = root, .audio = audio, .through = o.through }, mine) and opened[i];
            const sorted = try gpa.dupe(i96, mine);
            defer gpa.free(sorted);
            std.mem.sortUnstable(i96, sorted, {}, std.sort.asc(i96));
            medians[round][i] = toMs(percentile(sorted, 50));
        }
    }

    for (samples, 0..) |s, i| {
        std.mem.sortUnstable(i96, s, {}, std.sort.asc(i96));
        var low = medians[0][i];
        var high = medians[0][i];
        for (medians) |m| {
            low = @min(low, m[i]);
            high = @max(high, m[i]);
        }
        const res: Result = .{
            .through = o.through,
            .audio = i == 1,
            .device_opened = i == 1 and opened[1],
            .rounds = o.rounds,
            .presses = s.len,
            .min_ms = toMs(s[0]),
            .median_ms = toMs(percentile(s, 50)),
            .p95_ms = toMs(percentile(s, 95)),
            .max_ms = toMs(s[s.len - 1]),
            .round_median_min_ms = low,
            .round_median_max_ms = high,
        };
        std.log.info("delay: {f}", .{std.json.fmt(res, .{})});
        try out.print("{s:<10} {d:>8.2} {d:>8.2} {d:>8.2} {d:>8.2}   {d:.2} to {d:.2}{s}\n", .{
            if (res.audio) "audio" else "no audio",                              res.min_ms, res.median_ms, res.p95_ms, res.max_ms, low, high,
            if (res.audio and !res.device_opened) "  (no audio device)" else "",
        });
        if (jw) |w| {
            try std.json.Stringify.value(res, .{}, w);
            try w.writeByte('\n');
            try w.flush();
        }
    }
}

const Target = struct { exe: [:0]const u8, root: []const u8, audio: bool, through: Through };

fn measure(gpa: Allocator, io: Io, t: Target, out: []i96) !bool {
    const log_path = try gpa.printSentinel("{s}/temui.log", .{t.root}, 0);
    defer gpa.free(log_path);
    Io.Dir.cwd().deleteFile(io, log_path) catch |err| if (err != error.FileNotFound) return err;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const session: ?Session = if (t.through == .attach) try .start(arena_state.allocator(), io, t) else null;
    defer if (session) |s| s.end();
    var pty: Pty = try .start(gpa, io, t, if (session) |s| s.id else null, log_path);
    measurePresses(&pty, out) catch |err| {
        pty.end();
        logRun(gpa, io, log_path);
        return err;
    };
    pty.end();
    const text = try Io.Dir.cwd().readFileAlloc(io, log_path, gpa, .limited(16 << 20));
    defer gpa.free(text);
    return std.mem.find(u8, text, "info(audio): opened ") != null;
}

const Session = struct {
    arena: Allocator,
    io: Io,
    t: Target,
    environ: *const std.process.Environ.Map,
    id: [:0]const u8,

    fn start(arena: Allocator, io: Io, t: Target) !Session {
        const environ = try arena.create(std.process.Environ.Map);
        environ.* = .init(arena);
        try environ.put("TEMUI_RUNTIME_DIR", try arena.print("{s}/r", .{t.root}));
        var s: Session = .{ .arena = arena, .io = io, .t = t, .environ = environ, .id = "" };
        const log_path = try arena.print("{s}/session.log", .{t.root});
        const out = try s.temui(&.{
            "run",    "--headless",               "--detach",                  "--playable",                 "--no-config",
            "--rom",  bench_options.testcore_rom, "--core",                    bench_options.test_core_path, "--log-file",
            log_path, "--option",                 testcore.flash_key ++ "=on", "--option",                   testcore.tone_key ++ "=off",
        });
        s.id = try arena.dupeSentinel(u8, std.mem.trim(u8, out, "\n"), 0);
        return s;
    }

    fn end(s: *const Session) void {
        _ = s.temui(&.{ "ctl", s.id, "kill", "--force" }) catch |err| std.log.warn("cannot end session {s}: {t}", .{ s.id, err });
    }

    fn temui(s: *const Session, args: []const []const u8) ![]const u8 {
        const r = try std.process.run(s.arena, s.io, .{
            .argv = try std.mem.concat(s.arena, []const u8, &.{ &.{s.t.exe}, args }),
            .environ_map = s.environ,
        });
        if (r.term == .exited and r.term.exited == 0) return r.stdout;
        std.log.err("temui {s} failed: {s}", .{ args[0], r.stderr });
        return error.TemuiFailed;
    }
};

fn logRun(gpa: Allocator, io: Io, log_path: []const u8) void {
    const text = Io.Dir.cwd().readFileAlloc(io, log_path, gpa, .limited(16 << 20)) catch |err| {
        std.log.err("the run failed, and its log can't be read: {t}", .{err});
        return;
    };
    defer gpa.free(text);
    std.log.err("the run failed; its log:\n{s}", .{text});
}

fn measurePresses(pty: *Pty, out: []i96) !void {
    const give_up = pty.now() + start_timeout_ns;
    while (true) {
        pty.scanner = .{};
        try pty.write(press_a);
        const seen = try pty.drawnBefore(pty.now() + retry_ns);
        try pty.write(release_a);
        try pty.pause(settle_ns);
        if (seen != null) break;
        if (pty.now() > give_up) return error.NeverDrawn;
    }
    for (0..warmup + out.len) |i| {
        try pty.pause(settle_ns + phase(i));
        pty.scanner = .{};
        const t0 = pty.now();
        try pty.write(press_a);
        const drawn = try pty.drawnBefore(t0 + press_timeout_ns) orelse return error.PressNotDrawn;
        try pty.write(release_a);
        if (i >= warmup) out[i - warmup] = drawn - t0;
    }
}

fn phase(i: usize) i96 {
    const golden = 0.6180339887498949;
    return @intFromFloat(@mod(@as(f64, @floatFromInt(i)) * golden, 1) * frame_ns);
}

const libc = struct {
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;
};

const tiocswinsz = if (builtin.os.tag.isDarwin()) @as(c_int, @bitCast(@as(u32, 0x80087467))) else c.T.IOCSWINSZ;

const Pty = struct {
    io: Io,
    master: c_int,
    pid: c.pid_t,
    scanner: Scanner = .{},

    fn start(gpa: Allocator, io: Io, t: Target, session: ?[:0]const u8, log_path: [:0]const u8) !Pty {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const core = try Io.Dir.cwd().realPathFileAlloc(io, bench_options.test_core_path, arena);
        const rom = try Io.Dir.cwd().realPathFileAlloc(io, bench_options.testcore_rom, arena);
        const what: []const [:0]const u8 = if (session) |id| &.{ "attach", id } else &.{
            "play", rom, "--core", core, "--option", testcore.flash_key ++ "=on", "--option", testcore.tone_key ++ "=off",
        };
        const args = try std.mem.concat(arena, [:0]const u8, &.{
            &.{t.exe}, what, &.{ "--renderer", "ascii", "--keyboard", "kitty", "--no-config", "--log-file", log_path },
        });
        const argv = try arena.allocSentinel(?[*:0]const u8, args.len + @intFromBool(!t.audio), null);
        for (args, argv[0..args.len]) |a, *p| p.* = a.ptr;
        if (!t.audio) argv[args.len] = "--no-audio";
        const envp = [_:null]?[*:0]const u8{
            "TERM=xterm-256color",
            "COLORTERM=truecolor",
            (try arena.printSentinel("TEMUI_RUNTIME_DIR={s}/r", .{t.root}, 0)).ptr,
        };

        const master = libc.posix_openpt(@bitCast(@as(u32, @bitCast(c.O{ .ACCMODE = .RDWR, .NOCTTY = true }))));
        if (master < 0) return error.OpenPtFailed;
        errdefer _ = c.close(master);
        if (libc.grantpt(master) != 0 or libc.unlockpt(master) != 0) return error.PtyFailed;
        const slave = try arena.dupeSentinel(u8, std.mem.span(libc.ptsname(master) orelse return error.PtyFailed), 0);

        const pid = c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            _ = c.close(master);
            _ = c.setsid();
            const fd = c.open(slave, .{ .ACCMODE = .RDWR });
            if (fd < 0) c._exit(120);
            const ws: c.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
            _ = c.ioctl(fd, tiocswinsz, @intFromPtr(&ws));
            if (c.dup2(fd, 0) < 0 or c.dup2(fd, 1) < 0 or c.dup2(fd, 2) < 0) c._exit(121);
            if (fd > 2) _ = c.close(fd);
            _ = c.execve(t.exe, argv.ptr, &envp);
            c._exit(122);
        }
        return .{ .io = io, .master = master, .pid = pid };
    }

    fn end(p: *Pty) void {
        _ = c.kill(p.pid, .TERM);
        const give_up = p.now() + press_timeout_ns;
        var status: c_int = 0;
        while (c.waitpid(p.pid, &status, c.W.NOHANG) == 0) {
            if (p.now() > give_up) {
                std.log.warn("temui didn't end on SIGTERM; killing it", .{});
                _ = c.kill(p.pid, .KILL);
                _ = c.waitpid(p.pid, &status, 0);
                break;
            }
            _ = p.read(10) catch {
                p.io.sleep(.fromMilliseconds(10), .awake) catch {};
            };
        }
        _ = c.close(p.master);
    }

    fn now(p: *const Pty) i96 {
        return Io.Clock.awake.now(p.io).nanoseconds;
    }

    fn write(p: *Pty, bytes: []const u8) !void {
        if (c.write(p.master, bytes.ptr, bytes.len) != @as(isize, @intCast(bytes.len))) return error.WriteFailed;
    }

    fn read(p: *Pty, timeout_ms: c_int) !bool {
        var fds = [1]c.pollfd{.{ .fd = p.master, .events = c.POLL.IN, .revents = 0 }};
        if (c.poll(&fds, 1, timeout_ms) <= 0) return false;
        var buf: [16384]u8 = undefined;
        const n = c.read(p.master, &buf, buf.len);
        if (n <= 0) return error.Ended;
        return p.scanner.feed(buf[0..@intCast(n)]);
    }

    fn msUntil(p: *const Pty, deadline: i96) c_int {
        return @intCast(@max(0, @divFloor(deadline - p.now() + ms - 1, ms)));
    }

    fn drawnBefore(p: *Pty, deadline: i96) !?i96 {
        while (p.now() < deadline) {
            if (try p.read(p.msUntil(deadline))) return p.now();
        }
        return null;
    }

    fn pause(p: *Pty, ns: i96) !void {
        const until = p.now() + ns;
        while (p.now() < until) {
            const left = until - p.now();
            if (left > ms) {
                _ = try p.read(@intCast(@divFloor(left, ms)));
            } else if (left > 0) try p.io.sleep(.fromNanoseconds(left), .awake);
        }
    }
};

fn percentile(sorted: []const i96, pct: usize) i96 {
    return sorted[(sorted.len * pct + 99) / 100 - 1];
}

fn toMs(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / ms;
}

const testing = std.testing;

test "scanner: the flash color, also split between reads or after a false start" {
    var s: Scanner = .{};
    try testing.expect(!s.feed("\x1b[0m\x1b[4;2H\x1b[38;2;255;255;255m@"));
    try testing.expect(s.feed("\x1b[4;2H" ++ flash_text ++ "+++"));
    try testing.expect(!s.feed("+++\x1b[0m"));
    for (1..flash_text.len) |cut| {
        try testing.expect(!s.feed(flash_text[0..cut]));
        try testing.expect(s.feed(flash_text[cut..]));
    }
    try testing.expect(s.feed("\x1b[38;2;254;1;\x1b" ++ flash_text));
}

test "scanner: a frame that already has the color counts only until it is reset" {
    var s: Scanner = .{};
    try testing.expect(s.feed(flash_text ++ "+++" ++ flash_text[0..5]));
    s = .{};
    try testing.expect(!s.feed(flash_text[5..]));
    try testing.expect(s.feed(flash_text));
}

test "phases spread evenly over a frame, however many there are" {
    for ([_]usize{ 10, 40, 100 }) |n| {
        var quarters: [4]usize = @splat(0);
        for (0..n) |i| quarters[@intCast(@divFloor(phase(i) * 4, frame_ns))] += 1;
        for (quarters) |q| {
            try testing.expect(q + 2 >= n / 4);
            try testing.expect(q <= n / 4 + 2);
        }
    }
}

test "percentile uses the nearest rank" {
    const v = [_]i96{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
    try testing.expectEqual(5, percentile(&v, 50));
    try testing.expectEqual(10, percentile(&v, 95));
    try testing.expectEqual(7, percentile(&.{7}, 50));
}
