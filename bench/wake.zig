//! `temui-bench wake`: how late the play loop's deadline wakes are
//! (`Events.wait`, D8). The unit tests only check that a wake is never
//! early and that the wait doesn't spin (D14); how close to the deadline it
//! lands depends on the machine and its load, so it's measured here.

const std = @import("std");
const temui = @import("temui");
const bench_options = @import("bench_options");

const Io = std.Io;
const Events = temui.play.events;
const us = std.time.ns_per_us;

pub const Result = struct {
    type: []const u8 = "wake",
    optimize: []const u8 = bench_options.optimize,
    waits: u32,
    interval_ms: f64,
    /// Wake time minus deadline, in µs.
    late_min_us: f64,
    late_median_us: f64,
    late_p99_us: f64,
    late_max_us: f64,
    /// Wakes before the deadline (always 0 unless `wait` is broken).
    early: u32,
    /// Calls beyond one per deadline (a resize wakes the wait early).
    extra_calls: u32,
    /// This thread's CPU time as a share of the time it waited.
    cpu_pct: f64,
};

pub fn run(gpa: std.mem.Allocator, io: Io, waits: u32, interval_ns: i96) !Result {
    var ev: Events = try .init(io, .{ .in = null, .out = undefined });
    defer ev.deinit();
    const late = try gpa.alloc(i96, waits);
    defer gpa.free(late);

    var early: u32 = 0;
    var extra: u32 = 0;
    const cpu0 = Io.Clock.cpu_thread.now(io).nanoseconds;
    const wall0 = now(io);
    for (late) |*l| {
        const deadline = now(io) + interval_ns;
        while ((try ev.wait(deadline)).resized) extra += 1;
        l.* = now(io) - deadline;
        if (l.* < 0) early += 1;
    }
    const cpu = Io.Clock.cpu_thread.now(io).nanoseconds - cpu0;
    const wall = now(io) - wall0;

    std.mem.sortUnstable(i96, late, {}, std.sort.asc(i96));
    return .{
        .waits = waits,
        .interval_ms = toF(interval_ns) / std.time.ns_per_ms,
        .late_min_us = toF(late[0]) / us,
        .late_median_us = toF(late[late.len / 2]) / us,
        .late_p99_us = toF(late[(late.len * 99) / 100]) / us,
        .late_max_us = toF(late[late.len - 1]) / us,
        .early = early,
        .extra_calls = extra,
        .cpu_pct = 100 * toF(cpu) / toF(wall),
    };
}

pub fn printSummary(w: *Io.Writer, r: Result) !void {
    try w.print(
        \\wake ({s}): {d} waits of {d:.1} ms
        \\  late (µs): min {d:.0}  median {d:.0}  p99 {d:.0}  max {d:.0}
        \\  early: {d}  extra calls: {d}  cpu: {d:.1}% of the time waited
        \\
    , .{
        r.optimize,     r.waits,          r.interval_ms,
        r.late_min_us,  r.late_median_us, r.late_p99_us,
        r.late_max_us,  r.early,          r.extra_calls,
        r.cpu_pct,
    });
}

fn now(io: Io) i96 {
    return Io.Clock.awake.now(io).nanoseconds;
}

fn toF(v: i96) f64 {
    return @floatFromInt(v);
}

test "a short run reports every wait, none early" {
    const r = try run(std.testing.allocator, std.testing.io, 5, std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u32, 5), r.waits);
    try std.testing.expectEqual(@as(u32, 0), r.early);
    try std.testing.expect(r.late_min_us <= r.late_median_us and r.late_median_us <= r.late_max_us);
}
