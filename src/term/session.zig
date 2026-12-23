//! The terminal session: raw mode and (optionally) the alternate screen with
//! a hidden cursor, and a restore that works from anywhere: normal exit, a
//! signal handler, the panic handler, or a Windows console control handler.
//!
//! Process-wide by nature (signal handlers can't take a context), so the
//! state is global and there is at most one session.
//!
//! `restore` is idempotent and async-signal-safe: one atomic swap, one
//! pre-built byte string written with `write(2)` (`WriteFile` on Windows),
//! then `tcsetattr` (`SetConsoleMode`). The byte string deletes every kitty
//! image on the alternate screen (`a=d,d=A`): temui owns the alt screen, and
//! its image store is separate from the main screen's, so no id registry is
//! needed. Renderers still delete only their own ids in `clear`.
//!
//! With `contain_stdio` (POSIX), session output goes to a private
//! duplicate of fd 1, and fds 1 and 2 are pointed at a pipe (or
//! `/dev/null`), so a core's `printf` never lands on the screen. `restore`
//! puts fds 1 and 2 back (`dup2`, async-signal-safe) so panics, signal
//! traces and the exit summary reach the terminal. Windows doesn't redirect:
//! CRT-level core output may reach the console (D13).
//!
//! SIGKILL can't be caught; `reset` recovers the terminal (see README).

const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;
const c = std.c;
const posix = std.posix;
const win = std.os.windows;

/// Alternate screen on, cursor hidden, screen cleared and homed, then every
/// kitty placement there deleted, so a fresh start never shows stale images.
const enter_alt = "\x1b[?1049h\x1b[?25l\x1b[2J\x1b[H\x1b_Ga=d,d=A,q=2\x1b\\";
/// Kitty images on the alt screen deleted, SGR reset, cursor shown, alt
/// screen left.
const leave_alt = "\x1b_Ga=d,d=A,q=2\x1b\\\x1b[0m\x1b[?25h\x1b[?1049l";

/// String terminator. Leads every cleanup string, so a kitty image
/// sequence cut off mid-write (a crash, a signal) is closed and the rest of
/// the cleanup is read as commands, not as image data.
const string_terminator = "\x1b\\";
/// Focus reporting (`CSI I` / `CSI O`) on and off.
const focus_on = "\x1b[?1004h";
const focus_off = "\x1b[?1004l";
/// Bracketed paste on and off: a paste arrives between `CSI 200 ~` and
/// `CSI 201 ~`, so it can be told from typed keys.
const paste_on = "\x1b[?2004h";
const paste_off = "\x1b[?2004l";
/// Pops the kitty keyboard flags pushed at `enter`.
const kitty_pop = "\x1b[<u";
/// Asks for the current kitty keyboard flags, then sends DA1 as a sentinel:
/// a terminal that doesn't know the protocol answers only the DA1.
pub const kitty_query = "\x1b[?u\x1b[c";

pub const Options = struct {
    /// Enter the alternate screen and hide the cursor; otherwise only raw
    /// mode (e.g. for terminal detection).
    alt_screen: bool = true,
    /// Keep the process's own stdout/stderr off the terminal (POSIX; a
    /// no-op on Windows).
    contain_stdio: Contain = .off,
    /// Push these kitty keyboard protocol flags (`CSI > flags u`) after
    /// entering the alternate screen, then query them (`kitty_query`); pop
    /// them on restore. POSIX terminals.
    kitty_keyboard_flags: ?u8 = null,
    /// Turn on focus reporting; off again on restore. POSIX terminals.
    focus_events: bool = false,
    /// Turn on bracketed paste; off again on restore. POSIX terminals.
    bracketed_paste: bool = false,
    /// Windows: deliver console input as VT sequences
    /// (`ENABLE_VIRTUAL_TERMINAL_INPUT`). Off, `ReadConsoleInputW` returns
    /// `KEY_EVENT` records with virtual-key codes, key-down and key-up.
    vt_input: bool = true,
};

/// The bytes `enter` writes and the cleanup `restore` writes.
const Strings = struct {
    enter: []const u8,
    cleanup: []const u8,
};

