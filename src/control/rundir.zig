//! The runtime directory (D5): where instances register, one per user. It
//! holds each instance's lock, socket, metadata and frame file
//! (`registry.zig`), so only its owner may get in: temui creates it 0700 and
//! refuses one that isn't private.
//!
//! - Linux: `$XDG_RUNTIME_DIR/temui`, else `/tmp/temui-<uid>`.
//! - macOS: `$TMPDIR/temui` (per user, under `/var/folders`), else
//!   `/tmp/temui-<uid>`.
//! - Windows: `%LOCALAPPDATA%\temui\run`, private through the profile's ACL.
//! - `TEMUI_RUNTIME_DIR` replaces all of these.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Os = std.Target.Os.Tag;
const dirs = @import("../fs/dirs.zig");
const fs_path = @import("../fs/path.zig");
const reason = @import("../fs/reason.zig");
const text = @import("../term/text.zig");
const registry = @import("registry.zig");

const os = builtin.os.tag;
const is_windows = os == .windows;

/// The runtime directory, open for iteration.
pub const RunDir = struct {
    /// Absolute and normalized.
    path: []u8,
    dir: Io.Dir,

    pub fn deinit(r: *RunDir, gpa: Allocator, io: Io) void {
        r.dir.close(io);
        gpa.free(r.path);
        r.* = undefined;
    }
};

/// Why there is no usable runtime directory. `{f}` writes it as a sentence.
pub const Failure = struct {
    /// The directory, or the variable's value when that is what's wrong.
    /// Free with `deinit`.
    path: []u8,
    why: Why,

    pub const Why = union(enum) {
        /// Windows: `LOCALAPPDATA` is unset.
        no_base,
        /// `TEMUI_RUNTIME_DIR` isn't an absolute path.
        relative,
        /// A socket in it wouldn't fit `sun_path`.
        too_long,
        not_a_directory,
        /// Owned by this user id.
        not_ours: u32,
        /// Others may get in, by this mode.
        open_to_others: u32,
        failed: anyerror,
    };

    pub fn deinit(f: Failure, gpa: Allocator) void {
        gpa.free(f.path);
    }

    pub fn format(f: Failure, w: *Io.Writer) Io.Writer.Error!void {
        const p = text.escaped(f.path);
        switch (f.why) {
            .no_base => try w.writeAll("no runtime directory: LOCALAPPDATA is not set"),
            .relative => try w.print("TEMUI_RUNTIME_DIR must be an absolute path, not {f}", .{p}),
            .too_long => try w.print("the runtime directory {f} is too long for a socket path; set TEMUI_RUNTIME_DIR to a shorter one", .{p}),
            .not_a_directory => try w.print("the runtime directory {f} is not a directory", .{p}),
            .not_ours => |uid| try w.print("the runtime directory {f} belongs to another user (uid {d})", .{ p, uid }),
            .open_to_others => |mode| try w.print("the runtime directory {f} is open to other users (mode {o:0>4}, expected 0700)", .{ p, mode }),
            .failed => |err| try w.print("cannot use the runtime directory {f}: {s}", .{ p, reason.of(err) }),
        }
    }
};

fn Result(comptime T: type) type {
    return union(enum) { ok: T, err: Failure };
}

/// The runtime directory for this process, created if needed and checked.
pub fn open(gpa: Allocator, io: Io, env: dirs.Env) Allocator.Error!Result(RunDir) {
    return switch (try runtimeDir(gpa, os, env, currentUid())) {
        .err => |f| .{ .err = f },
        .ok => |p| openPath(io, p),
    };
}

