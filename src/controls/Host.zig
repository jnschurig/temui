//! Hosts the controls screen (item 11) for `play` and the app: owns the
//! session's `Store`, the `Screen` over it and its `View`, and does the I/O
//! the pure screen asks for.
//!
//! Opening it pauses a running game (its still frame is the dimmed
//! backdrop) and lets go of every button; closing it resumes the game only
//! if it was running, and says where to return (game mode, TUI mode or the
//! browser). A remap applies at once: `Modes` reads the running game's
//! mapping through `mapping`, which points into the store. Each remap is
//! saved to `controls.lua` at once; a failed save keeps the change for the
//! session and says so in a box (and the log, `Store.save`).
//!
//! A `Host` must not move once initialized: the screen points at its
//! store, and `Modes` at its mappings.

const std = @import("std");
const time = @import("../time.zig");
const Pinned = @import("../Pinned.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const keys = @import("../term/keys.zig");
const caps = @import("../term/caps.zig");
const session = @import("../term/session.zig");
const host = @import("../libretro/host.zig");
const Engine = @import("../play/Engine.zig");
const Game = @import("../play/Game.zig");
const panel = @import("../ui/panel.zig");
const map = @import("map.zig");
const Store = @import("Store.zig");
const Screen = @import("Screen.zig");
const View = @import("View.zig");

const log = std.log.scoped(.controls);

const Host = @This();

/// Where the screen was opened from, and so where closing it returns.
pub const Origin = enum { game_mode, tui_mode, browser };

/// The loaded game the screen opens over.
pub const Over = struct {
    /// Paused while the screen is open, if it is running.
    engine: *Engine,
    /// For the status line. Not owned.
    name: []const u8,
    /// Opened from the game (not the browser), the screen opens at its
    /// system's view.
    system: map.System,
};

/// What the caller does after a key.
pub const Outcome = struct {
    /// Draw the screen again.
    redraw: bool = false,
    /// The screen closed: return here (the game is running again if it was).
    closed: ?Origin = null,
    /// Ctrl-C closed the screen: hand it to the layer returned to.
    handoff: ?keys.Event = null,
};

pinned: Pinned = .{},
gpa: Allocator,
io: Io,
store: Store,
screen: Screen,
view: View,
fx: Screen.Effects = .{},
/// Set by `open`.
origin: Origin = .browser,
engine: ?*Engine = null,
/// The game was running when the screen opened: closing resumes it.
was_running: bool = false,
/// The game behind the panel must be drawn again (just opened, or the
/// window changed size).
backdrop_stale: bool = true,
/// The frame being drawn, sent in one write.
out: Io.Writer.Allocating,
/// The save failure's first line.
err_buf: [160]u8 = undefined,

/// In place: the screen points at `h.store`. Call `deinit`.
pub fn init(h: *Host, gpa: Allocator, io: Io, store: Store, screen_cfg: Screen.Config, frame: panel.Frame) void {
    h.* = .{
        .gpa = gpa,
        .io = io,
        .store = store,
        .screen = undefined,
        .view = .init(frame),
        .out = .init(gpa),
    };
    h.screen = .init(screen_cfg, &h.store);
    h.pinned.pin();
}

pub fn deinit(h: *Host) void {
    h.out.deinit();
}

pub fn isOpen(h: *const Host) bool {
    return h.screen.is_open;
}

/// What games of `sys` play with: point `Modes` here, so a remap applies
/// at once.
pub fn mapping(h: *const Host, sys: map.System) *const map.Mapping {
    h.pinned.assertNotMoved();
    return h.store.mapping(sys);
}

/// Every system's mapping, for the leader scan.
pub fn mappings(h: *const Host) map.Mappings {
    return h.store.mappings();
}

/// Opens the screen from `origin`, over `over` if a game is loaded: at
/// the game's system unless opened from the browser (then at the system
/// list). A running game is paused, and every port let go of.
pub fn open(h: *Host, origin: Origin, over: ?Over, t: i96) Outcome {
    h.pinned.assertNotMoved();
    h.origin = origin;
    h.engine = if (over) |o| o.engine else null;
    h.was_running = false;
    h.view.game = if (over) |o| o.name else "";
    if (over) |o| {
        h.was_running = !o.engine.paused();
        if (h.was_running) o.engine.apply(.pause, t);
        for (0..host.max_ports) |port| o.engine.apply(.{ .set_input = .{ .port = @intCast(port), .buttons = @splat(false) } }, t);
    }
    log.info("controls opened from {t}{s}", .{ origin, if (h.was_running) ": game paused" else "" });
    h.backdrop_stale = true;
    h.fx.clear();
    const at: ?map.System = if (origin == .browser) null else if (over) |o| o.system else null;
    h.screen.open(at, &h.fx);
    return h.apply(t);
}

/// One input to the open screen.
pub fn handle(h: *Host, in: keys.Input, t: i96) Outcome {
    h.pinned.assertNotMoved();
    std.debug.assert(h.isOpen());
    h.fx.clear();
    h.screen.handle(in, &h.fx);
    return h.apply(t);
}

/// The window changed size: the next `draw` lays out again, backdrop
/// included.
pub fn resize(h: *Host, cols: u32, rows: u32) void {
    h.view.frame.resize(cols, rows);
    h.backdrop_stale = true;
}

/// The game it is open over was unloaded: closing it returns to the browser.
pub fn gameGone(h: *Host) void {
    h.engine = null;
    h.was_running = false;
    h.view.game = "";
    h.origin = .browser;
    h.backdrop_stale = true;
}

/// Draws the screen: a panel over `game`'s dimmed still frame, or the
/// whole window (no game, or a window too small for a panel).
pub fn draw(h: *Host, game: ?*Game, ws: ?caps.WinSize) !void {
    h.pinned.assertNotMoved();
    try Game.showPanel(game, &h.view.frame, ws, &h.backdrop_stale);
    h.out.clearRetainingCapacity();
    try h.view.draw(&h.out.writer, &h.screen);
    try session.writeOut(h.out.written());
}

fn apply(h: *Host, t: i96) Outcome {
    var out: Outcome = .{};
    // By index: a save failure's box adds a redraw.
    var i: usize = 0;
    while (i < h.fx.len) : (i += 1) switch (h.fx.buf[i]) {
        .redraw => out.redraw = true,
        .changed => |sys| {
            out.redraw = true;
            h.save(sys);
        },
        .closed => out.closed = h.close(t),
        .handoff => |e| out.handoff = e,
    };
    return out;
}

/// Saves after a change of `sys` (already in the store, so already in a
/// running game of it); a failure shows a box.
fn save(h: *Host, sys: map.System) void {
    log.info("controls.{t} changed", .{sys});
    h.store.save(h.io, h.gpa) catch |err| {
        const first = std.mem.print(&h.err_buf, "Could not save controls.lua: {t}", .{err}) catch &h.err_buf;
        h.screen.showError(&.{ first, "The change lasts until temui quits." }, &h.fx);
    };
}

fn close(h: *Host, t: i96) Origin {
    if (h.engine) |e| if (h.was_running) e.apply(.@"resume", t);
    log.info("controls closed: back to {t}{s}", .{ h.origin, if (h.was_running) ", game running" else "" });
    h.engine = null;
    h.was_running = false;
    return h.origin;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const logs = @import("../testing/logs.zig");
const ConfigFile = @import("../config/Config.zig");
const Modes = @import("../play/Modes.zig");
const lr = @import("libretro");

const Fixture = struct {
    tmp: testing.TmpDir,
    path: []u8,
    cfg: ConfigFile = .{},
    h: Host = undefined,
    fc: time.FakeClock = .{},
    engine: Engine = undefined,

    /// Heap-allocated: the host must not move. `controls.lua` in a temp dir.
    fn create() !*Fixture {
        const f = try testing.allocator.create(Fixture);
        errdefer testing.allocator.destroy(f);
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(dir);
        f.* = .{ .tmp = tmp, .path = try Io.Dir.path.join(testing.allocator, &.{ dir, "controls.lua" }) };
        var store: Store = .init(&f.cfg, f.path);
        store.required = true;
        f.h.init(testing.allocator, testing.io, store, .{}, .{ .cols = 80, .rows = 24 });
        return f;
    }

    fn destroy(f: *Fixture) void {
        f.h.deinit();
        testing.allocator.free(f.path);
        f.tmp.cleanup();
        testing.allocator.destroy(f);
    }

    /// With the test core loaded (the engine asks it for its timing).
    fn startEngine(f: *Fixture) void {
        f.engine = .init(f.fc.clock(), .{});
    }

    fn over(f: *Fixture) Over {
        return .{ .engine = &f.engine, .name = "test", .system = .retropad };
    }

    fn key(f: *Fixture, e: keys.Event) Outcome {
        return f.h.handle(.{ .key = e }, f.fc.t);
    }

    fn char(f: *Fixture, c: u21) Outcome {
        return f.key(keys.Event.char(c));
    }

    fn named(f: *Fixture, n: keys.Named) Outcome {
        return f.key(keys.Event.named(n));
    }

    /// Selects button `b`'s row in the open system's view.
    fn selectRow(f: *Fixture, b: map.Button) void {
        f.h.screen.row = @intCast(std.mem.findScalar(map.Button, f.h.screen.system.buttons(), b).?);
    }
};

test "a rebind reaches the running core on the next frame, and is saved" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var f = try Fixture.create();
    defer f.destroy();
    f.startEngine();
    var modes: Modes = .init(.{ .path = .kitty, .mapping = f.h.mapping(.retropad) });
    var fx: Modes.Effects = .{};

    // Opened over the running game from game mode: paused, at its system.
    _ = f.h.open(.game_mode, f.over(), f.fc.t);
    try testing.expect(f.engine.paused() and f.h.isOpen());
    try testing.expectEqual(Screen.Layer.view, f.h.screen.layer);
    try testing.expectEqual(map.System.retropad, f.h.screen.system);

    f.selectRow(.a);
    _ = f.named(.enter);
    const o = f.char('m');
    try testing.expect(o.redraw and o.closed == null);
    try testing.expect(f.h.mapping(.retropad).get(.{ .port = 0, .button = .a }).?.eql(.{ .char = 'm' }));
    // Saved at once.
    const saved = try f.tmp.dir.readFileAlloc(testing.io, "controls.lua", testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(saved);
    try testing.expect(std.mem.find(u8, saved, "a = \"m\"") != null);

    // The leader closes it: back to game mode, running again.
    const c = f.char(' ');
    try testing.expectEqual(Origin.game_mode, c.closed.?);
    try testing.expect(!f.h.isOpen() and !f.engine.paused());

    // `m` presses A on port 0 from the next frame.
    modes.handle(.{ .key = keys.Event.char('m') }, 0, false, &fx);
    for (fx.slice()) |e| if (e == .engine) f.engine.apply(e.engine, f.fc.t);
    f.engine.apply(.pause, f.fc.t);
    f.engine.apply(.step, f.fc.t);
    _ = try f.engine.tick(f.fc.t, Engine.no_budget);
    try testing.expectEqual(@as(u16, 1) << lr.RETRO_DEVICE_ID_JOYPAD_A, Engine.coreButtons(0));
}

test "close resumes only a game that was running; from the browser it opens at the list" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var f = try Fixture.create();
    defer f.destroy();
    f.startEngine();

    // Paused already: stays paused; Esc backs out to the list, then closes.
    f.engine.apply(.pause, 0);
    _ = f.h.open(.tui_mode, f.over(), 0);
    try testing.expectEqual(Screen.Layer.view, f.h.screen.layer);
    try testing.expectEqual(null, f.named(.escape).closed);
    try testing.expectEqual(Origin.tui_mode, f.named(.escape).closed.?);
    try testing.expect(f.engine.paused());

    // From the browser (the game behind it is paused): the system list.
    _ = f.h.open(.browser, f.over(), 0);
    try testing.expectEqual(Screen.Layer.list, f.h.screen.layer);
    try testing.expectEqual(Origin.browser, f.char(' ').closed.?);
    try testing.expect(f.engine.paused());

    // No game at all.
    _ = f.h.open(.browser, null, 0);
    try testing.expectEqual(Screen.Layer.list, f.h.screen.layer);
    try testing.expectEqual(Origin.browser, f.named(.escape).closed.?);
}

test "opening lets go of every port; Ctrl-C closes, resumes and is handed on" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var f = try Fixture.create();
    defer f.destroy();
    f.startEngine();
    var b: host.Buttons = @splat(false);
    b[lr.RETRO_DEVICE_ID_JOYPAD_B] = true;
    f.engine.apply(.{ .set_input = .{ .port = 1, .buttons = b } }, 0);
    _ = f.h.open(.game_mode, f.over(), 0);
    f.engine.apply(.step, 0);
    _ = try f.engine.tick(0, Engine.no_budget);
    try testing.expectEqual(0, Engine.coreButtons(1));

    const ctrl_c: keys.Event = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
    const o = f.key(ctrl_c);
    try testing.expectEqual(Origin.game_mode, o.closed.?);
    try testing.expect(o.handoff.?.isCtrlC());
    try testing.expect(!f.engine.paused());
}

