const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;
const c = std.c;
const posix = std.posix;
const win = std.os.windows;

const enter_alt = "\x1b[?1049h\x1b[?25l\x1b[2J\x1b[H\x1b_Ga=d,d=A,q=2\x1b\\";
const leave_alt = "\x1b_Ga=d,d=A,q=2\x1b\\\x1b[0m\x1b[?25h\x1b[?1049l";

const string_terminator = "\x1b\\";
const focus_on = "\x1b[?1004h";
const focus_off = "\x1b[?1004l";
const paste_on = "\x1b[?2004h";
const paste_off = "\x1b[?2004l";
const kitty_pop = "\x1b[<u";
pub const kitty_query = "\x1b[?u\x1b[c";

pub const Options = struct {
    alt_screen: bool = true,
    contain_stdio: Contain = .off,
    kitty_keyboard_flags: ?u8 = null,
    focus_events: bool = false,
    bracketed_paste: bool = false,
    vt_input: bool = true,
};

const Strings = struct {
    enter: []const u8,
    cleanup: []const u8,
};

const max_string_len = 128;

fn buildStrings(opts: Options, enter_out: *[max_string_len]u8, cleanup_out: *[max_string_len]u8) Strings {
    var e: std.Io.Writer = .fixed(enter_out);
    var x: std.Io.Writer = .fixed(cleanup_out);
    if (opts.alt_screen) e.writeAll(enter_alt) catch unreachable;
    if (opts.kitty_keyboard_flags) |f| e.print("\x1b[>{d}u", .{f}) catch unreachable;
    if (opts.focus_events) e.writeAll(focus_on) catch unreachable;
    if (opts.bracketed_paste) e.writeAll(paste_on) catch unreachable;
    if (opts.kitty_keyboard_flags != null) e.writeAll(kitty_query) catch unreachable;

    const any = opts.alt_screen or opts.kitty_keyboard_flags != null or opts.focus_events or opts.bracketed_paste;
    if (any) x.writeAll(string_terminator) catch unreachable;
    if (opts.bracketed_paste) x.writeAll(paste_off) catch unreachable;
    if (opts.focus_events) x.writeAll(focus_off) catch unreachable;
    if (opts.kitty_keyboard_flags != null) x.writeAll(kitty_pop) catch unreachable;
    if (opts.alt_screen) x.writeAll(leave_alt) catch unreachable;
    return .{ .enter = e.buffered(), .cleanup = x.buffered() };
}

pub const Contain = enum {
    off,
    pipe,
    discard,
};

pub const Fd = if (is_windows) win.HANDLE else c.fd_t;

const Saved = if (is_windows) struct {
    in_mode: win.DWORD,
    out_mode: win.DWORD,
    out_cp: win.UINT,
} else Termios;

const Termios = extern struct {
    t: c.termios,
    glibc_tail_beyond_kernel_termios: [if (builtin.os.tag == .linux) 64 else 0]u8 = undefined,

    comptime {
        if (builtin.os.tag == .linux and @sizeOf(Termios) < 60) @compileError("glibc and musl write a 60-byte struct termios");
    }
};

var active: std.atomic.Value(bool) = .init(false);
var in_fd: Fd = undefined;
var out_fd: Fd = undefined;
var saved: ?Saved = null;
var cleanup: []const u8 = "";
var cleanup_pop: []const u8 = "";
var kitty_pushed: std.atomic.Value(bool) = .init(false);
var enter_buf: [max_string_len]u8 = undefined;
var cleanup_buf: [max_string_len]u8 = undefined;
var cleanup_pop_buf: [max_string_len]u8 = undefined;

fn setStrings(opts: Options) []const u8 {
    const strings = buildStrings(opts, &enter_buf, &cleanup_buf);
    cleanup = strings.cleanup;
    var with_pop = opts;
    const any_flags = 1;
    if (with_pop.kitty_keyboard_flags == null) with_pop.kitty_keyboard_flags = any_flags;
    var scratch: [max_string_len]u8 = undefined;
    cleanup_pop = buildStrings(with_pop, &scratch, &cleanup_pop_buf).cleanup;
    kitty_pushed.store(opts.kitty_keyboard_flags != null, .release);
    return strings.enter;
}

fn cleanupNow() []const u8 {
    return if (kitty_pushed.load(.acquire)) cleanup_pop else cleanup;
}
var handlers_installed = false;
var contained = false;
var saved_err: c.fd_t = -1;
var stdio_read: c.fd_t = -1;

pub const EnterError = error{ NotATerminal, AlreadyActive, WriteFailed, ContainFailed };

pub fn enter(opts: Options) EnterError!void {
    if (active.load(.acquire)) return error.AlreadyActive;
    if (is_windows) try enterWindows(opts.vt_input) else try enterPosix();
    if (!is_windows and opts.contain_stdio != .off) {
        containPosix(opts.contain_stdio) catch {
            _ = c.tcsetattr(in_fd, .FLUSH, &saved.?.t);
            return error.ContainFailed;
        };
    }
    const enter_str = setStrings(opts);
    active.store(true, .release);
    installHandlers();
    if (enter_str.len > 0 and !signal_safe.writeAll(out_fd, enter_str)) {
        restore();
        return error.WriteFailed;
    }
}

pub fn isActive() bool {
    return active.load(.acquire);
}

pub fn outFd() Fd {
    return out_fd;
}

pub fn inFd() Fd {
    return in_fd;
}

pub fn writeOut(bytes: []const u8) error{WriteFailed}!void {
    return writeFd(out_fd, bytes);
}

pub fn writeFd(fd: Fd, bytes: []const u8) error{WriteFailed}!void {
    if (!signal_safe.writeAll(fd, bytes)) return error.WriteFailed;
}

pub fn requestKittyFlags(flags: u8) error{WriteFailed}!void {
    var buf: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    if (kitty_pushed.swap(true, .acq_rel)) {
        w.print("\x1b[={d};1u", .{flags}) catch unreachable;
    } else {
        w.print("\x1b[>{d}u", .{flags}) catch unreachable;
    }
    w.writeAll(kitty_query) catch unreachable;
    try writeOut(w.buffered());
}

pub fn stdioPipe() ?Fd {
    if (is_windows or stdio_read < 0) return null;
    return stdio_read;
}

pub fn flushContained() void {
    if (is_windows) return;
    _ = fflush(null);
}

