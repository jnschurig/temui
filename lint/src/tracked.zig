const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Iterator = struct {
    paths: std.mem.TokenIterator(u8, .scalar),

    pub fn next(it: *Iterator) ?[]const u8 {
        while (it.paths.next()) |path| {
            if (!std.mem.startsWith(u8, path, "vendor/") and !std.mem.endsWith(u8, path, ".md")) return path;
        }
        return null;
    }
};

pub fn files(io: Io, arena: Allocator) !Iterator {
    return .{ .paths = std.mem.tokenizeScalar(u8, try git(io, arena, &.{ "ls-files", "-z" }), 0) };
}

pub fn read(io: Io, arena: Allocator, path: []const u8) !?[]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

pub fn git(io: Io, arena: Allocator, arguments: []const []const u8) ![]const u8 {
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{"git"}, arguments });
    const result = try std.process.run(arena, io, .{ .argv = argv });
    const succeeded = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!succeeded) {
        std.log.err("git {s} failed: {s}", .{ arguments[0], result.stderr });
        return error.GitFailed;
    }
    return result.stdout;
}
