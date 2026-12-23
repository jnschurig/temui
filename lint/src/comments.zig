const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Problem = struct {
    line: usize,
    kind: Kind,

    pub const Kind = enum { comment, unterminated };
};

pub const Language = enum {
    zig,
    c,
    shell,
    yaml,
    toml,
    git_config,
    no_comment_syntax,

    const by_extension = std.StaticStringMap(Language).initComptime(.{
        .{ ".zig", .zig },
        .{ ".zon", .zig },
        .{ ".c", .c },
        .{ ".h", .c },
        .{ ".sh", .shell },
        .{ ".yml", .yaml },
        .{ ".yaml", .yaml },
        .{ ".toml", .toml },
        .{ ".bin", .no_comment_syntax },
        .{ ".jpg", .no_comment_syntax },
        .{ ".json", .no_comment_syntax },
        .{ ".jsonl", .no_comment_syntax },
        .{ ".log", .no_comment_syntax },
        .{ ".ppm", .no_comment_syntax },
        .{ ".rom", .no_comment_syntax },
        .{ ".sig", .no_comment_syntax },
        .{ ".txt", .no_comment_syntax },
    });

    const by_name = std.StaticStringMap(Language).initComptime(.{
        .{ ".gitattributes", .git_config },
        .{ ".gitignore", .git_config },
        .{ "LICENSE", .no_comment_syntax },
    });

    pub fn detect(path: []const u8, source: []const u8) ?Language {
        const name = std.Io.Dir.path.basenamePosix(path);
        if (by_name.get(name)) |language| return language;
        if (by_extension.get(std.Io.Dir.path.extension(name))) |language| return language;
        if (!std.mem.startsWith(u8, source, "#!")) return null;
        const shebang, _ = std.mem.cutScalar(u8, source, '\n') orelse .{ source, "" };
        return if (std.mem.endsWith(u8, std.mem.trimEnd(u8, shebang, " \r"), "sh")) .shell else null;
    }
};

pub fn check(arena: Allocator, language: Language, source: []const u8) Allocator.Error![]const Problem {
    var sink: Sink = .init(arena, source);
    switch (language) {
        .zig => try @import("comments/zig.zig").scan(&sink, try arena.dupeSentinel(u8, source, 0)),
        .c => try @import("comments/c.zig").scan(&sink),
        .shell => try @import("comments/shell.zig").scan(&sink),
        .yaml => try @import("comments/yaml.zig").scan(&sink),
        .toml => try @import("comments/toml.zig").scan(&sink),
        .git_config => try @import("comments/git_config.zig").scan(&sink),
        .no_comment_syntax => {},
    }
    return sink.problems.items;
}

pub const Sink = struct {
    arena: Allocator,
    source: []const u8,
    first_line: usize = 1,
    problems: std.ArrayList(Problem) = .empty,

    pub fn init(arena: Allocator, source: []const u8) Sink {
        return .{ .arena = arena, .source = source };
    }

    pub fn comment(sink: *Sink, start: usize, end: usize) Allocator.Error!void {
        if (!isOnlyUrl(sink.source[start..end])) try sink.add(start, .comment);
    }

    pub fn unterminated(sink: *Sink, start: usize) Allocator.Error!void {
        try sink.add(start, .unterminated);
    }

    pub fn endOfLine(sink: *const Sink, from: usize) usize {
        return std.mem.findScalarPos(u8, sink.source, from, '\n') orelse sink.source.len;
    }

    pub fn lineAt(sink: *const Sink, at: usize) usize {
        return sink.first_line + std.mem.countScalar(u8, sink.source[0..at], '\n');
    }

    fn add(sink: *Sink, at: usize, kind: Problem.Kind) Allocator.Error!void {
        try sink.problems.append(sink.arena, .{ .line = sink.lineAt(at), .kind = kind });
    }
};

fn isOnlyUrl(comment: []const u8) bool {
    const text = std.mem.trim(u8, comment, "/*!# \t\r\n");
    const address = std.mem.cutPrefix(u8, text, "https://") orelse
        std.mem.cutPrefix(u8, text, "http://") orelse return false;
    return address.len > 0 and std.mem.findAny(u8, address, " \t\r\n") == null;
}

pub fn expectProblems(language: Language, source: []const u8, expected: []const Problem) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualSlices(Problem, expected, try check(arena.allocator(), language, source));
}

pub fn expectCommentLines(language: Language, source: []const u8, comptime lines: []const usize) !void {
    var expected: [lines.len]Problem = undefined;
    for (&expected, lines) |*problem, line| problem.* = .{ .line = line, .kind = .comment };
    try expectProblems(language, source, &expected);
}

test "a language is found by name, extension or shell shebang" {
    try std.testing.expectEqual(.zig, Language.detect("src/main.zig", ""));
    try std.testing.expectEqual(.zig, Language.detect("build.zig.zon", ""));
    try std.testing.expectEqual(.git_config, Language.detect("docs/.gitignore", ""));
    try std.testing.expectEqual(.no_comment_syntax, Language.detect("LICENSE", ""));
    try std.testing.expectEqual(.shell, Language.detect(".githooks/pre-commit", "#!/usr/bin/env bash\necho\n"));
    try std.testing.expectEqual(null, Language.detect("tools/report", "#!/usr/bin/env python3\n"));
    try std.testing.expectEqual(null, Language.detect("tools/report.py", ""));
}

test "only a lone URL is allowed" {
    try std.testing.expect(isOnlyUrl("// https://ziglang.org/"));
    try std.testing.expect(isOnlyUrl("/* http://example.com/a#b */"));
    try std.testing.expect(!isOnlyUrl("// see https://ziglang.org/"));
    try std.testing.expect(!isOnlyUrl("// https://ziglang.org/ explains this"));
    try std.testing.expect(!isOnlyUrl("// https://"));
    try std.testing.expect(!isOnlyUrl("//"));
}
