const std = @import("std");
const time = @import("../time.zig");
const builtin = @import("builtin");
const Io = std.Io;
const session = @import("../term/session.zig");
const key_decoder = @import("../term/key_decoder.zig");
const console_keys = @import("../term/console_keys.zig");
const Events = @import("Events.zig");

const is_windows = builtin.os.tag == .windows;
const c = std.c;
const win = std.os.windows;

const Watchdog = @This();

const Raw = Events.Raw;
const handback_len = if (is_windows) 64 else 512;

pub const Exit = struct {
    ctx: ?*anyopaque = null,
    exitFn: *const fn (ctx: ?*anyopaque) void = quitNow,
};

pub const Options = struct {
    in: Events.Fd,
    stale_ns: i64 = std.time.ns_per_s,
    tick_ms: u32 = 100,
    exit: Exit = .{},
    clock: time.Clock,
};

io: Io,
opts: Options,
busy_since_ns: std.atomic.Value(i64) = .init(0),
stop_flag: std.atomic.Value(bool) = .init(false),
shared: Shared = .{},
thread: ?std.Thread = null,

const Shared = struct {
    mutex: Io.Mutex = .init,
    only_through_lock: Input = .{},

    fn lock(s: *Shared, io: Io) *Input {
        s.mutex.lockUncancelable(io);
        return &s.only_through_lock;
    }

    fn unlock(s: *Shared, io: Io) void {
        s.mutex.unlock(io);
    }
};

const Input = struct {
    held: [handback_len]Raw = undefined,
    held_len: usize = 0,
    scanner: CtrlCScanner = .{},
};

pub fn init(io: Io, opts: Options) Watchdog {
    return .{ .io = io, .opts = opts };
}

pub fn start(self: *Watchdog) !void {
    std.debug.assert(self.thread == null);
    self.arm();
    self.thread = try std.Thread.spawn(.{}, run, .{self});
}

pub fn arm(self: *Watchdog) void {
    self.busy_since_ns.store(self.now(), .release);
}

pub fn stop(self: *Watchdog) void {
    const t = self.thread orelse return;
    self.stop_flag.store(true, .release);
    t.join();
    self.thread = null;
}

pub fn handback(self: *Watchdog) Events.Handback {
    return .{ .ctx = self, .enterFn = enterWait, .leaveFn = leaveWait };
}

fn enterWait(ctx: *anyopaque, out: []Raw) usize {
    const self: *Watchdog = @ptrCast(@alignCast(ctx));
    const input = self.shared.lock(self.io);
    defer self.shared.unlock(self.io);
    self.busy_since_ns.store(0, .release);
    input.scanner = .{};
    const n = @min(out.len, input.held_len);
    @memcpy(out[0..n], input.held[0..n]);
    std.mem.copyForwards(Raw, input.held[0 .. input.held_len - n], input.held[n..input.held_len]);
    input.held_len -= n;
    return n;
}

fn leaveWait(ctx: *anyopaque) void {
    const self: *Watchdog = @ptrCast(@alignCast(ctx));
    self.busy_since_ns.store(self.now(), .release);
}

fn isStale(busy_since_ns: i64, now_ns: i64, stale_ns: i64) bool {
    return busy_since_ns != 0 and now_ns - busy_since_ns >= stale_ns;
}

fn now(self: *const Watchdog) i64 {
    const t: i64 = @intCast(self.opts.clock.now());
    return @max(1, t);
}

fn stale(self: *const Watchdog) bool {
    return isStale(self.busy_since_ns.load(.acquire), self.now(), self.opts.stale_ns);
}

fn run(self: *Watchdog) void {
    const tick: Io.Duration = .fromMilliseconds(self.opts.tick_ms);
    while (!self.stop_flag.load(.acquire)) switch (self.step()) {
        .idle => self.io.sleep(tick, .awake) catch return,
        .checked => {},
        .quit => {
            self.opts.exit.exitFn(self.opts.exit.ctx);
            return;
        },
    };
}

pub const Step = enum {
    idle,
    checked,
    quit,
};

pub fn step(self: *Watchdog) Step {
    if (!self.stale()) return .idle;
    return if (self.checkOnce()) .quit else .checked;
}

fn checkOnce(self: *Watchdog) bool {
    const input = self.shared.lock(self.io);
    defer self.shared.unlock(self.io);
    if (!self.stale()) return false;
    var scratch: [handback_len]Raw = undefined;
    const got = self.readInput(&scratch);
    const keep = @min(got.len, input.held.len - input.held_len);
    @memcpy(input.held[input.held_len..][0..keep], got[0..keep]);
    input.held_len += keep;
    return input.scanner.feed(got, self.now()) >= 2;
}

