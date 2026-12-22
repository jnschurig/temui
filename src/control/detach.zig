//! `run --detach` (D5): temui starts itself again in the background, on
//! every OS in the same way, waits until that run is listening, prints its
//! id and leaves it running.
//!
//! The run (the child: `--detached-child`) has pipes to the first process as
//! its stdout and stderr. Once it listens it ends its stderr with a NUL and
//! writes a NUL, its id and a newline to stdout: a core may have printed to
//! either before, but no NULs. Then it lets go of both pipes. If it fails
//! instead, its stderr says why and its exit status is passed on.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const File = std.Io.File;
const win = std.os.windows;

const is_windows = builtin.os.tag == .windows;

/// What the child is started with, besides the user's own arguments.
pub const child_flag = "--detached-child";

const mark = "\x00";

/// Runs temui again with `args` (without the program's name) in the
/// background. The exit status: 0 once it listens, with its id on `stdout`;
/// else its own, with its reason on `stderr`. Its warnings go to `stderr`
/// either way.
pub fn launch(gpa: std.mem.Allocator, io: Io, args: []const [:0]const u8, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    const exe = std.process.executablePathAlloc(io, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failed(stderr, "cannot find temui's own executable: {t}", .{err}),
    };
    defer gpa.free(exe);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, exe);
    for (args) |a| try argv.append(gpa, a);
    try argv.append(gpa, child_flag);

    keepStdio();
    var child = std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        // A console of its own, without a window: this one's Ctrl-C and its
        // closing don't reach the run.
        .create_no_window = true,
    }) catch |err| return failed(stderr, "cannot start {s}: {t}", .{ exe, err });

    var buffer: File.MultiReader.Buffer(2) = undefined;
    var pipes: File.MultiReader = undefined;
    pipes.init(gpa, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer pipes.deinit();
    while (true) {
        if (Ready.find(pipes.reader(0).buffered(), pipes.reader(1).buffered())) |r| {
            try stderr.writeAll(r.warnings);
            try stderr.flush();
            try stdout.print("{s}\n", .{r.id});
            try stdout.flush();
            return 0;
        }
        pipes.fill(256, .none) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
    }
    try pipes.checkAnyError();
    try stderr.writeAll(pipes.reader(1).buffered());
    switch (try child.wait(io)) {
        .exited => |code| {
            try stderr.flush();
            if (code != 0) return code;
            return failed(stderr, "the detached run ended without saying that it listens", .{});
        },
        else => |term| return failed(stderr, "the detached run ended before it listened: {any}", .{term}),
    }
}

fn failed(stderr: *Io.Writer, comptime fmt: []const u8, args: anytype) Io.Writer.Error!u8 {
    try stderr.print("temui: " ++ fmt ++ "\n", args);
    try stderr.flush();
    return 1;
}

/// What the child has said once it listens.
const Ready = struct {
    id: []const u8,
    /// What it wrote to stderr before.
    warnings: []const u8,

    /// Null until all of it has arrived.
    fn find(out: []const u8, err: []const u8) ?Ready {
        const at = std.mem.find(u8, out, mark) orelse return null;
        const rest = out[at + mark.len ..];
        const end = std.mem.findScalar(u8, rest, '\n') orelse return null;
        const warned = std.mem.find(u8, err, mark) orelse return null;
        return .{ .id = rest[0..end], .warnings = err[0..warned] };
    }
};

/// Keeps this process's own stdio from the child. Windows hands a child
/// every inheritable handle, so `id=$(temui run --detach ...)` would wait
/// for the end of a pipe that the run holds open.
fn keepStdio() void {
    if (!is_windows) return; // replaced in the child
    for ([_]File{ .stdin(), .stdout(), .stderr() }) |f| _ = SetHandleInformation(f.handle, HANDLE_FLAG_INHERIT, 0);
}

/// The run's side.
pub const Child = struct {
    /// The process's stdout and stderr.
    stdout: *File.Writer,
    stderr: *File.Writer,

    /// Says that instance `id` listens, and leaves the starting process's
    /// session and its pipes: what is printed from now on is dropped. Fails
    /// if that process is gone, as after a Ctrl-C: nobody knows of the run.
    ///
    /// Only now, so that a Ctrl-C while the game loads still ends both.
    pub fn announce(c: *Child, id: []const u8) error{ WriteFailed, NoNullDevice }!void {
        const null_device = try openNull();
        // Fails only for a process that leads a group: one started by hand.
        if (!is_windows) _ = std.c.setsid();
        const err = &c.stderr.interface;
        try err.writeAll(mark);
        try err.flush();
        const out = &c.stdout.interface;
        try out.print(mark ++ "{s}\n", .{id});
        try out.flush();
        if (is_windows) {
            // The pipes' handles stay open, with nobody at the other end: the
            // core's C runtime holds their numbers, which could otherwise
            // come to mean another file.
            c.stdout.file = null_device;
            c.stderr.file = null_device;
            _ = SetStdHandle(STD_OUTPUT_HANDLE, null_device.handle);
            _ = SetStdHandle(STD_ERROR_HANDLE, null_device.handle);
            return;
        }
        for ([_]std.c.fd_t{ 1, 2 }) |fd| _ = std.c.dup2(null_device.handle, fd);
        if (null_device.handle > 2) _ = std.c.close(null_device.handle);
    }
};

