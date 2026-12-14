//! Save times as the slot menu and the named-state explorer show them,
//! `12-10 14:02` (month-day hour:minute) in local time. POSIX asks libc
//! (`localtime_r`); Windows, which temui runs without libc, asks kernel32.

const std = @import("std");
const builtin = @import("builtin");

pub const Buf = [11]u8;

/// The last second of 9999 (UTC). A state's time comes from its file, so
/// anything outside 1970–9999 is damage, shown as `unknown`.
const max_unix_s = 253_402_300_799;

/// What a time outside that range shows, in the same shape.
pub const unknown = "??-?? ??:??";

/// `unix_s` as `MM-DD HH:MM` in local time, or in UTC if the local time
/// can't be found.
pub fn format(buf: *Buf, unix_s: i64) []const u8 {
    if (unix_s < 0 or unix_s > max_unix_s) {
        @memcpy(buf, unknown);
        return buf;
    }
    const t = local(unix_s) orelse utc(unix_s);
    return std.fmt.bufPrint(buf, "{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ t.month, t.day, t.hour, t.minute }) catch unreachable;
}

const Parts = struct { month: u8, day: u8, hour: u8, minute: u8 };

fn utc(unix_s: i64) Parts {
    const secs: u64 = @intCast(@max(0, unix_s));
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return .{
        .month = md.month.numeric(),
        .day = md.day_index + 1,
        .hour = ds.getHoursIntoDay(),
        .minute = ds.getMinutesIntoHour(),
    };
}

const local = switch (builtin.os.tag) {
    .windows => localWindows,
    else => localPosix,
};

// ---- POSIX ---------------------------------------------------------------

/// `struct tm`'s leading fields, the same on glibc and Darwin; the rest
/// (`tm_gmtoff`, `tm_zone`) are only room here.
const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};

extern "c" fn localtime_r(t: *const i64, out: *Tm) ?*Tm;
extern "c" fn tzset() void;

fn localPosix(unix_s: i64) ?Parts {
    if (@sizeOf(c_long) != 8) return null; // time_t is 64-bit only there
    // Picks up a changed TZ; cheap, and called a few times per menu.
    tzset();
    var tm: Tm = undefined;
    _ = localtime_r(&unix_s, &tm) orelse return null;
    return .{
        .month = @intCast(tm.mon + 1),
        .day = @intCast(tm.mday),
        .hour = @intCast(tm.hour),
        .minute = @intCast(tm.min),
    };
}

// ---- Windows -------------------------------------------------------------

const FileTime = extern struct { low: u32, high: u32 };
const SystemTime = extern struct {
    year: u16,
    month: u16,
    day_of_week: u16,
    day: u16,
    hour: u16,
    minute: u16,
    second: u16,
    ms: u16,
};

const kernel32 = struct {
    extern "kernel32" fn FileTimeToSystemTime(ft: *const FileTime, st: *SystemTime) callconv(.winapi) i32;
    extern "kernel32" fn SystemTimeToTzSpecificLocalTime(tz: ?*const anyopaque, utc: *const SystemTime, local: *SystemTime) callconv(.winapi) i32;
};

/// Seconds from 1601-01-01 (`FILETIME`'s epoch) to 1970-01-01.
const filetime_epoch_s = 11_644_473_600;

fn localWindows(unix_s: i64) ?Parts {
    if (unix_s < 0) return null;
    const ticks: u64 = (@as(u64, @intCast(unix_s)) + filetime_epoch_s) * 10_000_000;
    const ft: FileTime = .{ .low = @truncate(ticks), .high = @truncate(ticks >> 32) };
    var u: SystemTime = undefined;
    var l: SystemTime = undefined;
    if (kernel32.FileTimeToSystemTime(&ft, &u) == 0) return null;
    // Null: the current time zone, with the DST rule for that date.
    if (kernel32.SystemTimeToTzSpecificLocalTime(null, &u, &l) == 0) return null;
    return .{ .month = @intCast(l.month), .day = @intCast(l.day), .hour = @intCast(l.hour), .minute = @intCast(l.minute) };
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;

test "UTC parts" {
    // 2025-12-10 14:02:00 UTC.
    const p = utc(1_765_375_320);
    try testing.expectEqual(Parts{ .month = 12, .day = 10, .hour = 14, .minute = 2 }, p);
}

test "a time outside 1970-9999 shows as unknown, never overflowing" {
    var buf: Buf = undefined;
    for ([_]i64{ -1, std.math.minInt(i64), max_unix_s + 1, std.math.maxInt(i64), 1 << 62 }) |t|
        try testing.expectEqualStrings(unknown, format(&buf, t));
    // The edges themselves format.
    try testing.expectEqual(@as(usize, 11), format(&buf, 0).len);
    try testing.expect(!std.mem.eql(u8, unknown, format(&buf, max_unix_s)));
    try testing.expectEqual(Parts{ .month = 12, .day = 31, .hour = 23, .minute = 59 }, utc(max_unix_s));
}

test "local time has the shape MM-DD HH:MM" {
    var buf: Buf = undefined;
    // The zone is the host's, so only the shape and ranges are checked.
    const s = format(&buf, 1_765_375_320);
    try testing.expectEqual(@as(usize, 11), s.len);
    try testing.expectEqual(@as(u8, '-'), s[2]);
    try testing.expectEqual(@as(u8, ' '), s[5]);
    try testing.expectEqual(@as(u8, ':'), s[8]);
    const month = try std.fmt.parseInt(u8, s[0..2], 10);
    const day = try std.fmt.parseInt(u8, s[3..5], 10);
    try testing.expect(month == 12 and (day == 10 or day == 11 or day == 9));
    try testing.expect(try std.fmt.parseInt(u8, s[6..8], 10) < 24);
    // Minutes only shift by whole or half hours (or 45).
    const minute = try std.fmt.parseInt(u8, s[9..11], 10);
    try testing.expect(minute == 2 or minute == 32 or minute == 47 or minute == 17);
}
