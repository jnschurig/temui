//! A pty harness for the end-to-end smoke tests (POSIX): runs the built
//! `temui` as a subprocess on a pseudo-terminal, feeds it a script of steps
//! and collects its output and log. Used by `play/smoke_test.zig` and
//! `browse/smoke_test.zig`.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const posix = std.posix;
const testing = std.testing;
const Instances = @import("Instances.zig");

const runtime_var = "TEMUI_RUNTIME_DIR=";

const glibc_2_28_pty = struct {
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;
};

/// How long one step may wait, and the exit after the last: a hang guard,
/// not a speed check (D14).
const timeout_ns = 30 * std.time.ns_per_s;
/// `_IOW('t', 103, struct winsize)`; std.c lacks it for Darwin.
const tiocswinsz = if (builtin.os.tag.isDarwin()) @as(c_int, @bitCast(@as(u32, 0x80087467))) else c.T.IOCSWINSZ;

/// One script step: `bytes` is written to the pty once the alternate screen
/// is up and what the step waits for has appeared since the previous step
/// was sent. A step waits for the effect of the one before it, never for a
/// fixed time (D14).
pub const Step = struct {
    bytes: []const u8,
    /// Text the log must gain.
    log: ?[]const u8 = null,
    /// Bytes the pty output must gain.
    out: ?[]const u8 = null,
    /// Sent to the child after `bytes`.
    signal: ?posix.SIG = null,
    hangup: enum { none, with_sighup, without_sighup } = .none,
    /// Run after `bytes`, on a thread of its own, as the child must not
    /// wait for its output to be read meanwhile. The next step (or the end)
    /// waits until it is done.
    act: ?Act = null,
};

/// Something a test does to the child from outside its terminal.
pub const Act = struct {
    ctx: *const anyopaque,
    func: *const fn (ctx: *const anyopaque) anyerror!void,
};

/// The step's `Act` under way.
const Acting = struct {
    act: Act,
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,

    fn main(a: *Acting) void {
        a.act.func(a.act.ctx) catch |err| {
            a.err = err;
        };
        a.done.store(true, .release);
    }
};

pub const Run = struct {
    /// The raw `waitpid` status.
    status: u32,
    /// Everything the child wrote to the terminal.
    out: std.ArrayList(u8),
    log_text: []u8,

    pub fn deinit(r: *Run, gpa: std.mem.Allocator) void {
        r.out.deinit(gpa);
        gpa.free(r.log_text);
    }

    pub fn exitCode(r: *const Run) ?u8 {
        return if (posix.W.IFEXITED(r.status)) posix.W.EXITSTATUS(r.status) else null;
    }

    pub fn dump(r: *const Run) void {
        std.debug.print("status {d}; pty output:\n{f}\nlog:\n{s}\n", .{ r.status, std.ascii.hexEscape(r.out.items, .lower), r.log_text });
    }

    /// Fails, dumping the run, unless the child exited with `code`.
    pub fn expectExit(r: *const Run, code: u8) !void {
        if (r.exitCode() == code) return;
        std.debug.print("expected exit {d}\n", .{code});
        r.dump();
        return error.TestUnexpectedResult;
    }

    /// Where the child left the alternate screen.
    pub fn leaveAt(r: *const Run) error{NoAltScreenLeave}!usize {
        return std.mem.find(u8, r.out.items, "\x1b[?1049l") orelse error.NoAltScreenLeave;
    }
};

pub const Spawn = struct {
    /// The arguments after the program name.
    args: []const [:0]const u8,
    /// The `--log-file` given in `args` (absolute): read after the run.
    log_path: [:0]const u8,
    /// `NAME=value` entries besides `TERM`. Without a `TEMUI_RUNTIME_DIR`
    /// the child gets one of its own, so it never registers in the user's.
    env: []const [:0]const u8 = &.{},
    /// The child's working directory (absolute), if not this one.
    cwd: ?[:0]const u8 = null,
};

const PreparedChild = struct {
    exe: [:0]u8,
    argv: [32:null]?[*:0]const u8,
    envp: [16:null]?[*:0]const u8,
    cwd: ?[:0]const u8,
    own_runtime: ?OwnRuntime,

    const OwnRuntime = struct { instances: Instances, env_entry: [:0]u8 };

    fn deinit(p: *PreparedChild, gpa: std.mem.Allocator) void {
        gpa.free(p.exe);
        if (p.own_runtime) |*own| {
            gpa.free(own.env_entry);
            own.instances.deinit();
        }
    }
};

