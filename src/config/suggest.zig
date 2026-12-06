//! "Did you mean …?": the nearest name to a misspelled one, for unknown
//! config keys and unknown dotted-key flags.

const std = @import("std");

/// Suggestions are at most this many edits away.
pub const max_distance = 2;

/// The candidate nearest `name`, if one is within `max_distance` edits.
pub fn nearest(name: []const u8, candidates: []const []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_d: usize = max_distance + 1;
    for (candidates) |c| {
        const d = distance(name, c);
        if (d < best_d) {
            best = c;
            best_d = d;
        }
    }
    return best;
}

/// Levenshtein distance, ignoring ASCII case; names over 64 bytes are
/// never near anything.
pub fn distance(a: []const u8, b: []const u8) usize {
    const max = 64;
    if (a.len > max or b.len > max) return std.math.maxInt(usize);
    var row: [max + 1]usize = undefined;
    for (0..b.len + 1) |j| row[j] = j;
    for (a, 1..) |ca, i| {
        var diag = row[0];
        row[0] = i;
        for (b, 1..) |cb, j| {
            const sub = diag + @intFromBool(std.ascii.toLower(ca) != std.ascii.toLower(cb));
            diag = row[j];
            row[j] = @min(sub, row[j] + 1, row[j - 1] + 1);
        }
    }
    return row[b.len];
}

const testing = std.testing;

test "distance" {
    try testing.expectEqual(@as(usize, 0), distance("audio", "AUDIO"));
    try testing.expectEqual(@as(usize, 1), distance("audo", "audio"));
    try testing.expectEqual(@as(usize, 2), distance("levle", "level"));
    try testing.expectEqual(@as(usize, 3), distance("", "abc"));
}

test "nearest" {
    const names = [_][]const u8{ "audio", "video", "input" };
    try testing.expectEqualStrings("audio", nearest("audo", &names).?);
    try testing.expectEqualStrings("video", nearest("VIDEO", &names).?);
    try testing.expectEqual(null, nearest("network", &names));
}
