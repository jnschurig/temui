const std = @import("std");
const comments = @import("../comments.zig");

pub fn scan(sink: *comments.Sink) !void {
    const source = sink.source;
    var at: usize = 0;
    while (at < source.len) {
        const rest = source[at..];
        if (std.mem.startsWith(u8, rest, "//")) {
            const end = endOfSplicedLine(source, at);
            try sink.comment(at, end);
            at = end;
        } else if (std.mem.startsWith(u8, rest, "/*")) {
            const close = std.mem.findPos(u8, source, at + 2, "*/") orelse return sink.unterminated(at);
            try sink.comment(at, close + 2);
            at = close + 2;
        } else switch (rest[0]) {
            '"', '\'' => |quote| at = endOfLiteral(source, at + 1, quote),
            else => at += 1,
        }
    }
}

fn endOfSplicedLine(source: []const u8, start: usize) usize {
    var from = start;
    while (std.mem.findScalarPos(u8, source, from, '\n')) |newline| {
        if (!std.mem.endsWith(u8, std.mem.trimEnd(u8, source[start..newline], "\r"), "\\")) return newline;
        from = newline + 1;
    }
    return source.len;
}

fn endOfLiteral(source: []const u8, start: usize, quote: u8) usize {
    var at = start;
    while (at < source.len) : (at += 1) {
        if (source[at] == '\\') {
            at += 1;
        } else if (source[at] == quote) {
            return at + 1;
        } else if (source[at] == '\n') {
            return at;
        }
    }
    return source.len;
}

test "every comment form is found, a block once" {
    try comments.expectCommentLines(.c,
        \\/* block
        \\ * continued */
        \\int a; /* trailing */ int b; // line
        \\// spliced \
        \\   into this line
        \\int c; // NOLINT
    , &.{ 1, 3, 3, 4, 6 });
}

test "string and character literals are not comments" {
    try comments.expectCommentLines(.c,
        \\const char *a = "// no /* no */";
        \\const char *b = "\"// no";
        \\int c = '"'; int d = '\''; int e = 4 / 2;
        \\#error don't stop here
        \\int f; // yes
    , &.{5});
}

test "lone URLs are allowed" {
    try comments.expectCommentLines(.c,
        \\/* https://example.com/a */
        \\// https://example.com/b
        \\/* https://example.com/c
        \\ * https://example.com/d */
    , &.{3});
}

test "an unterminated block comment is reported" {
    try comments.expectProblems(.c, "int a;\n/* open", &.{.{ .line = 2, .kind = .unterminated }});
}
