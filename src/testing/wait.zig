const std = @import("std");
const Io = std.Io;

pub const default_timeout: Io.Duration = .fromSeconds(30);
pub const poll_interval: Io.Duration = .fromMilliseconds(2);

pub const Deadline = struct {
    io: Io,
    what: []const u8,
    at: Io.Timestamp,

    pub fn start(io: Io, what: []const u8) Deadline {
        return startFor(io, what, default_timeout);
    }

    pub fn startFor(io: Io, what: []const u8, timeout: Io.Duration) Deadline {
        return .{ .io = io, .what = what, .at = Io.Timestamp.now(io, .awake).addDuration(timeout) };
    }

    pub fn tick(d: *const Deadline) error{TestTimeout}!void {
        if (d.expired()) {
            std.debug.print("timed out waiting for {s}\n", .{d.what});
            return error.TestTimeout;
        }
        d.io.sleep(poll_interval, .awake) catch {};
    }

    pub fn expired(d: *const Deadline) bool {
        return Io.Timestamp.now(d.io, .awake).nanoseconds >= d.at.nanoseconds;
    }
};

pub fn untilSet(io: Io, what: []const u8, flag: *const std.atomic.Value(bool)) !void {
    const d: Deadline = .start(io, what);
    while (!flag.load(.acquire)) try d.tick();
}

test "a deadline expires once it has passed" {
    const d: Deadline = .startFor(std.testing.io, "nothing", .zero);
    try std.testing.expect(d.expired());
    const later: Deadline = .start(std.testing.io, "nothing");
    try std.testing.expect(!later.expired());
}

test "untilSet returns once the flag is set" {
    var flag: std.atomic.Value(bool) = .init(true);
    try untilSet(std.testing.io, "a set flag", &flag);
}
