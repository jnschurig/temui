const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const dirs = @import("../fs/dirs.zig");
const table = @import("../term/table.zig");
const Speed = @import("../play/Pacer.zig").Speed;
const client = @import("client.zig");
const proto = @import("proto.zig");
const registry = @import("registry.zig");
const rundir = @import("rundir.zig");

const Cell = table.Cell;
const ascii = Cell.ascii;

const timeout: Io.Duration = .fromSeconds(1);

const max_name_cells = 32;

pub fn run(gpa: Allocator, io: Io, env: dirs.Env, json: bool, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    var dir = switch (try rundir.open(gpa, io, env)) {
        .ok => |r| r,
        .err => |f| {
            defer f.deinit(gpa);
            try stderr.print("temui: {f}\n", .{f});
            return 1;
        },
    };
    defer dir.deinit(gpa, io);
    var l = try client.list(gpa, io, dir.dir, timeout, null);
    defer l.deinit();
    if (json) {
        try writeJson(stdout, l.items);
    } else try writeTable(gpa, stdout, l.items, Io.Timestamp.now(io, .real).toSeconds());
    return 0;
}

fn writeJson(w: *Io.Writer, items: []const client.Listed) Io.Writer.Error!void {
    var jw: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_2 } };
    try jw.beginArray();
    for (items) |item| {
        try jw.beginObject();
        try jw.objectField("status");
        try jw.write(if (item.state == .info) "ok" else @tagName(item.state));
        switch (item.state) {
            .info => |i| inline for (@typeInfo(proto.Info).@"struct".field_names) |name| {
                try jw.objectField(name);
                try jw.write(@field(i, name));
            },
            else => inline for (@typeInfo(registry.Metadata).@"struct".field_names) |name| {
                if (comptime std.mem.eql(u8, name, "version")) continue;
                try jw.objectField(name);
                try jw.write(@field(item.meta, name));
            },
        }
        try jw.endObject();
    }
    try jw.endArray();
    try w.writeByte('\n');
}

const columns = [_][]const u8{ "id", "name", "pid", "kind", "system", "rom", "frame", "fps", "state", "speed", "viewers", "uptime" };
const Row = [columns.len]Cell;

fn writeTable(gpa: Allocator, w: *Io.Writer, items: []const client.Listed, now: i64) !void {
    if (items.len == 0) return w.writeAll("No instances are running. To start one: temui run --headless --detach --rom <path>\n");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rows = try arena.alloc(Row, items.len + 1);
    for (&rows[0], columns) |*c, name| c.* = ascii(name);
    for (rows[1..], items) |*r, *item| r.* = try rowFor(arena, item, now);
    try table.write(w, columns.len, rows);
}

fn rowFor(arena: Allocator, item: *const client.Listed, now: i64) !Row {
    const m = item.meta;
    var r: Row = @splat(ascii("-"));
    const set = struct {
        fn set(row: *Row, comptime column: []const u8, c: Cell) void {
            const i = comptime for (columns, 0..) |name, i| {
                if (std.mem.eql(u8, name, column)) break i;
            } else unreachable;
            row[i] = c;
        }
    }.set;
    set(&r, "id", ascii(m.id));
    if (m.name) |n| if (try Cell.clean(arena, n, max_name_cells)) |c| set(&r, "name", c);
    set(&r, "pid", ascii(try arena.print("{d}", .{m.pid})));
    set(&r, "kind", ascii(try arena.print("{f}", .{KindText{ .kind = m.kind, .playable = m.playable, .detached = m.detached }})));
    if (m.system) |s| if (try Cell.clean(arena, s, max_name_cells)) |c| set(&r, "system", c);
    if (try Cell.clean(arena, Io.Dir.path.basename(m.rom), max_name_cells)) |c| set(&r, "rom", c);
    var uptime: f64 = @floatFromInt(@max(now - m.started, 0));
    set(&r, "state", ascii(switch (item.state) {
        .unresponsive => "unresponsive",
        .busy => "busy",
        .other_protocol => try arena.print("protocol {d}", .{m.protocol}),
        .info => |i| state: {
            set(&r, "frame", ascii(try arena.print("{f}", .{Progress{ .info = &i }})));
            set(&r, "fps", ascii(try arena.print("{d:.1}", .{i.fps})));
            set(&r, "speed", ascii(try arena.print("{f}", .{SpeedText{ .speed = i.speed.value }})));
            set(&r, "viewers", ascii(try arena.print("{d}", .{i.viewers})));
            uptime = i.uptime;
            break :state stateText(&i);
        },
    }));
    set(&r, "uptime", ascii(try arena.print("{f}", .{Uptime{ .seconds = uptime }})));
    return r;
}

