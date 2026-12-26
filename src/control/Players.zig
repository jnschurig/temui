const std = @import("std");
const host = @import("../libretro/host.zig");
const common = @import("../ui/common.zig");
const InputQueue = @import("InputQueue.zig");
const Server = @import("Server.zig");
const proto = @import("proto.zig");

const Players = @This();

pub const Mode = common.Mode;
pub const Ports = InputQueue.Ports;

pub const Config = struct {
    playable: bool = true,
    paused: bool = false,
};

pub const Left = enum { not_joined, others_stay, last_detached, session_ends };

const Client = struct {
    number: u32,
    order: u64,
    can_play: bool,
    listening: bool = false,
    panel: bool = false,
    held: Ports = @splat(@splat(false)),
};

playable: bool,
mode: Mode = .game,
stopped: bool,
stays_paused: bool,
ending: bool = false,
clients: [Server.max_clients]?Client = @splat(null),
joined: u64 = 0,

pub fn init(config: Config) Players {
    return .{ .playable = config.playable, .stopped = config.paused, .stays_paused = config.paused };
}

pub fn join(p: *Players, ref: Server.Ref, can_play: bool) error{Ending}!void {
    if (p.ending) return error.Ending;
    if (p.find(ref)) |cl| {
        cl.can_play = can_play;
        if (!can_play) cl.held = @splat(@splat(false));
        return;
    }
    p.joined += 1;
    p.clients[ref.slot] = .{ .number = ref.number, .order = p.joined, .can_play = can_play };
}

pub fn leave(p: *Players, ref: Server.Ref, end: bool) Left {
    if (p.find(ref) == null) return .not_joined;
    p.clients[ref.slot] = null;
    if (p.count() > 0) return .others_stay;
    if (!end) return .last_detached;
    p.ending = true;
    return .session_ends;
}

pub fn drop(p: *Players, ref: Server.Ref) Left {
    return p.leave(ref, false);
}

pub fn count(p: *const Players) u32 {
    var n: u32 = 0;
    for (p.clients) |slot| n += @intFromBool(slot != null);
    return n;
}

pub fn has(p: *const Players, ref: Server.Ref) bool {
    const cl = p.clients[ref.slot] orelse return false;
    return cl.number == ref.number;
}

pub fn paused(p: *const Players) bool {
    return p.stopped or p.covered();
}

pub fn covered(p: *const Players) bool {
    return p.playable and p.anyPanel(null);
}

pub fn pausedBy(p: *const Players) ?proto.Status.PausedBy {
    if (p.covered()) return .panel;
    if (!p.stopped) return null;
    return if (p.stays_paused) .pause else .mode;
}

pub fn panelElsewhere(p: *const Players, ref: Server.Ref) bool {
    return p.anyPanel(ref);
}

pub fn pause(p: *Players) void {
    p.stopped = true;
    p.stays_paused = true;
}

pub fn unpause(p: *Players) error{Covered}!void {
    if (p.covered()) return error.Covered;
    p.stopped = false;
    p.stays_paused = false;
}

pub fn setStaysPaused(p: *Players, stays: bool) error{NotPausedByMode}!void {
    if (p.mode != .tui or !p.stopped) return error.NotPausedByMode;
    p.stays_paused = stays;
}

pub const PlayError = error{ NotJoined, WatchOnly, CantPlay };

pub fn setMode(p: *Players, ref: Server.Ref, mode: Mode) PlayError!bool {
    _ = try p.player(ref);
    if (p.mode == mode) return false;
    p.mode = mode;
    for (&p.clients) |*slot| if (slot.*) |*cl| {
        cl.held = @splat(@splat(false));
    };
    switch (mode) {
        .tui => p.stopped = true,
        .game => p.stopped = p.stays_paused,
    }
    return true;
}

pub fn hold(p: *Players, ref: Server.Ref, port: u8, buttons: host.Buttons) (PlayError || error{NotInGameMode})!void {
    std.debug.assert(port < host.max_ports);
    const cl = try p.player(ref);
    if (p.mode != .game) return error.NotInGameMode;
    cl.held[port] = buttons;
}

pub fn input(p: *const Players) Ports {
    var all: Ports = @splat(@splat(false));
    for (p.clients) |slot| if (slot) |cl| for (&all, cl.held) |*port, held| {
        for (port, held) |*down, h| down.* = down.* or h;
    };
    return all;
}

pub fn setPanel(p: *Players, ref: Server.Ref, open: bool) error{NotJoined}!void {
    const cl = p.find(ref) orelse return error.NotJoined;
    cl.panel = open;
    if (open) cl.held = @splat(@splat(false));
}

