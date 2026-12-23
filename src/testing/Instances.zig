//! A runtime directory of a test's own, so that its instances never meet
//! another test's or the user's, and temui processes that use it.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const dirs = @import("../fs/dirs.zig");
const rundir = @import("../control/rundir.zig");
const registry = @import("../control/registry.zig");
const wait = @import("wait.zig");
const Client = @import("ControlClient.zig");
const client = @import("../control/client.zig");
const detach = @import("../control/detach.zig");

const Instances = @This();

tmp: testing.TmpDir,
/// Absolute; made by the first instance.
path: []u8,

pub fn init() !Instances {
    var tmp = testing.tmpDir(.{});
    errdefer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    return .{ .tmp = tmp, .path = try Io.Dir.path.join(testing.allocator, &.{ root, "r" }) };
}

pub fn deinit(in: *Instances) void {
    testing.allocator.free(in.path);
    in.tmp.cleanup();
}

pub fn env(in: *const Instances) dirs.Env {
    return .{ .temui_runtime_dir = in.path };
}

/// The live instances.
pub fn list(in: *const Instances) !registry.List {
    var r = switch (try rundir.open(testing.allocator, testing.io, in.env())) {
        .ok => |r| r,
        .err => |f| {
            defer f.deinit(testing.allocator);
            std.debug.print("{f}\n", .{f});
            return error.TestUnexpectedResult;
        },
    };
    defer r.deinit(testing.allocator, testing.io);
    return registry.list(testing.allocator, testing.io, r.dir);
}

/// Waits for an instance to be listed; its socket's path, to free.
pub fn waitForOne(in: *const Instances) ![]u8 {
    const d: wait.Deadline = .start(testing.io, "an instance to be listed");
    while (true) {
        var l = try in.list();
        defer l.deinit();
        if (l.entries.len > 0) return testing.allocator.dupe(u8, l.entries[0].meta.socket);
        d.tick() catch |err| {
            in.printLog();
            return err;
        };
    }
}

/// What the temui processes logged, for a test that failed.
fn printLog(in: *const Instances) void {
    const text = in.tmp.dir.readFileAlloc(testing.io, log_name, testing.allocator, .limited(1 << 20)) catch |err| {
        std.debug.print("no {s}: {t}\n", .{ log_name, err });
        return;
    };
    defer testing.allocator.free(text);
    std.debug.print("{s}:\n{s}\n", .{ log_name, text });
}

/// Ends every instance that is still listed, best effort: detached ones
/// outlive a test that fails.
pub fn killAll(in: *const Instances) void {
    var l = in.list() catch return;
    defer l.deinit();
    for (l.entries) |e| {
        var c: Client = Client.remote(e.meta.socket) catch continue;
        defer c.close();
        c.send("{\"id\":99,\"cmd\":\"kill\",\"force\":true}\n") catch continue;
        while (c.line() catch null) |_| {}
    }
}

pub fn expectNone(in: *const Instances) !void {
    var l = try in.list();
    defer l.deinit();
    try testing.expectEqual(0, l.entries.len);
}

