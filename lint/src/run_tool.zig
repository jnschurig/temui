const std = @import("std");
const comments = @import("comments.zig");
const tracked = @import("tracked.zig");

const Group = enum {
    shell,
    c,
    workflows,

    fn contains(group: Group, path: []const u8, source: []const u8) bool {
        const language = comments.Language.detect(path, source);
        return switch (group) {
            .shell => language == .shell,
            .c => language == .c,
            .workflows => language == .yaml and std.mem.startsWith(u8, path, ".github/workflows/"),
        };
    }
};

const files_placeholder = "{files}";

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const group = std.meta.stringToEnum(Group, args[1]) orelse return error.UnknownGroup;
    const command = args[2..];

    var files: std.ArrayList([]const u8) = .empty;
    var paths = try tracked.files(io, arena);
    while (paths.next()) |path| {
        const source = try tracked.read(io, arena, path) orelse continue;
        if (group.contains(path, source)) try files.append(arena, path);
    }
    if (files.items.len == 0) return 0;

    var argv: std.ArrayList([]const u8) = .empty;
    for (command) |arg| {
        if (std.mem.eql(u8, arg, files_placeholder)) {
            try argv.appendSlice(arena, files.items);
        } else {
            try argv.append(arena, arg);
        }
    }

    var child = std.process.spawn(io, .{ .argv = argv.items }) catch |err| switch (err) {
        error.FileNotFound => {
            std.log.err("{s} is not on PATH: run `mise install`", .{command[0]});
            return 1;
        },
        else => return err,
    };
    return switch (try child.wait(io)) {
        .exited => |code| code,
        else => 1,
    };
}

test "a group holds only its own kind of file" {
    try std.testing.expect(Group.shell.contains(".githooks/pre-commit", "#!/bin/sh\n"));
    try std.testing.expect(!Group.shell.contains("src/main.zig", ""));
    try std.testing.expect(Group.c.contains("src/audio/ma_shim.c", ""));
    try std.testing.expect(Group.workflows.contains(".github/workflows/ci.yml", ""));
    try std.testing.expect(!Group.workflows.contains(".github/dependabot.yml", ""));
}
