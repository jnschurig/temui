//! Test scratch directories: by path, for code under test that takes a path
//! rather than a `Dir` (`run --dump-ppm`, the kitty file transport, detect's
//! probe objects), and what they hold.

const std = @import("std");

pub const PathBuf = [128]u8;

/// `sub` inside `tmp` (`""`: `tmp` itself), as a path relative to the
/// working directory, where `std.testing.tmpDir` puts it.
pub fn tmpPath(buf: *PathBuf, tmp: *const std.testing.TmpDir, sub: []const u8) []const u8 {
    const sep = if (sub.len == 0) "" else "/";
    return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}{s}{s}", .{ tmp.sub_path, sep, sub }) catch unreachable;
}

/// How many entries `dir` (opened with `.iterate`) holds.
pub fn countEntries(dir: std.Io.Dir) !usize {
    var n: usize = 0;
    var it = dir.iterate();
    while (try it.next(std.testing.io)) |_| n += 1;
    return n;
}

test "tmpPath names the dir and a path inside it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f", .data = "x" });
    var buf: PathBuf = undefined;
    const cwd = std.Io.Dir.cwd();
    try cwd.access(std.testing.io, tmpPath(&buf, &tmp, ""), .{});
    try cwd.access(std.testing.io, tmpPath(&buf, &tmp, "f"), .{});
}
