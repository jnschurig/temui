const std = @import("std");
const comments = @import("../comments.zig");

pub fn scan(sink: *comments.Sink) !void {
    const source = sink.source;
    var at: usize = 0;
    while (at < source.len) {
        switch (source[at]) {
            '#' => {
                const end = sink.endOfLine(at);
                try sink.comment(at, end);
                at = end;
            },
            '"', '\'' => at = endOfString(source, at) orelse return sink.unterminated(at),
            else => at += 1,
        }
    }
}

fn endOfString(source: []const u8, start: usize) ?usize {
    const quote = source[start];
    const has_escapes = quote == '"';
    const triple: []const u8 = &.{ quote, quote, quote };
    const is_multiline = std.mem.startsWith(u8, source[start..], triple);
    const delimiter = if (is_multiline) triple else triple[0..1];
    var at = start + delimiter.len;
    while (at < source.len) : (at += 1) {
        if (has_escapes and source[at] == '\\') {
            at += 1;
        } else if (std.mem.startsWith(u8, source[at..], delimiter)) {
            at += delimiter.len;
            while (is_multiline and at < source.len and source[at] == quote) at += 1;
            return at;
        } else if (source[at] == '\n' and !is_multiline) {
            return null;
        }
    }
    return null;
}

test "comments are found, strings are not comments" {
    try comments.expectCommentLines(.toml,
        \\# whole line
        \\a = "# no" # trailing
        \\b = '# no \' # after a literal string
        \\c = """
        \\# no \"""
        \\# no""""
        \\d = '''
        \\# no
        \\'''
        \\# https://example.com/
        \\[table] # after a table
    , &.{ 1, 2, 3, 11 });
}

test "an unterminated string is reported" {
    try comments.expectProblems(.toml, "a = 1\nb = \"open\n", &.{.{ .line = 2, .kind = .unterminated }});
}
