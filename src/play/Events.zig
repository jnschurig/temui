//! The play loop's one blocking call (D8): wait until a deadline, terminal
//! input, a resize or the control socket, whichever comes first. No
//! busy-spinning.
//!
//! POSIX: `poll` on stdin, a self-pipe (SIGWINCH, and a graceful
//! termination: `session.enableGracefulTermination`), the stdio containment
//! pipe and the control sockets, with the timeout floored to whole ms and
//! the sub-ms rest slept with `nanosleep`. Windows:
//! `WaitForMultipleObjects` on the termination event, the console input
//! handle, the control sockets' event and a high-resolution waitable timer;
//! console `KEY_EVENT`s become `keys.Input`s (`console_keys.translate`, in
//! `Wake.keys`), and `WINDOW_BUFFER_SIZE_EVENT` a resize.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const caps = @import("../term/caps.zig");
const detect = @import("../term/detect.zig");
const session = @import("../term/session.zig");
const keys = @import("../term/keys.zig");
const console_keys = @import("../term/console_keys.zig");
const Server = @import("../control/Server.zig");

const is_windows = builtin.os.tag == .windows;
const c = std.c;
const posix = std.posix;
const win = std.os.windows;

pub const Fd = session.Fd;

/// One unit of raw terminal input: a byte (POSIX) or a console input record
/// (Windows).
pub const Raw = if (is_windows) console_keys.InputRecord else u8;

/// Input the watchdog read on the loop's behalf, and the loop's waiting
/// state, guarded by the watchdog's lock.
pub const Handback = struct {
    ctx: *anyopaque,
    /// Marks the loop as in its wait, and moves the input the watchdog read
    /// into `out`. Returns how many units it moved.
    enterFn: *const fn (ctx: *anyopaque, out: []Raw) usize,
    /// Marks the loop as busy again.
    leaveFn: *const fn (ctx: *anyopaque) void,
};

const Events = @This();

pub const Options = struct {
    /// Terminal input; null waits on time (and resize) only.
    in: ?Fd,
    /// The terminal output, for `winSize`.
    out: Fd,
    /// The stdio containment pipe's read end (POSIX), if any.
    stdio: ?Fd = null,
    handback: ?Handback = null,
    /// The control socket, if there is one. May change between waits.
    control: ?*const Server = null,
};

/// What ended a wait. Several fields can be set at once; all empty means
/// the deadline passed.
pub const Wake = struct {
    /// Bytes read from the terminal (POSIX; valid until the next `wait`).
    input: []const u8 = "",
    /// Keys and focus changes (Windows; valid until the next `wait`).
    keys: []const keys.Input = &.{},
    /// The terminal input reached end of file (it went away).
    eof: bool = false,
    /// The window was resized; re-read `winSize`.
    resized: bool = false,
    /// The stdio pipe has data to drain.
    stdio_ready: bool = false,
    /// The control server has something to do (`Server.service`).
    control: bool = false,
    /// A termination signal (Windows: a console close) asked the run to
    /// end (`session.terminationRequested`): stop at once and tear down.
    terminate: bool = false,
};

/// Most `keys.Input`s one wait returns; a record's extra repeats past it
/// are dropped.
const max_keys = 128;

io: Io,
opts: Options,
buf: [512]u8 = undefined,
/// Console records read (Windows), and their translation.
records: [64]console_keys.InputRecord = undefined,
key_buf: [max_keys]keys.Input = undefined,
down: console_keys.DownSet = .empty,
vk_to_char: console_keys.VkToChar = console_keys.systemVkToChar,
/// Windows: the waitable timer, and the event a graceful termination sets.
timer: if (is_windows) win.HANDLE else void = undefined,
term_event: if (is_windows) win.HANDLE else void = undefined,
/// POSIX: the SIGWINCH self-pipe's read end and the previous action.
winch_read: if (is_windows) void else c.fd_t = undefined,
prev_winch: if (is_windows) void else posix.Sigaction = undefined,

