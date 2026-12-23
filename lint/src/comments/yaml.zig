const std = @import("std");
const comments = @import("../comments.zig");
const shell = @import("shell.zig");

const key_of_shell_script = "run";

pub fn scan(sink: *comments.Sink) !void {
    var scanner: Scanner = .{ .sink = sink, .source = sink.source };
    while (scanner.at < scanner.source.len) try scanner.line();
}

const Scanner = struct {
    sink: *comments.Sink,
    source: []const u8,
    at: usize = 0,
    flow_depth: usize = 0,

    fn line(s: *Scanner) !void {
        const line_start = s.at;
        var after_space = true;
        var at_value = true;
        var token_start = s.at;
        var parent_column: ?usize = null;
        var key: []const u8 = "";
        while (s.at < s.source.len) {
            const char = s.source[s.at];
            const was_after_space = after_space;
            after_space = false;
            switch (char) {
                '\n' => {
                    s.at += 1;
                    return;
                },
                ' ', '\t', '\r' => {
                    after_space = true;
                    s.at += 1;
                    continue;
                },
                '#' => if (was_after_space) {
                    const end = s.sink.endOfLine(s.at);
                    try s.sink.comment(s.at, end);
                    s.at = end;
                    continue;
                },
                '-', '?' => if (at_value and s.spaceFollows()) {
                    parent_column = s.at - line_start;
                    s.at += 1;
                    continue;
                },
                ':' => if (s.spaceFollows()) {
                    key = std.mem.trim(u8, s.source[token_start..s.at], " \t\"'");
                    if (s.flow_depth == 0) parent_column = token_start - line_start;
                    at_value = true;
                    s.at += 1;
                    continue;
                },
                ',' => if (s.flow_depth > 0) {
                    at_value = true;
                    s.at += 1;
                    continue;
                },
                '[', '{' => if (at_value) {
                    s.flow_depth += 1;
                    s.at += 1;
                    continue;
                },
                ']', '}' => s.flow_depth -|= 1,
                '!', '&' => if (at_value) {
                    s.at = std.mem.findAnyPos(u8, s.source, s.at, " \t\r\n") orelse s.source.len;
                    continue;
                },
                '\'', '"' => if (at_value) {
                    token_start = s.at;
                    at_value = false;
                    s.at = endOfQuoted(s.source, s.at) orelse {
                        try s.sink.unterminated(s.at);
                        s.at = s.source.len;
                        return;
                    };
                    continue;
                },
                '|', '>' => if (at_value and s.flow_depth == 0) {
                    return s.blockScalar(parent_column, std.mem.eql(u8, key, key_of_shell_script));
                },
                else => {},
            }
            if (at_value) token_start = s.at;
            at_value = false;
            s.at += 1;
        }
    }

    fn spaceFollows(s: *const Scanner) bool {
        const next = s.at + 1;
        return next >= s.source.len or std.mem.findScalar(u8, " \t\r\n", s.source[next]) != null;
    }

    fn blockScalar(s: *Scanner, parent_column: ?usize, is_shell_script: bool) !void {
        const header_end = s.sink.endOfLine(s.at);
        const header = s.source[s.at..header_end];
        if (std.mem.find(u8, header, " #")) |space| try s.sink.comment(s.at + space + 1, header_end);
        const indicators, _ = std.mem.cutScalar(u8, header, ' ') orelse .{ header, "" };
        const explicit_indent: ?usize = for (indicators) |char| {
            if (std.ascii.isDigit(char)) break char - '0';
        } else null;
        s.at = @min(header_end + 1, s.source.len);

        const body_start = s.at;
        const smallest_indent = if (parent_column) |column| column + 1 else 0;
        var body_indent: ?usize = if (explicit_indent) |indent| smallest_indent -| 1 + indent else null;
        var dedented: std.ArrayList(u8) = .empty;
        while (s.at < s.source.len) {
            const end = s.sink.endOfLine(s.at);
            const text = s.source[s.at..end];
            const indent = std.mem.findNone(u8, text, " ") orelse text.len;
            const is_blank = std.mem.trim(u8, text, " \t\r").len == 0;
            if (!is_blank) {
                if (indent < body_indent orelse smallest_indent) break;
                if (body_indent == null) body_indent = indent;
            }
            try dedented.appendSlice(s.sink.arena, text[@min(indent, body_indent orelse indent)..]);
            try dedented.append(s.sink.arena, '\n');
            s.at = @min(end + 1, s.source.len);
        }

        if (!is_shell_script) return;
        var script: comments.Sink = .init(s.sink.arena, dedented.items);
        script.first_line = s.sink.lineAt(body_start);
        try shell.scan(&script);
        try s.sink.problems.appendSlice(s.sink.arena, script.problems.items);
    }
};

fn endOfQuoted(source: []const u8, start: usize) ?usize {
    const quote = source[start];
    var at = start + 1;
    while (at < source.len) : (at += 1) {
        if (quote == '"' and source[at] == '\\') {
            at += 1;
        } else if (source[at] == quote) {
            const is_escaped_quote = quote == '\'' and at + 1 < source.len and source[at + 1] == quote;
            if (!is_escaped_quote) return at + 1;
            at += 1;
        }
    }
    return null;
}

test "comments are found, scalars are not comments" {
    try comments.expectCommentLines(.yaml,
        \\# whole line
        \\a: b # trailing
        \\c: d#e
        \\f: "# no" # yes
        \\g: 'it''s # no'
        \\h: don't # yes
        \\i: [ "# no", '# no' ] # yes
        \\- { a: '# no', b: c } # yes
        \\"j k": "a
        \\  # no"
        \\# https://example.com/
        \\l: https://example.com/#a
    , &.{ 1, 2, 4, 6, 7, 8 });
}

test "block scalars are not comments, except shell comments in a run script" {
    try comments.expectCommentLines(.yaml,
        \\steps:
        \\  - name: a
        \\    run: | # yes
        \\      echo "# no"
        \\
        \\      # yes
        \\      cat <<EOF
        \\      # no
        \\      EOF
        \\      echo "${{ matrix.a }}" # yes
        \\    # yes
        \\  - run: >-
        \\      echo # yes
        \\    with:
        \\      path: |
        \\        # no
        \\      other: |2
        \\          # no
        \\        # no
        \\      # yes
        \\  - |
        \\    # no
        \\  # yes
    , &.{ 3, 6, 10, 11, 13, 20, 23 });
}

test "a block scalar that ends at once hides nothing" {
    try comments.expectCommentLines(.yaml, "a:\n  b: |\n  c: d # yes\n", &.{3});
}

test "an unterminated quote is reported, in a run script too" {
    try comments.expectProblems(.yaml, "a: b\nc: 'open\n", &.{.{ .line = 2, .kind = .unterminated }});
    try comments.expectProblems(.yaml, "run: |\n  echo\n  echo 'open\n", &.{.{ .line = 3, .kind = .unterminated }});
}
