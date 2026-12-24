//! The control protocol's transport (D6): AF_UNIX stream sockets on every
//! OS, small enough to fold into the play loop's one wait
//! (`play/Events.zig`).
//!
//! The instance's side never blocks: `listen`, `accept`, `read` and `write`
//! on non-blocking sockets. The client's side (`connect`) blocks, with a
//! timeout on every call.
//!
//! POSIX waits on the sockets themselves (`poll`). Windows goes through
//! Winsock rather than Zig std's AFD sockets: `WSAEventSelect` ties the
//! listener and every accepted socket to one event (`Ready`), so the wait
//! gains one handle however many clients there are.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const session = @import("../term/session.zig");

const is_windows = builtin.os.tag == .windows;
const c = std.c;
const win = std.os.windows;
const log = std.log.scoped(.control);

const sockaddr_un = if (is_windows) win.ws2_32.sockaddr.un else c.sockaddr.un;

/// A socket: a file descriptor, or a Winsock `SOCKET`.
pub const Handle = if (is_windows) usize else c.fd_t;

/// Longest socket path: `sun_path` less its terminating NUL.
pub const max_path = @typeInfo(@FieldType(sockaddr_un, "path")).array.len - 1;

pub const Error = error{
    /// The path doesn't fit `sun_path` (`max_path`), or is empty.
    BadPathLength,
    AddressInUse,
    AccessDenied,
    /// Nothing is at the path. (Windows may say `ConnectionRefused`.)
    FileNotFound,
    /// Nobody listens on the socket file (any more).
    ConnectionRefused,
    Timeout,
    SystemResources,
    /// Logged, with the system's error code.
    Unexpected,
};

/// What a `read` or `write` did.
pub const Transfer = union(enum) {
    /// Bytes moved, at least one.
    n: usize,
    /// Nothing can move now. On a `connect`ed socket: it timed out.
    would_block,
    /// The other side is gone, or the connection broke.
    closed,
};

/// What wakes the loop for the instance's sockets. POSIX: nothing, since
/// `poll` takes the sockets. Windows: one manual-reset event that the
/// listener and all its clients set.
///
/// The event says "something happened", not where, and Winsock sets it once
/// per condition. So after a wake: `reset` first, then serve every socket.
/// `accept`, `read` and (after a `would_block`) `write` each arm their
/// condition again, and set the event at once if it still holds; a socket
/// left unread stays silent until its next `read`.
pub const Ready = struct {
    event: if (is_windows) win.HANDLE else void,

    pub fn init() error{SystemResources}!Ready {
        if (!is_windows) return .{ .event = {} };
        return .{ .event = CreateEventW(null, .TRUE, .FALSE, null) orelse return error.SystemResources };
    }

    pub fn deinit(r: Ready) void {
        if (is_windows) win.CloseHandle(r.event);
    }

    pub fn reset(r: Ready) void {
        if (is_windows) _ = ResetEvent(r.event);
    }
};

/// Listens on `path`, which must not exist, non-blocking. The socket file is
/// the user's alone (0600; on Windows it takes the directory's ACL).
/// `close` leaves the file: remove it with `unlinkPath`.
pub fn listen(path: []const u8, ready: Ready) Error!Handle {
    const addr = try address(path);
    const s = try open();
    errdefer close(s);
    if (is_windows) {
        if (bind(s, @ptrCast(&addr), @sizeOf(sockaddr_un)) != 0) return wsaError("bind");
        if (ws_listen(s, backlog) != 0) return wsaError("listen");
        // Makes the socket non-blocking too.
        if (WSAEventSelect(s, ready.event, FD_ACCEPT) != 0) return wsaError("WSAEventSelect");
    } else {
        try setNonblock(s);
        if (c.bind(s, @ptrCast(&addr), @sizeOf(sockaddr_un)) != 0) return posixError("bind");
        // Before `listen`, so nobody can connect in between. Not `umask`: it
        // is process-wide, and the save writer's thread creates files.
        if (c.chmod(@ptrCast(&addr.path), 0o600) != 0) return posixError("chmod");
        if (c.listen(s, backlog) != 0) return posixError("listen");
    }
    return s;
}