/// Longest output of `buildStrings`, with room to spare.
const max_string_len = 128;

/// Builds the enter and cleanup strings for `opts` into the buffers.
/// Enter: alternate screen, kitty push, focus on, paste on, kitty query.
/// Cleanup, in reverse: paste off, focus off, kitty pop, alternate screen
/// left, after a leading `string_terminator` (none when there is nothing
/// to clean up).
fn buildStrings(opts: Options, enter_out: *[max_string_len]u8, cleanup_out: *[max_string_len]u8) Strings {
    var e: std.Io.Writer = .fixed(enter_out);
    var x: std.Io.Writer = .fixed(cleanup_out);
    // Fixed parts, bounded well below `max_string_len`: the writes can't fail.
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
    /// fds 1 and 2 stay on the terminal.
    off,
    /// fds 1 and 2 go to a pipe; the caller drains `stdioPipe()` (into the
    /// log) and calls `flushContained` before `restore`.
    pipe,
    /// fds 1 and 2 go to `/dev/null` (logging disabled).
    discard,
};

pub const Fd = if (is_windows) win.HANDLE else c.fd_t;

const Saved = if (is_windows) struct {
    in_mode: win.DWORD,
    out_mode: win.DWORD,
    out_cp: win.UINT,
} else Termios;

/// libc's `struct termios`, with room to spare. On Linux, `std.c.termios`
/// is the kernel's layout (`NCCS` 19, 44 bytes), but glibc and musl use
/// `NCCS` 32 (60 bytes), so `tcgetattr` into a bare `c.termios` writes 16
/// bytes past it. On x86_64 Debug builds that overwrote `enter`'s stack
/// frame and crashed. The fields temui touches (the flags and `cc[VMIN]`,
/// `cc[VTIME]`) are at the same offsets in both layouts; pass `&x.t`.
const Termios = extern struct {
    t: c.termios,
    glibc_tail_beyond_kernel_termios: [if (builtin.os.tag == .linux) 64 else 0]u8 = undefined,

    comptime {
        // glibc and musl's struct termios on the arches temui targets.
        if (builtin.os.tag == .linux and @sizeOf(Termios) < 60) @compileError("glibc and musl write a 60-byte struct termios");
    }
};

/// Global session state. `active` gates `restore`; the rest is written by
/// `enter` before `active` is set and before any handler is installed.
var active: std.atomic.Value(bool) = .init(false);
var in_fd: Fd = undefined;
var out_fd: Fd = undefined;
var saved: ?Saved = null;
var cleanup: []const u8 = "";
/// `cleanup` with the kitty pop, for once `requestKittyFlags` has pushed
/// flags that `enter` didn't.
var cleanup_pop: []const u8 = "";
/// Whether kitty keyboard flags are pushed: `restore` then writes
/// `cleanup_pop`.
var kitty_pushed: std.atomic.Value(bool) = .init(false);
/// `buildStrings` output, kept for the life of the process: `cleanup`
/// and `cleanup_pop` point into it, and signal handlers read it.
var enter_buf: [max_string_len]u8 = undefined;
var cleanup_buf: [max_string_len]u8 = undefined;
var cleanup_pop_buf: [max_string_len]u8 = undefined;

/// Builds the strings for `opts` into the buffers above and sets
/// `cleanup`, `cleanup_pop` and `kitty_pushed`. Returns the enter string.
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
/// Containment state (POSIX): set by `enter` before `active`, cleared by
/// `restore`. `saved_err` is a duplicate of the original fd 2; `out_fd` is
/// then the private duplicate of the original fd 1.
var contained = false;
var saved_err: c.fd_t = -1;
var stdio_read: c.fd_t = -1;

pub const EnterError = error{ NotATerminal, AlreadyActive, WriteFailed, ContainFailed };

/// Puts the terminal into raw mode: no echo, no line buffering, no signals
/// from keys (ISIG off, so Ctrl-C arrives as byte 0x03), and with
/// `alt_screen`, the alternate screen with a hidden cursor. Installs
/// handlers for termination signals and crashes (`caught`; Windows: a
/// console control handler) that restore and then hand the signal to its
/// previous action. Undo with `restore`.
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