pub const KindText = struct {
    kind: registry.Kind,
    playable: bool,
    detached: bool,

    pub fn format(k: KindText, w: *Io.Writer) Io.Writer.Error!void {
        const playable = k.playable and k.kind == .run;
        try w.writeAll(@tagName(k.kind));
        if (playable or k.detached) try w.print(" ({s}{s}{s})", .{
            if (playable) "playable" else "",
            if (playable and k.detached) ", " else "",
            if (k.detached) "detached" else "",
        });
    }
};

pub fn stateText(i: *const proto.Info) []const u8 {
    return if (i.covered) "covered" else if (i.paused) "paused" else "running";
}

pub const Progress = struct {
    info: *const proto.Info,

    pub fn format(p: Progress, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{d}", .{p.info.frame});
        const limit = p.info.frame_limit orelse return;
        try w.print("/{d} ({d}%)", .{ limit, @as(u64, @intCast(@as(u128, p.info.frame) * 100 / @max(limit, 1))) });
    }
};

pub const SpeedText = struct {
    speed: Speed,

    pub fn format(s: SpeedText, w: *Io.Writer) Io.Writer.Error!void {
        switch (s.speed) {
            .x => |x| try w.print("{d}x", .{x}),
            .max => try w.writeAll("max"),
        }
    }
};

pub const Uptime = struct {
    seconds: f64,

    pub fn format(u: Uptime, w: *Io.Writer) Io.Writer.Error!void {
        const s = std.math.lossyCast(u64, u.seconds);
        if (s < 60) return w.print("{d}s", .{s});
        if (s < 3600) return w.print("{d}m {d:0>2}s", .{ s / 60, s % 60 });
        if (s < 86400) return w.print("{d}h {d:0>2}m", .{ s / 3600, s % 3600 / 60 });
        return w.print("{d}d {d:0>2}h", .{ s / 86400, s % 86400 / 3600 });
    }
};

const testing = std.testing;

const test_meta: registry.Metadata = .{
    .id = "abcdef",
    .pid = 12,
    .kind = .run,
    .protocol = 1,
    .temui = "0.1.0",
    .rom = "/roms/a\x1b.sfc",
    .core = "/c.so",
    .started = 1000,
    .socket = "/r/abcdef.sock",
};

const test_info: proto.Info = .{
    .id = "abcdef",
    .name = "bot",
    .pid = 12,
    .kind = .run,
    .detached = true,
    .rom = "/roms/a.sfc",
    .core = "/c.so",
    .system = "snes",
    .frame = 599,
    .frame_limit = 600,
    .progress = 0.5,
    .paused = false,
    .covered = false,
    .speed = .{ .value = .max },
    .fps = 1234.56,
    .uptime = 65.9,
    .viewers = 2,
    .you_attached = false,
    .persist = null,
    .spaces = &.{},
    .transports = &.{"shm"},
};

