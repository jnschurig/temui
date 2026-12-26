const std = @import("std");
const builtin = @import("builtin");
const temui = @import("temui");
const bench_options = @import("bench_options");
const procstat = @import("procstat.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Child = std.process.Child;
const client = temui.control.client;
const registry = temui.control.registry;
const rundir = temui.control.rundir;
const proto = temui.control.proto;

const ns_per_s = std.time.ns_per_s;
const timeout: Io.Duration = .fromSeconds(30);

pub const Options = struct {
    frames: u64 = 20_000,
    rounds: u32 = 5,
    duration_s: f64 = 3,
};

const Case = enum {
    no_server,
    no_server_again,
    server,
    viewer_60,
    viewer_240,
    watcher,

    fn fps(c: Case) ?f64 {
        return switch (c) {
            .viewer_60 => 60,
            .viewer_240 => 240,
            else => null,
        };
    }

    fn served(c: Case) bool {
        return c != .no_server and c != .no_server_again;
    }

    fn label(c: Case) []const u8 {
        return switch (c) {
            .no_server => "no server",
            .no_server_again => "no server, again",
            .server => "server, no clients",
            .viewer_60 => "one viewer, 60 fps",
            .viewer_240 => "one viewer, 240 fps",
            .watcher => "one watcher",
        };
    }

    fn target(c: Case) ?f64 {
        return switch (c) {
            .server => 1,
            .viewer_60 => 5,
            else => null,
        };
    }
};
const case_count = std.enums.values(Case).len;

pub const Throughput = struct {
    type: []const u8 = "control-throughput",
    optimize: []const u8 = bench_options.optimize,
    case: Case,
    frames: u64,
    rounds: u32,
    fps: f64,
    time: Cost,
    cycles: ?Cost,
    instructions: ?Cost,
    events_per_s: ?f64,
    dropped: ?u64,
};

pub const Cost = struct { median: f64, min: f64, max: f64 };

pub const SideBySide = struct {
    type: []const u8 = "control-side-by-side",
    optimize: []const u8 = bench_options.optimize,
    instances: usize,
    cpus: usize,
    total_fps: f64,
    slowest_fps: f64,
    fastest_fps: f64,
    scaling: f64,
};

pub const Idle = struct {
    type: []const u8 = "control-idle",
    optimize: []const u8 = bench_options.optimize,
    viewer: bool,
    seconds: f64,
    cpu_pct: ?f64,
};

pub const Watched = struct {
    type: []const u8 = "control-watched",
    optimize: []const u8 = bench_options.optimize,
    rounds: u32,
    seconds: f64,
    reads: usize = watch_reads.len,
    events: u64,
    dropped: u64,
    cpu_pct: ?struct { without: f64, with: f64, cost: Cost },
};

const counts = [_]usize{ 1, 2, 4, 8 };

const watch_reads = reads: {
    var out: [16]proto.WatchRead = undefined;
    for (&out, 0..) |*r, i| r.* = .{ .space = "system_ram", .addr = i * 64, .len = 2 };
    break :reads out;
};

pub fn run(gpa: Allocator, io: Io, environ: *const std.process.Environ.Map, o: Options, out: *Io.Writer, jw: ?*Io.Writer) !void {
    var b: Bench = try .init(gpa, io, environ);
    defer b.deinit();
    try throughput(&b, o, out, jw);
    try sideBySide(&b, o, out, jw);
    try idle(&b, o, out, jw);
    try watched(&b, o, out, jw);
}

fn report(out: *Io.Writer, jw: ?*Io.Writer, res: anytype) !void {
    std.log.info("control: {f}", .{std.json.fmt(res, .{})});
    try out.flush();
    const w = jw orelse return;
    try std.json.Stringify.value(res, .{}, w);
    try w.writeByte('\n');
    try w.flush();
}

fn throughput(b: *Bench, o: Options, out: *Io.Writer, jw: ?*Io.Writer) !void {
    const gpa = b.gpa;
    const samples = try gpa.alloc([case_count]Sample, o.rounds);
    defer gpa.free(samples);
    try out.print("temui-bench control ({s}): test core, {d} frames per run, {d} rounds\n\n", .{ bench_options.optimize, o.frames, o.rounds });
    try out.flush();

    for (samples, 0..) |*round, i| {
        const start_plain = try b.timed(.no_server, 1);
        const start_served = try b.timed(.server, 1);
        for (0..case_count) |k| {
            const c: Case = @fromBackingInt(@intCast((i + k) % case_count));
            const t = try b.timed(c, o.frames);
            const start = if (c.served()) start_served else start_plain;
            const s = seconds(@max(t.wall_ns - start.wall_ns, 1));
            round[@backingInt(c)] = .{
                .s = s,
                .events_per_s = toF(t.events.seen) / s,
                .dropped = t.events.dropped,
                .cycles = toF(t.usage.cycles -| start.usage.cycles),
                .instructions = toF(t.usage.instructions -| start.usage.instructions),
            };
        }
    }

    try out.writeAll("Cost per frame against no server: median (min to max) of the rounds, in %\n");
    try out.print("{s:<20} {s:>9} {s:>9}  {s:<23}{s:<23}{s:<23}{s}\n", .{ "one instance", "frames/s", "events/s", "time", "cycles", "instructions", "target" });
    const scratch = try gpa.alloc(f64, o.rounds);
    defer gpa.free(scratch);
    for (std.enums.values(Case)) |c| {
        const k = @backingInt(c);
        for (scratch, samples) |*x, round| x.* = toF(o.frames) / round[k].s;
        const fps = median(scratch);
        for (scratch, samples) |*x, round| x.* = round[k].events_per_s;
        const events = median(scratch);
        const res: Throughput = .{
            .case = c,
            .frames = o.frames,
            .rounds = o.rounds,
            .fps = fps,
            .time = costOf("s", c, samples, scratch).?,
            .cycles = costOf("cycles", c, samples, scratch),
            .instructions = costOf("instructions", c, samples, scratch),
            .events_per_s = if (c.fps() != null or c == .watcher) events else null,
            .dropped = if (c == .watcher) dropped: {
                var n: u64 = 0;
                for (samples) |round| n += round[k].dropped;
                break :dropped n;
            } else null,
        };
        try out.print("{s:<20} {d:>9.0} ", .{ c.label(), res.fps });
        if (res.events_per_s) |e| try out.print("{d:>9.1}  ", .{e}) else try out.print("{s:>9}  ", .{"-"});
        for ([_]?Cost{ res.time, res.cycles, res.instructions }) |cost| {
            var buf: [48]u8 = undefined;
            try out.print("{s:<23}", .{if (cost) |x|
                std.mem.print(&buf, "{d:.2} ({d:.2} to {d:.2})", .{ x.median, x.min, x.max }) catch "?"
            else
                "-"});
        }
        if (c.target()) |t| try out.print("time <= {d}: {s}", .{ t, verdict(res.time.median <= t) });
        if (res.dropped) |n| try out.print("{d} of {d} events dropped", .{ n, o.frames * o.rounds });
        try out.writeByte('\n');
        try report(out, jw, res);
    }
}

const Sample = struct { s: f64, events_per_s: f64, dropped: u64 = 0, cycles: f64, instructions: f64 };

fn costOf(comptime what: []const u8, c: Case, samples: []const [case_count]Sample, scratch: []f64) ?Cost {
    for (scratch, samples) |*x, round| {
        const base = @field(round[@backingInt(Case.no_server)], what);
        if (base == 0) return null;
        x.* = 100 * (@field(round[@backingInt(c)], what) / base - 1);
    }
    return .{ .median = median(scratch), .min = std.mem.min(f64, scratch), .max = std.mem.max(f64, scratch) };
}

fn sideBySide(b: *Bench, o: Options, out: *Io.Writer, jw: ?*Io.Writer) !void {
    const cpus = std.Thread.getCpuCount() catch 0;
    try out.print("\n{s:<20} {s:>10} {s:>10} {s:>10} {s:>8}   ({d} CPUs)\n", .{ "side by side", "total", "slowest", "fastest", "scaling", cpus });
    var single: f64 = 0;
    for (counts) |n| {
        var total: f64 = 0;
        var slowest: f64 = std.math.inf(f64);
        var fastest: f64 = 0;
        {
            var instances: [counts[counts.len - 1]]Instance = undefined;
            var started: usize = 0;
            defer for (instances[0..started]) |*i| i.end(b);
            while (started < n) : (started += 1) instances[started] = try b.start(&.{});
            try b.sleep(0.5);
            var from: [instances.len]Reading = undefined;
            for (instances[0..n], from[0..n]) |*i, *f| f.* = try i.read(b);
            try b.sleep(o.duration_s);
            for (instances[0..n], from[0..n]) |*i, f| {
                const to = try i.read(b);
                const fps = toF(to.frame - f.frame) / seconds(to.at_ns - f.at_ns);
                total += fps;
                slowest = @min(slowest, fps);
                fastest = @max(fastest, fps);
            }
        }
        if (n == 1) single = total;
        const res: SideBySide = .{
            .instances = n,
            .cpus = cpus,
            .total_fps = total,
            .slowest_fps = slowest,
            .fastest_fps = fastest,
            .scaling = total / (single * toF(n)),
        };
        try out.print("{d:<20} {d:>10.0} {d:>10.0} {d:>10.0} {d:>7.0}%\n", .{ n, total, slowest, fastest, 100 * res.scaling });
        try report(out, jw, res);
    }
}

const idle_target_pct = 0.1;

fn idle(b: *Bench, o: Options, out: *Io.Writer, jw: ?*Io.Writer) !void {
    try out.print("\n{s:<20} {s:>10}\n", .{ "paused", "CPU" });
    for ([_]bool{ false, true }) |viewer| {
        var i = try b.start(&.{"--paused"});
        defer i.end(b);
        if (viewer) try i.attach(b, 60) else i.disconnect();
        try b.sleep(0.5);
        const before = try cpuOf(i.pid);
        const t0 = b.now();
        try b.sleep(o.duration_s);
        const after = try cpuOf(i.pid);
        const wall = b.now() - t0;
        const res: Idle = .{
            .viewer = viewer,
            .seconds = seconds(wall),
            .cpu_pct = if (before) |cpu0| 100 * toF(after.? - cpu0) / toF(wall) else null,
        };
        try out.print("{s:<20} ", .{if (viewer) "one viewer, 60 fps" else "no clients"});
        if (res.cpu_pct) |p|
            try out.print("{d:>9.4}%  < {d}%: {s}\n", .{ p, idle_target_pct, verdict(p < idle_target_pct) })
        else
            try out.writeAll("not measured on this OS\n");
        try report(out, jw, res);
    }
}

const watch_target_pct = 1;

fn watched(b: *Bench, o: Options, out: *Io.Writer, jw: ?*Io.Writer) !void {
    var i = try b.start(&.{ "--speed", "1" });
    defer i.end(b);
    try b.sleep(0.5);
    const columns = try b.gpa.alloc([3]f64, o.rounds);
    defer b.gpa.free(columns);
    var events: Events = .{};
    var measured = true;
    for (columns, 0..) |*row, round| {
        for (0..2) |k| {
            const watching = (round + k) % 2 == 1;
            if (watching) try watch(b, &i.conn.?);
            const before = try cpuOf(i.pid);
            const t0 = b.now();
            if (watching) {
                try eventsFor(b, &i.conn.?, o.duration_s, &events);
            } else try b.sleep(o.duration_s);
            const after = try cpuOf(i.pid);
            const wall = b.now() - t0;
            if (watching) try unwatch(b, &i.conn.?);
            if (before == null) measured = false else row[@intFromBool(watching)] = 100 * toF(after.? - before.?) / toF(wall);
        }
        if (measured) row[2] = row[1] - row[0];
    }

    var res: Watched = .{ .rounds = o.rounds, .seconds = o.duration_s, .events = events.seen, .dropped = events.dropped, .cpu_pct = null };
    if (measured) {
        const scratch = try b.gpa.alloc(f64, o.rounds);
        defer b.gpa.free(scratch);
        var costs: [3]Cost = undefined;
        for (&costs, 0..) |*cost, k| {
            for (scratch, columns) |*x, row| x.* = row[k];
            cost.* = .{ .median = median(scratch), .min = std.mem.min(f64, scratch), .max = std.mem.max(f64, scratch) };
        }
        res.cpu_pct = .{ .without = costs[0].median, .with = costs[1].median, .cost = costs[2] };
    }
    try out.print("\n{s:<20} {s:>10}   ({d} reads per frame, {d} events, {d} dropped)\n", .{ "60 fps", "CPU", watch_reads.len, res.events, res.dropped });
    if (res.cpu_pct) |p| {
        try out.print("{s:<20} {d:>9.3}%\n{s:<20} {d:>9.3}%\n", .{ "no watcher", p.without, "one watcher", p.with });
        try out.print("{s:<20} {d:>9.3}%  ({d:.3} to {d:.3})  <= {d}%: {s}\n", .{ "difference", p.cost.median, p.cost.min, p.cost.max, watch_target_pct, verdict(p.cost.median <= watch_target_pct) });
    } else try out.writeAll("not measured on this OS\n");
    try report(out, jw, res);
}

fn cpuOf(pid: u32) !?u64 {
    if (!procstat.has_usage) return null;
    return (procstat.usage(@intCast(pid)) orelse return error.NoSuchProcess).cpu_ns;
}

const Bench = struct {
    gpa: Allocator,
    io: Io,
    environ: std.process.Environ.Map,
    root: []u8,
    log_path: []u8,
    runtime: rundir.RunDir,

    fn init(gpa: Allocator, io: Io, environ: *const std.process.Environ.Map) !Bench {
        const tmp = if (builtin.os.tag == .windows)
            environ.get("TEMP") orelse return error.NoTempDirectory
        else
            temui.term.kitty_objects.defaultTmpDir();
        const name = try gpa.print("temui-bench-{d}", .{temui.log.pid()});
        defer gpa.free(name);
        const root = try Io.Dir.path.join(gpa, &.{ tmp, name });
        errdefer gpa.free(root);
        try Io.Dir.cwd().createDirPath(io, root);
        errdefer Io.Dir.cwd().deleteTree(io, root) catch {};
        const log_path = try Io.Dir.path.join(gpa, &.{ root, "temui.log" });
        errdefer gpa.free(log_path);

        const runtime_path = try Io.Dir.path.join(gpa, &.{ root, "r" });
        defer gpa.free(runtime_path);
        var env: std.process.Environ.Map = .init(gpa);
        errdefer env.deinit();
        try env.put("TEMUI_RUNTIME_DIR", runtime_path);
        if (environ.get("SystemRoot")) |r| try env.put("SystemRoot", r);

        const runtime = switch (try rundir.open(gpa, io, .{ .temui_runtime_dir = runtime_path })) {
            .ok => |r| r,
            .err => |f| {
                defer f.deinit(gpa);
                std.log.err("{f}", .{f});
                return error.NoRuntimeDirectory;
            },
        };
        return .{ .gpa = gpa, .io = io, .environ = env, .root = root, .log_path = log_path, .runtime = runtime };
    }

    fn deinit(b: *Bench) void {
        b.runtime.deinit(b.gpa, b.io);
        Io.Dir.cwd().deleteTree(b.io, b.root) catch |err| std.log.warn("cannot remove {s}: {t}", .{ b.root, err });
        b.environ.deinit();
        b.gpa.free(b.log_path);
        b.gpa.free(b.root);
    }

    fn now(b: *const Bench) i96 {
        return Io.Clock.awake.now(b.io).nanoseconds;
    }

    fn sleep(b: *const Bench, s: f64) !void {
        try b.io.sleep(.fromNanoseconds(@intFromFloat(s * ns_per_s)), .awake);
    }

    fn spawn(b: *Bench, args: []const []const u8) !Child {
        const argv = try std.mem.concat(b.gpa, []const u8, &.{
            &.{
                bench_options.temui_exe,      "run",      "--headless",               "--core",
                bench_options.test_core_path, "--rom",    bench_options.testcore_rom, "--no-config",
                "--log-file",                 b.log_path,
            },
            args,
        });
        defer b.gpa.free(argv);
        return std.process.spawn(b.io, .{
            .argv = argv,
            .environ_map = &b.environ,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
    }

    const Timed = struct { wall_ns: i96, events: Events, usage: procstat.Usage };

    fn timed(b: *Bench, c: Case, frames: u64) !Timed {
        var buf: [32]u8 = undefined;
        const n = std.mem.print(&buf, "{d}", .{frames}) catch unreachable;
        const t0 = b.now();
        var child = try b.spawn(if (c.served()) &.{ "--frames", n } else &.{ "--frames", n, "--no-server" });
        errdefer child.kill(b.io);
        var events: Events = .{};
        if (c.fps() != null or c == .watcher) {
            var conn = try b.connect();
            defer conn.close();
            if (c.fps()) |fps| try attachTo(b, &conn, fps) else try watch(b, &conn);
            try eventsFor(b, &conn, null, &events);
        }
        const none: procstat.Usage = .{ .cpu_ns = 0, .instructions = 0, .cycles = 0 };
        const usage = if (procstat.has_usage) procstat.usageAtExit(child.id.?) orelse return error.NoSuchProcess else none;
        const term = try child.wait(b.io);
        const wall = b.now() - t0;
        if (term != .exited or term.exited != 0) return b.failed();
        return .{ .wall_ns = wall, .events = events, .usage = usage };
    }

    fn start(b: *Bench, args: []const []const u8) !Instance {
        var known = try b.list();
        defer known.deinit();
        var child = try b.spawn(args);
        errdefer child.kill(b.io);
        const until = b.now() + timeout.nanoseconds;
        while (true) {
            var l = try b.list();
            defer l.deinit();
            for (l.entries) |*e| {
                for (known.entries) |k| {
                    if (std.mem.eql(u8, &k.id, &e.id)) break;
                } else return .{ .child = child, .pid = e.meta.pid, .conn = try .open(b.gpa, &e.meta, timeout) };
            }
            if (b.now() > until) return b.failed();
            try b.sleep(0.001);
        }
    }

    fn connect(b: *Bench) !client.Conn {
        const until = b.now() + timeout.nanoseconds;
        while (true) {
            var l = try b.list();
            defer l.deinit();
            if (l.entries.len > 0) return .open(b.gpa, &l.entries[0].meta, timeout);
            if (b.now() > until) return b.failed();
            try b.sleep(0.001);
        }
    }

    fn list(b: *Bench) !registry.List {
        return registry.list(b.gpa, b.io, b.runtime.dir);
    }

    fn failed(b: *Bench) error{RunFailed} {
        if (Io.Dir.cwd().readFileAlloc(b.io, b.log_path, b.gpa, .limited(1 << 20))) |text| {
            defer b.gpa.free(text);
            std.log.err("a run failed; the runs' log:\n{s}", .{text});
        } else |err| std.log.err("a run failed, and its log can't be read: {t}", .{err});
        return error.RunFailed;
    }
};

const Reading = struct { frame: u64, at_ns: i96 };

const Instance = struct {
    child: Child,
    pid: u32,
    conn: ?client.Conn,

    fn read(i: *Instance, b: *Bench) !Reading {
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        return switch (try i.conn.?.call(.info, arena.allocator(), .{})) {
            .ok => |info| .{ .frame = info.frame, .at_ns = b.now() },
            .failed => error.Refused,
        };
    }

    fn attach(i: *Instance, b: *Bench, fps: f64) !void {
        return attachTo(b, &i.conn.?, fps);
    }

    fn disconnect(i: *Instance) void {
        if (i.conn) |*c| c.close();
        i.conn = null;
    }

    fn end(i: *Instance, b: *Bench) void {
        i.disconnect();
        i.child.kill(b.io);
    }
};

fn attachTo(b: *Bench, conn: *client.Conn, fps: f64) !void {
    var arena: std.heap.ArenaAllocator = .init(b.gpa);
    defer arena.deinit();
    switch (try conn.call(.attach, arena.allocator(), .{ .fps = fps })) {
        .ok => {},
        .failed => return error.Refused,
    }
}

fn watch(b: *Bench, conn: *client.Conn) !void {
    var arena: std.heap.ArenaAllocator = .init(b.gpa);
    defer arena.deinit();
    if (try conn.call(.watch_ram, arena.allocator(), .{ .reads = &watch_reads }) == .failed) return error.Refused;
}

fn unwatch(b: *Bench, conn: *client.Conn) !void {
    var arena: std.heap.ArenaAllocator = .init(b.gpa);
    defer arena.deinit();
    if (try conn.call(.unwatch_ram, arena.allocator(), .{}) == .failed) return error.Refused;
}

const Events = struct { seen: u64 = 0, dropped: u64 = 0 };

fn eventsFor(b: *Bench, conn: *client.Conn, s: ?f64, events: *Events) !void {
    var arena: std.heap.ArenaAllocator = .init(b.gpa);
    defer arena.deinit();
    const t0 = b.now();
    while (try conn.line()) |line| {
        _ = arena.reset(.retain_capacity);
        switch (try proto.parseMessage(arena.allocator(), line)) {
            .event => |e| switch (e) {
                .frame => events.seen += 1,
                .ram => |ram| {
                    events.seen += 1;
                    events.dropped += ram.skipped;
                },
                .status, .audio, .exit => {},
            },
            else => {},
        }
        if (s) |limit| if (seconds(b.now() - t0) >= limit) return;
    }
    if (s != null) return error.Disconnected;
}

fn median(v: []f64) f64 {
    std.mem.sortUnstable(f64, v, {}, std.sort.asc(f64));
    const mid = v.len / 2;
    return if (v.len % 2 == 1) v[mid] else (v[mid - 1] + v[mid]) / 2;
}

fn verdict(ok: bool) []const u8 {
    return if (ok) "ok" else "MISS";
}

fn seconds(ns: i96) f64 {
    return toF(ns) / ns_per_s;
}

fn toF(v: anytype) f64 {
    return @floatFromInt(v);
}

const testing = std.testing;

test "median of odd and even counts" {
    var odd = [_]f64{ 3, 1, 2 };
    try testing.expectEqual(2, median(&odd));
    var even = [_]f64{ 4, 1, 3, 2 };
    try testing.expectEqual(2.5, median(&even));
}

test "a cost needs something to compare with" {
    var round: [case_count]Sample = @splat(.{ .s = 2, .events_per_s = 0, .cycles = 0, .instructions = 0 });
    round[@backingInt(Case.server)].s = 3;
    var scratch: [1]f64 = undefined;
    try testing.expectEqual(Cost{ .median = 50, .min = 50, .max = 50 }, costOf("s", .server, &.{round}, &scratch).?);
    try testing.expectEqual(null, costOf("cycles", .server, &.{round}, &scratch));
}

test "a cost has the median and the extremes of the rounds, in any order" {
    var rounds: [3][case_count]Sample = @splat(@splat(.{ .s = 2, .events_per_s = 0, .cycles = 0, .instructions = 0 }));
    for (&rounds, [_]f64{ 3, 5, 1 }) |*round, s| round[@backingInt(Case.server)].s = s;
    var scratch: [3]f64 = undefined;
    try testing.expectEqual(Cost{ .median = 50, .min = -50, .max = 150 }, costOf("s", .server, &rounds, &scratch).?);
}

test "a short run reports every case, count, idle state and the watched run" {
    const gpa = testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var lines: Io.Writer.Allocating = .init(gpa);
    defer lines.deinit();
    var environ = try testing.environ.createMap(gpa);
    defer environ.deinit();
    try run(gpa, testing.io, &environ, .{ .frames = 20, .rounds = 2, .duration_s = 0.02 }, &out.writer, &lines.writer);
    var it = std.mem.tokenizeScalar(u8, lines.written(), '\n');
    var n: usize = 0;
    while (it.next()) |line| : (n += 1) {
        const v = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
        defer v.deinit();
        try testing.expectStringStartsWith(v.value.object.get("type").?.string, "control-");
    }
    try testing.expectEqual(case_count + counts.len + 3, n);
}
