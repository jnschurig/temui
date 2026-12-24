const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const File = std.Io.File;
const registry = @import("registry.zig");
const win = std.os.windows;

const is_windows = builtin.os.tag == .windows;

pub const child_flag = "--detached-child";

const mark = 0;

pub const Started = union(enum) {
    id: registry.Id,
    failed: u8,
};

pub const Options = struct {
    exe: ?[]const u8 = null,
    environ: ?*const std.process.Environ.Map = null,
};

pub fn launch(gpa: std.mem.Allocator, io: Io, args: []const [:0]const u8, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    const plain = try gpa.alloc([]const u8, args.len);
    defer gpa.free(plain);
    for (plain, args) |*p, a| p.* = a;
    switch (try start(gpa, io, plain, .{}, stderr)) {
        .failed => |code| return code,
        .id => |id| {
            try stdout.print("{s}\n", .{id});
            try stdout.flush();
            return 0;
        },
    }
}

pub fn start(gpa: std.mem.Allocator, io: Io, args: []const []const u8, o: Options, stderr: *Io.Writer) !Started {
    const own_exe: ?[:0]u8 = if (o.exe != null) null else std.process.executablePathAlloc(io, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failed(stderr, "cannot find temui's own executable: {t}", .{err}),
    };
    defer if (own_exe) |e| gpa.free(e);
    const exe = o.exe orelse own_exe.?;
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, exe);
    try argv.appendSlice(gpa, args);
    try argv.append(gpa, child_flag);

    keepStdio();
    var child = std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = o.environ,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    }) catch |err| return failed(stderr, "cannot start {s}: {t}", .{ exe, err });

    var warnings: Warnings = .{ .io = io, .pipe = child.stderr.?, .text = .init(gpa) };
    defer warnings.text.deinit();
    const thread = std.Thread.spawn(.{}, Warnings.read, .{&warnings}) catch |err| {
        child.kill(io);
        return err;
    };
    var buf: [256]u8 = undefined;
    var out = child.stdout.?.readerStreaming(io, &buf);
    const id = readId(&out.interface);
    thread.join();
    try stderr.writeAll(warnings.text.written());
    try stderr.flush();
    if (id catch {
        child.kill(io);
        return failed(stderr, "cannot read from the detached run: {t}", .{out.err.?});
    }) |i| {
        child.stdout.?.close(io);
        child.stderr.?.close(io);
        return .{ .id = i };
    }
    switch (try child.wait(io)) {
        .exited => |code| {
            if (code != 0) return .{ .failed = code };
            return failed(stderr, "the detached run ended without saying that it listens", .{});
        },
        else => |term| return failed(stderr, "the detached run ended before it listened: {any}", .{term}),
    }
}

fn failed(stderr: *Io.Writer, comptime fmt: []const u8, args: anytype) Io.Writer.Error!Started {
    try stderr.print("temui: " ++ fmt ++ "\n", args);
    try stderr.flush();
    return .{ .failed = 1 };
}

fn readId(r: *Io.Reader) error{ReadFailed}!?registry.Id {
    _ = r.discardDelimiterInclusive(mark) catch |err| switch (err) {
        error.EndOfStream => return null,
        error.ReadFailed => |e| return e,
    };
    const line = r.takeDelimiterExclusive('\n') catch |err| switch (err) {
        error.EndOfStream, error.StreamTooLong => return null,
        error.ReadFailed => |e| return e,
    };
    return if (line.len == registry.id_len) line[0..registry.id_len].* else null;
}

const Warnings = struct {
    io: Io,
    pipe: File,
    text: Io.Writer.Allocating,

    fn read(w: *Warnings) void {
        var buf: [1024]u8 = undefined;
        var r = w.pipe.readerStreaming(w.io, &buf);
        _ = r.interface.streamDelimiterEnding(&w.text.writer, mark) catch {};
    }
};

fn keepStdio() void {
    if (!is_windows) return;
    for ([_]File{ .stdin(), .stdout(), .stderr() }) |f| _ = SetHandleInformation(f.handle, HANDLE_FLAG_INHERIT, 0);
}

pub const Child = struct {
    stdout: *File.Writer,
    stderr: *File.Writer,

    pub fn announce(c: *Child, id: []const u8) error{ WriteFailed, NoNullDevice }!void {
        const null_device = try openNull();
        if (!is_windows) _ = std.c.setsid();
        const err = &c.stderr.interface;
        try err.writeByte(mark);
        try err.flush();
        const out = &c.stdout.interface;
        try out.print("{c}{s}\n", .{ mark, id });
        try out.flush();
        if (is_windows) {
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

test "readId: the whole line after the mark, whatever the core printed" {
    for ([_]struct { []const u8, ?registry.Id }{
        .{ "", null },
        .{ "noise\n", null },
        .{ "noise\n\x00abcdef\n", "abcdef".* },
        .{ "\x00abcdef\nmore", "abcdef".* },
        .{ "\x00abc\n", null },
    }) |c| {
        var r: Io.Reader = .fixed(c[0]);
        try testing.expectEqual(c[1], try readId(&r));
    }
}

extern "c" fn getsid(pid: std.c.pid_t) std.c.pid_t;

test "run --detach prints the id of a run that goes on by itself" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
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

test "run --detach starts a run that has more warnings than a pipe holds" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const windows_command_line_max = 32 * 1024;
    const options = 64;
    const key_len = if (is_windows) windows_command_line_max / options / 2 else 1100;
    const padding: [key_len]u8 = @splat('x');
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena.allocator(), &.{ "run", "--headless", "--rom", rom, "--detach", "--paused" });
    for (0..options) |i|
        try args.appendSlice(arena.allocator(), &.{ "--option", try arena.allocator().print("{d}{s}=1", .{ i, &padding }) });

    const r = try in.run(args.items);
    defer r.deinit();
    try testing.expectEqual(options, std.mem.countScalar(u8, r.stderr, '\n'));
    try testing.expect(r.stderr.len > options * key_len);
    try testing.expectEqual(registry.id_len + 1, r.stdout.len);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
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