/// Whether a session is active (entered and not yet restored).
pub fn isActive() bool {
    return active.load(.acquire);
}

/// Where session output goes: the terminal (the private duplicate of fd 1
/// under containment). Valid while a session is active.
pub fn outFd() Fd {
    return out_fd;
}

/// Where session input comes from: stdin (Windows: the console input
/// handle). Valid while a session is active.
pub fn inFd() Fd {
    return in_fd;
}

/// Writes all of `bytes` to `outFd()`, retrying short writes and EINTR.
pub fn writeOut(bytes: []const u8) error{WriteFailed}!void {
    return writeFd(out_fd, bytes);
}

/// Writes all of `bytes` to `fd`, retrying short writes and EINTR.
pub fn writeFd(fd: Fd, bytes: []const u8) error{WriteFailed}!void {
    if (!signal_safe.writeAll(fd, bytes)) return error.WriteFailed;
}

/// Asks the terminal for the kitty keyboard protocol again (a recheck
/// before game mode, item 06), then sends `kitty_query`. Pushes `flags` if
/// none are pushed yet, and from then on `restore` pops them. Otherwise
/// sets them on the entry already pushed (`CSI = flags ; 1 u`), so repeated
/// rechecks never grow the stack. POSIX, with a session active.
pub fn requestKittyFlags(flags: u8) error{WriteFailed}!void {
    var buf: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    // Marked first: a pop with nothing pushed only empties the stack.
    if (kitty_pushed.swap(true, .acq_rel)) {
        w.print("\x1b[={d};1u", .{flags}) catch unreachable;
    } else {
        w.print("\x1b[>{d}u", .{flags}) catch unreachable;
    }
    w.writeAll(kitty_query) catch unreachable;
    try writeOut(w.buffered());
}

/// The non-blocking read end of the containment pipe (`contain_stdio =
/// .pipe`), or null. The caller drains it and owns it after `restore`.
pub fn stdioPipe() ?Fd {
    if (is_windows or stdio_read < 0) return null;
    return stdio_read;
}

/// Flushes C stdio buffers (a core's stdout is block-buffered when fd 1 is
/// a pipe) into the containment pipe. Call before `restore`, then drain the
/// pipe once more, so buffered core output lands in the log rather than on
/// the restored terminal. Not async-signal-safe.
pub fn flushContained() void {
    if (is_windows) return;
    _ = fflush(null);
}

extern "c" fn fflush(stream: ?*anyopaque) c_int;

const signal_safe = struct {
    /// Undoes `enter`: writes the cleanup bytes, puts fds 1 and 2 back on the
    /// terminal (under containment) and restores the saved terminal modes.
    /// Idempotent; safe to call from a signal handler, the panic handler, or
    /// with no session (does nothing).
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
                // FLUSH: unread replies and keys don't spill into the shell.
                _ = c.tcsetattr(in_fd, .FLUSH, &s.t);
            }
        }
    }

    /// `restore` for a watchdog that gave up on a stuck loop (item 06), which
    /// must not hang too. POSIX: writes the cleanup only if the terminal takes
    /// output within 200 ms (a terminal that stopped reading would block the
    /// write forever), restores the terminal modes at once (`TCSANOW`; the
    /// `FLUSH` in `restore` waits for output to drain) and then discards unread
    /// input. Never sets `O_NONBLOCK`, which is shared with the shell's tty
    /// description. Async-signal-safe. Windows: `restore`.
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

    /// Puts fds 1 and 2 back on the terminal if `enter` contained them. POSIX;
    /// async-signal-safe (only `dup2`), for `restore` and `restoreBestEffort`.
    fn uncontain() void {
        if (!contained) return;
        contained = false;
        _ = c.dup2(out_fd, 1);
        _ = c.dup2(saved_err, 2);
    }

    /// Writes all of `bytes`, retrying on EINTR and short writes. Returns false
    /// if the descriptor failed. Async-signal-safe.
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

    /// Takes `code` as the termination to handle gracefully, if graceful
    /// termination is on and none was taken yet. Async-signal-safe.
    fn claimTermination(code: u32) bool {
        if (!graceful.load(.acquire)) return false;
        return termination.cmpxchgStrong(0, code, .acq_rel, .acquire) == null;
    }

    /// Raises `sig` with its default action. Async-signal-safe.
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
/// 0 on Linux, 1 on macOS and the BSDs.
const TCIFLUSH: c_int = if (builtin.os.tag == .linux) 0 else 1;