/// Sets up the resize wake (POSIX: a SIGWINCH handler and self-pipe;
/// Windows: the timer). One instance at a time; undo with `deinit`.
pub fn init(io: Io, opts: Options) !Events {
    var self: Events = .{ .io = io, .opts = opts };
    if (is_windows) {
        self.timer = CreateWaitableTimerExW(null, null, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS) orelse
            // Before Windows 10 1803 (below D2's minimum): ~15 ms precision.
            CreateWaitableTimerExW(null, null, 0, TIMER_ALL_ACCESS) orelse return error.TimerFailed;
        // Manual reset: once set, every later wait returns at once.
        self.term_event = CreateEventW(null, .TRUE, .FALSE, null) orelse {
            win.CloseHandle(self.timer);
            return error.EventFailed;
        };
    } else {
        if (winch_write >= 0) return error.AlreadyActive;
        var p: [2]c.fd_t = undefined;
        if (c.pipe(&p) != 0) return error.PipeFailed;
        for (p) |fd| {
            _ = session.setNonblock(fd);
            _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        }
        self.winch_read = p[0];
        winch_write = p[1];
        const act: posix.Sigaction = .{
            .handler = .{ .handler = onWinch },
            .mask = posix.sigemptyset(),
            // Restart the core's interrupted syscalls (its stdio and file
            // I/O), which may not retry on EINTR. The wait still wakes:
            // `poll` is never restarted, and the self-pipe is readable.
            .flags = posix.SA.RESTART,
        };
        posix.sigaction(.WINCH, &act, &self.prev_winch);
    }
    return self;
}

pub fn deinit(self: *Events) void {
    if (is_windows) {
        win.CloseHandle(self.timer);
        win.CloseHandle(self.term_event);
    } else {
        posix.sigaction(.WINCH, &self.prev_winch, null);
        const w = winch_write;
        winch_write = -1;
        _ = c.close(w);
        _ = c.close(self.winch_read);
    }
}

/// What a graceful termination writes to or sets to wake the loop
/// (`session.enableGracefulTermination`): the self-pipe's write end
/// (POSIX), or the termination event (Windows).
pub fn wakeFd(self: *const Events) Fd {
    return if (is_windows) self.term_event else winch_write;
}

/// Waits until `deadline_ns` (on `Io.Clock.awake`; null: no deadline),
/// terminal input, a resize, stdio data, the control server or a
/// termination, whichever comes first. Never returns before the deadline
/// when nothing else happened. EINTR counts as a wake (with nothing set).
/// Input the handback holds is returned at once, and a termination already
/// requested at once, alone.
pub fn wait(self: *Events, deadline_ns: ?i96) !Wake {
    if (session.terminationRequested()) return .{ .terminate = true };
    var deadline = deadline_ns;
    const control_at = if (self.opts.control) |s| s.nextDeadline() else null;
    if (control_at) |t| deadline = @min(deadline orelse t, t);
    var w = try self.waitHandback(deadline);
    if (control_at) |t| if (self.now() >= t) {
        w.control = true;
    };
    w.terminate = session.terminationRequested();
    return w;
}

fn waitHandback(self: *Events, deadline_ns: ?i96) !Wake {
    const hb = self.opts.handback orelse return self.waitInner(deadline_ns);
    const raw: []Raw = if (is_windows) &self.records else &self.buf;
    const n = hb.enterFn(hb.ctx, raw);
    defer hb.leaveFn(hb.ctx);
    if (n > 0) return if (is_windows) self.translateRecords(self.records[0..n]) else .{ .input = self.buf[0..n] };
    return self.waitInner(deadline_ns);
}

fn waitInner(self: *Events, deadline_ns: ?i96) !Wake {
    return if (is_windows) self.waitWindows(deadline_ns) else self.waitPosix(deadline_ns);
}

/// The current window size of the terminal output.
pub fn winSize(self: *const Events) ?caps.WinSize {
    return detect.winSize(self.opts.out);
}

fn now(self: *const Events) i96 {
    return Io.Clock.awake.now(self.io).nanoseconds;
}

// ---------------------------------------------------------------- POSIX

/// The self-pipe's write end, for the handlers. -1 when no instance
/// exists. SIGWINCH writes `w`; a graceful termination writes `t`.
var winch_write: c.fd_t = -1;

fn onWinch(_: posix.SIG) callconv(.c) void {
    const saved_errno = c._errno().*;
    defer c._errno().* = saved_errno;
    const fd = winch_write;
    // Full pipe: a resize is already pending, which is all that matters.
    if (fd >= 0) _ = c.write(fd, "w", 1);
}