extern "c" fn fflush(stream: ?*anyopaque) c_int;

const signal_safe = struct {
    fn restore() void {
        if (!active.swap(false, .acq_rel)) return;
        _ = writeAll(out_fd, cleanupNow());
        if (!is_windows) uncontain();
        if (saved) |*s| {
            if (is_windows) {
                _ = SetConsoleMode(in_fd, s.in_mode);
                _ = SetConsoleMode(out_fd, s.out_mode);
                _ = SetConsoleOutputCP(s.out_cp);
            } else {
                _ = c.tcsetattr(in_fd, .FLUSH, &s.t);
            }
        }
    }

    fn restoreBestEffort() void {
        comptime if (max_string_len > posix_pipe_buf_min) @compileError("a writable terminal might not take the whole cleanup at once");
        if (is_windows) return signal_safe.restore();
        if (!active.swap(false, .acq_rel)) return;
        var fds = [_]c.pollfd{.{ .fd = out_fd, .events = c.POLL.OUT, .revents = 0 }};
        if (c.poll(&fds, 1, 200) == 1 and fds[0].revents & c.POLL.OUT != 0) _ = writeAll(out_fd, cleanupNow());
        uncontain();
        if (saved) |*s| {
            _ = c.tcsetattr(in_fd, .NOW, &s.t);
            _ = tcflush(in_fd, TCIFLUSH);
        }
    }

    fn uncontain() void {
        if (!contained) return;
        contained = false;
        _ = c.dup2(out_fd, 1);
        _ = c.dup2(saved_err, 2);
    }

    fn writeAll(fd: Fd, bytes: []const u8) bool {
        var rest = bytes;
        while (rest.len > 0) {
            if (is_windows) {
                var n: win.DWORD = undefined;
                const len: win.DWORD = @intCast(@min(rest.len, std.math.maxInt(win.DWORD)));
                if (WriteFile(fd, rest.ptr, len, &n, null) == .FALSE) return false;
                rest = rest[n..];
            } else {
                const n = c.write(fd, rest.ptr, rest.len);
                if (n < 0) {
                    if (c._errno().* == @backingInt(c.E.INTR)) continue;
                    return false;
                }
                rest = rest[@intCast(n)..];
            }
        }
        return true;
    }

    fn claimTermination(code: u32) bool {
        if (!graceful.load(.acquire)) return false;
        return termination.cmpxchgStrong(0, code, .acq_rel, .acquire) == null;
    }

    fn dieBy(sig: posix.SIG) noreturn {
        const dfl: posix.Sigaction = .{
            .handler = .{ .handler = posix.SIG.DFL },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(sig, &dfl, null);
        var set = posix.sigemptyset();
        posix.sigaddset(&set, sig);
        posix.sigprocmask(posix.SIG.UNBLOCK, &set, null);
        _ = c.raise(sig);
        c._exit(128 + @as(u8, @intCast(@backingInt(sig))));
    }
};

pub const restore = signal_safe.restore;
pub const restoreBestEffort = signal_safe.restoreBestEffort;

const posix_pipe_buf_min = 512;
extern "c" fn tcflush(fd: c.fd_t, queue: c_int) c_int;
const TCIFLUSH: c_int = if (builtin.os.tag == .linux) 0 else 1;

fn enterPosix() EnterError!void {
    var buf: Termios = undefined;
    if (c.tcgetattr(0, &buf.t) != 0) return error.NotATerminal;
    if (c.isatty(1) != 1) return error.NotATerminal;
    in_fd = 0;
    out_fd = 1;
    saved = buf;
    const t = &buf.t;
    t.lflag.ICANON = false;
    t.lflag.ECHO = false;
    t.lflag.ISIG = false;
    t.lflag.IEXTEN = false;
    t.iflag.IXON = false;
    t.iflag.ICRNL = false;
    t.cc[@backingInt(c.V.MIN)] = 1;
    t.cc[@backingInt(c.V.TIME)] = 0;
    if (c.tcsetattr(0, .FLUSH, t) != 0) return error.NotATerminal;
}

fn containPosix(mode: Contain) error{ContainFailed}!void {
    const term = c.fcntl(1, c.F.DUPFD_CLOEXEC, @as(c_int, 3));
    if (term < 0) return error.ContainFailed;
    errdefer _ = c.close(term);
    const err = c.fcntl(2, c.F.DUPFD_CLOEXEC, @as(c_int, 3));
    if (err < 0) return error.ContainFailed;
    errdefer _ = c.close(err);

    var read_end: c.fd_t = -1;
    const target: c.fd_t = switch (mode) {
        .off => unreachable,
        .pipe => blk: {
            var p: [2]c.fd_t = undefined;
            if (c.pipe(&p) != 0) return error.ContainFailed;
            if (!setNonblockCloexec(p[0]) or !setNonblockCloexec(p[1])) {
                _ = c.close(p[0]);
                _ = c.close(p[1]);
                return error.ContainFailed;
            }
            read_end = p[0];
            break :blk p[1];
        },
        .discard => c.open("/dev/null", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }),
    };
    if (target < 0) return error.ContainFailed;
    if (c.dup2(target, 1) < 0 or c.dup2(target, 2) < 0) {
        _ = c.dup2(term, 1);
        _ = c.dup2(err, 2);
        _ = c.close(target);
        if (read_end >= 0) _ = c.close(read_end);
        return error.ContainFailed;
    }
    _ = c.close(target);
    out_fd = term;
    saved_err = err;
    stdio_read = read_end;
    contained = true;
}

fn setNonblockCloexec(fd: c.fd_t) bool {
    if (!setNonblock(fd)) return false;
    return c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) == 0;
}

pub fn setNonblock(fd: c.fd_t) bool {
    const fl = c.fcntl(fd, c.F.GETFL);
    if (fl < 0) return false;
    const nonblock: c_int = @bitCast(@as(u32, @bitCast(c.O{ .NONBLOCK = true })));
    return c.fcntl(fd, c.F.SETFL, fl | nonblock) == 0;
}

pub fn readAvailable(fd: c.fd_t, buf: []u8) ![]u8 {
    var n: usize = 0;
    while (n < buf.len) {
        var fds = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
        if (c.poll(&fds, 1, 0) <= 0) break;
        const k = c.read(fd, buf[n..].ptr, buf.len - n);
        if (k < 0) return error.ReadFailed;
        if (k == 0) break;
        n += @intCast(k);
    }
    return buf[0..n];
}