// ---------------------------------------------------------------- POSIX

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

/// Moves terminal output to a private fd and points fds 1 and 2 at a pipe
/// or `/dev/null`. On error nothing has changed.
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
            // Read end: temui's, never blocks the loop. Write end: the
            // core's; a flood drops output (EAGAIN) instead of blocking it.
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
    // dup2 clears close-on-exec on 1 and 2, as for ordinary stdio.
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

/// Adds `O_NONBLOCK` to `fd`'s status flags. POSIX. False if `fcntl`
/// failed.
pub fn setNonblock(fd: c.fd_t) bool {
    const fl = c.fcntl(fd, c.F.GETFL);
    if (fl < 0) return false;
    const nonblock: c_int = @bitCast(@as(u32, @bitCast(c.O{ .NONBLOCK = true })));
    return c.fcntl(fd, c.F.SETFL, fl | nonblock) == 0;
}

/// Reads what `fd` holds now, up to `buf.len`, without blocking: the bytes
/// a test's fake terminal was sent. POSIX.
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

/// Termination requests, and crashes (a fault in a libretro core, `abort`).
const caught = if (is_windows) [_]void{} else [_]posix.SIG{ .INT, .TERM, .HUP, .QUIT, .ABRT, .SEGV, .BUS, .ILL, .FPE };
/// The action each `caught` signal had before (default, or Zig's segfault
/// handler that prints a stack trace).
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
        // An ignored signal (SIGHUP under nohup) stays ignored.
        if (prev.handler.handler != posix.SIG.IGN) posix.sigaction(sig, &act, null);
    }
}

fn onSignal(sig: posix.SIG) callconv(.c) void {
    signal_safe.restore();
    // Hand the signal on to the previous action: blocked until this handler
    // returns, then delivered, so a crash still prints its trace (on the
    // restored screen) and the exit status says which signal it was.
    for (caught, previous) |s, prev| {
        if (s == sig) posix.sigaction(sig, &prev, null);
    }
    _ = c.raise(sig);
}

// ---------------------------------------------------------------- graceful termination
//
// SIGTERM and SIGHUP (Windows: console close, logoff, shutdown) can end the
// run gracefully, so the game's saves are written. While enabled, the first
// one only records itself (`termination`), wakes the loop (`wake_fd`) and,
// on POSIX, arms a 1 s `alarm`. The loop then tears down as on quit, and
// `main` ends with `reraiseTermination`, so the exit status still names the
// signal. A second termination signal, or the alarm (a loop stuck in a
// core), takes today's path: restore and die at once. Crash signals never
// come here.
//
// A headless run has no session: `enableHeadlessTermination` does the same
// for it, for SIGINT (Ctrl-C) too.

/// The termination being handled: a POSIX signal number, or a Windows
/// console control type plus one; 0 for none. Set once, by the handler.
var termination: std.atomic.Value(u32) = .init(0);
/// Whether a termination is handled gracefully (`enableGracefulTermination`).
var graceful: std.atomic.Value(bool) = .init(false);
/// Where the loop is woken: its self-pipe's write end (POSIX) or an event
/// (Windows). Written before `graceful` is set.
var wake_fd: Fd = undefined;
var graceful_installed = false;
/// Windows: set by `reraiseTermination` once the teardown is done; the
/// console handler waits on it.
var done_event: if (is_windows) ?win.HANDLE else void = if (is_windows) null else {};