/// `poll`'s timeout for `deadline_ns` at `now_ns`: -1 (none) without a
/// deadline, 0 for one that has passed, else the time left floored to whole
/// ms (`waitPosix` sleeps off the rest).
fn pollTimeoutMs(deadline_ns: ?i96, now_ns: i96) c_int {
    const d = deadline_ns orelse return -1;
    const left = d - now_ns;
    if (left <= 0) return 0;
    return @intCast(@min(@divFloor(left, std.time.ns_per_ms), std.math.maxInt(c_int)));
}

fn waitPosix(self: *Events, deadline_ns: ?i96) !Wake {
    var fds: [3 + Server.max_poll_fds]c.pollfd = undefined;
    var n: usize = 0;
    fds[n] = .{ .fd = self.winch_read, .events = c.POLL.IN, .revents = 0 };
    n += 1;
    const in_i = n;
    if (self.opts.in) |fd| {
        fds[n] = .{ .fd = fd, .events = c.POLL.IN, .revents = 0 };
        n += 1;
    }
    const stdio_i = n;
    if (self.opts.stdio) |fd| {
        fds[n] = .{ .fd = fd, .events = c.POLL.IN, .revents = 0 };
        n += 1;
    }
    const control_i = n;
    if (self.opts.control) |s| n += s.pollFds(fds[control_i..][0..Server.max_poll_fds]);

    const ready = c.poll(&fds, @intCast(n), pollTimeoutMs(deadline_ns, self.now()));
    if (ready < 0) {
        if (c._errno().* == @backingInt(c.E.INTR)) return .{};
        return error.PollFailed;
    }
    if (ready == 0) {
        // Timed out: sleep off the sub-ms (or early-wake) remainder.
        if (deadline_ns) |d| {
            const left = d - self.now();
            if (left > 0) {
                const ts: c.timespec = .{
                    .sec = @intCast(@divFloor(left, std.time.ns_per_s)),
                    .nsec = @intCast(@mod(left, std.time.ns_per_s)),
                };
                _ = c.nanosleep(&ts, null);
            }
        }
        return .{};
    }

    var wake: Wake = .{};
    if (fds[0].revents != 0) {
        var sink: [64]u8 = undefined;
        while (true) {
            const r = c.read(self.winch_read, &sink, sink.len);
            if (r <= 0) break;
            // `t` (a termination) only wakes: `wait` reports it.
            if (std.mem.findScalar(u8, sink[0..@intCast(r)], 'w') != null) wake.resized = true;
        }
    }
    if (self.opts.in != null and fds[in_i].revents & c.POLL.NVAL != 0) return error.InputNotPollable;
    if (self.opts.in != null and fds[in_i].revents != 0) {
        const r = c.read(self.opts.in.?, &self.buf, self.buf.len);
        if (r > 0) {
            wake.input = self.buf[0..@intCast(r)];
        } else if (r == 0) {
            wake.eof = true;
        } else if (c._errno().* != @backingInt(c.E.INTR) and c._errno().* != @backingInt(c.E.AGAIN)) {
            return error.ReadFailed;
        }
    }
    if (self.opts.stdio != null and fds[stdio_i].revents != 0) wake.stdio_ready = true;
    for (fds[control_i..n]) |fd| if (fd.revents != 0) {
        wake.control = true;
    };
    return wake;
}

// ---------------------------------------------------------------- Windows

const CREATE_WAITABLE_TIMER_HIGH_RESOLUTION: win.DWORD = 0x00000002;
const TIMER_ALL_ACCESS: win.DWORD = 0x001F0003;
const WAIT_OBJECT_0: win.DWORD = 0;
const WAIT_TIMEOUT: win.DWORD = 0x102;
const INFINITE: win.DWORD = 0xFFFFFFFF;
const InputRecord = console_keys.InputRecord;