fn openNull() error{NoNullDevice}!File {
    if (is_windows) {
        const h = CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("NUL"), GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, 0, null);
        if (h == win.INVALID_HANDLE_VALUE) return error.NoNullDevice;
        return .{ .handle = h, .flags = .{ .nonblocking = false } };
    }
    const fd = std.c.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true });
    if (fd < 0) return error.NoNullDevice;
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

const HANDLE_FLAG_INHERIT = 1;
const GENERIC_WRITE = 0x40000000;
const FILE_SHARE_READ = 1;
const FILE_SHARE_WRITE = 2;
const OPEN_EXISTING = 3;
const STD_OUTPUT_HANDLE: win.DWORD = @bitCast(@as(i32, -11));
const STD_ERROR_HANDLE: win.DWORD = @bitCast(@as(i32, -12));
extern "kernel32" fn SetHandleInformation(h: win.HANDLE, mask: win.DWORD, flags: win.DWORD) callconv(.winapi) win.BOOL;
extern "kernel32" fn SetStdHandle(which: win.DWORD, h: win.HANDLE) callconv(.winapi) win.BOOL;
extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: win.DWORD, share: win.DWORD, attrs: ?*anyopaque, creation: win.DWORD, flags: win.DWORD, template: ?win.HANDLE) callconv(.winapi) win.HANDLE;

const testing = std.testing;
const Instances = @import("../testing/Instances.zig");
const Client = @import("../testing/ControlClient.zig");
const rom = @import("test_options").testcore_rom;

test "Ready: both marks and the whole id, whatever the core printed" {
    try testing.expectEqual(null, Ready.find("", ""));
    try testing.expectEqual(null, Ready.find("\x00abc", "\x00"));
    try testing.expectEqual(null, Ready.find("\x00abcdef\n", "warning"));
    try testing.expectEqual(null, Ready.find("noise\n", "\x00"));
    const r = Ready.find("noise\n\x00abcdef\n", "warning\n\x00").?;
    try testing.expectEqualStrings("abcdef", r.id);
    try testing.expectEqualStrings("warning\n", r.warnings);
}

extern "c" fn getsid(pid: std.c.pid_t) std.c.pid_t;

test "run --detach prints the id of a run that goes on by itself" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    // Its output ends, so the run holds on to neither pipe.
    const r = try in.run(&.{ "run", "--headless", "--rom", rom, "--detach", "--paused", "--option", "temui_test_nope=1" });
    defer r.deinit();
    try testing.expectEqualStrings("temui: warning: option \"temui_test_nope\" is not declared by the core; ignored\n", r.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);

    var l = try in.list();
    defer l.deinit();
    try testing.expectEqual(1, l.entries.len);
    const meta = l.entries[0].meta;
    try testing.expectEqualStrings(meta.id, std.mem.trimEnd(u8, r.stdout, "\n"));
    try testing.expectEqual(meta.id.len + 1, r.stdout.len);
    try testing.expect(meta.detached);
    if (!is_windows) {
        const pid: std.c.pid_t = @intCast(meta.pid);
        try testing.expectEqual(pid, getsid(pid));
    }

    var c: Client = try .remote(meta.socket);
    defer c.close();
    try c.ask("{\"id\":1,\"cmd\":\"step\",\"n\":3}", "{\"id\":1,\"ok\":true,\"result\":{\"frame\":3}}");
    try c.send("{\"id\":2,\"cmd\":\"kill\"}\n");
    try c.expectLast("\"id\":2,\"ok\":true");
    try in.expectNone();
}

test "run --detach fails with the run's reason and status" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const Case = struct { args: []const []const u8, code: u8, err: []const u8 };
    const base = [_][]const u8{ "run", "--headless", "--detach", "--paused" };
    const first = try in.run(&(base ++ .{ "--rom", rom, "--name", "bot" }));
    defer first.deinit();
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, first.term);
    for ([_]Case{
        .{ .args = &(base ++ .{ "--rom", "gone.rom" }), .code = 1, .err = "gone.rom" },
        .{ .args = &(base ++ .{ "--rom", rom, "--name", "bot" }), .code = 1, .err = "temui: another instance is already named 'bot'\n" },
        .{ .args = &(base ++ .{ "--rom", rom, "--persist", "Not A Name" }), .code = 2, .err = "'--persist'" },
    }) |case| {
        const r = try in.run(case.args);
        defer r.deinit();
        try testing.expectEqualStrings("", r.stdout);
        try testing.expectStringStartsWith(r.stderr, "temui: ");
        if (std.mem.find(u8, r.stderr, case.err) == null) {
            std.debug.print("no {s} in: {s}\n", .{ case.err, r.stderr });
            return error.TestUnexpectedResult;
        }
        try testing.expectEqual(std.process.Child.Term{ .exited = case.code }, r.term);
    }
    var l = try in.list();
    defer l.deinit();
    try testing.expectEqual(1, l.entries.len);
}

test "run --detach fails without a usable runtime directory: nothing could reach the run" {
    var in: Instances = try .init();
    defer in.deinit();
    try in.tmp.dir.writeFile(testing.io, .{ .sub_path = "r", .data = "" });
    const r = try in.run(&.{ "run", "--headless", "--rom", rom, "--detach" });
    defer r.deinit();
    try testing.expectStringStartsWith(r.stderr, "temui: no control socket: ");
    try testing.expectEqualStrings("", r.stdout);
    try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
}
