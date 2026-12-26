const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const text = @import("../term/text.zig");
const registry = @import("registry.zig");

pub const Which = struct {
    meta: *const registry.Metadata,

    pub fn format(w: Which, out: *Io.Writer) Io.Writer.Error!void {
        try out.writeAll(w.meta.id);
        if (w.meta.name) |n| try out.print(" ({f})", .{text.escaped(n)});
    }
};

pub fn one(arena: Allocator, entries: []const registry.Entry, ref: []const u8, what: []const u8, stderr: *Io.Writer) (Allocator.Error || Io.Writer.Error)!?*const registry.Entry {
    const named = text.escaped(ref);
    switch (try registry.resolve(arena, entries, ref)) {
        .one => |e| return e,
        .many => |many| {
            try stderr.print("temui: '{f}' could be ", .{named});
            for (many, 0..) |e, i| try stderr.print("{s}{f}", .{ if (i > 0) " or " else "", Which{ .meta = &e.meta } });
        },
        .none => if (entries.len == 0) {
            try stderr.print("temui: no {s} '{f}': none are running", .{ what, named });
        } else {
            try stderr.print("temui: no {s} '{f}'; running: ", .{ what, named });
            for (entries, 0..) |*e, i| try stderr.print("{s}{f}", .{ if (i > 0) ", " else "", Which{ .meta = &e.meta } });
        },
    }
    try stderr.writeByte('\n');
    return null;
}

test "one: found, unknown and ambiguous" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const meta: registry.Metadata = .{ .id = "abcdef", .name = "bot", .pid = 1, .kind = .run, .protocol = 1, .temui = "", .rom = "", .core = "", .started = 0, .socket = "" };
    var other = meta;
    other.id = "abcxyz";
    other.name = null;
    const entries = [_]registry.Entry{ .{ .id = "abcdef".*, .meta = meta }, .{ .id = "abcxyz".*, .meta = other } };
    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try testing.expectEqual(&entries[0], (try one(arena.allocator(), &entries, "bot", "session", &w)).?);
    try testing.expectEqualStrings("", w.buffered());
    const cases = [_]struct { []const registry.Entry, []const u8, []const u8 }{
        .{ &entries, "abc", "temui: 'abc' could be abcdef (bot) or abcxyz\n" },
        .{ &entries, "zz9", "temui: no session 'zz9'; running: abcdef (bot), abcxyz\n" },
        .{ &.{}, "zz9", "temui: no session 'zz9': none are running\n" },
    };
    for (cases) |c| {
        w = .fixed(&buf);
        try testing.expectEqual(null, try one(arena.allocator(), c[0], c[1], "session", &w));
        try testing.expectEqualStrings(c[2], w.buffered());
    }
}
