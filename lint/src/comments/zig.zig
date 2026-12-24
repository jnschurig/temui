const std = @import("std");
const comments = @import("../comments.zig");

pub fn scan(sink: *comments.Sink, source: [:0]const u8) !void {
    var tokenizer: std.zig.Tokenizer = .init(source);
    var previous_end: usize = 0;
    while (true) {
        const token = tokenizer.next();
        try scanGap(sink, previous_end, token.loc.start);
        switch (token.tag) {
            .eof => return,
            .doc_comment, .container_doc_comment => try sink.comment(token.loc.start, token.loc.end),
            else => {},
        }
        previous_end = token.loc.end;
    }
}

fn scanGap(sink: *comments.Sink, start: usize, end: usize) !void {
    var at = start;
    while (std.mem.findPos(u8, sink.source[0..end], at, "//")) |slashes| {
        at = @min(sink.endOfLine(slashes), end);
        try sink.comment(slashes, at);
    }
}

test "every comment form is found" {
    try comments.expectCommentLines(.zig,
        \\//! container doc
        \\const a = 1; // trailing
        \\/// doc
        \\fn b() void {
        \\    // first
        \\    // second
        \\}
        \\//// four slashes
        \\//
    , &.{ 1, 2, 3, 5, 6, 8, 9 });
}

test "switching a linter or the formatter off is a comment" {
    try comments.expectCommentLines(.zig,
        \\// zlinter-disable
        \\const a = 1; // zlinter-disable-current-line
        \\// zig fmt: off
    , &.{ 1, 2, 3 });
}

test "string literals are not comments" {
    try comments.expectCommentLines(.zig,
        \\const a = "// no";
        \\const b = "\"// no";
        \\const c =
        \\    \\// no
        \\    \\/// no
        \\;
        \\const d = '/';
        \\const e = 4 / 2;
        \\const @"// no" = 1;
    , &.{});
}

test "lone URLs are allowed in every form" {
    try comments.expectCommentLines(.zig,
        \\//! https://example.com/a
        \\/// https://example.com/b
        \\// https://example.com/c
        \\const a = 1; // https://example.com/d
        \\// see https://example.com/e
    , &.{5});
}
