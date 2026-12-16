//! The shm objects and temp files that kitty graphics' `shm` and `file`
//! transports (`caps.Transport`) name. POSIX-only.

const std = @import("std");
const builtin = @import("builtin");

const c = std.c;

const posix = builtin.os.tag != .windows;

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
    var rest = bytes;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n < 0) {
            if (c._errno().* == @backingInt(c.E.INTR)) continue;
            return error.TempFileWrite;
        }
        rest = rest[@intCast(n)..];
    }
}

pub fn writeShm(name: [:0]const u8, bytes: []const u8) !void {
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