pub fn listen(p: *Players, ref: Server.Ref, on: bool) error{NotJoined}!void {
    const cl = p.find(ref) orelse return error.NotJoined;
    cl.listening = on;
}

pub fn soundOwner(p: *const Players) ?Server.Ref {
    var owner: ?Server.Ref = null;
    var latest: u64 = 0;
    for (p.clients, 0..) |slot, i| if (slot) |cl| {
        if (!cl.listening or cl.order < latest) continue;
        latest = cl.order;
        owner = .{ .slot = @intCast(i), .number = cl.number };
    };
    return owner;
}

fn find(p: *Players, ref: Server.Ref) ?*Client {
    return if (p.has(ref)) &p.clients[ref.slot].? else null;
}

fn player(p: *Players, ref: Server.Ref) PlayError!*Client {
    const cl = p.find(ref) orelse return error.NotJoined;
    if (!p.playable) return error.WatchOnly;
    if (!cl.can_play) return error.CantPlay;
    return cl;
}

fn anyPanel(p: *const Players, except: ?Server.Ref) bool {
    for (p.clients, 0..) |slot, i| if (slot) |cl| {
        if (except) |ref| if (ref.slot == i and ref.number == cl.number) continue;
        if (cl.panel) return true;
    };
    return false;
}

const testing = std.testing;

const a: Server.Ref = .{ .slot = 3, .number = 7 };
const b: Server.Ref = .{ .slot = 0, .number = 8 };
const d: Server.Ref = .{ .slot = 5, .number = 9 };

fn pressed(ids: []const usize) host.Buttons {
    var out: host.Buttons = @splat(false);
    for (ids) |id| out[id] = true;
    return out;
}

fn withClients(config: Config, refs: []const Server.Ref) !Players {
    var p: Players = .init(config);
    for (refs) |ref| try p.join(ref, true);
    return p;
}

test "the count follows joins, leaves and drops; joining twice counts once" {
    var p = try withClients(.{}, &.{ a, b });
    try p.join(a, true);
    try testing.expectEqual(2, p.count());
    try testing.expectEqual(Left.others_stay, p.drop(a));
    try testing.expectEqual(1, p.count());
    try testing.expectEqual(Left.not_joined, p.drop(a));
    try testing.expectEqual(Left.not_joined, p.leave(a, true));
    try testing.expectEqual(1, p.count());
    try testing.expect(p.has(b) and !p.has(a));
}

test "a reused slot is another client" {
    var p = try withClients(.{}, &.{a});
    const later: Server.Ref = .{ .slot = a.slot, .number = a.number + 1 };
    try testing.expect(!p.has(later));
    try testing.expectError(error.NotJoined, p.hold(later, 0, pressed(&.{0})));
    try testing.expectEqual(Left.not_joined, p.leave(later, true));
    try testing.expectEqual(1, p.count());
}

test "only the last client's leaving ends the session, and only if it asks for that" {
    var p = try withClients(.{}, &.{ a, b });
    try testing.expectEqual(Left.others_stay, p.leave(a, true));
    try testing.expect(!p.ending);
    try testing.expectEqual(Left.last_detached, p.leave(b, false));
    try testing.expect(!p.ending);
    try p.join(d, true);
    try testing.expectEqual(Left.session_ends, p.leave(d, true));
    try testing.expect(p.ending);
    try testing.expectError(error.Ending, p.join(a, true));
}

test "two clients that leave in one pass end the session; a dropped one never does" {
    var p = try withClients(.{}, &.{ a, b });
    try testing.expectEqual(Left.others_stay, p.leave(b, true));
    try testing.expectEqual(Left.session_ends, p.leave(a, true));

    p = try withClients(.{}, &.{ a, b });
    try testing.expectEqual(Left.others_stay, p.leave(a, true));
    try testing.expectEqual(Left.last_detached, p.drop(b));
    try testing.expect(!p.ending);
}

test "what paused the game: a panel before the mode, the mode before a pause of its own" {
    var p = try withClients(.{}, &.{ a, b });
    try testing.expectEqual(null, p.pausedBy());
    _ = try p.setMode(a, .tui);
    try testing.expectEqual(.mode, p.pausedBy().?);
    try p.setPanel(b, true);
    try testing.expectEqual(.panel, p.pausedBy().?);
    _ = p.drop(b);
    try p.setStaysPaused(true);
    try testing.expectEqual(.pause, p.pausedBy().?);
    _ = try p.setMode(a, .game);
    try testing.expectEqual(.pause, p.pausedBy().?);
    try p.unpause();
    try testing.expectEqual(null, p.pausedBy());
}

