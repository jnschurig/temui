//! Building test strings.

/// `s` repeated `n` times, at comptime (Zig 0.17 has no `**` for slices).
pub fn rep(comptime s: []const u8, comptime n: usize) []const u8 {
    comptime var out: []const u8 = "";
    inline for (0..n) |_| out = out ++ s;
    return out;
}

test rep {
    const std = @import("std");
    try std.testing.expectEqualStrings("abab", comptime rep("ab", 2));
    try std.testing.expectEqualStrings("", comptime rep("x", 0));
}