/// The next waiting connection, non-blocking; null when there is none.
pub fn accept(listener: Handle, ready: Ready) Error!?Handle {
    while (true) {
        if (is_windows) {
            const s = ws_accept(listener, null, null);
            if (s == INVALID_SOCKET) switch (WSAGetLastError()) {
                WSAEWOULDBLOCK => return null,
                WSAECONNRESET, WSAEINTR => continue,
                else => |e| return wsaCode("accept", e),
            };
            errdefer close(s);
            _ = SetHandleInformation(@ptrFromInt(s), HANDLE_FLAG_INHERIT, 0);
            // An accepted socket starts with the listener's selection.
            if (WSAEventSelect(s, ready.event, FD_READ | FD_WRITE | FD_CLOSE) != 0) return wsaError("WSAEventSelect");
            return s;
        }
        const s = c.accept(listener, null, null);
        if (s < 0) switch (c.errno(s)) {
            .AGAIN => return null,
            .INTR, .CONNABORTED => continue,
            else => |e| return posixCode("accept", e),
        };
        errdefer close(s);
        try setCloexec(s);
        try setNonblock(s);
        return s;
    }
}

/// Connects to the instance listening on `path`. The socket blocks: this
/// call, and every later `read` and `write`, for at most `timeout`.
pub fn connect(path: []const u8, timeout: Io.Duration) Error!Handle {
    const addr = try address(path);
    const s = try open();
    errdefer close(s);
    if (is_windows) {
        try setBlocking(s, false);
        if (ws_connect(s, @ptrCast(&addr), @sizeOf(sockaddr_un)) != 0) switch (WSAGetLastError()) {
            WSAEWOULDBLOCK => try finishConnect(s, timeoutMs(timeout)),
            else => |e| return wsaCode("connect", e),
        };
        try setBlocking(s, true);
        try setTimeout(s, timeout);
        return s;
    }
    // Before connecting: on Linux the send timeout covers `connect`, which
    // waits while the listener's backlog is full.
    try setTimeout(s, timeout);
    while (c.connect(s, @ptrCast(&addr), @sizeOf(sockaddr_un)) != 0) switch (c.errno(-1)) {
        .INTR => continue,
        .AGAIN => return error.Timeout,
        else => |e| return posixCode("connect", e),
    };
    return s;
}

/// How long a `connect`ed socket's `read` and `write` block from now on;
/// null: until they can move something.
pub fn setTimeout(s: Handle, timeout: ?Io.Duration) Error!void {
    // Zero means "forever" to the system.
    const ms: u31 = if (timeout) |t| timeoutMs(t) else 0;
    if (is_windows) {
        const t: win.DWORD = ms;
        for ([_]c_int{ win.ws2_32.SO.RCVTIMEO, win.ws2_32.SO.SNDTIMEO }) |opt| {
            if (ws_setsockopt(s, win.ws2_32.SOL.SOCKET, opt, @ptrCast(&t), @sizeOf(win.DWORD)) != 0) return wsaError("setsockopt");
        }
        return;
    }
    const tv: c.timeval = .{
        .sec = @intCast(ms / std.time.ms_per_s),
        .usec = @intCast(@as(u32, ms % std.time.ms_per_s) * std.time.us_per_ms),
    };
    for ([_]u32{ c.SO.RCVTIMEO, c.SO.SNDTIMEO }) |opt| {
        if (c.setsockopt(s, c.SOL.SOCKET, opt, &tv, @sizeOf(c.timeval)) != 0) switch (c.errno(-1)) {
            // macOS: the other side is gone, as the next read or write says.
            .INVAL => return,
            else => |e| return posixCode("setsockopt", e),
        };
    }
}

fn timeoutMs(t: Io.Duration) u31 {
    return @intCast(std.math.clamp(t.toMilliseconds(), 1, std.math.maxInt(u31)));
}