fn readInput(self: *Watchdog, buf: []Raw) []Raw {
    if (is_windows) {
        if (WaitForSingleObject(self.opts.in, self.opts.tick_ms) != WAIT_OBJECT_0) return buf[0..0];
        var queued: win.DWORD = 0;
        if (GetNumberOfConsoleInputEvents(self.opts.in, &queued) == .FALSE or queued == 0) return buf[0..0];
        var got: win.DWORD = 0;
        const want: win.DWORD = @intCast(@min(queued, buf.len));
        if (ReadConsoleInputW(self.opts.in, buf.ptr, want, &got) == .FALSE) return buf[0..0];
        return buf[0..got];
    }
    var fds = [_]c.pollfd{.{ .fd = self.opts.in, .events = c.POLL.IN, .revents = 0 }};
    if (c.poll(&fds, 1, @intCast(self.opts.tick_ms)) != 1) return buf[0..0];
    if (fds[0].revents & c.POLL.IN == 0) {
        self.io.sleep(.fromMilliseconds(self.opts.tick_ms), .awake) catch {};
        return buf[0..0];
    }
    const r = c.read(self.opts.in, buf.ptr, buf.len);
    return if (r > 0) buf[0..@intCast(r)] else buf[0..0];
}

fn quitNow(_: ?*anyopaque) void {
    session.restoreBestEffort();
    const msg = "temui: not responding; quit\n";
    if (is_windows) {
        if (GetStdHandle(STD_ERROR_HANDLE)) |h| _ = WriteFile(h, msg, msg.len, null, null);
        _ = TerminateProcess(GetCurrentProcess(), 130);
        unreachable;
    }
    _ = c.write(2, msg, msg.len);
    c._exit(130);
}

const CtrlCScanner = struct {
    decoder: key_decoder.Decoder = .init(.kitty),
    count: usize = 0,

    pub fn feed(s: *CtrlCScanner, raw: []const Raw, now_ns: i96) usize {
        if (is_windows) {
            for (raw) |r| if (isCtrlCRecord(r)) {
                s.count += 1;
            };
        } else {
            _ = s.decoder.expire(now_ns);
            var it = s.decoder.feed(raw, now_ns);
            while (it.next()) |in| switch (in) {
                .key => |e| if (e.kind == .press and e.isCtrlC()) {
                    s.count += 1;
                },
                else => {},
            };
        }
        return s.count;
    }
};

fn isCtrlCRecord(r: console_keys.InputRecord) bool {
    if (r.EventType != console_keys.KEY_EVENT) return false;
    const k = r.Event.key;
    return k.bKeyDown != 0 and k.wVirtualKeyCode == 'C' and
        k.dwControlKeyState & (console_keys.LEFT_CTRL_PRESSED | console_keys.RIGHT_CTRL_PRESSED) != 0;
}

const WAIT_OBJECT_0: win.DWORD = 0;
const STD_ERROR_HANDLE: win.DWORD = @bitCast(@as(i32, -12));
extern "kernel32" fn WaitForSingleObject(h: win.HANDLE, ms: win.DWORD) callconv(.winapi) win.DWORD;
extern "kernel32" fn GetNumberOfConsoleInputEvents(in: win.HANDLE, n: *win.DWORD) callconv(.winapi) win.BOOL;
extern "kernel32" fn ReadConsoleInputW(in: win.HANDLE, records: [*]console_keys.InputRecord, len: win.DWORD, read: *win.DWORD) callconv(.winapi) win.BOOL;
extern "kernel32" fn GetStdHandle(n: win.DWORD) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn WriteFile(h: win.HANDLE, buf: [*]const u8, len: win.DWORD, written: ?*win.DWORD, overlapped: ?*anyopaque) callconv(.winapi) win.BOOL;
extern "kernel32" fn TerminateProcess(h: win.HANDLE, code: win.UINT) callconv(.winapi) win.BOOL;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) win.HANDLE;

const testing = std.testing;
const logs = @import("../testing/logs.zig");
const test_wait = @import("../testing/wait.zig");

test "isStale: never in the wait, not before the threshold" {
    const s = std.time.ns_per_s;
    try testing.expect(!isStale(0, 100 * s, s));
    try testing.expect(!isStale(10 * s, 10 * s + s - 1, s));
    try testing.expect(isStale(10 * s, 11 * s, s));
    try testing.expect(isStale(10 * s, 20 * s, s));
}

