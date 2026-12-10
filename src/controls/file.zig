//! `controls.lua` (item 11): the module temui writes the controls screen's
//! remaps to, beside the config in use. It returns a table of the same
//! shape as the config's `controls` section, and `config.lua` takes it with
//! `controls = require "controls"`. temui writes it whole each time, so
//! comments other than its header are lost (the header says so).

const std = @import("std");
const Writer = std.Io.Writer;
const map = @import("map.zig");
const keyname = @import("../config/keyname.zig");
const lua = @import("../config/lua.zig");

/// The file's name, beside `config.lua`.
pub const name = "controls.lua";

/// Every save starts with this (`config init`'s template too).
pub const header =
    \\-- controls.lua: game controls remapped in temui's controls screen.
    \\--
    \\-- temui writes this file. config.lua loads it with
    \\--
    \\--   controls = require "controls"
    \\--
    \\-- and removing that line stops these remaps from applying. You can edit
    \\-- the values by hand, but comments other than this header are lost when
    \\-- temui saves.
    \\
;

/// Per system, the mapping the file saves, or null: not in the file.
pub const Saved = std.EnumArray(map.System, ?map.Mapping);

/// The whole file: the header and `return { … }` with every saved system,
/// one controller per line.
pub fn write(w: *Writer, saved: *const Saved) Writer.Error!void {
    try w.writeAll(header);
    try w.writeByte('\n');
    var any = false;
    for (std.enums.values(map.System)) |s| if (saved.get(s) != null) {
        any = true;
    };
    if (!any) return w.writeAll("return {}\n");
    try w.writeAll("return {\n");
    for (std.enums.values(map.System)) |s| if (saved.get(s)) |*m| try writeSystem(w, "", s, m);
    try w.writeAll("}\n");
}

