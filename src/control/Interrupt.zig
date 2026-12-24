const std = @import("std");
const builtin = @import("builtin");

const Interrupt = @This();
const is_windows = builtin.os.tag == .windows;
const posix = std.posix;
const win = std.os.windows;

requested: std.atomic.Value(bool) = .init(false),
printing: std.atomic.Value(bool) = .init(false),

var installed: Interrupt = .{};

pub fn install() *Interrupt {
    if (is_windows) {
        _ = SetConsoleCtrlHandler(onCtrl, .TRUE);
        return &installed;
    }
    const act: posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    };
    var before: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &before);
    if (before.handler.handler != posix.SIG.IGN) posix.sigaction(.INT, &act, null);
    return &installed;
}

pub fn begin(i: *Interrupt) bool {
    i.printing.store(true, .seq_cst);
    return !i.requested.load(.seq_cst);
}

pub fn end(i: *Interrupt) bool {
    i.printing.store(false, .seq_cst);
    return !i.requested.load(.seq_cst);
}

fn endsNow(i: *Interrupt) bool {
    const again = i.requested.swap(true, .seq_cst);
    return again or !i.printing.load(.seq_cst);
}

fn onSignal(_: posix.SIG) callconv(.c) void {
    if (installed.endsNow()) std.c._exit(0);
}

const CTRL_C_EVENT: win.DWORD = 0;
const CTRL_BREAK_EVENT: win.DWORD = 1;

extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (win.DWORD) callconv(.winapi) win.BOOL, add: win.BOOL) callconv(.winapi) win.BOOL;

fn onCtrl(ctrl: win.DWORD) callconv(.winapi) win.BOOL {
    if (ctrl != CTRL_C_EVENT and ctrl != CTRL_BREAK_EVENT) return .FALSE;
    if (installed.endsNow()) std.process.exit(0);
    return .TRUE;
}

const testing = std.testing;

test "between lines it ends at once" {
    var i: Interrupt = .{};
    try testing.expect(i.begin());
    try testing.expect(i.end());
    try testing.expect(i.endsNow());
    try testing.expect(!i.begin());
}

test "a line being printed is finished first, unless asked again" {
    var i: Interrupt = .{};
    try testing.expect(i.begin());
    try testing.expect(!i.endsNow());
    try testing.expect(i.endsNow());
    try testing.expect(!i.end());
}