test "CtrlCScanner: legacy and kitty forms, split, mixed, release-only" {
    if (is_windows) return error.SkipZigTest;
    var s: CtrlCScanner = .{};
    try testing.expectEqual(@as(usize, 0), s.feed("abc", 0));
    try testing.expectEqual(@as(usize, 1), s.feed("x\x03y", 0));
    try testing.expectEqual(@as(usize, 1), s.feed("\x1b[9", 0));
    try testing.expectEqual(@as(usize, 2), s.feed("9;5u", 0));
    try testing.expectEqual(@as(usize, 3), s.feed("\x1b[99;69:1u", 0));

    var r: CtrlCScanner = .{};
    try testing.expectEqual(@as(usize, 0), r.feed("\x1b[99;5:2u\x1b[99;5:3u\x1b[100;5u\x1b[99;1u", 0));
    try testing.expectEqual(@as(usize, 0), r.feed("\x1b[99;13u", 0));
}

test "CtrlCScanner: a pasted Ctrl-C doesn't count; a paste with no end marker times out" {
    if (is_windows) return error.SkipZigTest;
    const lv = logs.quiet();
    defer logs.restore(lv);
    var s: CtrlCScanner = .{};
    try testing.expectEqual(@as(usize, 0), s.feed("\x1b[200~\x03\x03\x1b[201~", 0));
    try testing.expectEqual(@as(usize, 1), s.feed("\x03", 10 * ms));
    s = .{};
    try testing.expectEqual(@as(usize, 0), s.feed("\x1b[200~\x03", 0));
    try testing.expectEqual(@as(usize, 0), s.feed("", 400 * ms));
    try testing.expectEqual(@as(usize, 0), s.feed("", 500 * ms));
    try testing.expectEqual(@as(usize, 2), s.feed("\x03\x03", 600 * ms));
}

test "isCtrlCRecord: key-down VK C with either Ctrl" {
    const rec = console_keys.testRecord;
    try testing.expect(isCtrlCRecord(.keyRecord(rec(true, 'C', 0x03, console_keys.LEFT_CTRL_PRESSED))));
    try testing.expect(isCtrlCRecord(.keyRecord(rec(true, 'C', 0x03, console_keys.RIGHT_CTRL_PRESSED))));
    try testing.expect(!isCtrlCRecord(.keyRecord(rec(false, 'C', 0x03, console_keys.LEFT_CTRL_PRESSED))));
    try testing.expect(!isCtrlCRecord(.keyRecord(rec(true, 'C', 'c', 0))));
    try testing.expect(!isCtrlCRecord(.keyRecord(rec(true, 'D', 0x04, console_keys.LEFT_CTRL_PRESSED))));
    try testing.expect(!isCtrlCRecord(.focusRecord(true)));
}

const TestExit = struct {
    fired: std.atomic.Value(bool) = .init(false),

    fn exitFn(ctx: ?*anyopaque) void {
        const t: *TestExit = @ptrCast(@alignCast(ctx.?));
        t.fired.store(true, .release);
    }
};

const FakeClock = time.FakeClock;

const ms = std.time.ns_per_ms;

fn stepped(p: [2]c.fd_t, clock: *FakeClock) Watchdog {
    return .init(testing.io, .{ .in = p[0], .stale_ns = 50 * ms, .tick_ms = 0, .clock = clock.clock() });
}

fn testPipe() ![2]c.fd_t {
    var p: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&p));
    return p;
}

test "a stuck loop: reads start at the threshold, two Ctrl-Cs quit, other bytes are handed back" {
    if (is_windows) return error.SkipZigTest;
    const p = try testPipe();
    defer _ = c.close(p[0]);
    defer _ = c.close(p[1]);
    var clock: FakeClock = .{ .t = 1000 * ms };
    var wd = stepped(p, &clock);
    wd.arm();
    _ = c.write(p[1], "x\x03", 2);
    clock.t += 50 * ms - 1;
    try testing.expectEqual(Step.idle, wd.step());
    clock.t += 1;
    try testing.expectEqual(Step.checked, wd.step());
    try testing.expectEqual(Step.checked, wd.step());
    _ = c.write(p[1], "\x03", 1);
    try testing.expectEqual(Step.quit, wd.step());
    var out: [handback_len]Raw = undefined;
    const n = enterWait(&wd, &out);
    try testing.expectEqualStrings("x\x03\x03", out[0..n]);
}

test "a responsive loop: the watchdog never reads" {
    if (is_windows) return error.SkipZigTest;
    const p = try testPipe();
    defer _ = c.close(p[0]);
    defer _ = c.close(p[1]);
    var clock: FakeClock = .{ .t = 1000 * ms };
    var wd = stepped(p, &clock);
    wd.arm();
    var out: [handback_len]Raw = undefined;
    try testing.expectEqual(@as(usize, 0), enterWait(&wd, &out));
    _ = c.write(p[1], "\x03\x03", 2);
    clock.t += 10 * std.time.ns_per_s;
    try testing.expectEqual(Step.idle, wd.step());
    var buf: [4]u8 = undefined;
    try testing.expectEqual(@as(isize, 2), c.read(p[0], &buf, buf.len));
}