/// Where the runtime directory is, allocated with `gpa`. Pure. A default
/// too long for a socket path falls back to `/tmp/temui-<uid>`; a
/// `TEMUI_RUNTIME_DIR` never does, as whoever set it looks for it there.
pub fn runtimeDir(gpa: Allocator, target: Os, env: dirs.Env, uid: u32) Allocator.Error!Result([]u8) {
    if (dirs.nonEmpty(env.temui_runtime_dir)) |p| {
        if (!fs_path.isAbsolute(p, target)) return failure(try gpa.dupe(u8, p), .relative);
        const dir = try fs_path.normalize(gpa, p, target);
        return if (fits(dir, target)) .{ .ok = dir } else failure(dir, .too_long);
    }
    if (target == .windows) {
        const base = dirs.nonEmpty(env.local_app_data) orelse return failure(try gpa.dupe(u8, ""), .no_base);
        if (!fs_path.isAbsolute(base, target)) return failure(try gpa.dupe(u8, base), .no_base);
        const dir = try fs_path.join(gpa, base, "temui\\run", target);
        return if (fits(dir, target)) .{ .ok = dir } else failure(dir, .too_long);
    }
    if (dirs.nonEmpty(if (target == .macos) env.tmpdir else env.xdg_runtime_dir)) |base| {
        if (fs_path.isAbsolute(base, target)) {
            const dir = try fs_path.join(gpa, base, "temui", target);
            if (fits(dir, target)) return .{ .ok = dir };
            gpa.free(dir);
        }
    }
    // Always short enough.
    return .{ .ok = try gpa.print("/tmp/temui-{d}", .{uid}) };
}

fn failure(path: []u8, why: Failure.Why) Result([]u8) {
    return .{ .err = .{ .path = path, .why = why } };
}

/// Whether the path of a socket in `dir` fits `sun_path`, with its
/// terminating NUL.
fn fits(dir: []const u8, target: Os) bool {
    const sun_path: usize = if (target == .macos) 104 else 108;
    return dir.len + 1 + registry.socket_name_len < sun_path;
}

/// Creates (0700) and opens `path`, which it takes over, and checks that it
/// is a directory only this user can enter.
fn openPath(io: Io, path: []u8) Result(RunDir) {
    const dir = openChecked(io, path) catch |err| return .{ .err = .{ .path = path, .why = .{ .failed = err } } };
    return switch (dir) {
        .ok => |d| .{ .ok = .{ .path = path, .dir = d } },
        .refused => |why| .{ .err = .{ .path = path, .why = why } },
    };
}

fn openChecked(io: Io, path: []const u8) !union(enum) { ok: Io.Dir, refused: Failure.Why } {
    const cwd = Io.Dir.cwd();
    if (is_windows) {
        try cwd.createDirPath(io, path);
        return .{ .ok = try cwd.openDir(io, path, .{ .iterate = true }) };
    }
    // Only the last component: its parent is the system's to make.
    cwd.createDir(io, path, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => |e| return e,
    };
    // Not through a symlink: in /tmp anyone can plant one, to a private
    // directory of ours that isn't a runtime directory.
    const dir = cwd.openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.NotDir, error.SymLinkLoop => return .{ .refused = .not_a_directory },
        else => |e| return e,
    };
    errdefer dir.close(io);
    // The open directory's, so nothing can change in between.
    const st = try dirOwner(dir);
    if (refusal(st, currentUid())) |why| {
        dir.close(io);
        return .{ .refused = why };
    }
    return .{ .ok = dir };
}

const Owner = struct { uid: u32, mode: u32 };

fn refusal(o: Owner, uid: u32) ?Failure.Why {
    if (o.uid != uid) return .{ .not_ours = o.uid };
    if (o.mode & 0o077 != 0) return .{ .open_to_others = o.mode & 0o7777 };
    return null;
}

/// POSIX. `Io.Dir.stat` leaves out the owner.
fn dirOwner(dir: Io.Dir) error{Unexpected}!Owner {
    if (os == .linux) {
        // The system call: glibc has no `fstat` symbol before 2.33.
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        const rc = linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .MODE = true, .UID = true }, &st);
        if (linux.errno(rc) != .SUCCESS) return error.Unexpected;
        return .{ .uid = st.uid, .mode = st.mode };
    }
    var st: std.c.Stat = undefined;
    if (std.c.fstat(dir.handle, &st) != 0) return error.Unexpected;
    return .{ .uid = st.uid, .mode = st.mode };
}

