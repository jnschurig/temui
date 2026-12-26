const std = @import("std");
const time = @import("../time.zig");
const Player = @import("Player.zig");
const Link = @import("Link.zig");
const process = @import("../control/process.zig");

const Farewell = @This();

const ms = std.time.ns_per_ms;
const show_after_ns = 200 * ms;
const retry_ns = 10 * ms;
pub const patience_ns: i96 = if (process.ends_gracefully) 2 * std.time.ns_per_s else 10 * std.time.ns_per_s;

how: Player.Leave,
ticket: Link.Ticket,
show_at: i96,
give_up_at: i96,
answered: bool = false,
shown: bool = false,
stopped: bool = false,

pub const Due = enum { nothing, show, stop };

pub fn init(how: Player.Leave, ticket: Link.Ticket, now: i96) Farewell {
    return .{ .how = how, .ticket = ticket, .show_at = now + show_after_ns, .give_up_at = now + patience_ns };
}

pub fn due(f: *Farewell, now: i96) Due {
    if (f.unanswered() and now >= f.give_up_at) return .stop;
    if (f.shown or now < f.show_at) return .nothing;
    f.shown = true;
    return .show;
}

pub fn unanswered(f: *const Farewell) bool {
    return !f.answered and !f.stopped;
}

pub fn tryAgain(f: *Farewell, now: i96) void {
    f.give_up_at = now + retry_ns;
}

pub fn answer(f: *Farewell) void {
    f.answered = true;
    f.shown = false;
}

pub fn stop(f: *Farewell) void {
    f.stopped = true;
    f.shown = false;
    f.show_at = 0;
}

pub fn nextDeadline(f: *const Farewell) ?i96 {
    const show: ?i96 = if (f.shown) null else f.show_at;
    const give_up: ?i96 = if (f.unanswered()) f.give_up_at else null;
    return time.earliest(show, give_up);
}

pub fn text(f: *const Farewell) []const u8 {
    if (f.stopped) return "The session doesn't answer; stopping it…";
    return if (f.answered) "Saving… (Ctrl-C: don't wait)" else "Waiting for the session… (Ctrl-C: don't wait)";
}

const testing = std.testing;

test "an answered farewell only waits: shown once, and never stopped" {
    var f: Farewell = .init(.quit, 1, 0);
    try testing.expectEqual(.nothing, f.due(show_after_ns - 1));
    try testing.expectEqual(.show, f.due(show_after_ns));
    f.answer();
    try testing.expectEqual(.show, f.due(show_after_ns));
    try testing.expect(std.mem.find(u8, f.text(), "Saving") != null);
    try testing.expectEqual(null, f.nextDeadline());
    try testing.expectEqual(.nothing, f.due(100 * patience_ns));
}

test "one without an answer is stopped once its patience is over, and says so" {
    var f: Farewell = .init(.quit, 1, 0);
    try testing.expectEqual(.show, f.due(show_after_ns));
    try testing.expectEqual(patience_ns, f.nextDeadline().?);
    try testing.expectEqual(.nothing, f.due(patience_ns - 1));
    try testing.expectEqual(.stop, f.due(patience_ns));
    f.tryAgain(patience_ns);
    try testing.expectEqual(.nothing, f.due(patience_ns));
    try testing.expectEqual(.stop, f.due(patience_ns + retry_ns));
    f.stop();
    try testing.expectEqual(.show, f.due(patience_ns + retry_ns));
    try testing.expect(std.mem.find(u8, f.text(), "stopping it") != null);
    try testing.expectEqual(null, f.nextDeadline());
}