/// Reads what has arrived into `buf` (not empty).
pub fn read(s: Handle, buf: []u8) Transfer {
    std.debug.assert(buf.len > 0);
    if (is_windows) return wsaTransfer("recv", recv(s, buf.ptr, @intCast(@min(buf.len, max_transfer)), 0));
    while (true) {
        const n = c.recv(s, buf.ptr, buf.len, 0);
        return posixTransfer("recv", n) orelse continue;
    }
}

/// Writes as much of `bytes` (not empty) as fits now.
pub fn write(s: Handle, bytes: []const u8) Transfer {
    std.debug.assert(bytes.len > 0);
    if (is_windows) return wsaTransfer("send", send(s, bytes.ptr, @intCast(@min(bytes.len, max_transfer)), 0));
    while (true) {
        // A closed peer is an error here, never a SIGPIPE (macOS: `open`).
        const n = c.send(s, bytes.ptr, bytes.len, if (builtin.os.tag == .linux) c.MSG.NOSIGNAL else 0);
        return posixTransfer("send", n) orelse continue;
    }
}

pub fn close(s: Handle) void {
    if (is_windows) {
        _ = closesocket(s);
    } else {
        _ = c.close(s);
    }
}

/// Removes a socket file; one that doesn't exist is fine.
pub fn unlinkPath(io: Io, path: []const u8) !void {
    Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
}

/// Connections waiting to be accepted. When full, a connect waits (Linux)
/// or is refused (macOS, Windows).
const backlog = 64;

