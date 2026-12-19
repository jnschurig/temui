//! Keeping expected warnings out of a test's output: the test runner prints
//! every log line at `std.testing.log_level` or above (default `.warn`), and
//! a test that provokes a warning on purpose lowers it to errors only.
//!
//!     const lv = logs.quiet();
//!     defer logs.restore(lv);

const std = @import("std");

/// Shows only errors from now on; returns the level to `restore`.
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
