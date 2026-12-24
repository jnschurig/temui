const std = @import("std");
const comments = @import("../comments.zig");

const Error = std.mem.Allocator.Error || error{Reported};

pub fn scan(sink: *comments.Sink) std.mem.Allocator.Error!void {
    var scanner: Scanner = .{ .sink = sink, .source = sink.source };
    const is_script = sink.first_line == 1;
    if (is_script and std.mem.startsWith(u8, sink.source, "#!")) scanner.at = sink.endOfLine(0);
    scanner.commands(.end_of_file, 0) catch |err| switch (err) {
        error.Reported => {},
        error.OutOfMemory => return error.OutOfMemory,
    };
}

const Heredoc = struct {
    start: usize,
    delimiter: []const u8,
    strips_tabs: bool,
};

const keywords_before_a_command = std.StaticStringMap(void).initComptime(.{
    .{"if"}, .{"then"}, .{"elif"}, .{"else"}, .{"while"}, .{"until"}, .{"do"}, .{"!"}, .{"{"}, .{"time"},
});

const word_breaks = " \t\r\n;&|()<>";
const never_plain = word_breaks ++ "\\'\"$`";

const Scanner = struct {
    sink: *comments.Sink,
    source: []const u8,
    at: usize = 0,
    pending_heredocs: std.ArrayList(Heredoc) = .empty,

    const Closer = enum { end_of_file, parenthesis, backtick };

    fn commands(s: *Scanner, closer: Closer, opened_at: usize) Error!void {
        var at_word_start = true;
        var at_command = true;
        var open_cases: usize = 0;
        while (s.peek()) |char| switch (char) {
            '\n' => {
                s.at += 1;
                try s.skipHeredocBodies();
                at_word_start = true;
                at_command = true;
            },
            ' ', '\t', '\r', '>' => {
                s.at += 1;
                at_word_start = true;
            },
            ';', '&', '|' => {
                s.at += 1;
                at_word_start = true;
                at_command = true;
            },
            '<' => {
                try s.skipInputRedirection();
                at_word_start = true;
            },
            '(' => {
                const start = s.at;
                s.at += 1;
                if (at_command and s.peek() == '(') {
                    s.at += 1;
                    try s.skipArithmetic(start);
                } else {
                    try s.commands(.parenthesis, start);
                }
                at_word_start = true;
                at_command = open_cases > 0;
            },
            ')' => {
                s.at += 1;
                if (open_cases == 0 and closer == .parenthesis) return;
                at_word_start = true;
                at_command = true;
            },
            '`' => {
                const start = s.at;
                s.at += 1;
                if (closer == .backtick) return;
                try s.commands(.backtick, start);
                at_word_start = false;
                at_command = false;
            },
            '\\' => {
                const continues_line = std.mem.startsWith(u8, s.source[s.at..], "\\\n");
                s.at += 2;
                if (continues_line) continue;
                at_word_start = false;
                at_command = false;
            },
            '\'', '"', '$' => {
                try s.skipExpansionOrQuote(.unquoted);
                at_word_start = false;
                at_command = false;
            },
            '#' => if (at_word_start) {
                try s.comment(closer);
            } else {
                s.at += 1;
            },
            else => {
                const word = s.plainRun();
                const is_whole_word = at_word_start and s.atWordBreak();
                if (is_whole_word and at_command) {
                    if (std.mem.eql(u8, word, "case")) open_cases += 1;
                    if (std.mem.eql(u8, word, "esac")) open_cases -|= 1;
                }
                at_command = at_command and is_whole_word and keywords_before_a_command.has(word);
                at_word_start = false;
            },
        };
        if (closer != .end_of_file) return s.unterminated(opened_at);
        if (s.pending_heredocs.items.len > 0) return s.unterminated(s.pending_heredocs.items[0].start);
    }

    fn comment(s: *Scanner, closer: Closer) Error!void {
        const line_end = s.sink.endOfLine(s.at);
        const end = if (closer == .backtick)
            std.mem.findScalarPos(u8, s.source[0..line_end], s.at, '`') orelse line_end
        else
            line_end;
        try s.sink.comment(s.at, end);
        s.at = end;
    }

    const Context = enum { unquoted, double_quoted };

    fn skipExpansionOrQuote(s: *Scanner, context: Context) Error!void {
        const start = s.at;
        const char = s.source[s.at];
        s.at += 1;
        switch (char) {
            '\\' => s.at += 1,
            '`' => try s.commands(.backtick, start),
            '$' => try s.skipDollar(start, context),
            '"' => if (context == .unquoted) try s.skipDoubleQuoted(start),
            '\'' => if (context == .unquoted) {
                const close = std.mem.findScalarPos(u8, s.source, s.at, '\'') orelse return s.unterminated(start);
                s.at = close + 1;
            },
            else => {},
        }
    }

    fn skipDollar(s: *Scanner, start: usize, context: Context) Error!void {
        switch (s.peek() orelse return) {
            '#', '$' => s.at += 1,
            '{' => {
                s.at += 1;
                while (s.peek()) |char| {
                    if (char == '}') {
                        s.at += 1;
                        return;
                    }
                    if (char == '"') {
                        try s.skipExpansionOrQuote(.unquoted);
                    } else {
                        try s.skipExpansionOrQuote(context);
                    }
                }
                return s.unterminated(start);
            },
            '(' => {
                s.at += 1;
                if (s.peek() == '(') {
                    s.at += 1;
                    try s.skipArithmetic(start);
                } else {
                    try s.commands(.parenthesis, start);
                }
            },
            '\'' => if (context == .unquoted) {
                s.at += 1;
                while (s.peek()) |char| {
                    s.at += if (char == '\\') 2 else 1;
                    if (char == '\'') return;
                }
                return s.unterminated(start);
            },
            else => {},
        }
    }

    fn skipDoubleQuoted(s: *Scanner, start: usize) Error!void {
        while (s.peek()) |char| {
            if (char == '"') {
                s.at += 1;
                return;
            }
            try s.skipExpansionOrQuote(.double_quoted);
        }
        return s.unterminated(start);
    }

    fn skipArithmetic(s: *Scanner, start: usize) Error!void {
        var open: usize = 2;
        while (s.peek()) |char| {
            switch (char) {
                '(' => open += 1,
                ')' => open -= 1,
                else => {
                    try s.skipExpansionOrQuote(.unquoted);
                    continue;
                },
            }
            s.at += 1;
            if (open == 0) return;
        }
        return s.unterminated(start);
    }

    fn skipInputRedirection(s: *Scanner) Error!void {
        const start = s.at;
        const rest = s.source[s.at..];
        if (std.mem.startsWith(u8, rest, "<<<")) {
            s.at += 3;
            return;
        }
        if (!std.mem.startsWith(u8, rest, "<<")) {
            s.at += 1;
            return;
        }
        s.at += 2;
        const strips_tabs = s.peek() == '-';
        if (strips_tabs) s.at += 1;
        while (s.peek() == ' ' or s.peek() == '\t') s.at += 1;
        try s.pending_heredocs.append(s.sink.arena, .{
            .start = start,
            .delimiter = try s.unquotedWord(),
            .strips_tabs = strips_tabs,
        });
    }

    fn unquotedWord(s: *Scanner) Error![]const u8 {
        var word: std.ArrayList(u8) = .empty;
        var quote: ?u8 = null;
        while (s.peek()) |char| : (s.at += 1) {
            if (quote) |q| {
                if (char == q) quote = null else try word.append(s.sink.arena, char);
            } else switch (char) {
                '\'', '"' => quote = char,
                '\\' => {},
                else => {
                    if (s.atWordBreak()) break;
                    try word.append(s.sink.arena, char);
                },
            }
        }
        return word.items;
    }

    fn skipHeredocBodies(s: *Scanner) Error!void {
        for (s.pending_heredocs.items) |heredoc| {
            while (true) {
                if (s.at >= s.source.len) return s.unterminated(heredoc.start);
                const end = s.sink.endOfLine(s.at);
                const line = std.mem.trimEnd(u8, s.source[s.at..end], "\r");
                s.at = @min(end + 1, s.source.len);
                const content = if (heredoc.strips_tabs) std.mem.trimStart(u8, line, "\t") else line;
                if (std.mem.eql(u8, content, heredoc.delimiter)) break;
            }
        }
        s.pending_heredocs.clearRetainingCapacity();
    }

    fn plainRun(s: *Scanner) []const u8 {
        const start = s.at;
        s.at = std.mem.findAnyPos(u8, s.source, start, never_plain) orelse s.source.len;
        return s.source[start..s.at];
    }

    fn atWordBreak(s: *const Scanner) bool {
        const char = s.peek() orelse return true;
        return std.mem.findScalar(u8, word_breaks, char) != null;
    }

    fn peek(s: *const Scanner) ?u8 {
        return if (s.at < s.source.len) s.source[s.at] else null;
    }

    fn unterminated(s: *Scanner, start: usize) Error {
        try s.sink.unterminated(start);
        return error.Reported;
    }
};

