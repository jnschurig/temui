const std = @import("std");
const builtin = @import("builtin");

const SelfInfo = std.debug.SelfInfo;

pub const caches_unloaded_libraries = builtin.mode == .debug and SelfInfo != void and @hasField(SelfInfo, "ranges");

comptime {
    if (builtin.zig_version.order(.{ .major = 0, .minor = 17, .patch = 1 }) != .eq)
        @compileError("check whether std.debug.SelfInfo.Elf still keeps the unwind tables of a library after dlclose; if not, delete this file");
}

pub fn forgetUnloadedLibraries(io: std.Io) void {
    if (!caches_unloaded_libraries) return;
    const info = std.debug.getSelfDebugInfo() catch return;
    info.rwlock.lockUncancelable(io);
    defer info.rwlock.unlock(io);
    info.deinit(io);
    info.modules = .empty;
    info.ranges = .empty;
    info.unwind_cache = null;
}

pub fn rememberedLibraries() !usize {
    return (try std.debug.getSelfDebugInfo()).ranges.items.len;
}
