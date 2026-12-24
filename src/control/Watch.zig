const std = @import("std");
const Allocator = std.mem.Allocator;
const Memory = @import("../memory/Memory.zig");
const proto = @import("proto.zig");

const Watch = @This();

pub const Place = struct {
    space: Memory.Space,
    addr: u64,
    len: usize,
};

const Values = struct {
    bytes: []u8,
    data: []?proto.Bytes,

    fn init(arena: Allocator, places: []const Place) Allocator.Error!Values {
        var total: usize = 0;
        for (places) |p| total += p.len;
        const bytes = try arena.alloc(u8, total);
        @memset(bytes, 0);
        const data = try arena.alloc(?proto.Bytes, places.len);
        @memset(data, null);
        return .{ .bytes = bytes, .data = data };
    }

    fn read(v: Values, memory: Memory, places: []const Place) void {
        var at: usize = 0;
        for (places, v.data) |p, *d| {
            const out = v.bytes[at..][0..p.len];
            at += p.len;
            d.* = if (memory.read(p.space, p.addr, out) == null) .{ .bytes = out } else null;
        }
    }

    fn eql(a: Values, b: Values) bool {
        for (a.data, b.data) |x, y| {
            if ((x == null) != (y == null)) return false;
            if (x != null and !std.mem.eql(u8, x.?.bytes, y.?.bytes)) return false;
        }
        return true;
    }
};

arena: std.heap.ArenaAllocator.State,
places: []const Place,
on_change: bool,
now: Values,
last: Values,
skipped: u64 = 0,

pub fn init(gpa: Allocator, places: []const Place, on_change: bool) Allocator.Error!Watch {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const own = try a.dupe(Place, places);
    const now: Values = try .init(a, own);
    const last: Values = try .init(a, own);
    return .{ .arena = arena.state, .places = own, .on_change = on_change, .now = now, .last = last };
}

pub fn deinit(w: *Watch, gpa: Allocator) void {
    w.arena.promote(gpa).deinit();
    w.* = undefined;
}

pub fn sample(w: *Watch, memory: Memory) []const ?proto.Bytes {
    w.now.read(memory, w.places);
    return w.now.data;
}

pub fn due(w: *const Watch) bool {
    return !w.on_change or w.skipped > 0 or !w.now.eql(w.last);
}

pub fn sent(w: *Watch) void {
    std.mem.swap(Values, &w.now, &w.last);
    w.skipped = 0;
}