test "comments are found after any word break" {
    try comments.expectCommentLines(.shell,
        \\#!/bin/sh
        \\# whole line
        \\echo a # trailing
        \\echo a;# after a semicolon
        \\(# in a subshell
        \\)
        \\echo a \
        \\  # after a continued line
        \\#!/bin/sh
        \\# shellcheck disable=SC2086
        \\# https://example.com/
    , &.{ 2, 3, 4, 5, 8, 9, 10 });
}

test "a # inside a word or a parameter is not a comment" {
    try comments.expectCommentLines(.shell,
        \\echo a#b $# ${#a} ${a#b} ${a# b} "${a##* #}" \# \\#
        \\echo $((16#ff)) $(( 1 << 2 )) $$#
        \\((a = 1 << 2))
        \\echo "$#" # yes
    , &.{4});
}

test "quotes hide comment markers" {
    try comments.expectCommentLines(.shell,
        \\echo ' # no' " # no" $' # \' no' "\" # no"
        \\echo "it's # no" 'say "' # yes
        \\echo "a
        \\# no
        \\" # yes
        \\echo "${a:-it's}" # yes
        \\echo "${a:-"}"}" # yes
    , &.{ 2, 5, 6, 7 });
}

test "substitutions are scanned, inside quotes too" {
    try comments.expectCommentLines(.shell,
        \\echo "$(
        \\  echo a # yes
        \\) # no" # yes
        \\echo `echo a # yes` " # no"
        \\echo "$(case a in a) echo ;; (b) echo ;; esac) # no"
        \\echo "$(if true; then case a in a) echo ;; esac; fi) # no"
        \\echo "$(echo case) # no"
    , &.{ 2, 3, 4 });
}

