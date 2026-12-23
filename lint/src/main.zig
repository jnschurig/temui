const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const comments = @import("comments.zig");
const unconverted = @import("unconverted.zig");

const list_path = "lint/unconverted.txt";
const base_ref = "origin/main";

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_file: Io.File.Writer = .initStreaming(.stderr(), io, &stderr_buffer);
    const stderr = &stderr_file.interface;

    const list: unconverted.List = try .parse(arena, try readFile(io, arena, list_path));
    const base_list = try readBaseList(io, arena);

    var files: std.ArrayList(unconverted.CheckedFile) = .empty;
    var failures: usize = 0;
    var tracked = std.mem.tokenizeScalar(u8, try git(io, arena, &.{ "ls-files", "-z" }), 0);
    while (tracked.next()) |path| {
        if (std.mem.startsWith(u8, path, "vendor/") or std.mem.endsWith(u8, path, ".md")) continue;
        const source = readFile(io, arena, path) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        const language = comments.Language.detect(path, source) orelse {
            try stderr.print("{s}:1: unknown kind of file: add it to `Language` in lint/src/comments.zig\n", .{path});
            failures += 1;
            continue;
        };
        const problems = try comments.check(arena, language, source);
        try files.append(arena, .{ .path = path, .problems = problems });
        for (problems) |problem| {
            if (problem.kind == .comment and list.contains(path)) continue;
            try stderr.print("{s}:{d}: {s}\n", .{ path, problem.line, switch (problem.kind) {
                .comment => "comments are not allowed, except a lone URL",
                .unterminated => "a quote, block or substitution that starts here never ends",
            } });
            failures += 1;
        }
    }

    for (try list.complaints(arena, files.items, base_list)) |complaint| {
        try stderr.print("{s}:{d}: {s} {s}\n", .{ list_path, complaint.list_line, complaint.listed_path, switch (complaint.reason) {
            .not_tracked => "is not a tracked file: remove this line",
            .already_clean => "has no comments left: remove this line",
            .not_on_base_list => "is not on " ++ base_ref ++ "'s list: remove its comments instead",
        } });
        failures += 1;
    }

    try stderr.flush();
    return if (failures == 0) 0 else 1;
}

fn readBaseList(io: Io, arena: Allocator) !?unconverted.List {
    const listing = try git(io, arena, &.{ "ls-tree", "--name-only", base_ref, "--", list_path });
    if (listing.len == 0) return null;
    return try .parse(arena, try git(io, arena, &.{ "show", base_ref ++ ":" ++ list_path }));
}

fn readFile(io: Io, arena: Allocator, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
}

fn git(io: Io, arena: Allocator, arguments: []const []const u8) ![]const u8 {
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

test {
    _ = comments;
    _ = @import("comments/zig.zig");
    _ = @import("comments/c.zig");
    _ = @import("comments/shell.zig");
    _ = @import("comments/yaml.zig");
    _ = @import("comments/toml.zig");
    _ = @import("comments/git_config.zig");
    _ = unconverted;
}
