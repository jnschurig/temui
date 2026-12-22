//! A runtime directory of a test's own, so that its instances never meet
//! another test's or the user's, and temui processes that use it.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const dirs = @import("../fs/dirs.zig");
const rundir = @import("../control/rundir.zig");
const registry = @import("../control/registry.zig");
const wait = @import("wait.zig");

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
        try d.tick();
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

/// Starts the built temui with `args` and the test core, without the user's
/// environment or config. Its output is dropped.
pub fn spawn(in: *const Instances, args: []const []const u8) !std.process.Child {
    const o = @import("test_options");
    const gpa = testing.allocator;
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    const log_path = try Io.Dir.path.join(gpa, &.{ std.Io.Dir.path.dirname(in.path).?, "temui.log" });
    defer gpa.free(log_path);
    try argv.append(gpa, o.temui_exe);
    try argv.appendSlice(gpa, args);
    try argv.appendSlice(gpa, &.{ "--core", o.test_core_path, "--no-config", "--log-file", log_path });
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    try environ.put("TEMUI_RUNTIME_DIR", in.path);
    // A test run in a background job ignores SIGINT, and so would the child.
    const restore = defaultInterrupt();
    defer restore.undo();
    return std.process.spawn(testing.io, .{
        .argv = argv.items,
        .environ_map = &environ,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
}

const is_windows = @import("builtin").os.tag == .windows;

const Interrupt = struct {
    before: if (is_windows) void else std.posix.Sigaction,

    fn undo(i: Interrupt) void {
        if (!is_windows) std.posix.sigaction(.INT, &i.before, null);
    }
};

fn defaultInterrupt() Interrupt {
    if (is_windows) return .{ .before = {} };
    const posix = std.posix;
    var i: Interrupt = undefined;
    const dfl: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.INT, &dfl, &i.before);
    return i;
}
