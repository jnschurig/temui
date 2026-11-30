//! A writer that forwards to `inner` and fails once more than `max_bytes`
//! would have passed through. The count is of bytes actually written, never
//! a declared size (`Content-Length`, a zip header), so a zip bomb or an
//! endless body stops at the cap. Shared by extraction and HTTP fetch.
//!
//! `Writer` errors are only `WriteFailed`; check `exceeded` to tell the cap
//! apart from a failure of `inner`.

const std = @import("std");
const Writer = std.Io.Writer;
const Capped = @This();

inner: *Writer,
max_bytes: u64,
count: u64 = 0,
exceeded: bool = false,
writer: Writer,

pub fn init(inner: *Writer, max_bytes: u64, buffer: []u8) Capped {
    return .{
        .inner = inner,
        .max_bytes = max_bytes,
        .writer = .{ .buffer = buffer, .vtable = &.{ .drain = drain } },
    };
}

/// `error.TooLarge` if the cap was hit, else the `WriteFailed` it was given.
pub fn mapError(c: *const Capped, err: Writer.Error) error{ TooLarge, WriteFailed } {
    return if (c.exceeded) error.TooLarge else err;
}

fn take(c: *Capped, n: usize) Writer.Error!void {
    if (n > c.max_bytes - c.count) {
        c.exceeded = true;
        return error.WriteFailed;
    }
    c.count += n;
}

fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
    const c: *Capped = @alignCast(@fieldParentPtr("writer", w));
    const buffered = w.buffered();
    try c.take(buffered.len);
    try c.inner.writeAll(buffered);
    w.end = 0;
    var n: usize = 0;
    for (data[0 .. data.len - 1]) |s| {
        try c.take(s.len);
        try c.inner.writeAll(s);
        n += s.len;
    }
    const last = data[data.len - 1];
    try c.take(last.len * splat);
    try c.inner.splatBytesAll(last, splat);
    return n + last.len * splat;
}

const testing = std.testing;

fn capped(out: *Writer.Allocating, max: u64, data: []const u8) !void {
    var buf: [8]u8 = undefined;
    var c: Capped = .init(&out.writer, max, &buf);
    c.writer.writeAll(data) catch |err| return c.mapError(err);
    c.writer.flush() catch |err| return c.mapError(err);
    try testing.expectEqual(@as(u64, data.len), c.count);
}

test "at the cap passes, one byte over fails" {
    const gpa = testing.allocator;
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    const data = "0123456789abcdefghij";
    try capped(&out, data.len, data);
    try testing.expectEqualStrings(data, out.written());
    out.clearRetainingCapacity();
    try testing.expectError(error.TooLarge, capped(&out, data.len - 1, data));
    try testing.expectError(error.TooLarge, capped(&out, 0, "x"));
    try capped(&out, 0, "");
}

test "splats count every byte" {
    var sink: [64]u8 = undefined;
    var fixed: Writer = .fixed(&sink);
    var c: Capped = .init(&fixed, 10, &.{});
    try c.writer.splatByteAll('z', 10);
    try testing.expectEqualStrings("zzzzzzzzzz", fixed.buffered());
    try testing.expectError(error.WriteFailed, c.writer.splatByteAll('z', 1));
    try testing.expect(c.exceeded);
}