extern "kernel32" fn CreateWaitableTimerExW(attrs: ?*anyopaque, name: ?[*:0]const u16, flags: win.DWORD, access: win.DWORD) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn SetWaitableTimer(timer: win.HANDLE, due: *const i64, period: i32, completion: ?*anyopaque, arg: ?*anyopaque, resume_: win.BOOL) callconv(.winapi) win.BOOL;
extern "kernel32" fn CreateEventW(attrs: ?*anyopaque, manual_reset: win.BOOL, initial: win.BOOL, name: ?[*:0]const u16) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn CancelWaitableTimer(timer: win.HANDLE) callconv(.winapi) win.BOOL;
extern "kernel32" fn WaitForMultipleObjects(count: win.DWORD, handles: [*]const win.HANDLE, wait_all: win.BOOL, ms: win.DWORD) callconv(.winapi) win.DWORD;
extern "kernel32" fn GetNumberOfConsoleInputEvents(in: win.HANDLE, n: *win.DWORD) callconv(.winapi) win.BOOL;
extern "kernel32" fn ReadConsoleInputW(in: win.HANDLE, records: [*]InputRecord, len: win.DWORD, read: *win.DWORD) callconv(.winapi) win.BOOL;

fn waitWindows(self: *Events, deadline_ns: ?i96) !Wake {
    var handles: [4]win.HANDLE = undefined;
    // First: `WaitForMultipleObjects` reports the lowest index signalled.
    handles[0] = self.term_event;
    var n: win.DWORD = 1;
    const in_i = n;
    if (self.opts.in) |h| {
        handles[n] = h;
        n += 1;
    }
    // Before the timer, or a loop that is always late would never see it.
    const control_i = n;
    if (self.opts.control) |s| {
        handles[n] = s.ready.event;
        n += 1;
    }
    var ms: win.DWORD = INFINITE;
    if (deadline_ns) |d| {
        const left = d - self.now();
        if (left <= 0) {
            ms = 0;
        } else {
            // Relative due time, in 100 ns units (negative = relative).
            const due: i64 = -@as(i64, @intCast(@max(1, @divFloor(left, 100))));
            if (SetWaitableTimer(self.timer, &due, 0, null, null, .FALSE) == .FALSE) return error.TimerFailed;
            handles[n] = self.timer;
            n += 1;
        }
    }
    const r = WaitForMultipleObjects(n, &handles, .FALSE, ms);
    if (deadline_ns != null) _ = CancelWaitableTimer(self.timer);
    if (r == WAIT_TIMEOUT) return .{};
    if (r >= n) return error.WaitFailed;
    if (self.opts.control != null and r == WAIT_OBJECT_0 + control_i) return .{ .control = true };
    // The termination event (`wait` reports it), or the timer.
    if (self.opts.in == null or r != WAIT_OBJECT_0 + in_i) return .{};
    return self.readConsole(self.opts.in.?);
}

/// Reads up to one batch of the queued records (`ReadConsoleInputW` blocks
/// on an empty queue; the handle stays signalled while more are queued, so
/// the next wait returns at once) and translates them.
fn readConsole(self: *Events, in: win.HANDLE) !Wake {
    var queued: win.DWORD = 0;
    if (GetNumberOfConsoleInputEvents(in, &queued) == .FALSE) return error.ReadFailed;
    if (queued == 0) return .{};
    var got: win.DWORD = 0;
    const want: win.DWORD = @min(queued, self.records.len);
    if (ReadConsoleInputW(in, &self.records, want, &got) == .FALSE) return error.ReadFailed;
    return self.translateRecords(self.records[0..got]);
}