test "a game unloaded under the screen is left alone; closing goes back to the browser" {
    try host.loadTestCore(&.{});
    defer host.unload();
    var f = try Fixture.create();
    defer f.destroy();
    f.startEngine();
    _ = f.h.open(.game_mode, f.over(), 0);
    try testing.expect(f.h.was_running);
    f.h.gameGone();
    try testing.expectEqual(null, f.named(.escape).closed);
    try testing.expectEqual(Origin.browser, f.named(.escape).closed.?);
    try testing.expect(f.engine.paused());
    try testing.expectEqualStrings("", f.h.view.game);
}

test "a failed save keeps the change and shows a box" {
    var f = try Fixture.create();
    defer f.destroy();
    // A path under a file: the directory can't be created, even as root.
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "" });
    const dir = Io.Dir.path.dirname(f.path).?;
    const bad = try Io.Dir.path.join(testing.allocator, &.{ dir, "file", "controls.lua" });
    defer testing.allocator.free(bad);
    f.h.store.path = bad;
    // The failure is logged as a warning, which this test expects.
    const lv = logs.quiet();
    defer logs.restore(lv);

    _ = f.h.open(.browser, null, 0);
    _ = f.named(.enter); // SNES, the first system
    f.selectRow(.a);
    _ = f.named(.enter);
    try testing.expect(f.char('m').redraw);
    try testing.expect(f.h.mapping(.snes).get(.{ .port = 0, .button = .a }).?.eql(.{ .char = 'm' }));
    try testing.expect(f.h.screen.overlay.? == .err);
    const lines = f.h.screen.errLines();
    try testing.expect(std.mem.startsWith(u8, lines[0], "Could not save controls.lua: "));
    try testing.expectEqualStrings("The change lasts until temui quits.", lines[1]);
    // Any key closes the box; the screen stays open.
    _ = f.char('x');
    try testing.expect(f.h.screen.overlay == null and f.h.isOpen());
}
