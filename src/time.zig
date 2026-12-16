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

/// A UTC date and time of day.
pub const UtcParts = struct {
    year: u16,
    /// 1–12.
    month: u8,
    /// 1–31.
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
};

/// The UTC calendar fields of `secs`, whole seconds since the Unix epoch.
pub fn utcParts(secs: u64) UtcParts {
    const es: epoch.EpochSeconds = .{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return .{
        .year = yd.year,
        .month = md.month.numeric(),
        .day = @as(u8, md.day_index) + 1,
        .hour = ds.getHoursIntoDay(),
        .minute = ds.getMinutesIntoHour(),
        .second = ds.getSecondsIntoMinute(),
    };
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

test "utcParts" {
    try testing.expectEqual(UtcParts{ .year = 1970, .month = 1, .day = 1, .hour = 0, .minute = 0, .second = 0 }, utcParts(0));
    // 2024-02-29T23:59:59Z: a leap day.
    try testing.expectEqual(UtcParts{ .year = 2024, .month = 2, .day = 29, .hour = 23, .minute = 59, .second = 59 }, utcParts(1_709_251_199));
}
