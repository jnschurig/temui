const std = @import("std");

const Pinned = @This();

address: usize = 0,

pub fn pin(p: *Pinned) void {
    p.address = @intFromPtr(p);
}

pub fn assertNotMoved(p: *const Pinned) void {
    std.debug.assert(!p.hasMoved());
}

fn hasMoved(p: *const Pinned) bool {
    return p.address != @intFromPtr(p);
}

const testing = std.testing;

test "a copy of a pinned struct counts as moved, and so does one never pinned" {
    const Owner = struct { n: u32, pinned: Pinned = .{} };
    var a: Owner = .{ .n = 1 };
    try testing.expect(a.pinned.hasMoved());
    a.pinned.pin();
    a.pinned.assertNotMoved();
    var b = a;
    try testing.expect(b.pinned.hasMoved());
    b.pinned.pin();
    b.pinned.assertNotMoved();
    a.pinned.assertNotMoved();
}
