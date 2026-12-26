const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const caps = @import("../term/caps.zig");
const detect = @import("../term/detect.zig");
const session = @import("../term/session.zig");
const keys = @import("../term/keys.zig");
const console_keys = @import("../term/console_keys.zig");
const Server = @import("../control/Server.zig");
const Link = @import("../client/Link.zig");

const is_windows = builtin.os.tag == .windows;
const c = std.c;
const posix = std.posix;
const win = std.os.windows;

pub const Fd = session.Fd;

pub const Raw = if (is_windows) console_keys.InputRecord else u8;

pub const Handback = struct {
    ctx: *anyopaque,
    enterFn: *const fn (ctx: *anyopaque, out: []Raw) usize,
    leaveFn: *const fn (ctx: *anyopaque) void,
};

const Events = @This();

pub const Options = struct {
    in: ?Fd,
    out: Fd,
    stdio: ?Fd = null,
    handback: ?Handback = null,
    control: ?*const Server = null,
    link: ?*const Link = null,
};

pub const Wake = struct {
    input: []const u8 = "",
    keys: []const keys.Input = &.{},
    eof: bool = false,
    resized: bool = false,
    stdio_ready: bool = false,
    control: bool = false,
    link: bool = false,
    terminate: bool = false,
};

const max_keys = 128;

io: Io,
opts: Options,
buf: [512]u8 = undefined,
records: [64]console_keys.InputRecord = undefined,
key_buf: [max_keys]keys.Input = undefined,
down: console_keys.DownSet = .empty,
vk_to_char: console_keys.VkToChar = console_keys.systemVkToChar,
timer: if (is_windows) win.HANDLE else void = undefined,
term_event: if (is_windows) win.HANDLE else void = undefined,
winch_read: if (is_windows) void else c.fd_t = undefined,
prev_winch: if (is_windows) void else posix.Sigaction = undefined,

pub fn init(io: Io, opts: Options) !Events {
    var self: Events = .{ .io = io, .opts = opts };
    if (is_windows) {
        self.timer = CreateWaitableTimerExW(null, null, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS) orelse
            CreateWaitableTimerExW(null, null, 0, TIMER_ALL_ACCESS) orelse return error.TimerFailed;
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

pub fn wakeFd(self: *const Events) Fd {
    return if (is_windows) self.term_event else winch_write;
}

pub fn wait(self: *Events, deadline_ns: ?i96) !Wake {
    if (session.terminationRequested()) return .{ .terminate = true };
    var deadline = deadline_ns;
    const control_at = if (self.opts.control) |s| s.nextDeadline() else null;
    const link_at = if (self.opts.link) |l| l.nextDeadline() else null;
    for ([_]?i96{ control_at, link_at }) |at| if (at) |t| {
        deadline = @min(deadline orelse t, t);
    };
    var w = try self.waitHandback(deadline);
    if (control_at) |t| if (self.now() >= t) {
        w.control = true;
    };
    if (link_at) |t| if (self.now() >= t) {
        w.link = true;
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

pub fn winSize(self: *const Events) ?caps.WinSize {
    return detect.winSize(self.opts.out);
}

fn now(self: *const Events) i96 {
    return Io.Clock.awake.now(self.io).nanoseconds;
}

var winch_write: c.fd_t = -1;

fn onWinch(_: posix.SIG) callconv(.c) void {
    const saved_errno = c._errno().*;
    defer c._errno().* = saved_errno;
    const fd = winch_write;
    if (fd >= 0) _ = c.write(fd, "w", 1);
}

fn pollTimeoutMs(deadline_ns: ?i96, now_ns: i96) c_int {
    const d = deadline_ns orelse return -1;
    const left = d - now_ns;
    if (left <= 0) return 0;
    return @intCast(@min(@divFloor(left, std.time.ns_per_ms), std.math.maxInt(c_int)));
}

fn waitPosix(self: *Events, deadline_ns: ?i96) !Wake {
    var fds: [4 + Server.max_poll_fds]c.pollfd = undefined;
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
    const link_i = n;
    if (self.opts.link) |l| if (l.pollFd()) |fd| {
        fds[n] = fd;
        n += 1;
    };

    const ready = c.poll(&fds, @intCast(n), pollTimeoutMs(deadline_ns, self.now()));
    if (ready < 0) {
        if (c._errno().* == @backingInt(c.E.INTR)) return .{};
        return error.PollFailed;
    }
    if (ready == 0) {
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
    for (fds[control_i..link_i]) |fd| if (fd.revents != 0) {
        wake.control = true;
    };
    for (fds[link_i..n]) |fd| if (fd.revents != 0) {
        wake.link = true;
    };
    return wake;
}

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
    var handles: [5]win.HANDLE = undefined;
    handles[0] = self.term_event;
    var n: win.DWORD = 1;
    const in_i = n;
    if (self.opts.in) |h| {
        handles[n] = h;
        n += 1;
    }
    const control_i = n;
    if (self.opts.control) |s| {
        handles[n] = s.ready.event;
        n += 1;
    }
    const link_i = n;
    const link_event = if (self.opts.link) |l| l.waitEvent() else null;
    if (link_event) |h| {
        handles[n] = h;
        n += 1;
    }
    var ms: win.DWORD = INFINITE;
    if (deadline_ns) |d| {
        const left = d - self.now();
        if (left <= 0) {
            ms = 0;
        } else {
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
    if (link_event != null and r == WAIT_OBJECT_0 + link_i) return .{ .link = true };
    if (self.opts.in == null or r != WAIT_OBJECT_0 + in_i) return .{};
    return self.readConsole(self.opts.in.?);
}

fn readConsole(self: *Events, in: win.HANDLE) !Wake {
    var queued: win.DWORD = 0;
    if (GetNumberOfConsoleInputEvents(in, &queued) == .FALSE) return error.ReadFailed;
    if (queued == 0) return .{};
    var got: win.DWORD = 0;
    const want: win.DWORD = @min(queued, self.records.len);
    if (ReadConsoleInputW(in, &self.records, want, &got) == .FALSE) return error.ReadFailed;
    return self.translateRecords(self.records[0..got]);
}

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

const testing = std.testing;

fn waitUntil(ev: *Events, deadline: i96) !usize {
    var calls: usize = 1;
    while ((try ev.wait(deadline)).resized) calls += 1;
    return calls;
}

test "deadline wakes are never early and don't spin" {
    var ev: Events = try .init(testing.io, .{ .in = null, .out = undefined });
    defer ev.deinit();
    const cpu0 = Io.Clock.cpu_thread.now(testing.io).nanoseconds;
    const wall0 = ev.now();
    for (0..40) |_| {
        const deadline = ev.now() + 5 * std.time.ns_per_ms;
        try testing.expect(try waitUntil(&ev, deadline) <= 3);
        try testing.expect(ev.now() >= deadline);
    }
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
        .keyRecord(rec(true, 0x13, 0, 0)),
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

    const w = try ev.wait(null);
    try testing.expectEqualStrings("xy", w.input);
    try testing.expectEqual(@as(usize, 1), fake.entered);
    try testing.expectEqual(@as(usize, 1), fake.left);

    _ = c.write(in[1], "z", 1);
    const z = try ev.wait(null);
    try testing.expectEqualStrings("z", z.input);
    try testing.expectEqual(@as(usize, 2), fake.entered);
    try testing.expectEqual(@as(usize, 2), fake.left);
}
