const std = @import("std");
const comments = @import("../comments.zig");

pub fn scan(sink: *comments.Sink) !void {
    var at: usize = 0;
    while (at < sink.source.len) {
        const end = sink.endOfLine(at);
        const line = std.mem.trimStart(u8, sink.source[at..end], " \t");
        if (std.mem.startsWith(u8, line, "#")) try sink.comment(at, end);
        at = end + 1;
    }
}

test "only lines that start with # are comments" {
    try comments.expectCommentLines(.git_config,
        \\# whole line
        \\zig-out/
        \\\#literal
        \\file#1
        \\# https://git-scm.com/docs/gitignore
        \\*.ppm binary
        \\# last
    , &.{ 1, 7 });
}