const caught = if (is_windows) [_]void{} else [_]posix.SIG{ .INT, .TERM, .HUP, .QUIT, .ABRT, .SEGV, .BUS, .ILL, .FPE };
var previous: [caught.len]posix.Sigaction = undefined;

fn installHandlers() void {
    if (handlers_installed) return;
    handlers_installed = true;
    if (is_windows) {
        _ = SetConsoleCtrlHandler(onCtrl, .TRUE);
        return;
    }
    const act: posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    for (caught, &previous) |sig, *prev| {
        posix.sigaction(sig, null, prev);
        if (prev.handler.handler != posix.SIG.IGN) posix.sigaction(sig, &act, null);
    }
}

fn onSignal(sig: posix.SIG) callconv(.c) void {
    signal_safe.restore();
    for (caught, previous) |s, prev| {
        if (s == sig) posix.sigaction(sig, &prev, null);
    }
    _ = c.raise(sig);
}

var termination: std.atomic.Value(u32) = .init(0);
var graceful: std.atomic.Value(bool) = .init(false);
var wake_fd: Fd = undefined;
var graceful_installed = false;
var done_event: if (is_windows) ?win.HANDLE else void = if (is_windows) null else {};

pub fn enableGracefulTermination(wake: Fd) void {
    std.debug.assert(handlers_installed);
    wake_fd = wake;
    graceful.store(true, .release);
    if (graceful_installed) return;
    graceful_installed = true;
    if (is_windows) {
        done_event = CreateEventW(null, .TRUE, .FALSE, null);
        return;
    }
    const act: posix.Sigaction = .{
        .handler = .{ .handler = onTerminate },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    };
    for ([_]posix.SIG{ .TERM, .HUP }) |sig| {
        var cur: posix.Sigaction = undefined;
        posix.sigaction(sig, null, &cur);
        if (cur.handler.handler != posix.SIG.IGN) posix.sigaction(sig, &act, null);
    }
    const alarm_act: posix.Sigaction = .{
        .handler = .{ .handler = onAlarm },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.ALRM, &alarm_act, null);
}

pub fn disableGracefulTermination() void {
    graceful.store(false, .release);
}

const headless_signals = if (is_windows) [_]void{} else [_]posix.SIG{ .INT, .TERM, .HUP, .ALRM };
var headless_previous: [headless_signals.len]posix.Sigaction = undefined;

const CoreCalls = std.atomic.Value(u32);
const max_saving_s = 10;
var no_core_calls: CoreCalls = .init(0);
var core_calls: *const CoreCalls = &no_core_calls;
var core_calls_seen: CoreCalls = .init(0);
var saving_s: std.atomic.Value(u32) = .init(0);
var saving_limit_s: u32 = max_saving_s;

fn startWaiting() void {
    saving_s.store(0, .release);
    core_calls_seen.store(core_calls.load(.acquire), .release);
}

fn waitedLongEnough() bool {
    const calls = core_calls.load(.acquire);
    const inside = calls % 2 == 1;
    const stuck_in_core = inside and core_calls_seen.swap(calls, .acq_rel) == calls;
    if (!inside) core_calls_seen.store(calls, .release);
    return saving_s.fetchAdd(1, .acq_rel) + 1 >= saving_limit_s or stuck_in_core;
}

pub fn enableHeadlessTermination(wake: Fd, calls_odd_inside_the_core: *const CoreCalls) void {
    std.debug.assert(!isActive());
    core_calls = calls_odd_inside_the_core;
    wake_fd = wake;
    graceful.store(true, .release);
    if (is_windows) {
        if (done_event == null) done_event = CreateEventW(null, .TRUE, .FALSE, null);
        _ = SetConsoleCtrlHandler(onHeadlessCtrl, .TRUE);
        return;
    }
    for (headless_signals, &headless_previous) |sig, *prev| {
        const act: posix.Sigaction = .{
            .handler = .{ .handler = if (sig == .ALRM) onHeadlessAlarm else onHeadlessTerminate },
            .mask = posix.sigemptyset(),
            .flags = posix.SA.RESTART,
        };
        posix.sigaction(sig, null, prev);
        if (sig == .ALRM or prev.handler.handler != posix.SIG.IGN) posix.sigaction(sig, &act, null);
    }
}

pub fn disableHeadlessTermination() void {
    graceful.store(false, .release);
    if (is_windows) {
        _ = SetConsoleCtrlHandler(onHeadlessCtrl, .FALSE);
        return;
    }
    for (headless_signals, headless_previous) |sig, prev| {
        if (sig == .ALRM and terminationRequested()) continue;
        posix.sigaction(sig, &prev, null);
    }
}

fn onHeadlessTerminate(sig: posix.SIG) callconv(.c) void {
    const saved_errno = c._errno().*;
    defer c._errno().* = saved_errno;
    if (!signal_safe.claimTermination(@intCast(@backingInt(sig)))) signal_safe.dieBy(sig);
    _ = c.write(wake_fd, "t", 1);
    startWaiting();
    _ = alarm(1);
}

fn onHeadlessAlarm(_: posix.SIG) callconv(.c) void {
    const saved_errno = c._errno().*;
    defer c._errno().* = saved_errno;
    const n = termination.load(.acquire);
    if (n == 0) return;
    if (waitedLongEnough()) signal_safe.dieBy(@fromBackingInt(@intCast(n)));
    _ = alarm(1);
}

pub const for_tests = struct {
    pub fn secondsWaited() u32 {
        return saving_s.load(.acquire);
    }

    pub fn forgetHeadlessTermination() void {
        if (is_windows) return;
        _ = alarm(0);
        posix.sigaction(.ALRM, &headless_previous[headless_signals.len - 1], null);
        termination.store(0, .release);
        saving_s.store(0, .release);
    }
};

pub fn terminationRequested() bool {
    return termination.load(.acquire) != 0;
}

pub fn endRequested() bool {
    return terminationRequested() or hungUp(in_fd);
}

fn hungUp(fd: Fd) bool {
    if (is_windows) return false;
    const hangup_needs_pollin = c.POLL.IN;
    var fds = [1]c.pollfd{.{ .fd = fd, .events = hangup_needs_pollin, .revents = 0 }};
    return c.poll(&fds, 1, 0) > 0 and fds[0].revents & (c.POLL.HUP | c.POLL.ERR) != 0;
}