test "buttons of all clients are combined, and a dropped client's are released" {
    var p = try withClients(.{}, &.{ a, b });
    try p.hold(a, 0, pressed(&.{ 0, 4 }));
    try p.hold(b, 0, pressed(&.{ 4, 8 }));
    try p.hold(b, 1, pressed(&.{2}));
    try testing.expectEqual(pressed(&.{ 0, 4, 8 }), p.input()[0]);
    try testing.expectEqual(pressed(&.{2}), p.input()[1]);
    _ = p.drop(b);
    try testing.expectEqual(pressed(&.{ 0, 4 }), p.input()[0]);
    try testing.expectEqual(pressed(&.{}), p.input()[1]);
    try p.hold(a, 0, pressed(&.{}));
    try testing.expectEqual(pressed(&.{}), p.input()[0]);
}

test "a mode switch releases every client's buttons, and TUI mode takes none" {
    var p = try withClients(.{}, &.{ a, b });
    try p.hold(a, 0, pressed(&.{1}));
    try p.hold(b, 0, pressed(&.{2}));
    try testing.expect(try p.setMode(a, .tui));
    try testing.expectEqual(pressed(&.{}), p.input()[0]);
    try testing.expectError(error.NotInGameMode, p.hold(b, 0, pressed(&.{2})));
    try testing.expect(try p.setMode(b, .game));
    try testing.expectEqual(pressed(&.{}), p.input()[0]);
}

test "TUI mode pauses, and game mode resumes only what it paused" {
    var p = try withClients(.{}, &.{ a, b });
    try testing.expect(!p.paused());
    try testing.expect(try p.setMode(a, .tui));
    try testing.expect(p.paused());
    try testing.expect(!try p.setMode(b, .tui));
    try testing.expect(try p.setMode(b, .game));
    try testing.expect(!p.paused());

    p.pause();
    _ = try p.setMode(a, .tui);
    _ = try p.setMode(a, .game);
    try testing.expect(p.paused());
    try p.unpause();
    try testing.expect(!p.paused());
}

test "a pause can be kept for, or let go on, the return to game mode" {
    var p = try withClients(.{}, &.{a});
    try testing.expectError(error.NotPausedByMode, p.setStaysPaused(true));
    _ = try p.setMode(a, .tui);
    try p.setStaysPaused(true);
    _ = try p.setMode(a, .game);
    try testing.expect(p.paused());
    try testing.expectError(error.NotPausedByMode, p.setStaysPaused(false));
    _ = try p.setMode(a, .tui);
    try p.setStaysPaused(false);
    try testing.expect(p.paused());
    _ = try p.setMode(a, .game);
    try testing.expect(!p.paused());
}

test "a pause or resume from outside acts at once in either mode" {
    var p = try withClients(.{}, &.{a});
    _ = try p.setMode(a, .tui);
    try p.unpause();
    try testing.expect(!p.paused() and p.mode == .tui);
    try testing.expect(!try p.setMode(a, .tui));
    try testing.expect(!p.paused());
    try testing.expectError(error.NotPausedByMode, p.setStaysPaused(true));
    _ = try p.setMode(a, .game);
    try testing.expect(!p.paused());
    _ = try p.setMode(a, .tui);
    p.pause();
    _ = try p.setMode(a, .game);
    try testing.expect(p.paused());
}

test "a session started paused stays paused through the modes" {
    var p = try withClients(.{ .paused = true }, &.{a});
    try testing.expect(p.paused() and p.mode == .game);
    _ = try p.setMode(a, .tui);
    _ = try p.setMode(a, .game);
    try testing.expect(p.paused());
}

test "an open panel pauses until the last one closes, and resumes only a running game" {
    var p = try withClients(.{}, &.{ a, b });
    try p.setPanel(a, true);
    try p.setPanel(b, true);
    try testing.expect(p.paused() and p.covered());
    try testing.expectError(error.Covered, p.unpause());
    try p.setPanel(a, false);
    try testing.expect(p.paused());
    try testing.expect(p.panelElsewhere(a) and !p.panelElsewhere(b));
    try p.setPanel(b, false);
    try testing.expect(!p.paused() and !p.covered());

    p.pause();
    try p.setPanel(a, true);
    try p.setPanel(a, false);
    try testing.expect(p.paused());
}

test "a pause from outside, or TUI mode, outlasts a panel" {
    var p = try withClients(.{}, &.{ a, b });
    try p.setPanel(a, true);
    p.pause();
    try p.setPanel(a, false);
    try testing.expect(p.paused());
    try p.unpause();

    try p.setPanel(a, true);
    _ = try p.setMode(b, .tui);
    try p.setPanel(a, false);
    try testing.expect(p.paused());
    try p.setPanel(a, true);
    _ = try p.setMode(b, .game);
    try testing.expect(p.paused());
    try p.setPanel(a, false);
    try testing.expect(!p.paused());
}