/// Console records → keys, focus changes and a resize flag. A record with
/// `wRepeatCount` n stands for n events: the rest are repeats.
fn translateRecords(self: *Events, records: []const InputRecord) Wake {
    var wake: Wake = .{};
    var n: usize = 0;
    for (records) |rec| switch (rec.EventType) {
        console_keys.WINDOW_BUFFER_SIZE_EVENT => wake.resized = true,
        console_keys.FOCUS_EVENT => if (n < self.key_buf.len) {
            self.key_buf[n] = .{ .focus = rec.Event.focus != 0 };
            n += 1;
        },
        console_keys.KEY_EVENT => {
            const k = rec.Event.key;
            const ev = console_keys.translate(k, &self.down, self.vk_to_char) orelse continue;
            if (n == self.key_buf.len) continue;
            self.key_buf[n] = .{ .key = ev };
            n += 1;
            if (ev.kind == .release) continue;
            var rep = ev;
            rep.kind = .repeat;
            var extra = @max(k.wRepeatCount, 1) - 1;
            while (extra > 0 and n < self.key_buf.len) : (extra -= 1) {
                self.key_buf[n] = .{ .key = rep };
                n += 1;
            }
        },
        else => {},
    };
    wake.keys = self.key_buf[0..n];
    return wake;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// Waits for `deadline` as the play loop does (a resize wakes it early).
/// Returns how many `wait` calls it took.
fn waitUntil(ev: *Events, deadline: i96) !usize {
    var calls: usize = 1;
    while ((try ev.wait(deadline)).resized) calls += 1;
    return calls;
}

// How accurate deadline wakes are is measured by `temui-bench wake`, not
// tested: a loaded machine wakes late (D14).
test "deadline wakes are never early and don't spin" {
    var ev: Events = try .init(testing.io, .{ .in = null, .out = undefined });
    defer ev.deinit();
    const cpu0 = Io.Clock.cpu_thread.now(testing.io).nanoseconds;
    const wall0 = ev.now();
    for (0..40) |_| {
        const deadline = ev.now() + 5 * std.time.ns_per_ms;
        // One call per deadline, unless a real resize came in.
        try testing.expect(try waitUntil(&ev, deadline) <= 3);
        try testing.expect(ev.now() >= deadline);
    }
    // A waiting thread sleeps: it uses far less CPU than the time it waited
    // (a spinning one uses all of it). Load on the machine only lowers this.
    const cpu = Io.Clock.cpu_thread.now(testing.io).nanoseconds - cpu0;
    const wall = ev.now() - wall0;
    try testing.expect(cpu * 2 < wall);
}

test "pollTimeoutMs: none without a deadline, 0 once it has passed, else floored ms" {
    const ms = std.time.ns_per_ms;
    try testing.expectEqual(-1, pollTimeoutMs(null, 1000 * ms));
    try testing.expectEqual(0, pollTimeoutMs(1000 * ms - 1, 1000 * ms));
    try testing.expectEqual(0, pollTimeoutMs(1000 * ms, 1000 * ms));
    try testing.expectEqual(0, pollTimeoutMs(1000 * ms + ms - 1, 1000 * ms));
    try testing.expectEqual(5, pollTimeoutMs(1005 * ms + ms / 2, 1000 * ms));
    try testing.expectEqual(std.math.maxInt(c_int), pollTimeoutMs(std.math.maxInt(i96), 0));
}

test "a past deadline returns" {
    var ev: Events = try .init(testing.io, .{ .in = null, .out = undefined });
    defer ev.deinit();
    _ = try ev.wait(ev.now() - 1);
}

test "SIGWINCH wakes a wait with no deadline" {
    if (is_windows) return error.SkipZigTest;
    var ev: Events = try .init(testing.io, .{ .in = null, .out = undefined });
    defer ev.deinit();
    _ = c.raise(.WINCH);
    _ = c.raise(.WINCH);
    const w = try ev.wait(null);
    try testing.expect(w.resized);
    // Coalesced: both signals drained in one wake.
    const again = try ev.wait(ev.now());
    try testing.expect(!again.resized);
}

test "SIGWINCH restarts the core's calls that it interrupts" {
    if (is_windows) return error.SkipZigTest;
    var ev: Events = try .init(testing.io, .{ .in = null, .out = undefined });
    defer ev.deinit();
    var installed: posix.Sigaction = undefined;
    posix.sigaction(.WINCH, null, &installed);
    try testing.expect(installed.flags & posix.SA.RESTART != 0);
}

test "input, stdio readiness and end of input" {
    if (is_windows) return error.SkipZigTest;
    var in: [2]c.fd_t = undefined;
    var io_pipe: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&in));
    try testing.expectEqual(@as(c_int, 0), c.pipe(&io_pipe));
    defer _ = c.close(in[0]);
    defer _ = c.close(io_pipe[0]);
    defer _ = c.close(io_pipe[1]);
    var ev: Events = try .init(testing.io, .{ .in = in[0], .out = undefined, .stdio = io_pipe[0] });
    defer ev.deinit();

    _ = c.write(in[1], "ab", 2);
    const w = try ev.wait(null);
    try testing.expectEqualStrings("ab", w.input);
    try testing.expect(!w.stdio_ready and !w.eof);

    _ = c.write(io_pipe[1], "x\n", 2);
    const s = try ev.wait(null);
    try testing.expect(s.stdio_ready);
    try testing.expectEqualStrings("", s.input);
    var sink: [8]u8 = undefined;
    _ = c.read(io_pipe[0], &sink, sink.len);

    _ = c.close(in[1]);
    const e = try ev.wait(null);
    try testing.expect(e.eof);
}

