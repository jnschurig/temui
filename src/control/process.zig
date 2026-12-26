const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;
const win = std.os.windows;

pub const ends_gracefully = !is_windows;

pub const Error = error{ NoSuchProcess, NotAllowed };

pub fn end(pid: u32) Error!void {
    if (is_windows) return terminate(pid);
    const group_or_everyone = pid == 0 or pid > std.math.maxInt(std.c.pid_t);
    if (group_or_everyone) return error.NoSuchProcess;
    if (std.c.kill(@intCast(pid), .TERM) == 0) return;
    return if (std.c._errno().* == @backingInt(std.c.E.SRCH)) error.NoSuchProcess else error.NotAllowed;
}

fn terminate(pid: u32) Error!void {
    const h = OpenProcess(PROCESS_TERMINATE, .FALSE, pid) orelse return error.NoSuchProcess;
    defer win.CloseHandle(h);
    if (TerminateProcess(h, 1) == .FALSE) return error.NotAllowed;
}

const PROCESS_TERMINATE: win.DWORD = 0x0001;
extern "kernel32" fn OpenProcess(access: win.DWORD, inherit: win.BOOL, pid: win.DWORD) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn TerminateProcess(h: win.HANDLE, code: win.UINT) callconv(.winapi) win.BOOL;

test "a pid that names no single process is refused" {
    if (is_windows) return error.SkipZigTest;
    for ([_]u32{ 0, std.math.maxInt(u32) }) |pid| try std.testing.expectError(error.NoSuchProcess, end(pid));
}
