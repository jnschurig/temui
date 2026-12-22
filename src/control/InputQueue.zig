//! Input that clients sent ahead of time (`set_input`), by the frame it is
//! for. An entry is in effect for its frame and every later one, until the
//! port's next. `Engine` takes what is due right before each frame.

const std = @import("std");
const Allocator = std.mem.Allocator;
const host = @import("../libretro/host.zig");

const InputQueue = @This();

/// The most entries waiting, over all ports.
pub const cap = 4096;

/// Every port's button state.
pub const Ports = [host.max_ports]host.Buttons;

const Entry = struct {
    frame: u64,
    /// 0-based, below `host.max_ports`.
    port: u8,
    buttons: host.Buttons,
};

pub const PutError = error{ FrameInPast, QueueFull, OutOfMemory };

/// By frame; `entries.items[0..start]` are taken already.
entries: std.ArrayList(Entry) = .empty,
start: usize = 0,

pub fn deinit(q: *InputQueue, gpa: Allocator) void {
    q.entries.deinit(gpa);
    q.* = undefined;
}

/// Entries waiting.
pub fn len(q: *const InputQueue) usize {
    return q.entries.items.len - q.start;
}

/// Queues `buttons` on `port` for `frame` (null: the next one), replacing
/// what the port had for that frame. `last_run` is the last frame run.
pub fn put(q: *InputQueue, gpa: Allocator, last_run: u64, port: u8, buttons: host.Buttons, frame: ?u64) PutError!void {
    std.debug.assert(port < host.max_ports);
    const f = frame orelse last_run + 1;
    if (f <= last_run) return error.FrameInPast;

    // From the end: scripts mostly queue in order.
    var at = q.entries.items.len;
    while (at > q.start and q.entries.items[at - 1].frame >= f) {
        at -= 1;
        const e = &q.entries.items[at];
        if (e.frame == f and e.port == port) {
            e.buttons = buttons;
            return;
        }
    }
    if (q.len() == cap) return error.QueueFull;
    if (q.start > 0 and q.entries.items.len == q.entries.capacity) {
        q.entries.replaceRangeAssumeCapacity(0, q.start, &.{});
        at -= q.start;
        q.start = 0;
    }
    try q.entries.insert(gpa, at, .{ .frame = f, .port = port, .buttons = buttons });
}

/// Takes the entries due by `frame` and puts them into `ports`, which then
/// holds the state in effect for it.
pub fn take(q: *InputQueue, frame: u64, ports: *Ports) void {
    while (q.start < q.entries.items.len) {
        const e = q.entries.items[q.start];
        if (e.frame > frame) return;
        ports[e.port] = e.buttons;
        q.start += 1;
    }
    q.entries.clearRetainingCapacity();
    q.start = 0;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn pressed(id: usize) host.Buttons {
    var b: host.Buttons = @splat(false);
    b[id] = true;
    return b;
}

test "out of order in, frame order out; a state stays until the port's next" {
    const gpa = testing.allocator;
    var q: InputQueue = .{};
    defer q.deinit(gpa);
    try q.put(gpa, 0, 0, pressed(3), 5);
    try q.put(gpa, 0, 0, pressed(1), 2);
    try q.put(gpa, 0, 1, pressed(7), 5);
    try q.put(gpa, 0, 0, pressed(2), 3);
    try testing.expectEqual(4, q.len());

    var ports: Ports = @splat(@splat(false));
    const none: host.Buttons = @splat(false);
    const want = [_]host.Buttons{ none, pressed(1), pressed(2), pressed(2), pressed(3), pressed(3) };
    for (want, 1..) |w, frame| {
        q.take(frame, &ports);
        try testing.expectEqual(w, ports[0]);
        try testing.expectEqual(if (frame < 5) none else pressed(7), ports[1]);
    }
    try testing.expectEqual(0, q.len());
}

test "without a frame it is for the next one; a frame already run is refused" {
    const gpa = testing.allocator;
    var q: InputQueue = .{};
    defer q.deinit(gpa);
    try testing.expectError(error.FrameInPast, q.put(gpa, 10, 0, pressed(1), 9));
    try testing.expectError(error.FrameInPast, q.put(gpa, 10, 0, pressed(1), 10));
    try testing.expectError(error.FrameInPast, q.put(gpa, 0, 0, pressed(1), 0));
    try q.put(gpa, 10, 0, pressed(1), null);
    var ports: Ports = @splat(@splat(false));
    q.take(10, &ports);
    try testing.expectEqual(@as(host.Buttons, @splat(false)), ports[0]);
    q.take(11, &ports);
    try testing.expectEqual(pressed(1), ports[0]);
}

test "the same port and frame again replaces, even when full" {
    const gpa = testing.allocator;
    var q: InputQueue = .{};
    defer q.deinit(gpa);
    for (1..cap + 1) |f| try q.put(gpa, 0, 0, pressed(0), f);
    try testing.expectEqual(cap, q.len());
    try testing.expectError(error.QueueFull, q.put(gpa, 0, 0, pressed(1), cap + 1));
    try testing.expectError(error.QueueFull, q.put(gpa, 0, 1, pressed(1), 1));
    try q.put(gpa, 0, 0, pressed(9), 1);
    try testing.expectEqual(cap, q.len());

    // Taking one makes room for one.
    var ports: Ports = @splat(@splat(false));
    q.take(1, &ports);
    try testing.expectEqual(pressed(9), ports[0]);
    try q.put(gpa, 1, 0, pressed(1), cap + 1);
    try testing.expectError(error.QueueFull, q.put(gpa, 1, 0, pressed(1), cap + 2));
}

test "queueing ahead forever keeps the buffer small" {
    const gpa = testing.allocator;
    var q: InputQueue = .{};
    defer q.deinit(gpa);
    var ports: Ports = @splat(@splat(false));
    // Always 8 waiting, so it is never empty.
    for (1..9) |f| try q.put(gpa, 0, 0, pressed(f % 16), f);
    for (1..50_000) |f| {
        q.take(f, &ports);
        try testing.expectEqual(pressed(f % 16), ports[0]);
        try q.put(gpa, f, 0, pressed((f + 8) % 16), f + 8);
    }
    try testing.expectEqual(8, q.len());
    try testing.expect(q.entries.capacity < 256);
}