pub fn reraiseTermination() void {
    const n = termination.load(.acquire);
    if (n == 0) return;
    if (is_windows) {
        if (done_event) |e| _ = SetEvent(e);
        if (n == CTRL_C_EVENT + 1 or n == CTRL_BREAK_EVENT + 1) ExitProcess(STATUS_CONTROL_C_EXIT);
        return;
    }
    _ = alarm(0);
    restore();
    signal_safe.dieBy(@fromBackingInt(@intCast(n)));
}

fn onTerminate(sig: posix.SIG) callconv(.c) void {
    const saved_errno = c._errno().*;
    defer c._errno().* = saved_errno;
    if (!signal_safe.claimTermination(@intCast(@backingInt(sig)))) return onSignal(sig);
    _ = c.write(wake_fd, "t", 1);
    _ = alarm(1);
}

fn onAlarm(_: posix.SIG) callconv(.c) void {
    const n = termination.load(.acquire);
    if (n == 0) return;
    signal_safe.restoreBestEffort();
    signal_safe.dieBy(@fromBackingInt(@intCast(n)));
}

extern "c" fn alarm(seconds: c_uint) c_uint;

pub fn pollable(fd: Fd) bool {
    if (is_windows) return true;
    var fds = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
    if (c.poll(&fds, 1, 0) < 0) return true;
    return fds[0].revents & c.POLL.NVAL == 0;
}

const ENABLE_PROCESSED_INPUT: win.DWORD = 0x0001;
const ENABLE_LINE_INPUT: win.DWORD = 0x0002;
const ENABLE_ECHO_INPUT: win.DWORD = 0x0004;
const ENABLE_WINDOW_INPUT: win.DWORD = 0x0008;
const ENABLE_VIRTUAL_TERMINAL_INPUT: win.DWORD = 0x0200;
const ENABLE_PROCESSED_OUTPUT: win.DWORD = 0x0001;
const ENABLE_VIRTUAL_TERMINAL_PROCESSING: win.DWORD = 0x0004;
const STD_INPUT_HANDLE: win.DWORD = @bitCast(@as(i32, -10));
const STD_OUTPUT_HANDLE: win.DWORD = @bitCast(@as(i32, -11));
const CP_UTF8: win.UINT = 65001;

const CtrlHandler = *const fn (win.DWORD) callconv(.winapi) win.BOOL;

extern "kernel32" fn GetStdHandle(nStdHandle: win.DWORD) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn GetConsoleMode(hConsoleHandle: win.HANDLE, lpMode: *win.DWORD) callconv(.winapi) win.BOOL;
extern "kernel32" fn SetConsoleMode(hConsoleHandle: win.HANDLE, dwMode: win.DWORD) callconv(.winapi) win.BOOL;
extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) win.UINT;
extern "kernel32" fn SetConsoleOutputCP(wCodePageID: win.UINT) callconv(.winapi) win.BOOL;
extern "kernel32" fn SetConsoleCtrlHandler(HandlerRoutine: ?CtrlHandler, Add: win.BOOL) callconv(.winapi) win.BOOL;
extern "kernel32" fn WriteFile(hFile: win.HANDLE, lpBuffer: [*]const u8, nNumberOfBytesToWrite: win.DWORD, lpNumberOfBytesWritten: ?*win.DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) win.BOOL;

fn enterWindows(vt_input: bool) EnterError!void {
    const in = GetStdHandle(STD_INPUT_HANDLE) orelse return error.NotATerminal;
    const out = GetStdHandle(STD_OUTPUT_HANDLE) orelse return error.NotATerminal;
    var in_mode: win.DWORD = undefined;
    var out_mode: win.DWORD = undefined;
    if (GetConsoleMode(in, &in_mode) == .FALSE) return error.NotATerminal;
    if (GetConsoleMode(out, &out_mode) == .FALSE) return error.NotATerminal;
    in_fd = in;
    out_fd = out;
    saved = .{ .in_mode = in_mode, .out_mode = out_mode, .out_cp = GetConsoleOutputCP() };
    const cooked = ENABLE_PROCESSED_INPUT | ENABLE_LINE_INPUT | ENABLE_ECHO_INPUT;
    const vt: win.DWORD = if (vt_input) ENABLE_VIRTUAL_TERMINAL_INPUT else 0;
    const raw_in = (in_mode & ~(cooked | ENABLE_VIRTUAL_TERMINAL_INPUT)) | vt | ENABLE_WINDOW_INPUT;
    if (SetConsoleMode(in, raw_in) == .FALSE) return error.NotATerminal;
    const vt_out = out_mode | ENABLE_PROCESSED_OUTPUT | ENABLE_VIRTUAL_TERMINAL_PROCESSING;
    if (SetConsoleMode(out, vt_out) == .FALSE) {
        _ = SetConsoleMode(in, in_mode);
        return error.NotATerminal;
    }
    _ = SetConsoleOutputCP(CP_UTF8);
}

const CTRL_C_EVENT: win.DWORD = 0;
const CTRL_BREAK_EVENT: win.DWORD = 1;
const CTRL_CLOSE_EVENT: win.DWORD = 2;
const CTRL_LOGOFF_EVENT: win.DWORD = 5;
const CTRL_SHUTDOWN_EVENT: win.DWORD = 6;

extern "kernel32" fn CreateEventW(attrs: ?*anyopaque, manual_reset: win.BOOL, initial: win.BOOL, name: ?[*:0]const u16) callconv(.winapi) ?win.HANDLE;
const STATUS_CONTROL_C_EXIT: win.UINT = 0xC000013A;

extern "kernel32" fn ExitProcess(code: win.UINT) callconv(.winapi) noreturn;
extern "kernel32" fn SetEvent(event: win.HANDLE) callconv(.winapi) win.BOOL;
extern "kernel32" fn WaitForSingleObject(handle: win.HANDLE, ms: win.DWORD) callconv(.winapi) win.DWORD;

fn ctrlTerminates(ctrl: win.DWORD) bool {
    return ctrl == CTRL_CLOSE_EVENT or ctrl == CTRL_LOGOFF_EVENT or ctrl == CTRL_SHUTDOWN_EVENT;
}

fn onCtrl(ctrl: win.DWORD) callconv(.winapi) win.BOOL {
    if (ctrlTerminates(ctrl) and signal_safe.claimTermination(ctrl + 1)) {
        _ = SetEvent(wake_fd);
        if (done_event) |e| _ = WaitForSingleObject(e, 1000);
    }
    signal_safe.restore();
    return .FALSE;
}

