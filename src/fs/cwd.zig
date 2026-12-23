//! The working directory as the shell names it (logical: symlinks kept),
//! for the browser's start and for making a command-line path absolute.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const path = @import("path.zig");

const log = std.log.scoped(.app);
const os = builtin.os.tag;
const is_windows = os == .windows;

/// The working directory, logical where the shell says so: `$PWD` when it
/// is absolute and names the working directory, else the real path. If
/// neither works (the directory was deleted), `$PWD` as given, else the root.
pub fn logicalWorkingDir(gpa: Allocator, io: Io, env: *const std.process.Environ.Map) Allocator.Error![]u8 {
    const pwd: ?[]const u8 = if (is_windows) null else if (env.get("PWD")) |p| (if (path.isAbsolute(p, os)) p else null) else null;
    if (pwd) |p| if (sameAsCwd(io, p)) return path.normalize(gpa, p, os);
    const real = std.process.currentPathAlloc(io, gpa) catch |err| {
        log.warn("cannot get the working directory: {t}", .{err});
        if (pwd) |p| return path.normalize(gpa, p, os);
        return gpa.dupe(u8, if (is_windows) "C:\\" else "/");
    };
    defer gpa.free(real);
    return path.normalize(gpa, real, os);
}

/// Whether `p` (absolute) names the working directory. Real paths, not
/// inode numbers: those repeat across filesystems.
fn sameAsCwd(io: Io, p: []const u8) bool {
    var p_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var cwd_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const p_len = Io.Dir.realPathFileAbsolute(io, p, &p_buf) catch return false;
    const cwd_len = Io.Dir.cwd().realPath(io, &cwd_buf) catch return false;
    return std.mem.eql(u8, p_buf[0..p_len], cwd_buf[0..cwd_len]);
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;
const logs = @import("../testing/logs.zig");

test "sameAsCwd compares real paths" {
    if (is_windows) return error.SkipZigTest;
    const cwd = try std.process.currentPathAlloc(testing.io, testing.allocator);
    defer testing.allocator.free(cwd);
    try testing.expect(sameAsCwd(testing.io, cwd));
    const parent = Io.Dir.path.dirname(cwd) orelse return error.SkipZigTest;
    try testing.expect(!sameAsCwd(testing.io, parent));
    try testing.expect(!sameAsCwd(testing.io, "/no/such/dir/for/temui"));
}

test "logicalWorkingDir keeps a symlink that PWD names, and ignores a wrong PWD" {
    if (is_windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const real = try std.process.currentPathAlloc(testing.io, gpa);
    defer gpa.free(real);
    try tmp.dir.symLink(testing.io, real, "link", .{ .is_directory = true });
    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(tmp_path);
    const link = try Io.Dir.path.join(gpa, &.{ tmp_path, "link" });
    defer gpa.free(link);
    try expectWorkingDir(link, link);
    try expectWorkingDir(real, tmp_path);
    try expectWorkingDir(real, "link");
    try expectWorkingDir(real, null);
}

test "logicalWorkingDir falls back to PWD, then the root, when the directory was deleted" {
    if (is_windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var before = try Io.Dir.cwd().openDir(testing.io, ".", .{});
    defer before.close(testing.io);
    var gone = try tmp.dir.createDirPathOpen(testing.io, "gone", .{});
    defer gone.close(testing.io);
    try std.process.setCurrentDir(testing.io, gone);
    defer std.process.setCurrentDir(testing.io, before) catch |err| std.debug.panic("cannot return to the working directory: {t}", .{err});
    try tmp.dir.deleteDir(testing.io, "gone");
    const level = logs.quiet();
    defer logs.restore(level);
    try expectWorkingDir("/was/here", "/was/here");
    try expectWorkingDir("/", null);
}

fn expectWorkingDir(want: []const u8, pwd: ?[]const u8) !void {
    const gpa = testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    if (pwd) |p| try env.put("PWD", p);
    const got = try logicalWorkingDir(gpa, testing.io, &env);
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
}
