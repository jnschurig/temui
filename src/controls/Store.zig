const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const map = @import("map.zig");
const file = @import("file.zig");
const Config = @import("../config/Config.zig");
const atomic = @import("../fs/atomic.zig");
const text = @import("../term/text.zig");

const log = std.log.scoped(.controls);

const Store = @This();

systems: std.EnumArray(map.System, Entry),
path: ?[]const u8,
required: bool,

pub const Entry = struct {
    mapping: map.Mapping,
    source: Config.ControlsFrom,
    saved: ?map.Mapping,
    config_sets: bool,
};

pub fn init(cfg: *const Config, path: ?[]const u8) Store {
    var s: Store = .{ .systems = undefined, .path = path, .required = cfg.requires_controls };
    for (std.enums.values(map.System)) |sys| s.systems.set(sys, .{
        .mapping = cfg.controlsFor(sys).*,
        .source = cfg.controls_from.get(sys),
        .saved = if (cfg.controls_lua) |o| o.get(sys) else null,
        .config_sets = cfg.controls_from.get(sys) == .config,
    });
    return s;
}

pub fn get(s: *const Store, sys: map.System) *const Entry {
    return s.systems.getPtrConst(sys);
}

pub fn mapping(s: *const Store, sys: map.System) *const map.Mapping {
    return &s.get(sys).mapping;
}

pub fn mappings(s: *const Store) map.Mappings {
    var all: map.Mappings = undefined;
    for (std.enums.values(map.System)) |sys| all.set(sys, s.get(sys).mapping);
    return all;
}

pub fn overridden(s: *const Store, sys: map.System) bool {
    const e = s.get(sys);
    return s.required and e.config_sets and e.saved != null;
}

pub fn set(s: *Store, sys: map.System, m: map.Mapping) void {
    std.debug.assert(m.system == sys);
    const e = s.systems.getPtr(sys);
    e.mapping = m;
    e.saved = m;
    e.source = .@"controls.lua";
}

pub fn reset(s: *Store, sys: map.System) bool {
    const e = s.systems.getPtr(sys);
    e.mapping = sys.defaults();
    e.saved = null;
    e.source = .default;
    return e.config_sets;
}

pub fn save(s: *const Store, io: Io, gpa: Allocator) !void {
    const p = s.path orelse return;
    write(s, io, gpa, p) catch |err| {
        log.warn("could not save the controls to {f}: {t}", .{ text.escaped(p), err });
        return err;
    };
    log.info("saved the controls to {f}", .{text.escaped(p)});
}

fn write(s: *const Store, io: Io, gpa: Allocator, p: []const u8) !void {
    var saved: file.Saved = undefined;
    for (std.enums.values(map.System)) |sys| saved.set(sys, s.get(sys).saved);
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try file.write(&aw.writer, &saved);

    const dir_path = Io.Dir.path.dirname(p) orelse ".";
    try atomic.writeAtomicIn(io, Io.Dir.cwd(), dir_path, Io.Dir.path.basename(p), aw.written(), .{});
}

const testing = std.testing;
const logs = @import("../testing/logs.zig");
const builtin = @import("builtin");
const load = @import("../config/load.zig");
const schema = @import("../config/schema.zig");

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    dir: []const u8 = "",
    cfg: Config = .{},

    fn init() !Fixture {
        var f: Fixture = .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator) };
        f.dir = try f.tmp.dir.realPathFileAlloc(testing.io, ".", f.arena.allocator());
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }

    fn write(f: *Fixture, name: []const u8, source: []const u8) !void {
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = source });
    }

    fn read(f: *Fixture, name: []const u8) ![]const u8 {
        return f.tmp.dir.readFileAlloc(testing.io, name, f.arena.allocator(), .limited(1 << 16));
    }

    fn loadStore(f: *Fixture) !Store {
        const a = f.arena.allocator();
        const explicit = try Io.Dir.path.join(a, &.{ f.dir, "config.lua" });
        const l = switch (try load.load(testing.io, a, .{ .explicit = explicit, .env = .{}, .controls = true })) {
            .loaded => |l| l,
            else => return error.TestUnexpectedResult,
        };
        f.cfg = .{};
        const report = try schema.validateLayered(&f.cfg, a, l.value, l.controls, l.requires(load.controls_module), .{});
        for (report.errors) |e| std.debug.print("error: {s}\n", .{e});
        try testing.expectEqual(0, report.errors.len);
        return .init(&f.cfg, l.controls_path);
    }
};

const req = "return { controls = require 'controls' }";

test "a remap is saved and read back; the header is written" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("config.lua", req);
    var s = try f.loadStore();
    try testing.expect(s.required);
    try testing.expectEqual(null, s.get(.snes).saved);

    var m = s.mapping(.snes).*;
    _ = m.bind(.{ .port = 0, .button = .a }, .{ .char = 'm' });
    s.set(.snes, m);
    try testing.expectEqual(Config.ControlsFrom.@"controls.lua", s.get(.snes).source);
    try s.save(testing.io, testing.allocator);

    try testing.expect(std.mem.startsWith(u8, try f.read("controls.lua"), file.header));
    const again = try f.loadStore();
    try testing.expect(again.mapping(.snes).eql(&m));
    try testing.expectEqual(Config.ControlsFrom.@"controls.lua", again.get(.snes).source);
    try testing.expectEqual(null, again.get(.nes).saved);
}