fn onHeadlessCtrl(ctrl: win.DWORD) callconv(.winapi) win.BOOL {
    if (!signal_safe.claimTermination(ctrl + 1)) return .FALSE;
    startWaiting();
    _ = SetEvent(wake_fd);
    if (!ctrlTerminates(ctrl)) return .TRUE;
    if (done_event) |e| while (WaitForSingleObject(e, 1000) != 0) if (waitedLongEnough()) break;
    return .FALSE;
}

const testing = std.testing;

fn fakeSession(opts: Options) ![2]c.fd_t {
    var fds: [2]c.fd_t = undefined;
    if (c.pipe(&fds) != 0) return error.PipeFailed;
    out_fd = fds[1];
    saved = null;
    _ = setStrings(opts);
    active.store(true, .release);
    return fds;
}

test "cleanup strings" {
    try testing.expectEqualStrings("\x1b[?1049h\x1b[?25l\x1b[2J\x1b[H\x1b_Ga=d,d=A,q=2\x1b\\", enter_alt);
    try testing.expect(std.mem.find(u8, leave_alt, "a=d,d=A").? < std.mem.find(u8, leave_alt, "\x1b[?1049l").?);
    try testing.expect(std.mem.find(u8, leave_alt, "\x1b[?25h") != null);
    try testing.expect(std.mem.find(u8, leave_alt, "\x1b[0m") != null);
}

test "enter and cleanup strings for each option combination" {
    var eb: [max_string_len]u8 = undefined;
    var cb: [max_string_len]u8 = undefined;
    const Case = struct { opts: Options, enter: []const u8, cleanup: []const u8 };
    const cases = [_]Case{
        .{ .opts = .{ .alt_screen = false }, .enter = "", .cleanup = "" },
        .{ .opts = .{}, .enter = enter_alt, .cleanup = string_terminator ++ leave_alt },
        .{
            .opts = .{ .kitty_keyboard_flags = 15 },
            .enter = enter_alt ++ "\x1b[>15u" ++ "\x1b[?u\x1b[c",
            .cleanup = string_terminator ++ "\x1b[<u" ++ leave_alt,
        },
        .{
            .opts = .{ .focus_events = true },
            .enter = enter_alt ++ "\x1b[?1004h",
            .cleanup = string_terminator ++ "\x1b[?1004l" ++ leave_alt,
        },
        .{
            .opts = .{ .kitty_keyboard_flags = 15, .focus_events = true },
            .enter = enter_alt ++ "\x1b[>15u\x1b[?1004h\x1b[?u\x1b[c",
            .cleanup = string_terminator ++ "\x1b[?1004l\x1b[<u" ++ leave_alt,
        },
        .{
            .opts = .{ .bracketed_paste = true },
            .enter = enter_alt ++ "\x1b[?2004h",
            .cleanup = string_terminator ++ "\x1b[?2004l" ++ leave_alt,
        },
        .{
            .opts = .{ .kitty_keyboard_flags = 15, .focus_events = true, .bracketed_paste = true },
            .enter = enter_alt ++ "\x1b[>15u\x1b[?1004h\x1b[?2004h\x1b[?u\x1b[c",
            .cleanup = string_terminator ++ "\x1b[?2004l\x1b[?1004l\x1b[<u" ++ leave_alt,
        },
        .{
            .opts = .{ .alt_screen = false, .kitty_keyboard_flags = 1 },
            .enter = "\x1b[>1u\x1b[?u\x1b[c",
            .cleanup = string_terminator ++ "\x1b[<u",
        },
    };
    for (cases) |k| {
        const got = buildStrings(k.opts, &eb, &cb);
        try testing.expectEqualStrings(k.enter, got.enter);
        try testing.expectEqualStrings(k.cleanup, got.cleanup);
    }
    const big = buildStrings(.{ .kitty_keyboard_flags = 255, .focus_events = true, .bracketed_paste = true }, &eb, &cb);
    try testing.expect(big.enter.len < max_string_len * 3 / 4 and big.cleanup.len < max_string_len * 3 / 4);
}

test "restore writes the cleanup once and is idempotent" {
    if (is_windows) return error.SkipZigTest;
    const fds = try fakeSession(.{ .kitty_keyboard_flags = 15, .focus_events = true });
    defer _ = c.close(fds[0]);
    defer _ = c.close(fds[1]);
    try testing.expect(isActive());
    restore();
    try testing.expect(!isActive());
    restore();
    restore();
    var buf: [256]u8 = undefined;
    const got = try readAvailable(fds[0], &buf);
    try testing.expectEqualStrings(string_terminator ++ focus_off ++ kitty_pop ++ leave_alt, got);
    try testing.expect(std.mem.find(u8, got, kitty_pop).? < std.mem.find(u8, got, "\x1b[?1049l").?);
    try testing.expect(std.mem.find(u8, got, focus_off).? < std.mem.find(u8, got, "\x1b[?1049l").?);
}

test "requestKittyFlags pushes once, then sets; restore pops what was pushed" {
    if (is_windows) return error.SkipZigTest;
    var buf: [256]u8 = undefined;
    {
        const fds = try fakeSession(.{ .focus_events = true });
        defer _ = c.close(fds[0]);
        defer _ = c.close(fds[1]);
        try requestKittyFlags(15);
        try testing.expectEqualStrings("\x1b[>15u" ++ kitty_query, try readAvailable(fds[0], &buf));
        try requestKittyFlags(15);
        try testing.expectEqualStrings("\x1b[=15;1u" ++ kitty_query, try readAvailable(fds[0], &buf));
        restore();
        try testing.expectEqualStrings(string_terminator ++ focus_off ++ kitty_pop ++ leave_alt, try readAvailable(fds[0], &buf));
    }
    {
        const fds = try fakeSession(.{ .kitty_keyboard_flags = 15 });
        defer _ = c.close(fds[0]);
        defer _ = c.close(fds[1]);
        try requestKittyFlags(15);
        try testing.expectEqualStrings("\x1b[=15;1u" ++ kitty_query, try readAvailable(fds[0], &buf));
        restore();
        try testing.expectEqualStrings(string_terminator ++ kitty_pop ++ leave_alt, try readAvailable(fds[0], &buf));
    }
    {
        const fds = try fakeSession(.{ .focus_events = true });
        defer _ = c.close(fds[0]);
        defer _ = c.close(fds[1]);
        restore();
        try testing.expectEqualStrings(string_terminator ++ focus_off ++ leave_alt, try readAvailable(fds[0], &buf));
    }
}

