//! A screen's effects: what one call into its state machine asks the
//! caller to do, in order. The game's modes, the controls screen, the
//! browser and the state explorer each push into one of these.

const std = @import("std");

/// Room for `n` effects of type `T`. Pushing past `n` is a bug (asserted):
/// size it for the most one call can push.
pub fn Effects(comptime T: type, comptime n: usize) type {
    return struct {
        const Self = @This();

        buf: [n]T = undefined,
        len: usize = 0,

        pub fn push(e: *Self, x: T) void {
            std.debug.assert(e.len < e.buf.len);
            e.buf[e.len] = x;
            e.len += 1;
        }

        pub fn slice(e: *const Self) []const T {
            return e.buf[0..e.len];
        }

        pub fn clear(e: *Self) void {
            e.len = 0;
        }

        /// For tests: whether `effects` holds `want`, payload included.
        /// Slices compare by pointer and length (`std.meta.eql`).
        pub fn has(effects: []const T, want: T) bool {
            for (effects) |x| if (std.meta.eql(x, want)) return true;
            return false;
        }

        /// For tests: whether `effects` holds an effect tagged `tag`,
        /// whatever its payload.
        pub fn hasTag(effects: []const T, tag: std.meta.Tag(T)) bool {
            for (effects) |x| if (x == tag) return true;
            return false;
        }
    };
}

const testing = std.testing;

test "push, slice and clear keep order; has matches payloads, hasTag only tags" {
    const E = union(enum) { redraw, moved: u8 };
    const Fx = Effects(E, 3);
    var fx: Fx = .{};
    fx.push(.redraw);
    fx.push(.{ .moved = 2 });
    try testing.expectEqualSlices(E, &.{ .redraw, .{ .moved = 2 } }, fx.slice());
    try testing.expect(Fx.has(fx.slice(), .{ .moved = 2 }));
    try testing.expect(!Fx.has(fx.slice(), .{ .moved = 3 }));
    try testing.expect(Fx.hasTag(fx.slice(), .moved));
    fx.clear();
    try testing.expectEqual(0, fx.slice().len);
    try testing.expect(!Fx.hasTag(fx.slice(), .redraw));
}