/// `config init`'s file: the header, how the table is shaped, the reserved
/// keys (with the leader and mode key `config.lua` starts with), and every
/// system's defaults commented out, in a table that is empty as written.
pub fn template(w: *Writer, leader: keyname.Key, mode_key: keyname.Key) Writer.Error!void {
    try w.writeAll(header);
    try w.writeAll(
        \\
        \\-- Each system is a list of controllers (controller 1 is the first), each
        \\-- with a `keys` table of button = key. A system given here replaces its
        \\-- defaults wholesale: a button left out is unbound. Systems and how many
        \\-- controllers each can have:
        \\
    );
    for (std.enums.values(map.System)) |s| {
        try w.print("--   {t}: 1 to {d} (", .{ s, s.maxCount() });
        for (s.buttons(), 0..) |b, i| try w.print("{s}{t}", .{ if (i == 0) "" else " ", b });
        try w.writeAll(")\n");
    }
    try w.print(
        \\--
        \\-- Key names: one character ("k", ";"), space, enter, tab, backspace, up,
        \\-- down, left, right, home, end, pageup, pagedown, insert, delete, f1 to
        \\-- f12, lshift, rshift. Reserved, never bound: esc, ctrl-c, the leader
        \\-- (input.leader, {f} by default), the mode key (input.mode_key, {f} by
        \\-- default) and the speed keys + = - 0.
        \\--
        \\-- Every system's defaults, commented out: uncomment one to start from it.
        \\return {{
        \\
    , .{ leader, mode_key });
    for (std.enums.values(map.System), 0..) |s, i| {
        if (i > 0) try w.writeAll("\n");
        const d = s.defaults();
        try writeSystem(w, "-- ", s, &d);
    }
    try w.writeAll("}\n");
}

/// `  snes = {` … `  },`, one controller per line; `comment` goes after the
/// indent of each line (`"-- "` comments the system out).
fn writeSystem(w: *Writer, comment: []const u8, s: map.System, m: *const map.Mapping) Writer.Error!void {
    try w.print("  {s}{t} = {{\n", .{ comment, s });
    for (m.slice()) |*c| {
        try w.print("  {s}  {{ keys = {{", .{comment});
        var first = true;
        for (s.buttons()) |b| {
            const k = c.keys.get(b) orelse continue;
            try w.print("{s} {t} = ", .{ if (first) "" else ",", b });
            try writeKey(w, k);
            first = false;
        }
        try w.writeAll(if (first) "} },\n" else " } },\n");
    }
    try w.print("  {s}}},\n", .{comment});
}

/// A key as a Lua string of its game key name (`"k"`, `"space"`, `"\\"`).
pub fn writeKey(w: *Writer, k: @import("../term/keys.zig").Key) Writer.Error!void {
    var buf: [16]u8 = undefined;
    var bw: Writer = .fixed(&buf);
    keyname.formatGame(k, &bw) catch unreachable;
    try lua.writeString(w, bw.buffered());
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const Config = @import("../config/Config.zig");
const schema = @import("../config/schema.zig");

/// Runs `source` as controls.lua and validates it alone: what startup would
/// read back. Fails the test on any error (warnings, such as a US-shifted
/// symbol's, are allowed).
pub fn readBack(arena: std.mem.Allocator, source: []const u8) !Config.OwnControls {
    const res = try lua.run(testing.io, arena, .{ .source = source, .name = name });
    const v = switch (res.outcome) {
        .value => |v| v,
        .failed => |m| {
            std.debug.print("controls.lua failed: {s}\n{s}\n", .{ m, source });
            return error.TestUnexpectedResult;
        },
    };
    var cfg: Config = .{};
    const report = try schema.validateControlsLua(&cfg, arena, v, .{});
    for (report.errors) |e| std.debug.print("error: {s}\n", .{e});
    try testing.expectEqual(0, report.errors.len);
    return cfg.controls_lua.?;
}

fn render(gpa: std.mem.Allocator, saved: *const Saved) ![]u8 {
    var aw: Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    try write(&aw.writer, saved);
    return aw.toOwnedSlice();
}

test "empty: the header and return {}" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const saved: Saved = .initFill(null);
    const got = try render(arena.allocator(), &saved);
    try testing.expect(std.mem.startsWith(u8, got, header));
    try testing.expect(std.mem.endsWith(u8, got, "\nreturn {}\n"));
    const back = try readBack(arena.allocator(), got);
    for (back.values) |m| try testing.expectEqual(null, m);
}

test "template: valid as written (empty), and the built-in defaults uncommented" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var aw: Writer.Allocating = .init(a);
    try template(&aw.writer, .space, .ctrl_bracket);
    const t = aw.written();
    try testing.expect(std.mem.startsWith(u8, t, header));
    try testing.expect(std.mem.indexOf(u8, t, "(input.leader, space by default), the mode key (input.mode_key, ctrl-] by") != null);
    try testing.expect(std.mem.indexOf(u8, t, "--   nes: 1 to 4 (up down left right a b start select)\n") != null);
    const as_is = try readBack(a, t);
    for (as_is.values) |m| try testing.expectEqual(null, m);

    // Uncomment the system lines (after `return {`): every default, exactly.
    var un: std.ArrayList(u8) = .empty;
    const body = t[std.mem.indexOf(u8, t, "\nreturn {\n").?..];
    try un.appendSlice(a, t[0 .. t.len - body.len]);
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "  -- ")) {
            try un.appendSlice(a, "  ");
            try un.appendSlice(a, line["  -- ".len..]);
        } else try un.appendSlice(a, line);
        try un.append(a, '\n');
    }
    const back = try readBack(a, un.items);
    for (std.enums.values(map.System)) |s| try testing.expect(s.defaults().eql(&back.get(s).?));
}

test "round-trip: every system, unbound controllers, escaped and named keys" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var saved: Saved = .initFill(null);
    for (std.enums.values(map.System)) |s| saved.set(s, s.defaults());
    var snes = map.System.snes.defaults();
    _ = snes.bind(.{ .port = 1, .button = .a }, .{ .char = '"' });
    _ = snes.bind(.{ .port = 1, .button = .b }, .{ .char = '\\' });
    _ = snes.bind(.{ .port = 1, .button = .up }, .{ .named = .up });
    _ = snes.bind(.{ .port = 1, .button = .x }, .{ .char = ' ' });
    _ = snes.bind(.{ .port = 1, .button = .y }, .{ .named = .right_shift });
    try snes.addController();
    saved.set(.snes, snes);
    var gb = map.System.gb.defaults();
    gb.clear(.{ .port = 0, .button = .start });
    saved.set(.gb, gb);
    saved.set(.nes, null);

    const got = try render(arena.allocator(), &saved);
    try testing.expect(std.mem.indexOf(u8, got, "a = \"\\\"\"") != null);
    try testing.expect(std.mem.indexOf(u8, got, "b = \"\\\\\"") != null);
    try testing.expect(std.mem.indexOf(u8, got, "{ keys = {} },") != null);
    const back = try readBack(arena.allocator(), got);
    for (std.enums.values(map.System)) |s| {
        const want = saved.get(s) orelse {
            try testing.expectEqual(null, back.get(s));
            continue;
        };
        try testing.expect(want.eql(&back.get(s).?));
    }
}