test "the table: every state" {
    var named = test_meta;
    named.name = "bot";
    named.system = "snes";
    named.detached = true;
    var foreign = test_meta;
    foreign.protocol = 2;
    foreign.kind = .play;
    var paused = test_info;
    paused.paused = true;
    paused.frame_limit = null;
    paused.speed = .{ .value = .{ .x = 0.5 } };
    var covered = paused;
    covered.covered = true;
    const items = [_]client.Listed{
        .{ .meta = &named, .state = .{ .info = test_info } },
        .{ .meta = &named, .state = .{ .info = paused } },
        .{ .meta = &named, .state = .{ .info = covered } },
        .{ .meta = &test_meta, .state = .unresponsive },
        .{ .meta = &test_meta, .state = .busy },
        .{ .meta = &foreign, .state = .other_protocol },
    };
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeTable(testing.allocator, &out.writer, &items, 1000 + 7384);
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    for ([_][]const []const u8{
        &.{ "id", "name", "pid", "kind", "system", "rom", "frame", "fps", "state", "speed", "viewers", "uptime" },
        &.{ "abcdef", "bot", "12", "run (detached)", "snes", null_rom, "599/600 (99%)", "1234.6", "running", "max", "2", "1m 05s" },
        &.{ "abcdef", "bot", "12", "run (detached)", "snes", null_rom, "599", "1234.6", "paused", "0.5x", "2", "1m 05s" },
        &.{ "abcdef", "bot", "12", "run (detached)", "snes", null_rom, "599", "1234.6", "covered", "0.5x", "2", "1m 05s" },
        &.{ "abcdef", "-", "12", "run", "-", null_rom, "-", "-", "unresponsive", "-", "-", "2h 03m" },
        &.{ "abcdef", "-", "12", "run", "-", null_rom, "-", "-", "busy", "-", "-", "2h 03m" },
        &.{ "abcdef", "-", "12", "play", "-", null_rom, "-", "-", "protocol 2", "-", "-", "2h 03m" },
    }) |want| {
        const line = lines.next().?;
        errdefer std.debug.print("in: {s}\n", .{line});
        var rest = line;
        for (want) |cell| {
            if (cell.ptr == null_rom.ptr) {
                try testing.expectEqual(null, std.mem.findScalar(u8, rest, 0x1b));
                const end = std.mem.find(u8, rest, ".sfc").? + ".sfc".len;
                rest = std.mem.trimStart(u8, rest[end..], " ");
                continue;
            }
            try testing.expectStringStartsWith(rest, cell);
            rest = std.mem.trimStart(u8, rest[cell.len..], " ");
        }
        try testing.expectEqualStrings("", rest);
    }
    try testing.expectEqualStrings("", lines.next().?);
}

const null_rom: []const u8 = "<rom>";

test "the kind says playable only where it isn't given" {
    for ([_]struct { KindText, []const u8 }{
        .{ .{ .kind = .run, .playable = false, .detached = false }, "run" },
        .{ .{ .kind = .run, .playable = true, .detached = false }, "run (playable)" },
        .{ .{ .kind = .run, .playable = true, .detached = true }, "run (playable, detached)" },
        .{ .{ .kind = .play, .playable = true, .detached = false }, "play" },
        .{ .{ .kind = .browser, .playable = true, .detached = true }, "browser (detached)" },
    }) |c| try testing.expectFmt(c[1], "{f}", .{c[0]});
}

test "the table: nothing runs" {
    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeTable(testing.allocator, &w, &.{}, 0);
    try testing.expectStringStartsWith(w.buffered(), "No instances are running.");
}

test "JSON: info's fields, or the metadata's, and a status" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeJson(&out.writer, &.{
        .{ .meta = &test_meta, .state = .{ .info = test_info } },
        .{ .meta = &test_meta, .state = .unresponsive },
    });
    const v = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer v.deinit();
    const items = v.value.array.items;
    try testing.expectEqual(2, items.len);
    try testing.expectEqualStrings("ok", items[0].object.get("status").?.string);
    try testing.expectEqual(599, items[0].object.get("frame").?.integer);
    try testing.expectEqualStrings("max", items[0].object.get("speed").?.string);
    try testing.expectEqualStrings("unresponsive", items[1].object.get("status").?.string);
    try testing.expectEqualStrings("abcdef", items[1].object.get("id").?.string);
    try testing.expectEqual(null, items[1].object.get("frame"));

    out.clearRetainingCapacity();
    try writeJson(&out.writer, &.{});
    try testing.expectEqualStrings("[]\n", out.written());
}

test "uptime" {
    for ([_]struct { f64, []const u8 }{
        .{ 0.4, "0s" },       .{ 59.9, "59s" },    .{ 60, "1m 00s" },
        .{ 3599, "59m 59s" }, .{ 3600, "1h 00m" }, .{ 86399, "23h 59m" },
        .{ 90000, "1d 01h" },
    }) |c| try testing.expectFmt(c[1], "{f}", .{Uptime{ .seconds = c[0] }});
}
