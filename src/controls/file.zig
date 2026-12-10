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
    for (std.enums.values(map.System)) |s| {
        const m = saved.get(s) orelse continue;
        try w.print("  {t} = {{\n", .{s});
        for (m.slice()) |*c| {
            try w.writeAll("    { keys = {");
            var first = true;
            for (s.buttons()) |b| {
                const k = c.keys.get(b) orelse continue;
                try w.print("{s} {t} = ", .{ if (first) "" else ",", b });
                try writeKey(w, k);
                first = false;
            }
            try w.writeAll(if (first) "} },\n" else " } },\n");
        }
        try w.writeAll("  },\n");
    }
    try w.writeAll("}\n");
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