test "restoreBestEffort gives up on a terminal that stopped reading" {
    if (is_windows) return error.SkipZigTest;
    const fds = try fakeSession(.{ .kitty_keyboard_flags = 15 });
    defer _ = c.close(fds[0]);
    defer _ = c.close(fds[1]);
    const fl = c.fcntl(fds[1], c.F.GETFL);
    try testing.expect(setNonblock(fds[1]));
    const chunk: [4096]u8 = @splat('x');
    while (c.write(fds[1], &chunk, chunk.len) > 0) {}
    while (c.write(fds[1], &chunk, 1) > 0) {}
    _ = c.fcntl(fds[1], c.F.SETFL, fl);

    const t0 = std.Io.Clock.awake.now(testing.io).nanoseconds;
    restoreBestEffort();
    const took = std.Io.Clock.awake.now(testing.io).nanoseconds - t0;
    try testing.expect(!isActive());
    try testing.expect(took >= 150 * std.time.ns_per_ms);
    if (took >= 30 * std.time.ns_per_s) {
        std.debug.print("restoreBestEffort took {d} ms: it should give up after 200 ms\n", .{@divTrunc(took, std.time.ns_per_ms)});
        return error.TestUnexpectedResult;
    }
    restoreBestEffort();
    restore();
}

test "restoreBestEffort writes the cleanup when the terminal reads" {
    if (is_windows) return error.SkipZigTest;
    const fds = try fakeSession(.{});
    defer _ = c.close(fds[0]);
    defer _ = c.close(fds[1]);
    restoreBestEffort();
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(string_terminator ++ leave_alt, try readAvailable(fds[0], &buf));
}

test "raw-only session writes nothing on restore" {
    if (is_windows) return error.SkipZigTest;
    const fds = try fakeSession(.{ .alt_screen = false });
    defer _ = c.close(fds[0]);
    defer _ = c.close(fds[1]);
    restore();
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("", try readAvailable(fds[0], &buf));
}

test "a signal restores, then takes its previous action; crashes are caught" {
    if (is_windows) return error.SkipZigTest;
    var fds: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer _ = c.close(fds[0]);
    const pid = c.fork();
    try testing.expect(pid >= 0);
    if (pid == 0) {
        _ = c.close(fds[0]);
        out_fd = fds[1];
        saved = null;
        _ = setStrings(.{});
        active.store(true, .release);
        handlers_installed = false;
        installHandlers();
        var q: posix.Sigaction = undefined;
        posix.sigaction(.SEGV, null, &q);
        if (q.handler.handler != onSignal) c._exit(2);
        _ = c.raise(.TERM);
        c._exit(3);
    }
    _ = c.close(fds[1]);
    var status: c_int = 0;
    try testing.expectEqual(pid, c.waitpid(pid, &status, 0));
    const st: u32 = @bitCast(status);
    try testing.expect(posix.W.IFSIGNALED(st));
    try testing.expectEqual(posix.SIG.TERM, posix.W.TERMSIG(st));
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(string_terminator ++ leave_alt, try readAvailable(fds[0], &buf));
}

test "claimTermination: only while enabled, and only the first" {
    defer {
        graceful.store(false, .release);
        termination.store(0, .release);
    }
    try testing.expect(!signal_safe.claimTermination(15));
    try testing.expect(!terminationRequested());
    graceful.store(true, .release);
    try testing.expect(signal_safe.claimTermination(15));
    try testing.expect(terminationRequested());
    try testing.expect(!signal_safe.claimTermination(1));
    try testing.expectEqual(@as(u32, 15), termination.load(.acquire));
    disableGracefulTermination();
    try testing.expect(terminationRequested());
}

test "hungUp: only once the other end is closed, unread input or not" {
    if (is_windows) return error.SkipZigTest;
    var fds: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer _ = c.close(fds[0]);
    try testing.expect(!hungUp(fds[0]));
    try testing.expectEqual(@as(isize, 1), c.write(fds[1], "x", 1));
    try testing.expect(!hungUp(fds[0]));
    _ = c.close(fds[1]);
    try testing.expect(hungUp(fds[0]));
}

test "ctrlTerminates: close, logoff and shutdown, not Ctrl-C or Ctrl-Break" {
    try testing.expect(ctrlTerminates(CTRL_CLOSE_EVENT));
    try testing.expect(ctrlTerminates(CTRL_LOGOFF_EVENT));
    try testing.expect(ctrlTerminates(CTRL_SHUTDOWN_EVENT));
    try testing.expect(!ctrlTerminates(CTRL_C_EVENT));
    try testing.expect(!ctrlTerminates(CTRL_BREAK_EVENT));
}

const GracefulChild = struct {
    status: u32,
    term: []u8,
    wake: []u8,
};

fn runGraceful(body: *const fn (report: c.fd_t) void, term_buf: []u8, wake_buf: []u8) !GracefulChild {
    var term: [2]c.fd_t = undefined;
    var wake: [2]c.fd_t = undefined;
    if (c.pipe(&term) != 0 or c.pipe(&wake) != 0) return error.PipeFailed;
    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = c.close(term[0]);
        _ = c.close(wake[0]);
        out_fd = term[1];
        saved = null;
        _ = setStrings(.{});
        active.store(true, .release);
        handlers_installed = false;
        graceful_installed = false;
        installHandlers();
        enableGracefulTermination(wake[1]);
        body(wake[1]);
        c._exit(3);
    }
    _ = c.close(term[1]);
    _ = c.close(wake[1]);
    defer _ = c.close(term[0]);
    defer _ = c.close(wake[0]);
    var status: c_int = 0;
    if (c.waitpid(pid, &status, 0) != pid) return error.WaitFailed;
    return .{ .status = @bitCast(status), .term = try readToEof(term[0], term_buf), .wake = try readToEof(wake[0], wake_buf) };
}

fn expectKilledBy(sig: posix.SIG, status: u32) !void {
    try testing.expect(posix.W.IFSIGNALED(status));
    try testing.expectEqual(sig, posix.W.TERMSIG(status));
}