test "case patterns do not end a script" {
    try comments.expectCommentLines(.shell,
        \\case $1 in
        \\  a) (echo a) ;; # yes
        \\  (b) echo b ;;
        \\esac
        \\# yes
    , &.{ 2, 5 });
}

test "heredoc bodies are not comments" {
    try comments.expectCommentLines(.shell,
        \\cat <<EOF # yes
        \\# no
        \\it's
        \\EOF
        \\cat <<'A B' <<"C"
        \\# no
        \\A B
        \\# no
        \\C
        \\# yes
        \\cat <<<"a" # yes
        \\echo "$(cat <<\EOF
        \\# no )"
        \\EOF
        \\)" # yes
    , &.{ 1, 10, 11, 15 });
}

test "only <<- lets tabs precede the delimiter" {
    try comments.expectCommentLines(.shell, "cat <<-A\n# no\n\tA\n# yes\n", &.{4});
    try comments.expectCommentLines(.shell, "cat <<A\n\tA\n# no\nA\n# yes\n", &.{5});
}

test "unterminated constructs are reported where they start" {
    const open_on_line_two = [_][]const u8{
        "a\necho 'b\n",
        "a\necho \"b\n",
        "a\necho $(b\n",
        "a\necho ${b\n",
        "a\necho $((b\n",
        "a\necho `b\n",
        "a\ncat <<EOF\nb\n",
        "a\ncat <<EOF",
    };
    for (open_on_line_two) |source| {
        try comments.expectProblems(.shell, source, &.{.{ .line = 2, .kind = .unterminated }});
    }
}