fn prepareChild(gpa: std.mem.Allocator, spawn: Spawn) !PreparedChild {
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, @import("test_options").temui_exe, gpa);
    errdefer gpa.free(exe);
    var p: PreparedChild = .{ .exe = exe, .argv = @splat(null), .envp = @splat(null), .cwd = spawn.cwd, .own_runtime = null };
    std.debug.assert(spawn.args.len + 1 < p.argv.len);
    p.argv[0] = exe;
    for (spawn.args, 1..) |a, i| p.argv[i] = a.ptr;
    std.debug.assert(spawn.env.len + 2 < p.envp.len);
    p.envp[0] = "TERM=xterm-256color";
    for (spawn.env, 1..) |e, i| p.envp[i] = e.ptr;
    for (spawn.env) |e| {
        if (std.mem.startsWith(u8, e, runtime_var)) return p;
    }
    var instances: Instances = try .init();
    errdefer instances.deinit();
    const env_entry = try gpa.printSentinel(runtime_var ++ "{s}", .{instances.path}, 0);
    p.envp[spawn.env.len + 1] = env_entry.ptr;
    p.own_runtime = .{ .instances = instances, .env_entry = env_entry };
    return p;
}

const ChildPty = struct { master: c_int, slave: [:0]const u8, controlling: bool };

fn forkChild(child: *const PreparedChild, pty: ChildPty) error{ForkFailed}!c.pid_t {
    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid > 0) return pid;
    _ = c.close(pty.master);
    _ = c.setsid();
    const fd = c.open(pty.slave, .{ .ACCMODE = .RDWR, .NOCTTY = !pty.controlling });
    if (fd < 0) c._exit(120);
    const ws: c.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
    _ = c.ioctl(fd, tiocswinsz, @intFromPtr(&ws));
    if (c.dup2(fd, 0) < 0 or c.dup2(fd, 1) < 0 or c.dup2(fd, 2) < 0) c._exit(121);
    if (fd > 2) _ = c.close(fd);
    if (child.cwd) |d| if (c.chdir(d) != 0) c._exit(123);
    _ = c.execve(child.exe, &child.argv, &child.envp);
    c._exit(122);
}