test "graceful SIGTERM: recorded, wakes the loop, then the re-raise ends by it" {
    if (is_windows) return error.SkipZigTest;
    var tb: [256]u8 = undefined;
    var wb: [64]u8 = undefined;
    const r = try runGraceful(struct {
        fn body(report: c.fd_t) void {
            _ = c.raise(.TERM);
            const ok = terminationRequested() and isActive();
            _ = c.write(report, if (ok) "|ok" else "|bad", if (ok) 3 else 4);
            reraiseTermination();
        }
    }.body, &tb, &wb);
    try expectKilledBy(.TERM, r.status);
    try testing.expectEqualStrings("t|ok", r.wake);
    try testing.expectEqualStrings(string_terminator ++ leave_alt, r.term);
}

test "graceful termination: a core's interrupted syscalls restart" {
    if (is_windows) return error.SkipZigTest;
    var tb: [256]u8 = undefined;
    var wb: [64]u8 = undefined;
    const r = try runGraceful(struct {
        fn body(report: c.fd_t) void {
            for ([_]posix.SIG{ .TERM, .HUP }) |sig| {
                var act: posix.Sigaction = undefined;
                posix.sigaction(sig, null, &act);
                const restarts = act.handler.handler == onTerminate and act.flags & posix.SA.RESTART != 0;
                _ = c.write(report, if (restarts) "|restart" else "|eintr", if (restarts) 8 else 6);
            }
        }
    }.body, &tb, &wb);
    try testing.expectEqualStrings("|restart|restart", r.wake);
}

test "graceful SIGHUP: a second termination signal ends at once" {
    if (is_windows) return error.SkipZigTest;
    var tb: [256]u8 = undefined;
    var wb: [64]u8 = undefined;
    const r = try runGraceful(struct {
        fn body(report: c.fd_t) void {
            _ = c.raise(.HUP);
            _ = c.write(report, "|1", 2);
            _ = c.raise(.TERM);
            _ = c.write(report, "|2", 2);
        }
    }.body, &tb, &wb);
    try expectKilledBy(.TERM, r.status);
    try testing.expectEqualStrings("t|1", r.wake);
    try testing.expectEqualStrings(string_terminator ++ leave_alt, r.term);
}

test "graceful termination: a loop that doesn't finish dies by the signal after the alarm" {
    if (is_windows) return error.SkipZigTest;
    var tb: [256]u8 = undefined;
    var wb: [64]u8 = undefined;
    const r = try runGraceful(struct {
        fn body(_: c.fd_t) void {
            _ = c.raise(.TERM);
            while (true) _ = pause();
        }
    }.body, &tb, &wb);
    try expectKilledBy(.TERM, r.status);
    try testing.expectEqualStrings("t", r.wake);
    try testing.expectEqualStrings(string_terminator ++ leave_alt, r.term);
}

test "graceful termination disabled: SIGTERM restores and ends at once" {
    if (is_windows) return error.SkipZigTest;
    var tb: [256]u8 = undefined;
    var wb: [64]u8 = undefined;
    const r = try runGraceful(struct {
        fn body(report: c.fd_t) void {
            disableGracefulTermination();
            _ = c.raise(.TERM);
            _ = c.write(report, "|after", 6);
        }
    }.body, &tb, &wb);
    try expectKilledBy(.TERM, r.status);
    try testing.expectEqualStrings("", r.wake);
    try testing.expectEqualStrings(string_terminator ++ leave_alt, r.term);
}

extern "c" fn pause() c_int;

var test_core_calls: CoreCalls = .init(0);

fn runHeadless(body: *const fn (wake: c.fd_t) void, buf: []u8) !struct { u32, []u8 } {
    var wake: [2]c.fd_t = undefined;
    if (c.pipe(&wake) != 0) return error.PipeFailed;
    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = c.close(wake[0]);
        const dfl: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
        for ([_]posix.SIG{ .INT, .TERM, .HUP }) |sig| posix.sigaction(sig, &dfl, null);
        enableHeadlessTermination(wake[1], &test_core_calls);
        body(wake[1]);
        c._exit(3);
    }
    _ = c.close(wake[1]);
    defer _ = c.close(wake[0]);
    var status: c_int = 0;
    if (c.waitpid(pid, &status, 0) != pid) return error.WaitFailed;
    return .{ @bitCast(status), try readToEof(wake[0], buf) };
}

test "headless termination: SIGINT is recorded and wakes the loop; the re-raise ends by it" {
    if (is_windows) return error.SkipZigTest;
    var buf: [64]u8 = undefined;
    const status, const wake = try runHeadless(struct {
        fn body(report: c.fd_t) void {
            _ = c.raise(.INT);
            _ = c.write(report, if (terminationRequested()) "|ok" else "|no", 3);
            disableHeadlessTermination();
            reraiseTermination();
        }
    }.body, &buf);
    try expectKilledBy(.INT, status);
    try testing.expectEqualStrings("t|ok", wake);
}

test "headless termination: a second signal ends at once" {
    if (is_windows) return error.SkipZigTest;
    var buf: [64]u8 = undefined;
    const second, const wake = try runHeadless(struct {
        fn body(report: c.fd_t) void {
            _ = c.raise(.HUP);
            _ = c.write(report, "|1", 2);
            _ = c.raise(.INT);
            _ = c.write(report, "|2", 2);
        }
    }.body, &buf);
    try expectKilledBy(.INT, second);
    try testing.expectEqualStrings("t|1", wake);

}

test "headless termination: a core that doesn't return ends the process, however long saving may take" {
    if (is_windows) return error.SkipZigTest;
    var buf: [64]u8 = undefined;
    for ([_]*const fn (c.fd_t) void{
        struct {
            fn before(_: c.fd_t) void {
                saving_limit_s = std.math.maxInt(u32);
                test_core_calls.store(1, .release);
                _ = c.raise(.TERM);
                while (true) _ = pause();
            }
        }.before,
        struct {
            fn after(_: c.fd_t) void {
                saving_limit_s = std.math.maxInt(u32);
                _ = c.raise(.TERM);
                disableHeadlessTermination();
                test_core_calls.store(1, .release);
                while (true) _ = pause();
            }
        }.after,
    }) |body| {
        const stuck, _ = try runHeadless(body, &buf);
        try expectKilledBy(.TERM, stuck);
    }
}

