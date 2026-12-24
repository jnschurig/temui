const std = @import("std");
const Io = std.Io;
const comments = @import("comments.zig");
const tracked = @import("tracked.zig");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_file: Io.File.Writer = .initStreaming(.stderr(), io, &stderr_buffer);
    const stderr = &stderr_file.interface;

    var failures: usize = 0;
    var paths = try tracked.files(io, arena);
    while (paths.next()) |path| {
        const source = try tracked.read(io, arena, path) orelse continue;
        const language = comments.Language.detect(path, source) orelse {
            try stderr.print("{s}:1: unknown kind of file: add it to `Language` in lint/src/comments.zig\n", .{path});
            failures += 1;
            continue;
        };
        for (try comments.check(arena, language, source)) |problem| {
            try stderr.print("{s}:{d}: {s}\n", .{ path, problem.line, switch (problem.kind) {
                .comment => "comments are not allowed, except a lone URL",
                .unterminated => "a quote, block or substitution that starts here never ends",
            } });
            failures += 1;
        }
    }

    try stderr.flush();
    return if (failures == 0) 0 else 1;
}

test {
    _ = comments;
    _ = @import("comments/zig.zig");
    _ = @import("comments/c.zig");
    _ = @import("comments/shell.zig");
    _ = @import("comments/yaml.zig");
    _ = @import("comments/toml.zig");
    _ = @import("comments/git_config.zig");
    _ = @import("run_tool.zig");
}