/// Makes SIGTERM and SIGHUP (Windows: console close, logoff, shutdown)
/// graceful from now on: the first wakes the loop through `wake` (a byte
/// written to a pipe on POSIX, `SetEvent` on Windows) and
/// `terminationRequested` turns true. Call with a session active; undo with
/// `disableGracefulTermination` before `wake` is closed. A signal that was
/// ignored (SIGHUP under nohup) stays ignored.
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
        // The handler returns: restart the core's interrupted syscalls, as
        // for SIGWINCH. The loop's `poll` still wakes on the pipe.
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

/// From now on a termination signal restores and ends the process at once
/// (a termination already taken stays recorded). Call before the wake fd
/// is closed.
pub fn disableGracefulTermination() void {
    graceful.store(false, .release);
}

/// What ends a run without a terminal session.
const headless_signals = if (is_windows) [_]void{} else [_]posix.SIG{ .INT, .TERM, .HUP, .ALRM };
/// Their actions before `enableHeadlessTermination`.
var headless_previous: [headless_signals.len]posix.Sigaction = undefined;

/// As `enableGracefulTermination`, for a run without a terminal session,
/// where Ctrl-C is a signal too: SIGINT, SIGTERM and SIGHUP (Windows:
/// Ctrl-C, Ctrl-Break, console close, logoff and shutdown). A second one
/// ends the process at once. Undo with `disableHeadlessTermination` before
/// `wake` is closed.
pub fn enableHeadlessTermination(wake: Fd) void {
    std.debug.assert(!isActive());
    wake_fd = wake;
    graceful.store(true, .release);
    if (is_windows) {
        if (done_event == null) done_event = CreateEventW(null, .TRUE, .FALSE, null);
        _ = SetConsoleCtrlHandler(onHeadlessCtrl, .TRUE);
        return;
    }
    for (headless_signals, &headless_previous) |sig, *prev| {
        const act: posix.Sigaction = .{
            .handler = .{ .handler = if (sig == .ALRM) onAlarm else onHeadlessTerminate },
            .mask = posix.sigemptyset(),
            // As in `enableGracefulTermination`.
            .flags = if (sig == .ALRM) 0 else posix.SA.RESTART,
        };
        posix.sigaction(sig, null, prev);
        if (sig == .ALRM or prev.handler.handler != posix.SIG.IGN) posix.sigaction(sig, &act, null);
    }
}

/// Puts the actions from before `enableHeadlessTermination` back. A
/// termination already taken stays recorded, and its alarm set.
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
    // A full pipe: a wake is pending already.
    _ = c.write(wake_fd, "t", 1);
    _ = alarm(1);
}

/// Whether a termination signal (Windows: a console close) asked the run
/// to end. The loop stops at once and tears down; `main` then calls
/// `reraiseTermination`.
pub fn terminationRequested() bool {
    return termination.load(.acquire) != 0;
}

/// Whether the run has to end because of something outside it: a
/// termination signal, or the terminal having hung up. A read or a write can
/// fail on a terminal that is gone just before its SIGHUP arrives, so the
/// loop's owner asks this about an error, to end gracefully all the same.
/// Call with a session active.
pub fn endRequested() bool {
    return terminationRequested() or hungUp(in_fd);
}

/// Windows: false (a console close is a termination).
fn hungUp(fd: Fd) bool {
    if (is_windows) return false;
    const hangup_needs_pollin = c.POLL.IN;
    var fds = [1]c.pollfd{.{ .fd = fd, .events = hangup_needs_pollin, .revents = 0 }};
    return c.poll(&fds, 1, 0) > 0 and fds[0].revents & (c.POLL.HUP | c.POLL.ERR) != 0;
}

