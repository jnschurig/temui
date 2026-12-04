//! Bare `temui`: the ROM browser and at most one game over one terminal
//! session (roadmap 08). A stub until the app loop lands.

const std = @import("std");
const cli = @import("cli.zig");
const host = @import("libretro/host.zig");

/// Runs the browser until the user quits. On failure `diag` says why.
pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    opts: *const cli.Options,
    diag: *host.Diagnostic,
) !void {
    _ = .{ gpa, io, env, opts };
    diag.set("the ROM browser is not built yet; use 'temui play <rom>'", .{});
    return error.NotImplemented;
}