/// No instance left a file behind (only a sweep removes those of one that
/// was cut short).
pub fn expectNoFiles(in: *const Instances) !void {
    var dir = try Io.Dir.cwd().openDir(testing.io, in.path, .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    while (try it.next(testing.io)) |e| {
        if (std.mem.eql(u8, e.name, "registry.lock")) continue;
        std.debug.print("left behind: {s}\n", .{e.name});
        return error.TestUnexpectedResult;
    }
}

const log_name = "temui.log";

/// The built temui with some arguments, without the user's environment; for
/// a command that runs a game, with the test core, a log and no config.
const Command = struct {
    argv: std.ArrayList([]const u8) = .empty,
    environ: std.process.Environ.Map,
    log_path: []u8,

    fn init(in: *const Instances, args: []const []const u8) !Command {
        const o = @import("test_options");
        const gpa = testing.allocator;
        var c: Command = .{
            .environ = .init(gpa),
            .log_path = try Io.Dir.path.join(gpa, &.{ Io.Dir.path.dirname(in.path).?, log_name }),
        };
        errdefer c.deinit();
        try c.argv.append(gpa, o.temui_exe);
        try c.argv.appendSlice(gpa, args);
        const drives = std.mem.eql(u8, args[0], "ls") or
            (std.mem.eql(u8, args[0], "ctl") and !(args.len > 1 and std.mem.eql(u8, args[1], "spawn")));
        if (!drives) try c.argv.appendSlice(gpa, &.{ "--core", o.test_core_path, "--no-config", "--log-file", c.log_path });
        try c.environ.put("TEMUI_RUNTIME_DIR", in.path);
        if (is_windows) {
            // Winsock finds its providers through it.
            const root = try testing.environ.getAlloc(gpa, "SystemRoot");
            defer gpa.free(root);
            try c.environ.put("SystemRoot", root);
        }
        return c;
    }

    fn deinit(c: *Command) void {
        c.argv.deinit(testing.allocator);
        c.environ.deinit();
        testing.allocator.free(c.log_path);
    }
};

/// Starts temui with `args`. Its output is dropped.
pub fn spawn(in: *const Instances, args: []const []const u8) !std.process.Child {
    var c: Command = try .init(in, args);
    defer c.deinit();
    // A test run in a background job ignores SIGINT, and so would the child.
    const restore = withoutInheritedSigintIgnore();
    defer restore.undo();
    return std.process.spawn(testing.io, .{
        .argv = c.argv.items,
        .environ_map = &c.environ,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
}

/// Starts a detached run with `args` through the client library.
pub fn detached(in: *const Instances, args: []const []const u8, stderr: *Io.Writer) !detach.Started {
    var c: Command = try .init(in, args);
    defer c.deinit();
    return client.spawn(testing.allocator, testing.io, c.argv.items[1..], .{ .exe = c.argv.items[0], .environ = &c.environ }, stderr);
}

/// `detached`, for a run that must start; its id.
pub fn start(in: *const Instances, args: []const []const u8) !registry.Id {
    var err: Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    switch (try in.detached(args, &err.writer)) {
        .id => |id| return id,
        .failed => |code| {
            std.debug.print("exit {d}: {s}\n", .{ code, err.written() });
            return error.RunFailed;
        },
    }
}

pub const Output = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(r: *const Output) void {
        testing.allocator.free(r.stdout);
        testing.allocator.free(r.stderr);
    }
};

/// Runs temui with `args` until it has ended and nothing holds its output
/// open. (On Windows a run that hangs ends only by the test's own timeout:
/// Zig 0.17.1 can't cancel the reads of its output.)
pub fn run(in: *const Instances, args: []const []const u8) !Output {
    return in.runWith(args, null);
}

/// `run`, with `stdin` as its input.
pub fn runWith(in: *const Instances, args: []const []const u8, stdin: ?[]const u8) !Output {
    return in.runCommand(args, stdin) catch |err| {
        in.printLog();
        return err;
    };
}

/// `std.process.run`, which has no stdin.
fn runCommand(in: *const Instances, args: []const []const u8, stdin: ?[]const u8) !Output {
    const io = testing.io;
    const gpa = testing.allocator;
    var c: Command = try .init(in, args);
    defer c.deinit();
    const input: ?Io.File = if (stdin) |text| input: {
        try in.tmp.dir.writeFile(io, .{ .sub_path = "stdin", .data = text });
        break :input try in.tmp.dir.openFile(io, "stdin", .{});
    } else null;
    defer if (input) |f| f.close(io);
    var child = try std.process.spawn(io, .{
        .argv = c.argv.items,
        .environ_map = &c.environ,
        .stdin = if (input) |f| .{ .file = f } else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    });
    defer child.kill(io);
    var buf: Io.File.MultiReader.Buffer(2) = undefined;
    var output: Io.File.MultiReader = undefined;
    output.init(gpa, io, buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer output.deinit();
    while (output.fill(64, .{ .duration = .{ .raw = wait.default_timeout, .clock = .awake } })) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try output.checkAnyError();
    const term = try child.wait(io);
    const out = try output.toOwnedSlice(0);
    errdefer gpa.free(out);
    return .{ .term = term, .stdout = out, .stderr = try output.toOwnedSlice(1) };
}

/// Runs temui with `args`, and checks its exit status and its output: all of
/// stdout, and a part of stderr (empty: nothing there).
pub fn expectRun(in: *const Instances, args: []const []const u8, code: u8, stdout: []const u8, stderr: []const u8) !void {
    const r = try in.run(args);
    defer r.deinit();
    errdefer std.debug.print("{s} {s}: {any}\nstdout: {s}\nstderr: {s}\n", .{ args[0], args[args.len - 1], r.term, r.stdout, r.stderr });
    try testing.expectEqualStrings(stdout, r.stdout);
    if (stderr.len == 0) try testing.expectEqualStrings("", r.stderr);
    try testing.expect(std.mem.find(u8, r.stderr, stderr) != null);
    try testing.expectEqual(std.process.Child.Term{ .exited = code }, r.term);
}

/// Runs `ctl` with `args` on the one instance there is, and checks its exit
/// status and for `part` in what it printed.
pub fn expectCtl(in: *const Instances, args: []const []const u8, code: u8, part: []const u8) !void {
    const id = id: {
        var l = try in.list();
        defer l.deinit();
        try testing.expectEqual(1, l.entries.len);
        break :id try testing.allocator.dupe(u8, l.entries[0].meta.id);
    };
    defer testing.allocator.free(id);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "ctl", id });
    try argv.appendSlice(testing.allocator, args);
    const r = try in.run(argv.items);
    defer r.deinit();
    errdefer std.debug.print("ctl {s}: {any}, not {d} with {s}\nstdout: {s}\nstderr: {s}\n", .{ args[0], r.term, code, part, r.stdout, r.stderr });
    try testing.expectEqual(std.process.Child.Term{ .exited = code }, r.term);
    try testing.expect(std.mem.find(u8, if (code == 0) r.stdout else r.stderr, part) != null);
}

const is_windows = @import("builtin").os.tag == .windows;

const Interrupt = struct {
    before: if (is_windows) void else std.posix.Sigaction,

    fn undo(i: Interrupt) void {
        if (!is_windows) std.posix.sigaction(.INT, &i.before, null);
    }
};

fn withoutInheritedSigintIgnore() Interrupt {
    if (is_windows) return .{ .before = {} };
    const posix = std.posix;
    var i: Interrupt = undefined;
    const dfl: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.INT, &dfl, &i.before);
    return i;
}