fn address(path: []const u8) error{BadPathLength}!sockaddr_un {
    if (path.len == 0 or path.len > max_path) return error.BadPathLength;
    var addr: sockaddr_un = .{ .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    return addr;
}

/// A new blocking socket that child processes don't inherit.
fn open() Error!Handle {
    if (is_windows) {
        try startWinsock();
        const s = WSASocketW(win.ws2_32.AF.UNIX, win.ws2_32.SOCK.STREAM, 0, null, 0, WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
        return if (s == INVALID_SOCKET) wsaError("socket") else s;
    }
    const s = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (s < 0) return posixError("socket");
    errdefer close(s);
    try setCloexec(s);
    if (builtin.os.tag == .macos) {
        // Accepted sockets inherit it from the listener.
        const on: c_int = 1;
        if (c.setsockopt(s, c.SOL.SOCKET, SO_NOSIGPIPE, &on, @sizeOf(c_int)) != 0) return posixError("setsockopt");
    }
    return s;
}

// ---------------------------------------------------------------- POSIX

/// macOS (sys/socket.h); not in Zig's std.
const SO_NOSIGPIPE = 0x1022;

fn setNonblock(s: Handle) Error!void {
    if (!session.setNonblock(s)) return posixError("fcntl");
}

fn setCloexec(s: Handle) Error!void {
    if (c.fcntl(s, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) return posixError("fcntl");
}

/// Null: interrupted, try again.
fn posixTransfer(what: []const u8, n: isize) ?Transfer {
    if (n > 0) return .{ .n = @intCast(n) };
    if (n == 0) return .closed;
    switch (c.errno(n)) {
        .INTR => return null,
        .AGAIN => return .would_block,
        .PIPE, .CONNRESET, .NOTCONN => {},
        else => |e| log.warn("control socket: {s} failed: {t}", .{ what, e }),
    }
    return .closed;
}

fn posixError(what: []const u8) Error {
    return posixCode(what, c.errno(-1));
}

fn posixCode(what: []const u8, e: c.E) Error {
    return switch (e) {
        .ADDRINUSE => error.AddressInUse,
        .ACCES, .PERM => error.AccessDenied,
        .NOENT, .NOTDIR => error.FileNotFound,
        .CONNREFUSED => error.ConnectionRefused,
        .MFILE, .NFILE, .NOBUFS, .NOMEM => error.SystemResources,
        else => {
            log.warn("control socket: {s} failed: {t}", .{ what, e });
            return error.Unexpected;
        },
    };
}

// ---------------------------------------------------------------- Windows

const INVALID_SOCKET = std.math.maxInt(usize);
const max_transfer = std.math.maxInt(c_int);
const WSA_FLAG_OVERLAPPED: win.DWORD = 0x01;
const WSA_FLAG_NO_HANDLE_INHERIT: win.DWORD = 0x80;
const HANDLE_FLAG_INHERIT: win.DWORD = 1;
const FIONBIO: c_long = @bitCast(@as(c_ulong, 0x8004667E));
const FD_READ: c_long = 0x01;
const FD_WRITE: c_long = 0x02;
const FD_ACCEPT: c_long = 0x08;
const FD_CLOSE: c_long = 0x20;

const WSAEINTR = 10004;
const WSAEACCES = 10013;
const WSAEMFILE = 10024;
const WSAEWOULDBLOCK = 10035;
const WSAEADDRINUSE = 10048;
const WSAECONNABORTED = 10053;
const WSAECONNRESET = 10054;
const WSAENOBUFS = 10055;
const WSAENOTCONN = 10057;
const WSAESHUTDOWN = 10058;
const WSAETIMEDOUT = 10060;
const WSAECONNREFUSED = 10061;

/// `select`'s set, holding one socket.
const FdSet = extern struct { count: c_uint = 1, sockets: [64]usize };
const WinTimeval = extern struct { sec: c_long, usec: c_long };

extern "kernel32" fn CreateEventW(attrs: ?*anyopaque, manual_reset: win.BOOL, initial: win.BOOL, name: ?[*:0]const u16) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn ResetEvent(event: win.HANDLE) callconv(.winapi) win.BOOL;
extern "kernel32" fn WaitForSingleObject(h: win.HANDLE, ms: win.DWORD) callconv(.winapi) win.DWORD;
extern "kernel32" fn SetHandleInformation(h: win.HANDLE, mask: win.DWORD, flags: win.DWORD) callconv(.winapi) win.BOOL;
extern "ws2_32" fn WSAStartup(version: win.WORD, data: *anyopaque) callconv(.winapi) c_int;
extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
extern "ws2_32" fn WSASocketW(af: c_int, kind: c_int, protocol: c_int, info: ?*anyopaque, group: c_uint, flags: win.DWORD) callconv(.winapi) usize;
extern "ws2_32" fn WSAEventSelect(s: usize, event: ?win.HANDLE, events: c_long) callconv(.winapi) c_int;
extern "ws2_32" fn ioctlsocket(s: usize, cmd: c_long, arg: *c_ulong) callconv(.winapi) c_int;
extern "ws2_32" fn bind(s: usize, addr: *const anyopaque, len: c_int) callconv(.winapi) c_int;
extern "ws2_32" fn recv(s: usize, buf: [*]u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
extern "ws2_32" fn send(s: usize, buf: [*]const u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
extern "ws2_32" fn closesocket(s: usize) callconv(.winapi) c_int;
extern "ws2_32" fn select(n: c_int, r: ?*FdSet, w: ?*FdSet, e: ?*FdSet, timeout: ?*const WinTimeval) callconv(.winapi) c_int;
// Named like this file's own functions, so imported under other names.
const ws_listen = @extern(*const fn (usize, c_int) callconv(.winapi) c_int, .{ .name = "listen", .library_name = "ws2_32" });
const ws_accept = @extern(*const fn (usize, ?*anyopaque, ?*c_int) callconv(.winapi) usize, .{ .name = "accept", .library_name = "ws2_32" });
const ws_connect = @extern(*const fn (usize, *const anyopaque, c_int) callconv(.winapi) c_int, .{ .name = "connect", .library_name = "ws2_32" });
const ws_setsockopt = @extern(*const fn (usize, c_int, c_int, *const anyopaque, c_int) callconv(.winapi) c_int, .{ .name = "setsockopt", .library_name = "ws2_32" });
const ws_getsockopt = @extern(*const fn (usize, c_int, c_int, *anyopaque, *c_int) callconv(.winapi) c_int, .{ .name = "getsockopt", .library_name = "ws2_32" });

var winsock_started: std.atomic.Value(bool) = .init(false);

/// Once per process. Winsock counts its users, so two threads racing here do
/// no harm; it is never shut down.
fn startWinsock() Error!void {
    if (winsock_started.load(.acquire)) return;
    // A `WSADATA`, at most 408 bytes; nothing in it is needed.
    var data: [512]u8 align(8) = undefined;
    const r = WSAStartup(0x0202, &data);
    if (r != 0) return wsaCode("WSAStartup", r);
    winsock_started.store(true, .release);
}

fn setBlocking(s: usize, blocking: bool) Error!void {
    var nonblocking: c_ulong = @intFromBool(!blocking);
    if (ioctlsocket(s, FIONBIO, &nonblocking) != 0) return wsaError("ioctlsocket");
}

/// Waits for a pending `connect` and returns how it ended.
fn finishConnect(s: usize, ms: u31) Error!void {
    var writable: FdSet = .{ .sockets = undefined };
    var failed: FdSet = .{ .sockets = undefined };
    writable.sockets[0] = s;
    failed.sockets[0] = s;
    const tv: WinTimeval = .{
        .sec = @intCast(ms / std.time.ms_per_s),
        .usec = @intCast(@as(u32, ms % std.time.ms_per_s) * std.time.us_per_ms),
    };
    const n = select(0, null, &writable, &failed, &tv);
    if (n < 0) return wsaError("select");
    if (n == 0) return error.Timeout;
    var code: c_int = 0;
    var len: c_int = @sizeOf(c_int);
    if (ws_getsockopt(s, win.ws2_32.SOL.SOCKET, win.ws2_32.SO.ERROR, &code, &len) != 0) return wsaError("getsockopt");
    if (code != 0) return wsaCode("connect", code);
}

fn wsaTransfer(what: []const u8, n: c_int) Transfer {
    if (n > 0) return .{ .n = @intCast(n) };
    if (n == 0) return .closed;
    switch (WSAGetLastError()) {
        WSAEWOULDBLOCK, WSAETIMEDOUT => return .would_block,
        WSAECONNRESET, WSAECONNABORTED, WSAENOTCONN, WSAESHUTDOWN => {},
        else => |e| log.warn("control socket: {s} failed: Winsock error {d}", .{ what, e }),
    }
    return .closed;
}

fn wsaError(what: []const u8) Error {
    return wsaCode(what, WSAGetLastError());
}

fn wsaCode(what: []const u8, e: c_int) Error {
    return switch (e) {
        WSAEADDRINUSE => error.AddressInUse,
        WSAEACCES => error.AccessDenied,
        WSAECONNREFUSED => error.ConnectionRefused,
        WSAETIMEDOUT => error.Timeout,
        WSAEMFILE, WSAENOBUFS => error.SystemResources,
        else => {
            log.warn("control socket: {s} failed: Winsock error {d}", .{ what, e });
            return error.Unexpected;
        },
    };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const wait = @import("../testing/wait.zig");
const tmp_paths = @import("../testing/tmp.zig");

const test_timeout = wait.default_timeout;

const Want = enum { read, write };

/// Waits as the loop does until `s` (one of `ready`'s) can be served, then
/// resets. Fails after `test_timeout`.
fn waitReady(ready: Ready, s: Handle, want: Want) !void {
    const ms: u31 = @intCast(test_timeout.toMilliseconds());
    if (is_windows) {
        if (WaitForSingleObject(ready.event, ms) != 0) return error.TestTimeout;
        return ready.reset();
    }
    var fds = [_]c.pollfd{.{ .fd = s, .events = if (want == .read) c.POLL.IN else c.POLL.OUT, .revents = 0 }};
    const d: wait.Deadline = .start(testing.io, "a socket to become ready");
    while (c.poll(&fds, 1, ms) != 1) if (d.expired()) return error.TestTimeout;
}

/// `accept`, waiting for the connection.
fn acceptOne(listener: Handle, ready: Ready) !Handle {
    const d: wait.Deadline = .start(testing.io, "a connection");
    while (true) {
        try waitReady(ready, listener, .read);
        if (try accept(listener, ready)) |s| return s;
        try d.tick();
    }
}

/// Reads until `want` has arrived; `ready` null for a blocking client.
fn expectRead(s: Handle, ready: ?Ready, want: []const u8) !void {
    const d: wait.Deadline = .start(testing.io, "a line");
    var buf: [64]u8 = undefined;
    var len: usize = 0;
    while (len < want.len) switch (read(s, buf[len..])) {
        .n => |n| len += n,
        .would_block => {
            if (ready) |r| try waitReady(r, s, .read);
            try d.tick();
        },
        .closed => return error.UnexpectedClose,
    };
    try testing.expectEqualStrings(want, buf[0..len]);
}

fn exchange(path: []const u8) !void {
    const ready: Ready = try .init();
    defer ready.deinit();
    const listener = try listen(path, ready);
    defer unlinkPath(testing.io, path) catch {};
    defer close(listener);
    try testing.expectEqual(null, try accept(listener, ready));

    // An incoming connection wakes the loop.
    const client = try connect(path, test_timeout);
    var client_open = true;
    defer if (client_open) close(client);
    const s = try acceptOne(listener, ready);
    defer close(s);

    // Nothing sent yet: a read returns at once.
    var buf: [8]u8 = undefined;
    try testing.expectEqual(Transfer.would_block, read(s, &buf));

    // Data wakes it, and a line goes each way.
    try testing.expectEqual(Transfer{ .n = 6 }, write(client, "hello\n"));
    try waitReady(ready, s, .read);
    try expectRead(s, ready, "hello\n");
    try testing.expectEqual(Transfer{ .n = 3 }, write(s, "ok\n"));
    try expectRead(client, null, "ok\n");

    // So does the other side closing.
    close(client);
    client_open = false;
    const d: wait.Deadline = .start(testing.io, "the close");
    while (true) switch (read(s, &buf)) {
        .closed => break,
        .would_block => {
            try waitReady(ready, s, .read);
            try d.tick();
        },
        .n => return error.UnexpectedData,
    };
}

test "a line each way, and what wakes the loop" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: tmp_paths.PathBuf = undefined;
    try exchange(tmp_paths.tmpPath(&buf, &tmp, "s.sock"));

    // Absolute, as instances use it, unless the checkout is too deep.
    var abs: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = abs[0..try tmp.dir.realPath(testing.io, &abs)];
    const path = try testing.allocator.print("{s}{c}a.sock", .{ dir, Io.Dir.path.sep });
    defer testing.allocator.free(path);
    if (path.len <= max_path) try exchange(path);
}

test "a full socket blocks the writer until the reader catches up" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: tmp_paths.PathBuf = undefined;
    const path = tmp_paths.tmpPath(&buf, &tmp, "s.sock");
    const ready: Ready = try .init();
    defer ready.deinit();
    const listener = try listen(path, ready);
    defer close(listener);
    const client = try connect(path, test_timeout);
    defer close(client);
    const s = try acceptOne(listener, ready);
    defer close(s);

    const chunk: [64 * 1024]u8 = @splat('x');
    var sent: usize = 0;
    while (true) switch (write(s, &chunk)) {
        .n => |n| {
            sent += n;
            // Far more than any OS buffers.
            try testing.expect(sent < 256 * 1024 * 1024);
        },
        .would_block => break,
        .closed => return error.UnexpectedClose,
    };
    try testing.expect(sent > 0);
    ready.reset();

    var sink: [64 * 1024]u8 = undefined;
    while (sent > 0) switch (read(client, &sink)) {
        .n => |n| sent -= n,
        else => return error.UnexpectedEnd,
    };
    try waitReady(ready, s, .write);
    try testing.expect(write(s, "y") == .n);
}

test "writing to a closed peer reports it, without a signal" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: tmp_paths.PathBuf = undefined;
    const path = tmp_paths.tmpPath(&buf, &tmp, "s.sock");
    const ready: Ready = try .init();
    defer ready.deinit();
    const listener = try listen(path, ready);
    defer close(listener);
    const client = try connect(path, test_timeout);
    const s = try acceptOne(listener, ready);
    defer close(s);
    close(client);
    const d: wait.Deadline = .start(testing.io, "a write to fail");
    while (write(s, "x") != .closed) try d.tick();
}

test "a client's read times out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: tmp_paths.PathBuf = undefined;
    const path = tmp_paths.tmpPath(&buf, &tmp, "s.sock");
    const ready: Ready = try .init();
    defer ready.deinit();
    const listener = try listen(path, ready);
    defer close(listener);
    const client = try connect(path, .fromMilliseconds(20));
    defer close(client);
    var b: [8]u8 = undefined;
    try testing.expectEqual(Transfer.would_block, read(client, &b));
}

test "connecting gives up when nobody accepts and the queue is full" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: tmp_paths.PathBuf = undefined;
    const path = tmp_paths.tmpPath(&buf, &tmp, "s.sock");
    const ready: Ready = try .init();
    defer ready.deinit();
    const listener = try listen(path, ready);
    defer close(listener);
    var clients: [2 * backlog]Handle = undefined;
    var n: usize = 0;
    defer for (clients[0..n]) |s| close(s);
    while (n < clients.len) : (n += 1) {
        clients[n] = connect(path, .fromMilliseconds(20)) catch |err| return testing.expectEqual(error.Timeout, err);
    }
    return error.QueueNeverFull;
}

test "a timeout of zero isn't the system's zero, which waits forever" {
    try testing.expectEqual(1, timeoutMs(.zero));
    try testing.expectEqual(1, timeoutMs(.fromNanoseconds(1)));
}

test "a client's timeout can be lifted" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: tmp_paths.PathBuf = undefined;
    const path = tmp_paths.tmpPath(&buf, &tmp, "s.sock");
    const ready: Ready = try .init();
    defer ready.deinit();
    const listener = try listen(path, ready);
    defer close(listener);
    const client = try connect(path, .fromMilliseconds(1));
    defer close(client);
    const s = try acceptOne(listener, ready);
    defer close(s);
    try setTimeout(client, null);
    const Late = struct {
        fn send(to: Handle) void {
            // Past the timeout it had; if this thread is late, no harm.
            testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
            _ = write(to, "x");
        }
    };
    const t: std.Thread = try .spawn(.{}, Late.send, .{s});
    defer t.join();
    var b: [8]u8 = undefined;
    try testing.expectEqual(Transfer{ .n = 1 }, read(client, &b));
}

test "paths: too long, taken, missing, abandoned, removed" {
    const ready: Ready = try .init();
    defer ready.deinit();
    const long: [max_path + 1]u8 = @splat('a');
    try testing.expectError(error.BadPathLength, listen(&long, ready));
    try testing.expectError(error.BadPathLength, connect(&long, test_timeout));
    try testing.expectError(error.BadPathLength, connect("", test_timeout));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: tmp_paths.PathBuf = undefined;
    const path = tmp_paths.tmpPath(&buf, &tmp, "s.sock");
    if (connect(path, test_timeout)) |s| {
        close(s);
        return error.TestUnexpectedResult;
    } else |err| try testing.expect(err == error.FileNotFound or err == error.ConnectionRefused);

    const listener = try listen(path, ready);
    try testing.expectError(error.AddressInUse, listen(path, ready));
    if (!is_windows) {
        const st = try tmp.dir.statFile(testing.io, "s.sock", .{});
        try testing.expectEqual(0o600, st.permissions.toMode() & 0o777);
    }
    close(listener);
    try testing.expectError(error.ConnectionRefused, connect(path, test_timeout));
    try unlinkPath(testing.io, path);
    try unlinkPath(testing.io, path);
    close(try listen(path, ready));
}