test "headless termination: saving outlives the core's limit, also between core calls, but not its own" {
    if (is_windows) return error.SkipZigTest;
    var buf: [64]u8 = undefined;
    const status, const wake = try runHeadless(struct {
        fn body(report: c.fd_t) void {
            saving_limit_s = std.math.maxInt(u32);
            test_core_calls.store(1, .release);
            _ = c.raise(.TERM);
            test_core_calls.store(3, .release);
            _ = c.raise(.ALRM);
            test_core_calls.store(4, .release);
            for (0..max_saving_s) |_| _ = c.raise(.ALRM);
            _ = c.write(report, "|alive", 6);
            saving_limit_s = for_tests.secondsWaited() + 1;
            while (true) _ = pause();
        }
    }.body, &buf);
    try expectKilledBy(.TERM, status);
    try testing.expectEqualStrings("t|alive", wake);
}

test "headless termination, disabled again: the signals do what they did before" {
    if (is_windows) return error.SkipZigTest;
    var fds: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer for (fds) |fd| {
        _ = c.close(fd);
    };
    var before: [headless_signals.len]posix.Sigaction = undefined;
    for (headless_signals, &before) |sig, *b| posix.sigaction(sig, null, b);
    enableHeadlessTermination(fds[1], &test_core_calls);
    disableHeadlessTermination();
    for (headless_signals, before) |sig, b| {
        var now: posix.Sigaction = undefined;
        posix.sigaction(sig, null, &now);
        try testing.expectEqual(b.handler.handler, now.handler.handler);
    }
}

test "restore without a session does nothing" {
    try testing.expect(!isActive());
    restore();
    try testing.expect(!isActive());
}

test "enter fails cleanly without a terminal" {
    if (is_windows) return error.SkipZigTest;
    if (c.isatty(0) == 1 and c.isatty(1) == 1) return error.SkipZigTest;
    try testing.expectError(error.NotATerminal, enter(.{}));
    try testing.expect(!isActive());
}

test "pollable: a pipe is, a closed fd is not" {
    if (is_windows) return error.SkipZigTest;
    var fds: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer _ = c.close(fds[1]);
    try testing.expect(pollable(fds[0]));
    _ = c.close(fds[0]);
    try testing.expect(!pollable(fds[0]));
}

extern "c" fn printf(format: [*:0]const u8, ...) c_int;

fn readToEof(fd: c.fd_t, buf: []u8) ![]u8 {
    var len: usize = 0;
    while (len < buf.len) {
        const n = c.read(fd, buf[len..].ptr, buf.len - len);
        if (n < 0) {
            if (c._errno().* == @backingInt(c.E.INTR)) continue;
            return error.ReadFailed;
        }
        if (n == 0) break;
        len += @intCast(n);
    }
    return buf[0..len];
}

fn runContained(mode: Contain, term_buf: []u8, drained_buf: []u8) !struct { term: []u8, drained: []u8 } {
    var term: [2]c.fd_t = undefined;
    var fwd: [2]c.fd_t = undefined;
    if (c.pipe(&term) != 0 or c.pipe(&fwd) != 0) return error.PipeFailed;
    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = c.close(term[0]);
        _ = c.close(fwd[0]);
        if (c.dup2(term[1], 1) < 0 or c.dup2(term[1], 2) < 0) c._exit(10);
        _ = c.close(term[1]);
        saved = null;
        containPosix(mode) catch c._exit(11);
        _ = setStrings(.{});
        active.store(true, .release);
        if (outFd() == 1) c._exit(12);
        if ((stdioPipe() != null) != (mode == .pipe)) c._exit(13);

        _ = printf("printf-text\n");
        _ = c.write(2, "err-text\n", 9);
        flushContained();
        if (stdioPipe()) |r| {
            var buf: [256]u8 = undefined;
            const n = c.read(r, &buf, buf.len);
            if (n > 0) _ = c.write(fwd[1], &buf, @intCast(n));
        }
        restore();
        restore();
        _ = c.write(1, "after1\n", 7);
        _ = c.write(2, "after2\n", 7);
        _ = printf("after3\n");
        _ = fflush(null);
        c._exit(0);
    }
    _ = c.close(term[1]);
    _ = c.close(fwd[1]);
    defer _ = c.close(term[0]);
    defer _ = c.close(fwd[0]);
    var status: c_int = 0;
    if (c.waitpid(pid, &status, 0) != pid) return error.WaitFailed;
    const st: u32 = @bitCast(status);
    try testing.expect(posix.W.IFEXITED(st));
    try testing.expectEqual(@as(u32, 0), posix.W.EXITSTATUS(st));
    return .{ .term = try readToEof(term[0], term_buf), .drained = try readToEof(fwd[0], drained_buf) };
}

test "contain_stdio pipe: stdio goes to the pipe, never the terminal; restore puts it back" {
    if (is_windows) return error.SkipZigTest;
    var tb: [512]u8 = undefined;
    var db: [512]u8 = undefined;
    const r = try runContained(.pipe, &tb, &db);
    try testing.expectEqualStrings(string_terminator ++ leave_alt ++ "after1\nafter2\nafter3\n", r.term);
    try testing.expectEqualStrings("err-text\nprintf-text\n", r.drained);
}

test "contain_stdio pipe: a flood nobody drains is dropped, not waited on" {
    if (is_windows) return error.SkipZigTest;
    const pid = c.fork();
    try testing.expect(pid >= 0);
    if (pid == 0) {
        containPosix(.pipe) catch c._exit(11);
        const dfl: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
        posix.sigaction(.ALRM, &dfl, null);
        _ = alarm(30);
        const chunk: [4096]u8 = @splat('x');
        for (0..1024) |_| _ = c.write(1, &chunk, chunk.len);
        c._exit(0);
    }
    var status: c_int = 0;
    try testing.expectEqual(pid, c.waitpid(pid, &status, 0));
    const st: u32 = @bitCast(status);
    try testing.expect(posix.W.IFEXITED(st));
    try testing.expectEqual(@as(u32, 0), posix.W.EXITSTATUS(st));
}

test "contain_stdio discard: stdio is dropped; restore puts it back" {
    if (is_windows) return error.SkipZigTest;
    var tb: [512]u8 = undefined;
    var db: [512]u8 = undefined;
    const r = try runContained(.discard, &tb, &db);
    try testing.expectEqualStrings(string_terminator ++ leave_alt ++ "after1\nafter2\nafter3\n", r.term);
    try testing.expectEqualStrings("", r.drained);
}
