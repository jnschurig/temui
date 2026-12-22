//! Splits a byte stream into the control protocol's lines: bytes are read
//! into it as they come, and whole lines taken out.
//!
//!     const n = read(socket, try lines.space(gpa, chunk));
//!     lines.filled(n);
//!     while (try lines.next()) |line| …

const std = @import("std");
const Allocator = std.mem.Allocator;

const LineBuf = @This();

/// A buffer that grew past this for a long line is freed once empty.
const keep_capacity = 256 * 1024;

/// The longest line taken, its newline not counted.
limit: usize,
/// `buf.items[start..]` isn't taken yet, and has no newline before
/// `searched`.
buf: std.ArrayList(u8) = .empty,
start: usize = 0,
searched: usize = 0,

pub fn init(limit: usize) LineBuf {
    return .{ .limit = limit };
}

pub fn deinit(l: *LineBuf, gpa: Allocator) void {
    l.buf.deinit(gpa);
    l.* = undefined;
}

/// Room for at least `min` more bytes. Lines `next` returned are gone.
pub fn space(l: *LineBuf, gpa: Allocator, min: usize) Allocator.Error![]u8 {
    const left = l.pending();
    if (left == 0 and l.buf.capacity > keep_capacity) {
        l.buf.clearAndFree(gpa);
        l.start = 0;
        l.searched = 0;
    } else if (l.start > 0 and l.buf.capacity - l.buf.items.len < min) {
        // Only when out of room, so a line isn't moved for every read.
        @memmove(l.buf.items[0..left], l.buf.items[l.start..]);
        l.buf.items.len = left;
        l.searched -= l.start;
        l.start = 0;
    }
    try l.buf.ensureUnusedCapacity(gpa, min);
    return l.buf.unusedCapacitySlice();
}

/// The first `n` bytes of `space` now hold data.
pub fn filled(l: *LineBuf, n: usize) void {
    l.buf.items.len += n;
    std.debug.assert(l.buf.items.len <= l.buf.capacity);
}

/// The next whole line, without its newline; null until more is read. It
/// stays valid until the next `space`. error.LineTooLong as soon as a line
/// is past the limit, whole or not: there is no going on after it.
pub fn next(l: *LineBuf) error{LineTooLong}!?[]const u8 {
    const items = l.buf.items;
    const end = std.mem.findScalarPos(u8, items, l.searched, '\n') orelse {
        l.searched = items.len;
        return if (l.pending() > l.limit) error.LineTooLong else null;
    };
    const line = items[l.start..end];
    if (line.len > l.limit) return error.LineTooLong;
    l.start = end + 1;
    l.searched = l.start;
    return line;
}

/// Bytes held that no line returned so far covers.
pub fn pending(l: *const LineBuf) usize {
    return l.buf.items.len - l.start;
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;

fn feed(l: *LineBuf, bytes: []const u8) !void {
    const room = try l.space(testing.allocator, bytes.len);
    @memcpy(room[0..bytes.len], bytes);
    l.filled(bytes.len);
}

fn expectLine(l: *LineBuf, want: ?[]const u8) !void {
    const got = try l.next();
    if (want) |w| try testing.expectEqualStrings(w, got.?) else try testing.expectEqual(null, got);
}

test "a line split across reads, several lines in one" {
    var l: LineBuf = .init(100);
    defer l.deinit(testing.allocator);
    try expectLine(&l, null);
    try feed(&l, "ab");
    try expectLine(&l, null);
    try feed(&l, "c");
    try expectLine(&l, null);
    try feed(&l, "\none\n\ntw");
    try expectLine(&l, "abc");
    try expectLine(&l, "one");
    try expectLine(&l, "");
    try expectLine(&l, null);
    try feed(&l, "o\n");
    try expectLine(&l, "two");
    try expectLine(&l, null);
}

test "every split of a stream gives the same lines" {
    const stream = "a\nbcd\n\nefghij\nk";
    for (1..stream.len) |chunk| {
        var l: LineBuf = .init(6);
        defer l.deinit(testing.allocator);
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(testing.allocator);
        var i: usize = 0;
        while (i < stream.len) : (i += chunk) {
            try feed(&l, stream[i..@min(i + chunk, stream.len)]);
            while (try l.next()) |line| try got.print(testing.allocator, "[{s}]", .{line});
        }
        try testing.expectEqualStrings("[a][bcd][][efghij]", got.items);
    }
}

test "the limit: exactly it is fine, one more is not" {
    {
        var l: LineBuf = .init(4);
        defer l.deinit(testing.allocator);
        try feed(&l, "abcd");
        try expectLine(&l, null);
        try feed(&l, "\nabcde\n");
        try expectLine(&l, "abcd");
        try testing.expectError(error.LineTooLong, l.next());
    }
    // Before its newline comes.
    var l: LineBuf = .init(4);
    defer l.deinit(testing.allocator);
    try feed(&l, "a\nabcde");
    try expectLine(&l, "a");
    try testing.expectError(error.LineTooLong, l.next());
}

test "a long line's memory is given back" {
    var l: LineBuf = .init(2 * keep_capacity);
    defer l.deinit(testing.allocator);
    const long = try testing.allocator.alloc(u8, keep_capacity + 1);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    try feed(&l, long);
    try expectLine(&l, null);
    try feed(&l, "\n");
    try testing.expectEqual(long.len, (try l.next()).?.len);
    try feed(&l, "a\n");
    try testing.expect(l.buf.capacity < keep_capacity);
    try expectLine(&l, "a");
}
