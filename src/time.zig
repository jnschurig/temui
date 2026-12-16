//! Time helpers shared across modules: deadlines on the monotonic clock,
//! the clock the play loop reads (injectable, so tests use a fake one), and
//! UTC calendar fields for timestamps.

const std = @import("std");
const Io = std.Io;
const epoch = std.time.epoch;

/// The earlier of two optional deadlines; null only when both are.
pub fn earliest(a: ?i96, b: ?i96) ?i96 {
    const x = a orelse return b;
    const y = b orelse return x;
    return @min(x, y);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "earliest ignores a missing deadline" {
    try testing.expectEqual(@as(?i96, null), earliest(null, null));
    try testing.expectEqual(@as(?i96, 5), earliest(5, null));
    try testing.expectEqual(@as(?i96, 5), earliest(null, 5));
    try testing.expectEqual(@as(?i96, 3), earliest(5, 3));
    try testing.expectEqual(@as(?i96, -2), earliest(-2, 7));
}
