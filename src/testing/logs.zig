const std = @import("std");

pub fn quiet() std.log.Level {
    const prev = std.testing.log_level;
    std.testing.log_level = .err;
    return prev;
}

pub fn restore(prev: std.log.Level) void {
    std.testing.log_level = prev;
}

test "quiet, then restore" {
    const before = std.testing.log_level;
    const lv = quiet();
    try std.testing.expectEqual(std.log.Level.err, std.testing.log_level);
    restore(lv);
    try std.testing.expectEqual(before, std.testing.log_level);
}
