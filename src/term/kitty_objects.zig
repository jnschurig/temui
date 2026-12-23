//! The shm objects and temp files that kitty graphics' `shm` and `file`
//! transports (`caps.Transport`) name. POSIX-only.

const std = @import("std");
const builtin = @import("builtin");

const c = std.c;
const session = @import("session.zig");

const posix = builtin.os.tag != .windows;

const macos_shm_name_max = 31;

pub fn defaultTmpDir() []const u8 {
    if (posix) if (c.getenv("TMPDIR")) |p| {
        const s = std.mem.span(p);
        if (s.len > 0) return s;
    };
    return "/tmp";
}

pub fn writeFile(path: [:0]const u8, bytes: []const u8) !void {
    // EXCL: never follow or reuse something already at this name.
    const fd = c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, @as(c.mode_t, 0o600));
    if (fd < 0) return error.TempFileOpen;
    defer _ = c.close(fd);
    errdefer _ = c.unlink(path);
    session.writeFd(fd, bytes) catch return error.TempFileWrite;
}

pub fn writeShm(name: [:0]const u8, bytes: []const u8) !void {
    if (name.len > macos_shm_name_max) return error.ShmNameTooLong;
    const flags: c_int = @bitCast(c.O{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true });
    const fd = c.shm_open(name, flags, @as(c.mode_t, 0o600));
    if (fd < 0) return error.ShmOpen;
    defer _ = c.close(fd);
    errdefer _ = c.shm_unlink(name);
    if (c.ftruncate(fd, @intCast(bytes.len)) != 0) return error.ShmTruncate;
    const p = c.mmap(null, bytes.len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
    if (p == c.MAP_FAILED) return error.ShmMap;
    const mem: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(p));
    @memcpy(mem[0..bytes.len], bytes);
    _ = c.munmap(mem, bytes.len);
}

test "writeFile: a file or link already at the name is refused, not written through" {
    if (!posix) return error.SkipZigTest;
    const testing = std.testing;
    const tmp_path = @import("../testing/tmp.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "victim", .data = "save" });
    try tmp.dir.symLink(testing.io, "victim", "link", .{});
    var buf: tmp_path.PathBuf = undefined;
    for ([_][]const u8{ "victim", "link" }) |name| {
        const path = try testing.allocator.dupeSentinel(u8, tmp_path.tmpPath(&buf, &tmp, name), 0);
        defer testing.allocator.free(path);
        try testing.expectError(error.TempFileOpen, writeFile(path, "frame"));
    }
    var got: [16]u8 = undefined;
    try testing.expectEqualStrings("save", try tmp.dir.readFile(testing.io, "victim", &got));
}