test "console records become keys, repeats, focus changes and resizes" {
    // Pure: runs on every OS.
    var ev: Events = .{ .io = testing.io, .opts = .{ .in = null, .out = undefined }, .vk_to_char = console_keys.usTable };
    const rec = console_keys.testRecord;
    var held = rec(true, 'E', 'e', 0);
    held.wRepeatCount = 3;
    const records = [_]InputRecord{
        .keyRecord(rec(true, 'E', 'e', 0)),
        .keyRecord(held),
        .keyRecord(rec(false, 'E', 'e', 0)),
        .focusRecord(false),
        .{ .EventType = console_keys.WINDOW_BUFFER_SIZE_EVENT, .Event = .{ .other = @splat(0) } },
        .keyRecord(rec(true, 0x13, 0, 0)), // VK_PAUSE: not modelled, dropped
        .focusRecord(true),
    };
    const w = ev.translateRecords(&records);
    try testing.expect(w.resized);
    const e = keys.Event.char('e');
    var rep = e;
    rep.kind = .repeat;
    var rel = e;
    rel.kind = .release;
    const want = [_]keys.Input{ .{ .key = e }, .{ .key = rep }, .{ .key = rep }, .{ .key = rep }, .{ .key = rel }, .{ .focus = false }, .{ .focus = true } };
    try testing.expectEqual(want.len, w.keys.len);
    for (want, w.keys) |a, b| switch (a) {
        .key => |k| try testing.expect(b == .key and k.eql(b.key)),
        .focus => |f| try testing.expect(b == .focus and b.focus == f),
    };
}

test "a huge repeat count is capped at the key buffer" {
    var ev: Events = .{ .io = testing.io, .opts = .{ .in = null, .out = undefined }, .vk_to_char = console_keys.usTable };
    var r = console_keys.testRecord(true, 'E', 'e', 0);
    r.wRepeatCount = 1000;
    const w = ev.translateRecords(&.{ .keyRecord(r), .focusRecord(false) });
    try testing.expectEqual(@as(usize, max_keys), w.keys.len);
}

const FakeHandback = struct {
    pending: []const u8,
    entered: usize = 0,
    left: usize = 0,

    fn enter(ctx: *anyopaque, out: []Raw) usize {
        const f: *FakeHandback = @ptrCast(@alignCast(ctx));
        f.entered += 1;
        const n = @min(out.len, f.pending.len);
        if (!is_windows) @memcpy(out[0..n], f.pending[0..n]);
        f.pending = f.pending[n..];
        return n;
    }

    fn leave(ctx: *anyopaque) void {
        const f: *FakeHandback = @ptrCast(@alignCast(ctx));
        f.left += 1;
    }

    fn handback(f: *FakeHandback) Handback {
        return .{ .ctx = f, .enterFn = enter, .leaveFn = leave };
    }
};

test "handed-back bytes are returned before a poll" {
    if (is_windows) return error.SkipZigTest;
    var in: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&in));
    defer _ = c.close(in[0]);
    defer _ = c.close(in[1]);
    var fake: FakeHandback = .{ .pending = "xy" };
    var ev: Events = try .init(testing.io, .{ .in = in[0], .out = undefined, .handback = fake.handback() });
    defer ev.deinit();

    // Nothing on the pipe and no deadline: this would block if it polled.
    const w = try ev.wait(null);
    try testing.expectEqualStrings("xy", w.input);
    try testing.expectEqual(@as(usize, 1), fake.entered);
    try testing.expectEqual(@as(usize, 1), fake.left);

    // Empty handback: a normal wait, still bracketed.
    _ = c.write(in[1], "z", 1);
    const z = try ev.wait(null);
    try testing.expectEqualStrings("z", z.input);
    try testing.expectEqual(@as(usize, 2), fake.entered);
    try testing.expectEqual(@as(usize, 2), fake.left);
}