/// Ends the process by the termination it took, after the teardown: the
/// terminal restored, the signal's default action restored and the signal
/// raised, so the exit status names it. Windows: tells the console
/// handler the teardown is done (it then lets the process end) and
/// returns. Without a termination, does nothing.
pub fn reraiseTermination() void {
    const n = termination.load(.acquire);
    if (n == 0) return;
    if (is_windows) {
        if (done_event) |e| _ = SetEvent(e);
        // Its handler has returned, so the process ends here, with the
        // status that Ctrl-C's default gives.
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
    // A full pipe: a wake is pending already.
    _ = c.write(wake_fd, "t", 1);
    _ = alarm(1);
}

/// The graceful teardown didn't finish within the second: restore (without
/// blocking on a terminal that stopped reading) and die by the signal.
fn onAlarm(_: posix.SIG) callconv(.c) void {
    const n = termination.load(.acquire);
    if (n == 0) return;
    signal_safe.restoreBestEffort();
    signal_safe.dieBy(@fromBackingInt(@intCast(n)));
}

extern "c" fn alarm(seconds: c_uint) c_uint;

/// Whether `poll` works on `fd`. macOS can't poll `/dev/tty` (the
/// controlling-terminal alias): `poll` reports POLLNVAL at once, so a wait
/// would spin and the following `read` would block. Seen when stdin is
/// redirected from `/dev/tty`. POSIX only; true on Windows.
pub fn pollable(fd: Fd) bool {
    if (is_windows) return true;
    var fds = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
    if (c.poll(&fds, 1, 0) < 0) return true; // EINTR and the like: not this problem
    return fds[0].revents & c.POLL.NVAL == 0;
}

// ---------------------------------------------------------------- Windows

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

/// Whether a console control event ends the session, so it may be handled
/// gracefully: close, logoff and shutdown (Ctrl-C and Ctrl-Break are keys
/// in raw mode).
fn ctrlTerminates(ctrl: win.DWORD) bool {
    return ctrl == CTRL_CLOSE_EVENT or ctrl == CTRL_LOGOFF_EVENT or ctrl == CTRL_SHUTDOWN_EVENT;
}

/// Ctrl-C (if processed input is on), Ctrl-Break, close, logoff, shutdown:
/// restore, then let the default handler terminate the process. With
/// graceful termination on, a close, logoff or shutdown first wakes the
/// loop and waits up to 1 s for its teardown (`reraiseTermination`). The
/// handler runs on its own thread.
fn onCtrl(ctrl: win.DWORD) callconv(.winapi) win.BOOL {
    if (ctrlTerminates(ctrl) and signal_safe.claimTermination(ctrl + 1)) {
        _ = SetEvent(wake_fd);
        if (done_event) |e| _ = WaitForSingleObject(e, 1000);
    }
    signal_safe.restore();
    return .FALSE;
}

/// `enableHeadlessTermination`'s: the first event wakes the loop. After a
/// close, logoff or shutdown the process ends when this returns, so it
/// waits for the teardown, up to 1 s.
fn onHeadlessCtrl(ctrl: win.DWORD) callconv(.winapi) win.BOOL {
    if (!signal_safe.claimTermination(ctrl + 1)) return .FALSE; // the default: end now
    _ = SetEvent(wake_fd);
    if (!ctrlTerminates(ctrl)) return .TRUE;
    if (done_event) |e| _ = WaitForSingleObject(e, 1000);
    return .FALSE;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// Points the session at a pipe, as if `enter(opts)` had succeeded without
/// a tty (no termios to restore), and returns the pipe.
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
    // Images are deleted while still on the alt screen, before leaving it.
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
    // The longest case stays well inside the buffers.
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
    // The pop and focus-off happen on the alt screen, before leaving it.
    try testing.expect(std.mem.find(u8, got, kitty_pop).? < std.mem.find(u8, got, "\x1b[?1049l").?);
    try testing.expect(std.mem.find(u8, got, focus_off).? < std.mem.find(u8, got, "\x1b[?1049l").?);
}

test "requestKittyFlags pushes once, then sets; restore pops what was pushed" {
    if (is_windows) return error.SkipZigTest;
    var buf: [256]u8 = undefined;
    // Nothing pushed at enter: the first request pushes, later ones set.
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
    // Pushed at enter: a request sets, and restore pops once.
    {
        const fds = try fakeSession(.{ .kitty_keyboard_flags = 15 });
        defer _ = c.close(fds[0]);
        defer _ = c.close(fds[1]);
        try requestKittyFlags(15);
        try testing.expectEqualStrings("\x1b[=15;1u" ++ kitty_query, try readAvailable(fds[0], &buf));
        restore();
        try testing.expectEqualStrings(string_terminator ++ kitty_pop ++ leave_alt, try readAvailable(fds[0], &buf));
    }
    // Never requested: no pop.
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
    // Fill the pipe (non-blocking only while filling; the restore sees a
    // blocking fd, as a real tty would be).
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
    // It waits for the terminal (200 ms)...
    try testing.expect(took >= 150 * std.time.ns_per_ms);
    // ...then gives up. A hang guard, not a speed check (D14).
    if (took >= 30 * std.time.ns_per_s) {
        std.debug.print("restoreBestEffort took {d} ms: it should give up after 200 ms\n", .{@divTrunc(took, std.time.ns_per_ms)});
        return error.TestUnexpectedResult;
    }
    // Idempotent, and a later `restore` does nothing either.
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
    // Pure state: runs on every OS (the Windows console handler's choice).
    defer {
        graceful.store(false, .release);
        termination.store(0, .release);
    }
    try testing.expect(!signal_safe.claimTermination(15));
    try testing.expect(!terminationRequested());
    graceful.store(true, .release);
    try testing.expect(signal_safe.claimTermination(15));
    try testing.expect(terminationRequested());
    // A second one falls through to the immediate exit.
    try testing.expect(!signal_safe.claimTermination(1));
    try testing.expectEqual(@as(u32, 15), termination.load(.acquire));
    // Disabled: a recorded termination stays recorded.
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

/// What a forked child running a graceful session reports back.
const GracefulChild = struct {
    status: u32,
    /// What the child wrote to its "terminal".
    term: []u8,
    /// What it wrote to the wake fd, then (after `|`) its own report.
    wake: []u8,
};

/// Forks a child with a fake session on a pipe and graceful termination on,
/// runs `body` in it, and returns how it ended.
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
        // Reports go after the handler's byte, on the same pipe.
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
            // Still running, with the termination recorded and the session up.
            const ok = terminationRequested() and isActive();
            _ = c.write(report, if (ok) "|ok" else "|bad", if (ok) 3 else 4);
            reraiseTermination();
        }
    }.body, &tb, &wb);
    try expectKilledBy(.TERM, r.status);
    try testing.expectEqualStrings("t|ok", r.wake);
    // The re-raise restored the terminal.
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
            // Stuck: only the alarm ends this.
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

