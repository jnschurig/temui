const std = @import("std");
const builtin = @import("builtin");
const time = @import("../time.zig");

pub const Buf = [11]u8;

const max_unix_s = 253_402_300_799;

const unknown = "??-?? ??:??";

pub fn format(buf: *Buf, unix_s: i64) []const u8 {
    if (unix_s < 0 or unix_s > max_unix_s) {
        @memcpy(buf, unknown);
        return buf;
    }
    const t = local(unix_s) orelse utc(unix_s);
    return std.mem.print(buf, "{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ t.month, t.day, t.hour, t.minute }) catch unreachable;
}

const Parts = struct { month: u8, day: u8, hour: u8, minute: u8 };

fn utc(unix_s: i64) Parts {
    const t = time.utcParts(@intCast(@max(0, unix_s)));
    return .{ .month = t.month, .day = t.day, .hour = t.hour, .minute = t.minute };
}

const local = switch (builtin.os.tag) {
    .windows => localWindows,
    else => localPosix,
};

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
const refreshTimeZone = tzset;

fn localPosix(unix_s: i64) ?Parts {
    if (@sizeOf(c_long) != 8) return null;
    refreshTimeZone();
    var tm: Tm = undefined;
    _ = localtime_r(&unix_s, &tm) orelse return null;
    return .{
        .month = @intCast(tm.mon + 1),
        .day = @intCast(tm.mday),
        .hour = @intCast(tm.hour),
        .minute = @intCast(tm.min),
    };
}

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

const filetime_epoch_s = 11_644_473_600;

fn localWindows(unix_s: i64) ?Parts {
    if (unix_s < 0) return null;
    const ticks: u64 = (@as(u64, @intCast(unix_s)) + filetime_epoch_s) * 10_000_000;
    const ft: FileTime = .{ .low = @truncate(ticks), .high = @truncate(ticks >> 32) };
    var u: SystemTime = undefined;
    var l: SystemTime = undefined;
    if (kernel32.FileTimeToSystemTime(&ft, &u) == 0) return null;
    if (kernel32.SystemTimeToTzSpecificLocalTime(null, &u, &l) == 0) return null;
    return .{ .month = @intCast(l.month), .day = @intCast(l.day), .hour = @intCast(l.hour), .minute = @intCast(l.minute) };
}

const testing = std.testing;

test "UTC parts" {
    const p = utc(1_765_375_320);
    try testing.expectEqual(Parts{ .month = 12, .day = 10, .hour = 14, .minute = 2 }, p);
}

test "a time outside 1970-9999 shows as unknown, never overflowing" {
    var buf: Buf = undefined;
    for ([_]i64{ -1, std.math.minInt(i64), max_unix_s + 1, std.math.maxInt(i64), 1 << 62 }) |t|
        try testing.expectEqualStrings(unknown, format(&buf, t));
    try testing.expectEqual(@as(usize, 11), format(&buf, 0).len);
    try testing.expect(!std.mem.eql(u8, unknown, format(&buf, max_unix_s)));
    try testing.expectEqual(Parts{ .month = 12, .day = 31, .hour = 23, .minute = 59 }, utc(max_unix_s));
}

test "local time has the shape MM-DD HH:MM" {
    var buf: Buf = undefined;
    const s = format(&buf, 1_765_375_320);
    try testing.expectEqual(@as(usize, 11), s.len);
    try testing.expectEqual(@as(u8, '-'), s[2]);
    try testing.expectEqual(@as(u8, ' '), s[5]);
    try testing.expectEqual(@as(u8, ':'), s[8]);
    const month = try std.fmt.parseInt(u8, s[0..2], 10);
    const day = try std.fmt.parseInt(u8, s[3..5], 10);
    try testing.expect(month == 12 and (day == 10 or day == 11 or day == 9));
    try testing.expect(try std.fmt.parseInt(u8, s[6..8], 10) < 24);
    const minute = try std.fmt.parseInt(u8, s[9..11], 10);
    try testing.expect(minute == 2 or minute == 32 or minute == 47 or minute == 17);
}