fn currentUid() u32 {
    return if (is_windows) 0 else std.c.getuid();
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;
const tmp_paths = @import("../testing/tmp.zig");

fn expectDir(want: []const u8, target: Os, env: dirs.Env) !void {
    switch (try runtimeDir(testing.allocator, target, env, 501)) {
        .ok => |p| {
            defer testing.allocator.free(p);
            try testing.expectEqualStrings(want, p);
        },
        .err => |f| {
            defer f.deinit(testing.allocator);
            std.debug.print("unexpected failure: {f}\n", .{f});
            return error.TestUnexpectedResult;
        },
    }
}

fn expectRefused(want: []const u8, target: Os, env: dirs.Env) !void {
    switch (try runtimeDir(testing.allocator, target, env, 501)) {
        .ok => |p| {
            testing.allocator.free(p);
            return error.TestExpectedFailure;
        },
        .err => |f| try expectMessage(want, f),
    }
}

/// Frees `f`.
fn expectMessage(want: []const u8, f: Failure) !void {
    defer f.deinit(testing.allocator);
    const got = try testing.allocator.print("{f}", .{f});
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "linux: XDG_RUNTIME_DIR when absolute, else /tmp" {
    try expectDir("/run/user/501/temui", .linux, .{ .xdg_runtime_dir = "/run/user/501" });
    try expectDir("/run/user/501/temui", .linux, .{ .xdg_runtime_dir = "/run/user/501/", .tmpdir = "/t" });
    for ([_]?[]const u8{ null, "", "run" }) |v|
        try expectDir("/tmp/temui-501", .linux, .{ .xdg_runtime_dir = v, .tmpdir = "/t", .home = "/home/a" });
}

test "macos: TMPDIR when absolute, else /tmp" {
    try expectDir("/var/folders/ab/T/temui", .macos, .{ .tmpdir = "/var/folders/ab/T/", .xdg_runtime_dir = "/x" });
    for ([_]?[]const u8{ null, "", "tmp" }) |v|
        try expectDir("/tmp/temui-501", .macos, .{ .tmpdir = v, .xdg_runtime_dir = "/x" });
}

test "windows: LOCALAPPDATA" {
    try expectDir("C:\\L\\temui\\run", .windows, .{ .local_app_data = "C:\\L\\", .tmpdir = "C:\\T" });
    try expectRefused("no runtime directory: LOCALAPPDATA is not set", .windows, .{ .tmpdir = "C:\\T" });
    try expectRefused("no runtime directory: LOCALAPPDATA is not set", .windows, .{ .local_app_data = "" });
}

test "TEMUI_RUNTIME_DIR overrides, and must be absolute" {
    const env: dirs.Env = .{ .temui_runtime_dir = "/r/x/", .xdg_runtime_dir = "/x", .tmpdir = "/t" };
    try expectDir("/r/x", .linux, env);
    try expectDir("/r/x", .macos, env);
    try expectDir("D:\\r", .windows, .{ .temui_runtime_dir = "D:/r", .local_app_data = "C:\\L" });
    try expectDir("/x/temui", .linux, .{ .temui_runtime_dir = "", .xdg_runtime_dir = "/x" });
    try expectRefused("TEMUI_RUNTIME_DIR must be an absolute path, not r/x", .linux, .{ .temui_runtime_dir = "r/x", .xdg_runtime_dir = "/x" });
}

test "a directory too long for a socket path falls back, an override fails" {
    // `<dir>/temui/abcdef.sock` and a NUL just fit, then don't.
    for ([_]struct { Os, usize }{ .{ .linux, 108 }, .{ .macos, 104 } }) |c| {
        const target, const sun_path = c;
        const longest = sun_path - 1 - "/abcdef.sock".len;
        const long: [128]u8 = @splat('a');
        var buf: [128]u8 = undefined;

        const ok = try std.mem.print(&buf, "/{s}", .{long[0 .. longest - "/temui".len - 1]});
        const want = try testing.allocator.print("{s}/temui", .{ok});
        defer testing.allocator.free(want);
        try testing.expectEqual(longest, want.len);
        try expectDir(want, target, .{ .xdg_runtime_dir = ok, .tmpdir = ok });
        try expectDir(want, target, .{ .temui_runtime_dir = want });

        const over = try std.mem.print(&buf, "/{s}", .{long[0 .. longest - "/temui".len]});
        try expectDir("/tmp/temui-501", target, .{ .xdg_runtime_dir = over, .tmpdir = over });

        const override = try std.mem.print(&buf, "/{s}", .{long[0..longest]});
        const msg = try testing.allocator.print("the runtime directory {s} is too long for a socket path; set TEMUI_RUNTIME_DIR to a shorter one", .{override});
        defer testing.allocator.free(msg);
        try expectRefused(msg, target, .{ .temui_runtime_dir = override, .tmpdir = "/t" });
    }
    const long_win = "C:\\" ++ @as([100]u8, @splat('a'));
    try expectRefused("the runtime directory " ++ long_win ++ "\\temui\\run is too long for a socket path; set TEMUI_RUNTIME_DIR to a shorter one", .windows, .{ .local_app_data = long_win });
}

fn openTmp(tmp: *const testing.TmpDir, sub: []const u8) !Result(RunDir) {
    var buf: tmp_paths.PathBuf = undefined;
    return openPath(testing.io, try testing.allocator.dupe(u8, tmp_paths.tmpPath(&buf, tmp, sub)));
}

test "open creates a private directory, and takes it again" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (0..2) |_| {
        var rd = switch (try openTmp(&tmp, "r")) {
            .ok => |rd| rd,
            .err => |f| {
                f.deinit(testing.allocator);
                return error.TestUnexpectedResult;
            },
        };
        defer rd.deinit(testing.allocator, testing.io);
        if (!is_windows) {
            const st = try rd.dir.stat(testing.io);
            try testing.expectEqual(0o700, st.permissions.toMode() & 0o777);
        }
    }
}

fn expectOpenRefused(tmp: *const testing.TmpDir, sub: []const u8, want: std.meta.Tag(Failure.Why)) !void {
    switch (try openTmp(tmp, sub)) {
        .ok => |r| {
            var rd = r;
            rd.deinit(testing.allocator, testing.io);
            return error.TestExpectedFailure;
        },
        .err => |f| {
            defer f.deinit(testing.allocator);
            try testing.expectEqual(want, std.meta.activeTag(f.why));
        },
    }
}

test "open refuses what isn't a private directory of ours" {
    if (is_windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    try tmp.dir.createDir(io, "open", .fromMode(0o755));
    try expectOpenRefused(&tmp, "open", .open_to_others);
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "" });
    try expectOpenRefused(&tmp, "file", .not_a_directory);
    try tmp.dir.createDir(io, "private", .fromMode(0o700));
    try tmp.dir.symLink(io, "private", "link", .{});
    try expectOpenRefused(&tmp, "link", .not_a_directory);
    try expectOpenRefused(&tmp, "no/parent", .failed);

    // Another user's can't be made here without being root.
    try testing.expectEqual(Failure.Why{ .not_ours = 0 }, refusal(.{ .uid = 0, .mode = 0o40700 }, 501).?);
    try testing.expectEqual(Failure.Why{ .open_to_others = 0o710 }, refusal(.{ .uid = 501, .mode = 0o40710 }, 501).?);
    try testing.expectEqual(null, refusal(.{ .uid = 501, .mode = 0o40700 }, 501));
}

test "failures name the directory and what's wrong" {
    const cases = [_]struct { Failure.Why, []const u8 }{
        .{ .not_a_directory, "the runtime directory /tmp/temui-501 is not a directory" },
        .{ .{ .not_ours = 502 }, "the runtime directory /tmp/temui-501 belongs to another user (uid 502)" },
        .{ .{ .open_to_others = 0o755 }, "the runtime directory /tmp/temui-501 is open to other users (mode 0755, expected 0700)" },
        .{ .{ .failed = error.AccessDenied }, "cannot use the runtime directory /tmp/temui-501: permission denied" },
    };
    for (cases) |c| try expectMessage(c[1], .{ .path = try testing.allocator.dupe(u8, "/tmp/temui-501"), .why = c[0] });
}
