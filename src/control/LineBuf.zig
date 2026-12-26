const std = @import("std");
const Allocator = std.mem.Allocator;

const LineBuf = @This();

const keep_capacity = 256 * 1024;

limit: usize,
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

pub fn space(l: *LineBuf, gpa: Allocator, min: usize) Allocator.Error![]u8 {
    const left = l.pending();
    if (left == 0 and l.buf.capacity > keep_capacity) {
        l.buf.clearAndFree(gpa);
        l.start = 0;
        l.searched = 0;
    } else if (l.start > 0 and l.buf.capacity - l.buf.items.len < min) {
        @memmove(l.buf.items[0..left], l.buf.items[l.start..]);
        l.buf.items.len = left;
        l.searched -= l.start;
        l.start = 0;
    }
    try l.buf.ensureUnusedCapacity(gpa, min);
    return l.buf.unusedCapacitySlice();
}

pub fn filled(l: *LineBuf, n: usize) void {
    l.buf.items.len += n;
    std.debug.assert(l.buf.items.len <= l.buf.capacity);
}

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

pub fn hasLine(l: *const LineBuf) bool {
    return std.mem.findScalarPos(u8, l.buf.items, l.searched, '\n') != null;
}

pub fn pending(l: *const LineBuf) usize {
    return l.buf.items.len - l.start;
}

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