test "a loop back in its wait by the time the watchdog has the lock keeps its input" {
    if (is_windows) return error.SkipZigTest;
    const p = try testPipe();
    defer _ = c.close(p[0]);
    defer _ = c.close(p[1]);
    const CountedClock = struct {
        reads: std.atomic.Value(u32) = .init(0),

        fn read(ctx: ?*anyopaque) i96 {
            const clock: *@This() = @ptrCast(@alignCast(ctx.?));
            _ = clock.reads.fetchAdd(1, .release);
            return 1000 * ms;
        }
    };
    var clock: CountedClock = .{};
    var wd: Watchdog = .init(testing.io, .{
        .in = p[0],
        .stale_ns = 50 * ms,
        .tick_ms = 0,
        .clock = .{ .custom = .{ .ctx = &clock, .nowFn = CountedClock.read } },
    });
    wd.busy_since_ns.store(1, .release);
    _ = c.write(p[1], "k", 1);
    {
        _ = wd.shared.lock(testing.io);
        const t = std.Thread.spawn(.{}, stepOnce, .{&wd}) catch |err| {
            wd.shared.unlock(testing.io);
            return err;
        };
        defer t.join();
        defer wd.shared.unlock(testing.io);
        const d: test_wait.Deadline = .start(testing.io, "the watchdog to find the loop stuck");
        while (clock.reads.load(.acquire) == 0) try d.tick();
        wd.busy_since_ns.store(0, .release);
    }
    var buf: [4]u8 = undefined;
    var fds = [_]c.pollfd{.{ .fd = p[0], .events = c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 1), c.poll(&fds, 1, 0));
    try testing.expectEqual(@as(isize, 1), c.read(p[0], &buf, buf.len));
}

fn stepOnce(wd: *Watchdog) void {
    _ = wd.step();
}

test "more input than the watchdog has room for: the first of it is kept, two Ctrl-Cs still quit" {
    if (is_windows) return error.SkipZigTest;
    const p = try testPipe();
    defer _ = c.close(p[0]);
    defer _ = c.close(p[1]);
    var clock: FakeClock = .{ .t = 1000 * ms };
    var wd = stepped(p, &clock);
    wd.arm();
    clock.t += 50 * ms;
    const typed: [handback_len + 10]u8 = @splat('x');
    _ = c.write(p[1], &typed, typed.len);
    try testing.expectEqual(Step.checked, wd.step());
    try testing.expectEqual(Step.checked, wd.step());
    _ = c.write(p[1], "\x03\x03", 2);
    try testing.expectEqual(Step.quit, wd.step());
    var out: [handback_len]Raw = undefined;
    const n = enterWait(&wd, &out);
    try testing.expectEqualStrings(typed[0..handback_len], out[0..n]);
}

test "a loop that recovers gets the bytes through Events.wait, and the count starts over" {
    if (is_windows) return error.SkipZigTest;
    const p = try testPipe();
    defer _ = c.close(p[0]);
    defer _ = c.close(p[1]);
    var clock: FakeClock = .{ .t = 1000 * ms };
    var wd = stepped(p, &clock);
    var ev: Events = try .init(testing.io, .{ .in = p[0], .out = undefined, .handback = wd.handback() });
    defer ev.deinit();
    wd.arm();

    _ = c.write(p[1], "\x03k", 2);
    clock.t += 50 * ms;
    try testing.expectEqual(Step.checked, wd.step());
    const w = try ev.wait(null);
    try testing.expectEqualStrings("\x03k", w.input);
    clock.t += 50 * ms - 1;
    try testing.expectEqual(Step.idle, wd.step());
    clock.t += 1;
    _ = c.write(p[1], "\x03", 1);
    try testing.expectEqual(Step.checked, wd.step());
    try testing.expectEqual(Step.checked, wd.step());
}

test "the thread: started, it quits a stuck loop on two Ctrl-Cs; stop joins it" {
    if (is_windows) return error.SkipZigTest;
    const p = try testPipe();
    defer _ = c.close(p[0]);
    defer _ = c.close(p[1]);
    var exit: TestExit = .{};
    var wd: Watchdog = .init(testing.io, .{
        .in = p[0],
        .stale_ns = 20 * ms,
        .tick_ms = 5,
        .exit = .{ .ctx = &exit, .exitFn = TestExit.exitFn },
        .clock = time.awake(testing.io),
    });
    try wd.start();
    defer wd.stop();
    _ = c.write(p[1], "\x03\x03", 2);
    try test_wait.untilSet(testing.io, "the watchdog to fire its exit", &exit.fired);
    wd.stop();
    try testing.expectEqual(@as(?std.Thread, null), wd.thread);
}