test "hand-edited values survive a save of another system; reset removes only its system" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("config.lua", req);
    try f.write("controls.lua",
        \\-- mine
        \\return { nes = { { keys = { a = "M",  b = "n" } } },
        \\  gb = { { keys = { start = "enter" } }, { keys = { a = "\\" } } } }
    );
    var s = try f.loadStore();
    const nes = s.mapping(.nes).*;
    const gb = s.mapping(.gb).*;
    try testing.expect(nes.get(.{ .port = 0, .button = .a }).?.eql(.{ .char = 'm' }));

    var m = s.mapping(.snes).*;
    _ = m.bind(.{ .port = 1, .button = .a }, .{ .char = 'z' });
    s.set(.snes, m);
    try s.save(testing.io, testing.allocator);
    var back = try f.loadStore();
    try testing.expect(back.mapping(.nes).eql(&nes));
    try testing.expect(back.mapping(.gb).eql(&gb));
    try testing.expect(back.mapping(.snes).eql(&m));
    try testing.expect(std.mem.find(u8, try f.read("controls.lua"), "-- mine") == null);

    try testing.expect(!back.reset(.gb));
    const def = map.System.gb.defaults();
    try testing.expect(back.mapping(.gb).eql(&def));
    try testing.expectEqual(Config.ControlsFrom.default, back.get(.gb).source);
    try back.save(testing.io, testing.allocator);
    const last = try f.loadStore();
    try testing.expectEqual(null, last.get(.gb).saved);
    try testing.expect(last.mapping(.gb).eql(&def));
    try testing.expect(last.mapping(.nes).eql(&nes));
    try testing.expect(last.mapping(.snes).eql(&m));
}

test "config.lua setting a system: overridden, and reset says so" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("config.lua",
        \\local c = require "controls"
        \\c.nes = { { keys = { a = "q" } } }
        \\return { controls = c }
    );
    try f.write("controls.lua", "return { nes = { { keys = { a = 'm' } } }, gb = { { keys = { a = 'm' } } } }");
    var s = try f.loadStore();
    try testing.expect(s.overridden(.nes));
    try testing.expect(!s.overridden(.gb));
    try testing.expect(s.mapping(.nes).get(.{ .port = 0, .button = .a }).?.eql(.{ .char = 'q' }));
    s.set(.nes, s.get(.nes).saved.?);
    try testing.expect(s.overridden(.nes));
    try testing.expect(s.reset(.nes));
    try testing.expect(!s.reset(.gb));
}

test "a config that doesn't require controls; no path saves nothing" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("config.lua", "return {}");
    const s = try f.loadStore();
    try testing.expect(!s.required);
    try testing.expect(!s.overridden(.snes));

    var none: Store = .init(&f.cfg, null);
    none.set(.gb, map.System.gb.defaults());
    try none.save(testing.io, testing.allocator);
    try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(testing.io, "controls.lua", .{}));
}

test "a save keeps what controls.lua holds even when the config doesn't require it" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("config.lua", "return {}");
    try f.write("controls.lua", "return { nes = { { keys = { a = 'm' } } } }");
    var s = try f.loadStore();
    try testing.expect(!s.required);
    const nes = s.get(.nes).saved.?;
    s.set(.gb, map.System.gb.defaults());
    try s.save(testing.io, testing.allocator);
    const back = try file.readBack(f.arena.allocator(), try f.read("controls.lua"));
    try testing.expect(back.get(.nes).?.eql(&nes));
    try testing.expect(back.get(.gb) != null);
}

test "save creates the config directory" {
    var f: Fixture = try .init();
    defer f.deinit();
    const p = try Io.Dir.path.join(f.arena.allocator(), &.{ f.dir, "new", "temui", "controls.lua" });
    var s: Store = .init(&f.cfg, p);
    s.set(.gb, map.System.gb.defaults());
    try s.save(testing.io, testing.allocator);
    const back = try file.readBack(f.arena.allocator(), try f.read("new/temui/controls.lua"));
    const def = map.System.gb.defaults();
    try testing.expect(back.get(.gb).?.eql(&def));
}

test "a failed save keeps the session's change and the old file" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("config.lua", req);
    try f.write("controls.lua", "return {}");
    var s = try f.loadStore();
    var m = s.mapping(.snes).*;
    _ = m.bind(.{ .port = 0, .button = .a }, .{ .char = 'm' });
    s.set(.snes, m);

    const ro = try f.tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer ro.close(testing.io);
    try ro.setPermissions(testing.io, .fromMode(0o555));
    defer ro.setPermissions(testing.io, .fromMode(0o755)) catch {};
    const lv = logs.quiet();
    defer logs.restore(lv);
    if (s.save(testing.io, testing.allocator)) |_| {
        return error.SkipZigTest;
    } else |_| {}
    try testing.expect(s.mapping(.snes).eql(&m));
    try testing.expectEqualStrings("return {}", try f.read("controls.lua"));
}