/// As `runGraceful`, without a session: `body` gets the wake pipe's write
/// end. Returns the raw status and what the pipe got.
fn runHeadless(body: *const fn (wake: c.fd_t) void, buf: []u8) !struct { u32, []u8 } {
    var wake: [2]c.fd_t = undefined;
    if (c.pipe(&wake) != 0) return error.PipeFailed;
    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = c.close(wake[0]);
        // Whatever the tests were started with (ignored, in a background job).
        const dfl: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
        for ([_]posix.SIG{ .INT, .TERM, .HUP }) |sig| posix.sigaction(sig, &dfl, null);
        enableHeadlessTermination(wake[1]);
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

test "headless termination: a second signal, or a teardown that takes too long, ends at once" {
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

    const stuck, _ = try runHeadless(struct {
        fn body(_: c.fd_t) void {
            _ = c.raise(.TERM);
            // The alarm outlives this.
            disableHeadlessTermination();
            while (true) _ = pause();
        }
    }.body, &buf);
    try expectKilledBy(.TERM, stuck);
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
    enableHeadlessTermination(fds[1]);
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
    // Under `zig build test` stdin/stdout are not a tty; skip if run by
    // hand in one, since entering raw mode would disturb the terminal.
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

/// Runs a contained session in a forked child whose fds 1 and 2 are a pipe
/// standing in for the terminal (the test runner's own stdout is its IPC
/// channel, so it must not be redirected in-process). The child writes to
/// fd 1 with C stdio (block-buffered, as a core's would be) and to fd 2,
/// flushes, forwards what it drained from the containment pipe on `fwd`,
/// restores (twice), and writes again. Returns the "terminal" and drained
/// bytes.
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
    // Unbuffered fd 2 arrives first; C stdio's buffer only on fflush.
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