test "a panel releases its own client's buttons only" {
    var p = try withClients(.{}, &.{ a, b });
    try p.hold(a, 0, pressed(&.{1}));
    try p.hold(b, 0, pressed(&.{2}));
    try p.setPanel(a, true);
    try testing.expectEqual(pressed(&.{2}), p.input()[0]);
}

test "a dropped client's panel closes with it" {
    var p = try withClients(.{}, &.{ a, b });
    try p.setPanel(a, true);
    try testing.expectEqual(Left.others_stay, p.drop(a));
    try testing.expect(!p.paused() and !p.covered());

    try p.setPanel(b, true);
    try testing.expectEqual(Left.last_detached, p.drop(b));
    try testing.expect(!p.paused());
}

test "a client dropped in TUI mode leaves the others able to play on" {
    var p = try withClients(.{}, &.{ a, b });
    _ = try p.setMode(a, .tui);
    _ = p.drop(a);
    try testing.expect(p.paused() and p.mode == .tui);
    try testing.expect(try p.setMode(b, .game));
    try testing.expect(!p.paused());
    try p.hold(b, 0, pressed(&.{3}));
    try testing.expectEqual(pressed(&.{3}), p.input()[0]);
}

test "mode and pause are remembered while nobody is attached" {
    var p = try withClients(.{}, &.{a});
    _ = try p.setMode(a, .tui);
    try p.setStaysPaused(true);
    try testing.expectEqual(Left.last_detached, p.leave(a, false));
    try testing.expect(p.paused() and p.mode == .tui);
    try p.join(b, true);
    try testing.expect(p.paused() and p.mode == .tui);
    _ = try p.setMode(b, .game);
    try testing.expect(p.paused());

    p = try withClients(.{}, &.{a});
    _ = p.leave(a, false);
    try p.join(b, true);
    try testing.expect(!p.paused() and p.mode == .game);
}

test "a client that can't play changes neither the mode nor the pause by joining" {
    var p = try withClients(.{}, &.{a});
    try p.hold(a, 0, pressed(&.{1}));
    try p.join(b, false);
    try testing.expect(!p.paused() and p.mode == .game and p.count() == 2);
    try testing.expectEqual(pressed(&.{1}), p.input()[0]);
    try testing.expectError(error.CantPlay, p.setMode(b, .tui));
    try testing.expectError(error.CantPlay, p.hold(b, 0, pressed(&.{2})));
    try p.setPanel(b, true);
    try testing.expect(p.paused());
    try p.setPanel(b, false);
    p.pause();
    try testing.expect(p.paused());
}

test "joining again changes whether a client can play, and nothing else" {
    var p = try withClients(.{}, &.{ a, b });
    try p.listen(a, true);
    try p.listen(b, true);
    try p.hold(a, 0, pressed(&.{1}));
    try p.join(a, false);
    try testing.expectEqual(pressed(&.{}), p.input()[0]);
    try testing.expectError(error.CantPlay, p.setMode(a, .tui));
    try p.join(a, true);
    try testing.expectEqual(b, p.soundOwner().?);
    try testing.expect(try p.setMode(a, .tui));
}

test "sound goes to the client that joined last with sound on, and back when it leaves" {
    var p = try withClients(.{}, &.{ a, b, d });
    try testing.expectEqual(null, p.soundOwner());
    try p.listen(b, true);
    try p.listen(a, true);
    try testing.expectEqual(b, p.soundOwner().?);
    try p.listen(d, true);
    try testing.expectEqual(d, p.soundOwner().?);
    _ = p.drop(d);
    try testing.expectEqual(b, p.soundOwner().?);
    try p.listen(b, false);
    try testing.expectEqual(a, p.soundOwner().?);
    _ = p.leave(a, false);
    try testing.expectEqual(null, p.soundOwner());
}

test "a watch-only session takes no input or mode, and panels don't pause it" {
    var p = try withClients(.{ .playable = false }, &.{a});
    try testing.expectError(error.WatchOnly, p.setMode(a, .tui));
    try testing.expectError(error.WatchOnly, p.hold(a, 0, pressed(&.{0})));
    try p.setPanel(a, true);
    try testing.expect(!p.paused() and !p.covered());
    p.pause();
    try testing.expect(p.paused());
    try p.unpause();
    try testing.expect(!p.paused());
}

test "a connection that never joined can't act as a client" {
    var p: Players = .init(.{});
    try testing.expectError(error.NotJoined, p.setMode(a, .tui));
    try testing.expectError(error.NotJoined, p.hold(a, 0, pressed(&.{0})));
    try testing.expectError(error.NotJoined, p.setPanel(a, true));
    try testing.expectError(error.NotJoined, p.listen(a, true));
}