/// Runs the built binary on a pty, writing `script` once the alternate
/// screen is entered. Reads the pty until the child has exited and its
/// output is drained, so it never blocks writing to the terminal.
pub fn runTemui(gpa: std.mem.Allocator, spawn: Spawn, script: []const Step) !Run {
    var child = try prepareChild(gpa, spawn);
    defer child.deinit(gpa);

    const controlling = for (script) |st| {
        if (st.hangup == .without_sighup) break false;
    } else true;

    var master = glibc_2_28_pty.posix_openpt(@bitCast(@as(u32, @bitCast(c.O{ .ACCMODE = .RDWR, .NOCTTY = true }))));
    if (master < 0) return error.OpenPtFailed;
    defer if (master >= 0) {
        _ = c.close(master);
    };
    if (glibc_2_28_pty.grantpt(master) != 0 or glibc_2_28_pty.unlockpt(master) != 0) return error.PtyFailed;
    var slave_buf: [128]u8 = undefined;
    const slave = try std.mem.printSentinel(&slave_buf, "{s}", .{glibc_2_28_pty.ptsname(master) orelse return error.PtyFailed}, 0);
    const pid = try forkChild(&child, .{ .master = master, .slave = slave, .controlling = controlling });

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var status: c_int = 0;
    var exited = false;
    const now = struct {
        fn f() i96 {
            return std.Io.Clock.awake.now(testing.io).nanoseconds;
        }
    }.f;
    // The current wait (a step, or the exit after the last) started here.
    var since = now();
    var next_step: usize = 0;
    // Where the next step's `out` and `log` are searched from. The output
    // mark is null until the alternate screen is entered.
    var out_mark: ?usize = null;
    var log_mark: usize = 0;
    var acting: ?Acting = null;
    // An act that still runs ends by its own deadlines.
    defer if (acting) |*a| a.thread.join();
    while (true) {
        if (acting) |*a| if (a.done.load(.acquire)) {
            const err = a.err;
            a.thread.join();
            acting = null;
            since = now();
            if (err) |e| {
                if (!exited) {
                    _ = c.kill(pid, .KILL);
                    _ = c.waitpid(pid, &status, 0);
                }
                const log_text = try readLog(gpa, spawn.log_path);
                defer gpa.free(log_text);
                std.debug.print("the act of script step {d} failed: {t}; log:\n{s}\n", .{ next_step - 1, e, log_text });
                return e;
            }
        };
        if (acting == null and now() - since > timeout_ns) {
            _ = c.kill(pid, .KILL);
            _ = c.waitpid(pid, &status, 0);
            const log_text = try readLog(gpa, spawn.log_path);
            defer gpa.free(log_text);
            if (next_step < script.len) {
                const st = script[next_step];
                std.debug.print("timed out before script step {d} ({f}), waiting for log \"{s}\" and output \"{f}\"\n", .{
                    next_step, std.ascii.hexEscape(st.bytes, .lower), st.log orelse "", std.ascii.hexEscape(st.out orelse "", .lower),
                });
            } else std.debug.print("timed out waiting for the exit\n", .{});
            std.debug.print("pty output since the last step:\n{f}\nlog since the last step:\n{s}\n", .{
                std.ascii.hexEscape(out.items[out_mark orelse 0 ..], .lower), log_text[@min(log_mark, log_text.len)..],
            });
            return error.Timeout;
        }
        if (out_mark == null) out_mark = std.mem.find(u8, out.items, "\x1b[?1049h");
        if (!exited and acting == null and next_step < script.len) if (out_mark) |om| {
            const st = script[next_step];
            const out_ok = if (st.out) |want| std.mem.find(u8, out.items[om..], want) != null else true;
            const log_now: ?[]u8 = if (out_ok) try readLog(gpa, spawn.log_path) else null;
            defer if (log_now) |l| gpa.free(l);
            const log_ok = if (log_now) |l| if (st.log) |want| std.mem.find(u8, l[@min(log_mark, l.len)..], want) != null else true else false;
            if (out_ok and log_ok) {
                // Marked before writing: the reply may come at once.
                out_mark = out.items.len;
                log_mark = log_now.?.len;
                if (c.write(master, st.bytes.ptr, st.bytes.len) != @as(isize, @intCast(st.bytes.len))) return error.WriteFailed;
                if (st.signal) |sig| _ = c.kill(pid, sig);
                if (st.hangup != .none) {
                    _ = c.close(master);
                    master = -1;
                }
                if (st.act) |act| {
                    acting = .{ .act = act };
                    errdefer acting = null;
                    acting.?.thread = try std.Thread.spawn(.{}, Acting.main, .{&acting.?});
                }
                next_step += 1;
                since = now();
            }
        };
        if (master < 0) {
            // The terminal is gone: only the exit is left to wait for.
            if (acting == null and c.waitpid(pid, &status, c.W.NOHANG) == pid) break;
            std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
            continue;
        }
        var pfd = [1]c.pollfd{.{ .fd = master, .events = c.POLL.IN, .revents = 0 }};
        const ready = c.poll(&pfd, 1, 10);
        var got = false;
        if (ready > 0) {
            var buf: [4096]u8 = undefined;
            const n = c.read(master, &buf, buf.len);
            if (n > 0) {
                try out.appendSlice(gpa, buf[0..@intCast(n)]);
                got = true;
            }
        }
        if (got) continue;
        if (exited) {
            if (acting == null) break;
            std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
            continue;
        }
        if (c.waitpid(pid, &status, c.W.NOHANG) == pid) {
            exited = true;
            continue; // drain what's left
        }
        // The master reports a hangup (no data) while no slave is open, so
        // poll returns at once; don't spin.
        if (ready > 0) std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
    }
    if (next_step < script.len) {
        std.debug.print("exited before script step {d}, status {d}; pty output:\n{f}\n", .{ next_step, status, std.ascii.hexEscape(out.items, .lower) });
        return error.ScriptNotFinished;
    }

    return .{ .status = @bitCast(status), .out = out, .log_text = try readLog(gpa, spawn.log_path) };
}

/// The log so far; empty before it exists (and when temui stops before
/// logging starts: a config error).
fn readLog(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(4 << 20)) catch |err| switch (err) {
        error.FileNotFound => try gpa.alloc(u8, 0),
        else => return err,
    };
}

/// `needle` occurs in `out[from..to]`.
pub fn expectBetween(out: []const u8, from: usize, to: usize, needle: []const u8) !void {
    const end = @min(to, out.len);
    if (std.mem.find(u8, out[from..end], needle) != null) return;
    std.debug.print("pty output lacks {f} in [{d}, {d}):\n{f}\n", .{ std.ascii.hexEscape(needle, .lower), from, end, std.ascii.hexEscape(out, .lower) });
    return error.TestUnexpectedResult;
}

/// `needle` occurs exactly `n` times in `log_text`.
pub fn expectCount(log_text: []const u8, needle: []const u8, n: usize) !void {
    const got = std.mem.count(u8, log_text, needle);
    if (got == n) return;
    std.debug.print("log has \"{s}\" {d} times, not {d}:\n{s}\n", .{ needle, got, n, log_text });
    return error.TestUnexpectedResult;
}

pub fn expectContains(log_text: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, log_text, needle) != null) return;
    std.debug.print("log lacks \"{s}\":\n{s}\n", .{ needle, log_text });
    return error.TestUnexpectedResult;
}
