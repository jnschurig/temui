const std = @import("std");
const term_text = @import("../term/text.zig");
const time = @import("../time.zig");
const keys = @import("../term/keys.zig");
const host = @import("../libretro/host.zig");
const map = @import("../controls/map.zig");
const Engine = @import("Engine.zig");
const FixedHold = @import("FixedHold.zig");
const leader = @import("../ui/leader.zig");
const keyname = @import("../config/keyname.zig");
const common = @import("../ui/common.zig");
const effects = @import("../ui/effects.zig");
const Sync = @import("../control/Sync.zig");

const log = std.log.scoped(.input);

const Modes = @This();

pub const Path = enum {
    kitty,
    console,
    legacy,
    disabled,

    pub fn hasReleases(p: Path) bool {
        return p == .kitty or p == .console;
    }
};

pub const Config = struct {
    path: Path,
    keys: keyname.Reserved = .{},
    mapping: *const map.Mapping = &default_mapping,
    game_name: []const u8 = "",
    browser: bool = false,
    paused: bool = false,
    quit_resumes: bool = false,
    of_session: bool = false,
};

const default_mapping = map.System.retropad.defaults();

const Mode = common.Mode;
const Modal = enum { none, reset_prompt, end_prompt, input_lost };
const Transient = struct {
    kind: enum { ctrl_c, game_disabled },
    until: i96,
};

pub const notice_ns: i96 = 3 * std.time.ns_per_s;
pub const status_notice_ns: i96 = 8 * std.time.ns_per_s;

pub const Effect = union(enum) {
    engine: Engine.Command,
    layers_changed,
    toggle_stats,
    quit,
    force_present,
    recheck_keyboard,
    open_browser,
    close_game,
    set_mode: SetMode,
    can_play: bool,
    end_session,
    end_for_all,
    detach,
    open_controls,
    audio: AudioCmd,
    state: StateCmd,
    sync: Sync.Op,
};

pub const SetMode = struct { mode: Mode, stay_paused: ?bool = null };

pub const AudioCmd = enum { toggle_mute, volume_up, volume_down };

const StateDir = common.StateDir;

pub const StateCmd = union(enum) {
    save_slot: u8,
    load_slot: u8,
    quick_save,
    quick_load,
    read_slots,
    open_explorer: StateDir,
};

pub const Effects = effects.Effects(Effect, map.max_controllers + 16);

pub const Action = enum { toggle_pause, step, faster, slower, reset_speed, toggle_stats, framerate_menu, sync_menu, audio_menu, controls, save_menu, load_menu, game, browser, reset, quit_menu, quit, close_game, end_session, detach, mute, volume_up, volume_down, slot, named_states };

const Menu = enum { leader, framerate, sync, audio, save, load, quit };

pub const MenuItem = struct {
    key: u8,
    label: []const u8,
    action: Action,
    direct: bool = true,
};

pub const all_items = [_]MenuItem{
    .{ .key = 'p', .label = "pause / resume", .action = .toggle_pause },
    .{ .key = '.', .label = "step one frame", .action = .step },
    .{ .key = 'f', .label = "framerate", .action = .framerate_menu, .direct = false },
    .{ .key = 'o', .label = "detailed stats", .action = .toggle_stats },
    .{ .key = 'a', .label = "audio", .action = .audio_menu, .direct = false },
    .{ .key = 'c', .label = "controls", .action = .controls, .direct = false },
    .{ .key = 's', .label = "save state", .action = .save_menu, .direct = false },
    .{ .key = 'l', .label = "load state", .action = .load_menu, .direct = false },
    .{ .key = 'i', .label = "back to game", .action = .game },
    .{ .key = 'e', .label = "ROM browser", .action = .browser },
    .{ .key = 'r', .label = "reset", .action = .reset, .direct = false },
    .{ .key = 'q', .label = "quit / close", .action = .quit_menu, .direct = false },
};

fn menuFor(comptime browser: bool, comptime no_game_item: bool) []const MenuItem {
    comptime {
        var out: [all_items.len]MenuItem = undefined;
        var n: usize = 0;
        for (all_items) |item| {
            if (item.action == .browser and !browser) continue;
            if (item.action == .game and no_game_item) continue;
            out[n] = item;
            n += 1;
        }
        const final = out[0..n].*;
        return &final;
    }
}

pub const menu_items = menuFor(false, false)[0..].*;
pub const menu_items_disabled = menuFor(false, true)[0..].*;
const menu_items_browser = menuFor(true, false)[0..].*;
const menu_items_browser_disabled = menuFor(true, true)[0..].*;
const menu_items_watching = blk: {
    var out: [all_items.len]MenuItem = undefined;
    var n: usize = 0;
    for (all_items) |item| switch (item.action) {
        .toggle_pause, .step, .framerate_menu, .toggle_stats, .audio_menu, .quit_menu => {
            out[n] = item;
            n += 1;
        },
        else => {},
    };
    break :blk out[0..n].*;
};
pub const sync_items = [_]MenuItem{
    .{ .key = '+', .label = "faster", .action = .faster, .direct = false },
    .{ .key = '-', .label = "slower", .action = .slower, .direct = false },
    .{ .key = '0', .label = "normal speed", .action = .reset_speed, .direct = false },
    .{ .key = 'p', .label = "pause / resume", .action = .toggle_pause, .direct = false },
    .{ .key = '.', .label = "step one frame", .action = .step, .direct = false },
};
pub const framerate_items = sync_items ++ [_]MenuItem{
    .{ .key = 's', .label = "sync all", .action = .sync_menu, .direct = false },
};
pub const audio_items = [_]MenuItem{
    .{ .key = 'm', .label = "mute / unmute", .action = .mute, .direct = false },
    .{ .key = 'k', .label = "volume up (or ↑)", .action = .volume_up, .direct = false },
    .{ .key = 'j', .label = "volume down (or ↓)", .action = .volume_down, .direct = false },
};
pub const state_items = blk: {
    var out: [10]MenuItem = undefined;
    for (out[0..9], 1..) |*item, n| item.* = .{
        .key = '0' + n,
        .label = std.fmt.comptimePrint("slot {d}", .{n}),
        .action = .slot,
        .direct = false,
    };
    out[9] = .{ .key = 'e', .label = "named states…", .action = .named_states, .direct = false };
    break :blk out;
};
pub const quit_items = [_]MenuItem{
    .{ .key = 'q', .label = "quit temui", .action = .quit, .direct = false },
};
pub const quit_items_browser = quit_items ++ [_]MenuItem{
    .{ .key = 'r', .label = "close ROM", .action = .close_game, .direct = false },
};
pub const session_items = quit_items ++ [_]MenuItem{
    .{ .key = 'x', .label = "end the session", .action = .end_session, .direct = false },
    .{ .key = 'd', .label = "detach: it keeps running", .action = .detach, .direct = false },
};
pub const max_menu_items = @max(all_items.len, framerate_items.len, audio_items.len, state_items.len, quit_items_browser.len, session_items.len);

const game_disabled_text = [_][]const u8{
    "Game input needs the kitty keyboard protocol",
    "(Ghostty, kitty, WezTerm, Rex, foot) or Windows.",
    "If yours has it, try --keyboard kitty.",
};
const input_lost_text = [_][]const u8{
    "The terminal stopped reporting key releases,",
    "so game input is off.",
    "Press any key.",
};

pub const Box = struct {
    lines: []const []const u8,
    modal: bool,
};

const Flag = common.Flag;

pub const View = struct {
    mode: Mode,
    flag: Flag = .none,
    menu: ?[]const MenuItem,
    menu_title: ?[]const u8 = null,
    audio_menu: bool = false,
    state_menu: ?StateDir = null,
    box: ?Box,
    leader: leader.Key = .space,
    notice: ?[]const u8 = null,
    held_pause: bool = false,
    watching: bool = false,
};

const max_held = 16;

config: Config,
path: Path,
mode: Mode = .game,
held_pause: bool = false,
menu_open: ?Menu = null,
modal: Modal = .none,
transient: ?Transient = null,
notice: ?struct { text: []const u8, until: ?i96 } = null,
held: [max_held]keys.Key = undefined,
held_len: usize = 0,
hold: FixedHold = .{},
sent: [map.max_controllers]host.Buttons = @splat(@splat(false)),
rechecking: bool = false,
watching: bool = false,
prompt_buf: [160]u8 = undefined,
prompt_lines: [2][]const u8 = undefined,

pub fn init(config: Config) Modes {
    var m: Modes = .{ .config = config, .path = config.path, .held_pause = config.paused };
    if (config.path == .disabled) {
        m.mode = .tui;
        log.warn("game input disabled: the terminal doesn't report key releases (no kitty keyboard protocol detected); if it has the protocol, try --keyboard kitty", .{});
    }
    return m;
}

pub fn prepareLaunch(m: *Modes, game_name: []const u8, mapping: *const map.Mapping, quit_resumes: bool) void {
    m.config.game_name = game_name;
    m.config.mapping = mapping;
    m.config.quit_resumes = quit_resumes;
    m.mode = if (m.path == .disabled) .tui else .game;
    m.held_pause = false;
    m.menu_open = null;
    m.modal = .none;
    m.transient = null;
    m.notice = null;
    m.releaseAll();
    m.sent = @splat(@splat(false));
    log.info("new game: {t} mode", .{m.mode});
}

pub fn watch(m: *Modes) void {
    m.watching = true;
    m.mode = .tui;
    m.releaseAll();
    m.sent = @splat(@splat(false));
}

pub fn follow(m: *Modes, mode: Mode, held_pause: bool) void {
    m.held_pause = held_pause;
    if (m.watching or m.path == .disabled or m.mode == mode) return;
    log.info("mode: {t}, as the session is", .{mode});
    m.mode = mode;
    m.releaseAll();
    m.sent = @splat(@splat(false));
}

pub fn switchToDisabled(m: *Modes, paused: bool, out: *Effects) void {
    if (!m.path.hasReleases()) return;
    log.warn("the terminal stopped reporting key releases: game input disabled{s}", .{if (m.config.of_session) "" else ", game paused"});
    m.path = .disabled;
    m.mode = .tui;
    if (m.config.of_session) {
        m.sent = @splat(@splat(false));
        out.push(.{ .can_play = false });
        if (m.watching) return m.releaseAll();
    } else {
        m.held_pause = true;
        if (!paused) out.push(.{ .engine = .pause });
    }
    const ctrl_c = if (m.transient) |t| t.kind == .ctrl_c else false;
    if (ctrl_c) {
        m.releaseAll();
        out.push(.layers_changed);
    } else m.openModal(.input_lost, out);
    m.syncButtons(out);
}

pub fn handle(m: *Modes, input: keys.Input, now: i96, paused: bool, out: *Effects) void {
    m.tick(now, out);
    switch (input) {
        .focus => |gained| if (!gained) {
            log.debug("focus lost: releasing every button", .{});
            m.releaseAll();
        },
        .key => |e| {
            log.debug("key: {f}", .{e});
            m.handleKey(e, now, paused, out);
        },
    }
    m.syncButtons(out);
}

pub fn showNotice(m: *Modes, text: []const u8, now: i96) void {
    m.notice = .{ .text = text, .until = now + status_notice_ns };
}

pub fn holdNotice(m: *Modes, text: ?[]const u8) void {
    m.notice = if (text) |t| .{ .text = t, .until = null } else null;
}

pub fn askEndForAll(m: *Modes, others: u32, out: *Effects) void {
    var w: std.Io.Writer = .fixed(&m.prompt_buf);
    w.print("{d} other client{s} this session. End it for everyone?", .{ others, if (others == 1) " shows" else "s show" }) catch unreachable;
    m.prompt_lines = .{ w.buffered(), common.confirm_hint };
    m.openModal(.end_prompt, out);
}

pub fn pausedOutside(m: *Modes, paused: bool, out: *Effects) void {
    m.held_pause = paused;
    log.info("{s} from outside", .{if (paused) "paused" else "resumed"});
    out.push(.layers_changed);
}

pub fn tick(m: *Modes, now: i96, out: *Effects) void {
    if (m.transient) |t| if (now >= t.until) {
        m.transient = null;
        out.push(.layers_changed);
    };
    if (m.notice) |n| if (n.until) |until| if (now >= until) {
        m.notice = null;
        out.push(.layers_changed);
    };
    if (m.path == .legacy and m.mode == .game) {
        var buf: [FixedHold.capacity]keys.Key = undefined;
        _ = m.hold.expire(now, &buf);
    }
    m.syncButtons(out);
}

pub fn nextDeadline(m: *const Modes) ?i96 {
    const hold = if (m.path == .legacy and m.mode == .game) m.hold.nextDeadline() else null;
    const transient = if (m.transient) |t| t.until else null;
    const notice = if (m.notice) |n| n.until else null;
    return time.earliest(time.earliest(hold, transient), notice);
}

pub fn view(m: *const Modes) View {
    const box: ?Box = switch (m.modal) {
        .reset_prompt, .end_prompt => .{ .lines = &m.prompt_lines, .modal = true },
        .input_lost => .{ .lines = &input_lost_text, .modal = true },
        .none => if (m.transient) |t| .{
            .lines = switch (t.kind) {
                .ctrl_c => &common.ctrl_c_text,
                .game_disabled => &game_disabled_text,
            },
            .modal = false,
        } else null,
    };
    return .{
        .mode = m.mode,
        .flag = if (m.watching) .none else switch (m.path) {
            .kitty, .console => .none,
            .legacy => .legacy,
            .disabled => .game_disabled,
        },
        .menu = if (m.menu_open) |k| switch (k) {
            .leader => m.menu(),
            .framerate => &framerate_items,
            .sync => &sync_items,
            .audio => &audio_items,
            .save, .load => &state_items,
            .quit => m.quitItems(),
        } else null,
        .menu_title = if (m.menu_open) |k| switch (k) {
            .framerate => "framerate",
            .sync => "sync every instance",
            else => null,
        } else null,
        .audio_menu = m.menu_open == .audio,
        .state_menu = if (m.menu_open) |k| switch (k) {
            .save => .save,
            .load => .load,
            else => null,
        } else null,
        .box = box,
        .leader = m.config.keys.leader,
        .notice = if (m.notice) |n| n.text else null,
        .held_pause = m.held_pause and !m.watching,
        .watching = m.watching,
    };
}

pub fn buttons(m: *const Modes, port: u8) host.Buttons {
    return m.sent[port];
}

fn quitItems(m: *const Modes) []const MenuItem {
    if (m.config.of_session) return &session_items;
    return if (m.config.browser) &quit_items_browser else &quit_items;
}

fn menu(m: *const Modes) []const MenuItem {
    if (m.watching) return &menu_items_watching;
    const no_game_item = m.path == .disabled or m.mode == .game;
    if (m.config.browser) return if (no_game_item) &menu_items_browser_disabled else &menu_items_browser;
    return if (no_game_item) &menu_items_disabled else &menu_items;
}

fn directItems(m: *const Modes) []const MenuItem {
    if (m.watching) return &menu_items_watching;
    return if (m.config.browser) &menu_items_browser else &menu_items;
}

fn handleKey(m: *Modes, e: keys.Event, now: i96, paused: bool, out: *Effects) void {
    if (e.isModifierKey() and !m.gameModifier(e)) return;

    if (e.isCtrlC()) {
        if (e.kind == .press) m.ctrlC(now, out);
        return;
    }

    if (m.modal != .none) {
        if (e.kind == .press) m.dismissModal(e, paused, out);
        return;
    }

    if (m.menu_open) |k| {
        if (e.kind == .press and m.isLeader(e)) return m.backOut(out);
        const steps = e.kind == .repeat and isStepKey(e) and (k == .framerate or k == .sync);
        if (e.kind == .press or steps) switch (k) {
            .leader => m.listKey(m.menu(), e, paused, out),
            .framerate => m.framerateKey(e, paused, out),
            .sync => m.syncKey(e, out),
            .audio => m.audioKey(e, paused, out),
            .save => m.stateKey(.save, e, out),
            .load => m.stateKey(.load, e, out),
            .quit => m.listKey(m.quitItems(), e, paused, out),
        };
        return;
    }

    switch (m.mode) {
        .game => m.gameKey(e, now, paused, out),
        .tui => switch (e.kind) {
            .press => m.tuiKey(e, paused, out),
            .repeat => if (isStepKey(e)) m.run(.step, paused, out),
            .release => {},
        },
    }
}

fn gameModifier(m: *const Modes, e: keys.Event) bool {
    if (m.mode != .game or m.modal != .none or m.menu_open != null) return false;
    return m.config.mapping.lookup(e) != null or (e.kind == .release and m.heldIndex(e.key) != null);
}

fn ctrlC(m: *Modes, now: i96, out: *Effects) void {
    if (m.transient) |t| if (t.kind == .ctrl_c and now < t.until) {
        log.info("quit confirmed (second Ctrl-C)", .{});
        out.push(.quit);
        return;
    };
    if (m.modal == .input_lost or m.modal == .end_prompt) m.closeModal(out);
    m.menu_open = null;
    m.transient = .{ .kind = .ctrl_c, .until = now + common.ctrl_c_window_ns };
    log.info("Ctrl-C: press it again to quit", .{});
    out.push(.layers_changed);
}

fn dismissModal(m: *Modes, e: keys.Event, paused: bool, out: *Effects) void {
    const enter = e.key == .named and e.key.named == .enter and !e.mods.chord();
    switch (m.modal) {
        .none => unreachable,
        .reset_prompt => {
            m.closeModal(out);
            if (!enter) return log.info("reset cancelled", .{});
            log.info("reset confirmed", .{});
            out.push(.{ .engine = .reset });
            if (paused) {
                out.push(.{ .engine = .step });
                out.push(.force_present);
            }
        },
        .end_prompt => {
            m.closeModal(out);
            if (!enter) return log.info("the session goes on", .{});
            log.info("end the session for everyone", .{});
            out.push(.end_for_all);
        },
        .input_lost => m.closeModal(out),
    }
}

fn gameKey(m: *Modes, e_in: keys.Event, now: i96, paused: bool, out: *Effects) void {
    var e = e_in;
    if (m.path == .legacy and e.mods.alt and !e.mods.ctrl and !e.mods.super) e.mods.alt = false;
    if (m.isLeader(e)) {
        if (e.kind == .press) m.openMenu(out);
        return;
    }
    if (m.isModeKey(e)) {
        if (e.kind == .press) m.setMode(.tui, paused, out);
        return;
    }
    if (m.quickKey(e)) |cmd| {
        if (e.kind == .press) quick(cmd, out);
        return;
    }
    if (speedKey(e)) |a| {
        if (e.kind == .press) m.run(a, paused, out);
        return;
    }
    if (paused and e.kind != .release and isStepKey(e)) return m.run(.step, paused, out);
    switch (m.path) {
        .kitty, .console => {
            if (e.kind != .release and m.config.mapping.lookup(e) == null) return;
            switch (e.kind) {
                .press => if (m.heldIndex(e.key) == null and m.held_len < max_held) {
                    m.held[m.held_len] = normalized(e.key);
                    m.held_len += 1;
                },
                .repeat => {},
                .release => if (m.heldIndex(e.key)) |i| {
                    m.held[i] = m.held[m.held_len - 1];
                    m.held_len -= 1;
                },
            }
        },
        .legacy => {
            if (m.config.mapping.lookup(e) == null) return;
            m.hold.press(normalized(e.key), now);
        },
        .disabled => unreachable,
    }
}

fn isStepKey(e: keys.Event) bool {
    return !e.mods.chord() and e.produced() == '.';
}

pub fn speedKey(e: keys.Event) ?Action {
    if (e.mods.chord()) return null;
    const c = e.produced() orelse return null;
    return switch (c) {
        '+', '=' => .faster,
        '-' => .slower,
        '0' => .reset_speed,
        else => null,
    };
}

fn tuiKey(m: *Modes, e: keys.Event, paused: bool, out: *Effects) void {
    if (m.isLeader(e)) return m.openMenu(out);
    if (m.isModeKey(e)) return m.enterGame(paused, out);
    if (m.quickKey(e)) |cmd| return quick(cmd, out);
    if (speedKey(e)) |a| return m.run(a, paused, out);
    if (e.mods.chord()) return;
    switch (e.key) {
        .named => |n| switch (n) {
            .enter => m.enterGame(paused, out),
            else => {},
        },
        .char => {
            const c = keys.lower(e.produced().?);
            const item = itemFor(m.directItems(), c) orelse return;
            if (item.direct) m.run(item.action, paused, out);
        },
    }
}

fn menuChar(m: *Modes, e: keys.Event, out: *Effects) ?u21 {
    if (e.mods.chord()) return null;
    switch (e.key) {
        .named => |n| {
            if (n == .escape) m.backOut(out);
            return null;
        },
        .char => return keys.lower(e.produced().?),
    }
}

fn listKey(m: *Modes, items: []const MenuItem, e: keys.Event, paused: bool, out: *Effects) void {
    const c = m.menuChar(e, out) orelse return;
    const item = itemFor(items, c) orelse return;
    m.closeMenu(out);
    m.run(item.action, paused, out);
}

fn framerateKey(m: *Modes, e: keys.Event, paused: bool, out: *Effects) void {
    const c = m.menuChar(e, out) orelse return;
    const item = itemFor(&framerate_items, c) orelse return;
    m.run(item.action, paused, out);
}

fn syncKey(m: *Modes, e: keys.Event, out: *Effects) void {
    const c = m.menuChar(e, out) orelse return;
    const item = itemFor(&sync_items, c) orelse return;
    const op: Sync.Op = switch (item.action) {
        .faster => .faster,
        .slower => .slower,
        .reset_speed => .normal_speed,
        .toggle_pause => .toggle_pause,
        .step => .step,
        else => unreachable,
    };
    log.info("sync: {t}", .{op});
    out.push(.{ .sync = op });
}

fn audioKey(m: *Modes, e: keys.Event, paused: bool, out: *Effects) void {
    if (!e.mods.chord() and e.key == .named) switch (e.key.named) {
        .up => return m.run(.volume_up, paused, out),
        .down => return m.run(.volume_down, paused, out),
        else => {},
    };
    const c = m.menuChar(e, out) orelse return;
    const item = itemFor(&audio_items, c) orelse return;
    m.run(item.action, paused, out);
}

fn stateKey(m: *Modes, dir: StateDir, e: keys.Event, out: *Effects) void {
    const c = m.menuChar(e, out) orelse return;
    const item = itemFor(&state_items, c) orelse return;
    m.closeMenu(out);
    const n: u8 = @intCast(c - '0');
    out.push(.{ .state = switch (item.action) {
        .slot => if (dir == .save) .{ .save_slot = n } else .{ .load_slot = n },
        .named_states => .{ .open_explorer = dir },
        else => unreachable,
    } });
    log.info("state menu: {t} {u}", .{ dir, c });
}

fn quickKey(m: *const Modes, e: keys.Event) ?StateCmd {
    if (leader.matches(m.config.keys.quick_save, e)) return .quick_save;
    if (leader.matches(m.config.keys.quick_load, e)) return .quick_load;
    return null;
}

fn quick(cmd: StateCmd, out: *Effects) void {
    log.info("{t}", .{cmd});
    out.push(.{ .state = cmd });
    out.push(.layers_changed);
}

fn run(m: *Modes, a: Action, paused: bool, out: *Effects) void {
    log.debug("action: {t}", .{a});
    switch (a) {
        .toggle_pause => if (m.mode == .tui and m.path != .disabled and !m.watching and paused) {
            m.held_pause = !m.held_pause;
            if (m.config.of_session) out.push(.{ .set_mode = .{ .mode = .tui, .stay_paused = m.held_pause } });
            log.info("pause {s} game mode", .{if (m.held_pause) "held into" else "released for"});
        } else {
            m.held_pause = !paused;
            out.push(.{ .engine = if (paused) .@"resume" else .pause });
        },
        .step => if (paused) {
            out.push(.{ .engine = .step });
            out.push(.force_present);
        },
        .faster => out.push(.{ .engine = .faster }),
        .slower => out.push(.{ .engine = .slower }),
        .reset_speed => out.push(.{ .engine = .reset_speed }),
        .toggle_stats => out.push(.toggle_stats),
        .framerate_menu, .sync_menu => {
            m.menu_open = if (a == .sync_menu) .sync else .framerate;
            log.info("{t} opened", .{a});
        },
        .audio_menu => {
            m.menu_open = .audio;
            log.info("audio menu opened", .{});
        },
        .save_menu, .load_menu => {
            m.menu_open = if (a == .save_menu) .save else .load;
            log.info("{t} opened", .{a});
            out.push(.{ .state = .read_slots });
        },
        .slot, .named_states => unreachable,
        .mute => out.push(.{ .audio = .toggle_mute }),
        .volume_up => out.push(.{ .audio = .volume_up }),
        .volume_down => out.push(.{ .audio = .volume_down }),
        .controls => out.push(.open_controls),
        .game => m.enterGame(paused, out),
        .browser => out.push(.open_browser),
        .reset => m.openResetPrompt(out),
        .quit_menu => {
            m.menu_open = .quit;
            log.info("quit menu opened", .{});
        },
        .quit => {
            if (m.config.of_session) log.info("quit", .{}) else log.info("quit ({s})", .{if (m.config.quit_resumes) "the game resumes next time" else "no resume state"});
            out.push(.quit);
        },
        .end_session => {
            log.info("end the session", .{});
            out.push(.end_session);
        },
        .detach => {
            log.info("detach", .{});
            out.push(.detach);
        },
        .close_game => {
            log.info("close the game{s}", .{if (m.config.quit_resumes) " (it resumes next time)" else ""});
            out.push(.close_game);
        },
    }
    switch (a) {
        .game, .browser, .controls, .reset, .quit, .close_game, .end_session, .detach => {},
        else => out.push(.layers_changed),
    }
}

fn itemFor(items: []const MenuItem, c: u21) ?MenuItem {
    for (items) |item| if (itemMatches(item, c)) return item;
    return null;
}

pub fn itemMatches(item: MenuItem, c: u21) bool {
    return item.key == if (c == '=') '+' else c;
}

pub fn labelOf(a: Action) []const u8 {
    for (all_items ++ framerate_items) |item| if (item.action == a) return item.label;
    unreachable;
}

fn isLeader(m: *const Modes, e: keys.Event) bool {
    return leader.matches(m.config.keys.leader, e);
}

fn isModeKey(m: *const Modes, e: keys.Event) bool {
    if (leader.matches(m.config.keys.mode_key, e)) return true;
    return m.path.hasReleases() and e.key == .named and e.key.named == .escape and !e.mods.chord();
}

fn enterGame(m: *Modes, paused: bool, out: *Effects) void {
    if (m.watching) return;
    if (m.path != .disabled) return m.setMode(.game, paused, out);
    if (m.rechecking) return;
    log.info("game mode asked for: asking the terminal for the kitty keyboard protocol again", .{});
    m.rechecking = true;
    out.push(.recheck_keyboard);
}

pub fn recheckDone(m: *Modes, active: bool, paused: bool, now: i96, out: *Effects) void {
    if (!m.rechecking) return;
    m.rechecking = false;
    if (!active) return m.refuseGame(now, out);
    log.info("the kitty keyboard protocol is active: game input enabled", .{});
    m.path = .kitty;
    if (m.config.of_session) out.push(.{ .can_play = true });
    out.push(.layers_changed);
    if (m.modal == .none) m.setMode(.game, paused, out);
}

fn refuseGame(m: *Modes, now: i96, out: *Effects) void {
    if (m.transient) |t| if (t.kind == .ctrl_c) return;
    log.debug("game mode refused: game input disabled", .{});
    m.transient = .{ .kind = .game_disabled, .until = now + notice_ns };
    out.push(.layers_changed);
}

fn setMode(m: *Modes, mode: Mode, paused: bool, out: *Effects) void {
    if (m.mode == mode) return;
    m.releaseAll();
    m.mode = mode;
    m.menu_open = null;
    log.info("mode: {t}", .{mode});
    if (m.config.of_session) {
        m.sent = @splat(@splat(false));
        out.push(.{ .set_mode = .{ .mode = mode } });
    } else switch (mode) {
        .tui => if (!paused) out.push(.{ .engine = .pause }),
        .game => if (paused and !m.held_pause) out.push(.{ .engine = .@"resume" }),
    }
    out.push(.layers_changed);
}

fn openResetPrompt(m: *Modes, out: *Effects) void {
    const name = if (m.config.game_name.len > 0) m.config.game_name else "the game";
    const suffix = "? Unsaved progress is lost.";
    const room = m.prompt_buf.len - "Reset ".len - suffix.len;
    var w: std.Io.Writer = .fixed(&m.prompt_buf);
    w.print("Reset {s}{s}", .{ term_text.utf8Cut(name, room), suffix }) catch unreachable;
    m.prompt_lines = .{ w.buffered(), common.confirm_hint };
    m.openModal(.reset_prompt, out);
}

fn openMenu(m: *Modes, out: *Effects) void {
    m.menu_open = .leader;
    m.releaseAll();
    log.info("menu opened ({t} mode)", .{m.mode});
    out.push(.layers_changed);
}

fn closeMenu(m: *Modes, out: *Effects) void {
    m.menu_open = null;
    out.push(.layers_changed);
}

fn backOut(m: *Modes, out: *Effects) void {
    if (m.menu_open != .sync) return m.closeMenu(out);
    m.menu_open = .framerate;
    out.push(.layers_changed);
}

fn openModal(m: *Modes, modal: Modal, out: *Effects) void {
    m.modal = modal;
    m.menu_open = null;
    m.transient = null;
    m.releaseAll();
    log.info("box: {t}", .{modal});
    out.push(.layers_changed);
}

fn closeModal(m: *Modes, out: *Effects) void {
    m.modal = .none;
    out.push(.layers_changed);
}

fn releaseAll(m: *Modes) void {
    m.held_len = 0;
    m.hold.releaseAll();
}

fn heldIndex(m: *const Modes, k: keys.Key) ?usize {
    const n = normalized(k);
    for (m.held[0..m.held_len], 0..) |h, i| if (h.eql(n)) return i;
    return null;
}

fn syncButtons(m: *Modes, out: *Effects) void {
    comptime std.debug.assert(map.max_controllers <= host.max_ports);
    var b: [map.max_controllers]host.Buttons = @splat(@splat(false));
    if (m.mode == .game and m.modal == .none and m.menu_open == null) {
        switch (m.path) {
            .kitty, .console => for (m.held[0..m.held_len]) |k| m.pressInto(&b, k),
            .legacy => for (m.hold.heldKeys()) |h| m.pressInto(&b, h.key),
            .disabled => {},
        }
    }
    for (&b, &m.sent, 0..) |*now, *was, port| {
        if (std.mem.eql(bool, now, was)) continue;
        was.* = now.*;
        out.push(.{ .engine = .{ .set_input = .{ .port = @intCast(port), .buttons = now.* } } });
    }
}

fn pressInto(m: *const Modes, b: *[map.max_controllers]host.Buttons, k: keys.Key) void {
    if (m.config.mapping.lookup(.{ .key = k })) |s| b[s.port][@backingInt(s.button)] = true;
}

fn normalized(k: keys.Key) keys.Key {
    return switch (k) {
        .char => |c| .{ .char = keys.lower(c) },
        .named => k,
    };
}

const testing = std.testing;
const logs = @import("../testing/logs.zig");
const ms = std.time.ns_per_ms;
const Button = map.Button;

const Harness = struct {
    m: Modes,
    out: Effects = .{},
    paused: bool = false,
    t: i96 = 0,
    recheck: ?bool = false,

    fn init(config: Config) Harness {
        return .{ .m = .init(config) };
    }

    fn apply(h: *Harness) void {
        var i: usize = 0;
        while (i < h.out.len) : (i += 1) switch (h.out.buf[i]) {
            .engine => |c| switch (c) {
                .pause => h.paused = true,
                .@"resume" => h.paused = false,
                else => {},
            },
            .recheck_keyboard => if (h.recheck) |active| h.m.recheckDone(active, h.paused, h.t, &h.out),
            else => {},
        };
    }

    fn in(h: *Harness, input: keys.Input, t_ms: i96) []const Effect {
        h.t = t_ms * ms;
        h.out.clear();
        h.m.handle(input, h.t, h.paused, &h.out);
        h.apply();
        return h.out.slice();
    }

    fn key(h: *Harness, e: keys.Event, t_ms: i96) []const Effect {
        return h.in(.{ .key = e }, t_ms);
    }

    fn tickAt(h: *Harness, t_ms: i96) []const Effect {
        h.t = t_ms * ms;
        h.out.clear();
        h.m.tick(h.t, &h.out);
        h.apply();
        return h.out.slice();
    }

    fn down(h: *const Harness, b: Button) bool {
        return h.downAt(0, b);
    }

    fn downAt(h: *const Harness, port: u8, b: Button) bool {
        return h.m.buttons(port)[@backingInt(b)];
    }

    fn anyDown(h: *const Harness) bool {
        for (0..map.max_controllers) |port| {
            if (std.mem.findScalar(bool, &h.m.buttons(@intCast(port)), true) != null) return true;
        }
        return false;
    }
};

fn press(c: u21) keys.Event {
    return keys.Event.char(c);
}

fn kind(c: u21, k: keys.Kind) keys.Event {
    return .{ .key = .{ .char = c }, .kind = k };
}

fn named(n: keys.Named) keys.Event {
    return keys.Event.named(n);
}

fn ctrl(c: u21) keys.Event {
    return ctrlAs(c, .press);
}

fn ctrlAs(c: u21, k: keys.Kind) keys.Event {
    return .{ .key = .{ .char = c }, .mods = .{ .ctrl = true }, .kind = k };
}

const has = Effects.has;

fn hasQuit(fx: []const Effect) bool {
    return has(fx, .quit);
}

test "kitty: press, hold and release drive the bound button" {
    var h: Harness = .init(.{ .path = .kitty });
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expect(h.m.view().box == null);

    var fx = h.key(press('e'), 0);
    try testing.expect(h.down(.up));
    try testing.expectEqual(1, fx.len);
    try testing.expect(fx[0] == .engine and fx[0].engine == .set_input);
    try testing.expectEqual(0, h.key(kind('e', .repeat), 400).len);
    _ = h.key(press('l'), 410);
    try testing.expect(h.down(.up) and h.down(.a));
    _ = h.key(kind('e', .release), 500);
    try testing.expect(!h.down(.up) and h.down(.a));
    _ = h.key(kind('l', .release), 510);
    try testing.expect(!h.anyDown());
    fx = h.key(press('z'), 600);
    try testing.expectEqual(0, fx.len);
    fx = h.key(named(.up), 601);
    try testing.expectEqual(0, fx.len);
    _ = h.key(.typed('E'), 700);
    try testing.expect(h.down(.up));
    _ = h.key(.{ .key = .{ .char = 'e' }, .mods = .{ .shift = true }, .kind = .release }, 710);
    try testing.expect(!h.anyDown());
    try testing.expectEqual(0, h.key(ctrl('e'), 720).len);
    try testing.expectEqual(0, h.key(named(.left_shift), 730).len);
}

test "controllers: each reaches its port; one set_input per changed port" {
    var m = map.System.snes.defaults();
    _ = m.bind(.{ .port = 1, .button = .a }, .{ .char = 'm' });
    _ = m.bind(.{ .port = 1, .button = .up }, .{ .named = .up });
    var h: Harness = .init(.{ .path = .kitty, .mapping = &m });
    var fx = h.key(press('m'), 0);
    try testing.expect(has(fx, .{ .engine = .{ .set_input = .{ .port = 1, .buttons = blk: {
        var b: host.Buttons = @splat(false);
        b[@backingInt(Button.a)] = true;
        break :blk b;
    } } } }));
    try testing.expectEqual(1, fx.len);
    try testing.expect(h.downAt(1, .a) and !h.down(.a));
    _ = h.key(press('e'), 1);
    _ = h.key(named(.up), 2);
    try testing.expect(h.down(.up) and h.downAt(1, .up) and h.downAt(1, .a));
    fx = h.key(named(.escape), 3);
    var n: usize = 0;
    for (fx) |e| if (e == .engine and e.engine == .set_input) {
        n += 1;
        try testing.expect(std.mem.findScalar(bool, &e.engine.set_input.buttons, true) == null);
    };
    try testing.expectEqual(2, n);
    try testing.expect(!h.anyDown());

    _ = h.key(named(.escape), 4);
    _ = h.key(press('m'), 5);
    try testing.expect(h.downAt(1, .a));
    try m.removeLast();
    _ = h.key(press('z'), 6);
    try testing.expect(!h.downAt(1, .a));
}

test "kitty: a bound Left/Right Shift acts in game mode; unbound or elsewhere it doesn't" {
    var m = map.System.snes.defaults();
    _ = m.bind(.{ .port = 1, .button = .b }, .{ .named = .left_shift });
    var h: Harness = .init(.{ .path = .kitty, .mapping = &m });
    const shift: keys.Mods = .{ .shift = true };
    _ = h.key(.{ .key = .{ .named = .left_shift }, .mods = shift }, 0);
    try testing.expect(h.downAt(1, .b));
    _ = h.key(.typed('E'), 1);
    try testing.expect(h.down(.up));
    _ = h.key(.{ .key = .{ .named = .left_shift }, .kind = .release }, 2);
    try testing.expect(!h.downAt(1, .b) and h.down(.up));
    _ = h.key(kind('e', .release), 3);
    try testing.expectEqual(0, h.key(named(.right_shift), 4).len);
    _ = h.key(press(' '), 5);
    try testing.expectEqual(0, h.key(named(.left_shift), 6).len);
    try testing.expect(h.m.view().menu != null and !h.anyDown());
    _ = h.key(press(' '), 7);
    _ = h.key(named(.escape), 8);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    try testing.expectEqual(0, h.key(named(.left_shift), 9).len);
}

test "kitty: Esc enters TUI mode and releases everything; its release is swallowed" {
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(press('e'), 0);
    const fx = h.key(named(.escape), 10);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    try testing.expect(!h.anyDown());
    try testing.expect(has(fx, .layers_changed));
    try testing.expect(has(fx, .{ .engine = .{ .set_input = .{ .port = 0, .buttons = @splat(false) } } }));
    try testing.expect(has(fx, .{ .engine = .pause }) and h.paused);
    try testing.expectEqual(0, h.key(.{ .key = .{ .named = .escape }, .kind = .repeat }, 20).len);
    try testing.expectEqual(0, h.key(.{ .key = .{ .named = .escape }, .kind = .release }, 30).len);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
}

test "kitty: a key held through the return to game mode stays released" {
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(press('e'), 0);
    _ = h.key(named(.escape), 10);
    _ = h.key(press('i'), 20);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expectEqual(0, h.key(kind('i', .release), 25).len);
    try testing.expectEqual(0, h.key(kind('e', .repeat), 30).len);
    try testing.expect(!h.anyDown());
    try testing.expectEqual(0, h.key(kind('e', .release), 40).len);
    _ = h.key(press('e'), 50);
    try testing.expect(h.down(.up));
}

test "mode key chord on every path; Enter and i return; Esc in TUI toggles only where it is the mode key" {
    for ([_]Path{ .kitty, .console, .legacy }) |path| {
        var h: Harness = .init(.{ .path = path });
        _ = h.key(ctrl(']'), 1);
        try testing.expectEqual(Mode.tui, h.m.view().mode);
        if (path == .legacy) {
            try testing.expectEqual(0, h.key(named(.escape), 2).len);
            try testing.expectEqual(Mode.tui, h.m.view().mode);
        } else {
            _ = h.key(named(.escape), 2);
            try testing.expectEqual(Mode.game, h.m.view().mode);
            _ = h.key(named(.escape), 2);
            try testing.expectEqual(Mode.tui, h.m.view().mode);
        }
        _ = h.key(ctrl(']'), 3);
        try testing.expectEqual(Mode.game, h.m.view().mode);
        _ = h.key(ctrl(']'), 4);
        _ = h.key(named(.enter), 5);
        try testing.expectEqual(Mode.game, h.m.view().mode);
        _ = h.key(ctrl(']'), 6);
        _ = h.key(.typed('I'), 7);
        try testing.expectEqual(Mode.game, h.m.view().mode);
    }
}

fn toTui(h: *Harness) void {
    _ = h.key(named(.escape), 0);
    std.debug.assert(h.m.view().mode == .tui);
}

test "Esc toggles on a press only, and backs out of the menu and a box first" {
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(named(.escape), 0);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    try testing.expectEqual(0, h.key(.{ .key = .{ .named = .escape }, .kind = .repeat }, 1).len);
    try testing.expectEqual(0, h.key(.{ .key = .{ .named = .escape }, .kind = .release }, 2).len);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    _ = h.key(press(' '), 3);
    _ = h.key(named(.escape), 4);
    try testing.expect(h.m.view().menu == null);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    _ = h.key(press(' '), 5);
    _ = h.key(press('r'), 6);
    try testing.expect(h.m.view().box != null);
    _ = h.key(named(.escape), 7);
    try testing.expect(h.m.view().box == null);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    _ = h.key(named(.escape), 8);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expectEqual(0, h.key(.{ .key = .{ .named = .escape }, .kind = .repeat }, 9).len);
    try testing.expectEqual(0, h.key(.{ .key = .{ .named = .escape }, .kind = .release }, 10).len);
    try testing.expectEqual(Mode.game, h.m.view().mode);
}

test "+ (or =), - and 0 change the speed in game mode too, once per press" {
    for ([_]Path{ .kitty, .console, .legacy }) |path| {
        var h: Harness = .init(.{ .path = path });
        try testing.expectEqual(Mode.game, h.m.view().mode);
        var fx = h.key(press('+'), 1);
        try testing.expect(has(fx, .{ .engine = .faster }) and has(fx, .layers_changed));
        try testing.expect(has(h.key(press('='), 2), .{ .engine = .faster }));
        try testing.expect(has(h.key(.{ .key = .{ .char = '=' }, .shifted = '+', .mods = .{ .shift = true } }, 3), .{ .engine = .faster }));
        try testing.expect(has(h.key(press('-'), 4), .{ .engine = .slower }));
        try testing.expect(has(h.key(press('0'), 4), .{ .engine = .reset_speed }));
        try testing.expectEqual(Mode.game, h.m.view().mode);
        if (path == .legacy) continue;
        try testing.expectEqual(0, h.key(kind('-', .repeat), 5).len);
        try testing.expectEqual(0, h.key(kind('-', .release), 6).len);
        try testing.expect(!h.anyDown());
        fx = h.key(ctrl('-'), 7);
        try testing.expect(!has(fx, .{ .engine = .slower }));
    }
}

test "--mode-key changes the chord; Ctrl-] then is just unbound" {
    var h: Harness = .init(.{ .path = .kitty, .keys = .{ .mode_key = .{ .ctrl = 'g' } } });
    _ = h.key(ctrl(']'), 0);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    _ = h.key(ctrl('g'), 1);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
}

test "a named mode key: Ctrl-Tab and Ctrl-Enter toggle, plain Tab and Enter don't" {
    const named_ctrl = struct {
        fn ev(n: keys.Named) keys.Event {
            return .{ .key = .{ .named = n }, .mods = .{ .ctrl = true } };
        }
    }.ev;
    for ([_]struct { leader.Key, keys.Named }{ .{ .{ .ctrl_named = .tab }, .tab }, .{ .{ .ctrl_named = .enter }, .enter } }) |c| {
        var h: Harness = .init(.{ .path = .kitty, .keys = .{ .mode_key = c[0] } });
        _ = h.key(named(c[1]), 0);
        _ = h.key(ctrl(']'), 1);
        try testing.expectEqual(Mode.game, h.m.view().mode);
        _ = h.key(named_ctrl(c[1]), 2);
        try testing.expectEqual(Mode.tui, h.m.view().mode);
        var rel = named_ctrl(c[1]);
        rel.kind = .release;
        try testing.expectEqual(0, h.key(rel, 3).len);
        _ = h.key(named_ctrl(c[1]), 4);
        try testing.expectEqual(Mode.game, h.m.view().mode);
    }
    var h: Harness = .init(.{ .path = .kitty, .keys = .{ .mode_key = .{ .ctrl_named = .tab } } });
    toTui(&h);
    _ = h.key(named(.tab), 1);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
}

test "legacy: starts in game mode with no box; Esc does nothing in game mode; ESC+byte is the plain key" {
    var h: Harness = .init(.{ .path = .legacy });
    var v = h.m.view();
    try testing.expectEqual(Mode.game, v.mode);
    try testing.expectEqual(Flag.legacy, v.flag);
    try testing.expect(v.box == null);
    try testing.expect(!h.paused);
    try testing.expectEqual(0, h.key(named(.escape), 10).len);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    _ = h.key(.{ .key = .{ .char = 'e' }, .mods = .{ .alt = true } }, 20);
    try testing.expect(h.down(.up));
    _ = h.key(ctrl(']'), 30);
    _ = h.key(press(' '), 40);
    v = h.m.view();
    try testing.expectEqual(menu_items.len, v.menu.?.len);
    _ = h.key(named(.escape), 50);
    try testing.expect(h.m.view().menu == null);
}

test "TUI direct keys" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    try testing.expect(h.paused);
    var fx = h.key(press('p'), 1);
    try testing.expect(!has(fx, .{ .engine = .pause }) and !has(fx, .{ .engine = .@"resume" }) and has(fx, .layers_changed));
    try testing.expect(h.paused and h.m.view().held_pause);
    fx = h.key(press('.'), 2);
    try testing.expect(has(fx, .{ .engine = .step }) and has(fx, .force_present));
    fx = h.key(press('p'), 3);
    try testing.expect(!has(fx, .{ .engine = .@"resume" }) and has(fx, .layers_changed));
    try testing.expect(h.paused and !h.m.view().held_pause);
    try testing.expect(has(h.key(press('.'), 4), .{ .engine = .step }));
    try testing.expect(has(h.key(press('+'), 5), .{ .engine = .faster }));
    try testing.expect(has(h.key(press('='), 6), .{ .engine = .faster }));
    try testing.expect(has(h.key(.{ .key = .{ .char = '=' }, .shifted = '+', .mods = .{ .shift = true } }, 7), .{ .engine = .faster }));
    try testing.expect(has(h.key(press('-'), 8), .{ .engine = .slower }));
    try testing.expect(has(h.key(press('0'), 9), .{ .engine = .reset_speed }));
    try testing.expect(has(h.key(press('o'), 10), .toggle_stats));
    try testing.expectEqual(0, h.key(press('q'), 11).len);
    try testing.expectEqual(0, h.key(kind('p', .repeat), 12).len);
    try testing.expectEqual(0, h.key(kind('p', .release), 13).len);
    try testing.expectEqual(0, h.key(press('e'), 14).len);
    try testing.expect(!h.anyDown());
}

test "leader menu: opens on Space, runs an entry and closes, ignores other keys" {
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(named(.escape), 1);
    _ = h.key(press(' '), 2);
    const v = h.m.view();
    try testing.expectEqual(menu_items.len, v.menu.?.len);
    try testing.expect(v.box == null);
    try testing.expectEqual(0, h.key(press('z'), 3).len);
    try testing.expectEqual(0, h.key(named(.enter), 4).len);
    try testing.expect(h.m.view().menu != null);
    const fx = h.key(press('p'), 5);
    try testing.expect(h.m.view().held_pause and !has(fx, .{ .engine = .pause }));
    try testing.expect(h.m.view().menu == null);
    _ = h.key(press(' '), 6);
    _ = h.key(press(' '), 7);
    try testing.expect(h.m.view().menu == null);
    _ = h.key(press(' '), 8);
    _ = h.key(named(.escape), 9);
    try testing.expect(h.m.view().menu == null);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    _ = h.key(press(' '), 10);
    _ = h.key(press('i'), 11);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expect(h.m.view().menu == null);
    try testing.expect(h.paused);
}

test "quit menu: leader q opens it; q quits, Esc and the leader close it, other keys do nothing" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    _ = h.key(press(' '), 1);
    _ = h.key(press('q'), 2);
    var v = h.m.view();
    try testing.expect(v.box == null);
    try testing.expectEqual(@as(usize, quit_items.len), v.menu.?.len);
    try testing.expectEqual(Action.quit, v.menu.?[0].action);
    for ([_]keys.Event{ press('r'), kind('q', .repeat), kind('q', .release), ctrl('q'), press('x') }, 3..) |e, t|
        try testing.expect(!hasQuit(h.key(e, @intCast(t))));
    try testing.expect(h.m.view().menu != null);
    try testing.expect(hasQuit(h.key(press('q'), 10)));

    h = .init(.{ .path = .kitty });
    _ = h.key(press(' '), 0);
    _ = h.key(press('q'), 1);
    try testing.expect(!hasQuit(h.key(named(.escape), 2)));
    v = h.m.view();
    try testing.expect(v.menu == null and v.box == null);
    try testing.expectEqual(Mode.game, v.mode);
    _ = h.key(press(' '), 3);
    _ = h.key(press('q'), 4);
    _ = h.key(press(' '), 5);
    try testing.expect(h.m.view().menu == null);

    h = .init(.{ .path = .kitty, .browser = true });
    _ = h.key(press(' '), 0);
    _ = h.key(press('q'), 1);
    try testing.expectEqual(@as(usize, quit_items_browser.len), h.m.view().menu.?.len);
    const fx = h.key(press('r'), 2);
    try testing.expect(has(fx, .close_game) and !hasQuit(fx));
    try testing.expect(h.m.view().menu == null);
}

test "quit_resumes: the quit menu still asks for q, and Ctrl-C still asks twice; prepareLaunch sets it per game" {
    var h: Harness = .init(.{ .path = .kitty, .quit_resumes = true });
    _ = h.key(press(' '), 1);
    try testing.expect(!hasQuit(h.key(press('q'), 2)));
    try testing.expect(hasQuit(h.key(press('q'), 3)));
    h = .init(.{ .path = .kitty, .quit_resumes = true });
    try testing.expect(!hasQuit(h.key(ctrl('c'), 0)));
    try testing.expectEqualStrings(common.ctrl_c_text[0], h.m.view().box.?.lines[0]);
    h = .init(.{ .path = .kitty, .quit_resumes = true });
    toTui(&h);
    try testing.expect(!hasQuit(h.key(ctrl('c'), 1)));
    h = .init(.{ .path = .kitty, .quit_resumes = true });
    _ = h.key(press(' '), 0);
    _ = h.key(press('a'), 1);
    try testing.expect(!hasQuit(h.key(ctrl('c'), 2)));
    try testing.expect(h.m.view().menu == null);
    h = .init(.{ .path = .kitty, .quit_resumes = true });
    _ = h.key(press(' '), 0);
    _ = h.key(press('r'), 1);
    try testing.expect(h.m.view().box.?.modal);
    try testing.expect(!hasQuit(h.key(ctrl('c'), 2)));
    try testing.expect(hasQuit(h.key(ctrl('c'), 3)));

    h = .init(.{ .path = .kitty });
    try testing.expect(!h.m.config.quit_resumes);
    h.m.prepareLaunch("next", &default_mapping, true);
    try testing.expect(h.m.config.quit_resumes);
    h.m.prepareLaunch("other", &default_mapping, false);
    try testing.expect(!h.m.config.quit_resumes);
}

test "Ctrl-C: transient prompt, second press within 3 s quits, then it starts over" {
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(press('e'), 0);
    var fx = h.key(ctrl('c'), 1000);
    try testing.expect(!hasQuit(fx));
    const v = h.m.view();
    try testing.expect(!v.box.?.modal);
    try testing.expectEqualStrings(common.ctrl_c_text[0], v.box.?.lines[0]);
    try testing.expect(h.down(.up));
    _ = h.key(press('l'), 1100);
    try testing.expect(h.down(.a));
    try testing.expectEqual(@as(?i96, 4000 * ms), h.m.nextDeadline());
    try testing.expect(!hasQuit(h.key(ctrlAs('c', .release), 1200)));
    try testing.expect(hasQuit(h.key(ctrl('c'), 3999)));

    h = .init(.{ .path = .kitty });
    _ = h.key(ctrl('c'), 0);
    fx = h.tickAt(2999);
    try testing.expectEqual(0, fx.len);
    fx = h.tickAt(3000);
    try testing.expect(has(fx, .layers_changed));
    try testing.expect(h.m.view().box == null);
    fx = h.key(ctrl('c'), 3001);
    try testing.expect(!hasQuit(fx));
    try testing.expect(h.m.view().box != null);
    try testing.expect(!h.anyDown());
}

test "Ctrl-C from the menu closes it; from TUI mode it works too" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    _ = h.key(press(' '), 1);
    _ = h.key(ctrl('c'), 2);
    const v = h.m.view();
    try testing.expect(v.menu == null and v.box != null);
    try testing.expect(has(h.key(press('p'), 3), .layers_changed) and h.m.view().held_pause);
    try testing.expect(hasQuit(h.key(ctrl('c'), 4)));
}

test "disabled: starts in TUI mode; no game key reaches the bindings" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    const v = h.m.view();
    try testing.expectEqual(Mode.tui, v.mode);
    try testing.expectEqual(Flag.game_disabled, v.flag);
    try testing.expect(v.box == null);
    try testing.expect(!h.paused);
    for ("esdfljka;hg") |c| try testing.expectEqual(0, h.key(press(c), 1).len);
    try testing.expectEqual(0, h.key(named(.escape), 2).len);
    try testing.expect(!h.anyDown());
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    try testing.expect(has(h.key(press('p'), 3), .{ .engine = .pause }));
}

test "disabled: i, Enter, the chord and the direct key show the notice for 3 s" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    const ways = [_]keys.Event{ press('i'), named(.enter), ctrl(']'), .typed('I') };
    for (ways) |way| {
        var h: Harness = .init(.{ .path = .disabled });
        const fx = h.key(way, 1000);
        try testing.expect(has(fx, .layers_changed));
        const v = h.m.view();
        try testing.expectEqual(Mode.tui, v.mode);
        try testing.expect(!v.box.?.modal);
        try testing.expectEqual(game_disabled_text.len, v.box.?.lines.len);
        try testing.expectEqualStrings("If yours has it, try --keyboard kitty.", v.box.?.lines[2]);
        try testing.expectEqual(@as(?i96, 4000 * ms), h.m.nextDeadline());
        try testing.expect(has(h.key(press('o'), 1500), .toggle_stats));
        try testing.expectEqual(0, h.tickAt(3999).len);
        try testing.expect(has(h.tickAt(4000), .layers_changed));
        try testing.expect(h.m.view().box == null);
    }
}

test "disabled: the menu has no i; Ctrl-C replaces the notice, and the notice doesn't replace the prompt" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    _ = h.key(press(' '), 0);
    const items = h.m.view().menu.?;
    try testing.expectEqual(menu_items.len - 1, items.len);
    for (items) |item| try testing.expect(item.action != .game);
    try testing.expectEqual(0, h.key(press('i'), 1).len);
    try testing.expect(h.m.view().menu != null);
    _ = h.key(press(' '), 2);

    _ = h.key(press('i'), 10);
    try testing.expectEqualStrings(game_disabled_text[0], h.m.view().box.?.lines[0]);
    _ = h.key(ctrl('c'), 20);
    try testing.expectEqualStrings(common.ctrl_c_text[0], h.m.view().box.?.lines[0]);
    _ = h.key(press('i'), 30);
    try testing.expectEqualStrings(common.ctrl_c_text[0], h.m.view().box.?.lines[0]);
    try testing.expect(hasQuit(h.key(ctrl('c'), 40)));

    h = .init(.{ .path = .disabled });
    _ = h.key(press('i'), 0);
    try testing.expect(!hasQuit(h.key(ctrl('c'), 10)));
}

test "disabled: a recheck that finds the protocol enables game input and enters game mode" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    h.recheck = null;
    try testing.expect(has(h.key(press('i'), 0), .recheck_keyboard));
    try testing.expect(h.m.view().box == null);
    try testing.expect(!has(h.key(named(.enter), 1), .recheck_keyboard));
    h.out.clear();
    h.m.recheckDone(true, h.paused, 5 * ms, &h.out);
    var v = h.m.view();
    try testing.expectEqual(Mode.game, v.mode);
    try testing.expectEqual(Flag.none, v.flag);
    try testing.expect(v.box == null);
    _ = h.key(press('e'), 10);
    try testing.expect(h.down(.up));
    _ = h.key(kind('e', .release), 20);
    try testing.expect(!h.anyDown());
    _ = h.key(named(.escape), 30);
    try testing.expectEqual(Mode.tui, h.m.view().mode);

    h.out.clear();
    h.m.switchToDisabled(h.paused, &h.out);
    h.apply();
    v = h.m.view();
    try testing.expectEqual(Flag.game_disabled, v.flag);
    _ = h.key(press('x'), 40);
    try testing.expect(has(h.key(press('i'), 50), .recheck_keyboard));
}

test "disabled: a recheck answered with a modal box open enables game input but stays in TUI mode" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    h.recheck = null;
    _ = h.key(press('i'), 0);
    _ = h.key(press(' '), 1);
    _ = h.key(press('r'), 2);
    try testing.expect(h.m.view().box.?.modal);
    h.out.clear();
    h.m.recheckDone(true, h.paused, 3 * ms, &h.out);
    const v = h.m.view();
    try testing.expectEqual(Mode.tui, v.mode);
    try testing.expectEqual(Flag.none, v.flag);
    try testing.expect(v.box.?.modal);
}

test "legacy: the fixed hold through Modes" {
    var h: Harness = .init(.{ .path = .legacy });
    _ = h.key(press('e'), 1000);
    try testing.expect(h.down(.up));
    try testing.expectEqual(@as(?i96, 1100 * ms), h.m.nextDeadline());
    try testing.expectEqual(0, h.tickAt(1099).len);
    try testing.expect(h.down(.up));
    try testing.expect(has(h.tickAt(1100), .{ .engine = .{ .set_input = .{ .port = 0, .buttons = @splat(false) } } }));

    var t: i96 = 2000;
    _ = h.key(press('f'), t);
    t += 33;
    while (t < 3000) : (t += 33) {
        try testing.expectEqual(0, h.key(press('f'), t).len);
        try testing.expect(h.down(.right));
    }
    const last = t - 33;
    _ = h.tickAt(last + 99);
    try testing.expect(h.down(.right));
    _ = h.tickAt(last + 100);
    try testing.expect(!h.anyDown());

    _ = h.key(press('e'), 4000);
    _ = h.key(press('l'), 4050);
    try testing.expect(h.down(.up) and h.down(.a));
    _ = h.tickAt(4100);
    try testing.expect(!h.down(.up) and h.down(.a));
    _ = h.tickAt(4150);
    try testing.expect(!h.anyDown());

    _ = h.key(press('z'), 5000);
    try testing.expectEqual(@as(?i96, null), h.m.nextDeadline());
}

test "legacy: a mode switch releases the fixed hold" {
    var h: Harness = .init(.{ .path = .legacy });
    _ = h.key(press('e'), 100);
    try testing.expect(h.down(.up));
    _ = h.key(ctrl(']'), 150);
    try testing.expect(!h.anyDown());
    try testing.expectEqual(@as(?i96, null), h.m.nextDeadline());
    _ = h.key(ctrl(']'), 160);
    try testing.expect(!h.anyDown());
    try testing.expect(!h.m.hold.isHeld(.{ .char = 'e' }));
}

test "kitty: keys held past the most that count do nothing" {
    var h: Harness = .init(.{ .path = .kitty });
    var many = map.System.snes.defaults();
    for (0..max_held + 1) |i| {
        const all = many.system.buttons();
        _ = many.bind(.{ .port = @intCast(i / all.len), .button = all[i % all.len] }, .{ .char = 'α' + @as(u21, @intCast(i)) });
    }
    h.m.config.mapping = &many;
    for (0..max_held + 1) |i| _ = h.key(press('α' + @as(u21, @intCast(i))), 0);
    try testing.expectEqual(max_held, h.m.held_len);
}

test "focus-out releases every button" {
    var h: Harness = .init(.{ .path = .console });
    _ = h.key(press('e'), 0);
    _ = h.key(press('l'), 1);
    try testing.expect(h.down(.up) and h.down(.a));
    _ = h.in(.{ .focus = false }, 2);
    try testing.expect(!h.anyDown());
    _ = h.in(.{ .focus = true }, 3);
    try testing.expectEqual(0, h.key(kind('e', .repeat), 4).len);
    try testing.expect(!h.anyDown());
}

test "switchToDisabled: releases, pauses, the box consumes its key, p resumes" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(press('e'), 0);
    try testing.expect(h.down(.up));
    h.out.clear();
    h.m.switchToDisabled(h.paused, &h.out);
    h.apply();
    try testing.expect(!h.anyDown());
    try testing.expect(h.paused);
    var v = h.m.view();
    try testing.expectEqual(Mode.tui, v.mode);
    try testing.expectEqual(Flag.game_disabled, v.flag);
    try testing.expect(v.box.?.modal);
    try testing.expectEqualStrings(input_lost_text[0], v.box.?.lines[0]);
    h.out.clear();
    h.m.switchToDisabled(h.paused, &h.out);
    try testing.expectEqual(0, h.out.len);
    const fx = h.key(press('p'), 10);
    try testing.expect(!has(fx, .{ .engine = .@"resume" }));
    try testing.expect(h.paused);
    try testing.expect(h.m.view().box == null);
    try testing.expect(has(h.key(press('p'), 20), .{ .engine = .@"resume" }));
    _ = h.key(named(.escape), 30);
    _ = h.key(press('i'), 40);
    v = h.m.view();
    try testing.expectEqual(Mode.tui, v.mode);
    try testing.expectEqualStrings(game_disabled_text[0], v.box.?.lines[0]);
    _ = h.key(press('e'), 50);
    try testing.expect(!h.anyDown());
}

test "switchToDisabled while paused, from the menu; Ctrl-C replaces the box" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    _ = h.key(press('p'), 1);
    _ = h.key(press(' '), 2);
    try testing.expect(h.paused);
    h.out.clear();
    h.m.switchToDisabled(h.paused, &h.out);
    try testing.expect(!has(h.out.slice(), .{ .engine = .pause }));
    h.apply();
    try testing.expect(h.m.view().menu == null);
    const fx = h.key(ctrl('c'), 3);
    try testing.expect(!has(fx, .{ .engine = .@"resume" }));
    const v = h.m.view();
    try testing.expect(!v.box.?.modal);
    try testing.expectEqualStrings(common.ctrl_c_text[0], v.box.?.lines[0]);
    try testing.expect(hasQuit(h.key(ctrl('c'), 4)));
}

test "kitty: a release with a modifier held since the press still lets go" {
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(press('f'), 0);
    try testing.expect(h.down(.right));
    _ = h.key(ctrlAs('f', .release), 1);
    try testing.expect(!h.anyDown());
    _ = h.key(.{ .key = .{ .char = 'f' }, .mods = .{ .alt = true } }, 2);
    try testing.expect(!h.anyDown());
}

test "switchToDisabled set off by Ctrl-C: the prompt stays, and the next Ctrl-C quits" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(ctrl('c'), 0);
    h.out.clear();
    h.m.switchToDisabled(h.paused, &h.out);
    h.apply();
    try testing.expect(h.paused);
    const v = h.m.view();
    try testing.expectEqual(Flag.game_disabled, v.flag);
    try testing.expectEqualStrings(common.ctrl_c_text[0], v.box.?.lines[0]);
    try testing.expect(hasQuit(h.key(ctrl('c'), 10)));
}

test "every menu item has a distinct key; only the menus other than the leader's and reset are menu-only" {
    for (all_items, 0..) |a, i| {
        for (all_items[0..i]) |b| try testing.expect(a.key != b.key);
        const menu_only = switch (a.action) {
            .quit_menu, .reset, .framerate_menu, .audio_menu, .controls, .save_menu, .load_menu => true,
            else => false,
        };
        try testing.expectEqual(!menu_only, a.direct);
    }
    for (framerate_items, 0..) |a, i| {
        for (framerate_items[0..i]) |b| try testing.expect(a.key != b.key);
        try testing.expect(!a.direct);
    }
    for (audio_items, 0..) |a, i| {
        for (audio_items[0..i]) |b| try testing.expect(a.key != b.key);
        try testing.expect(!a.direct);
    }
    for (state_items, 0..) |a, i| {
        for (state_items[0..i]) |b| try testing.expect(a.key != b.key);
        try testing.expect(!a.direct);
    }
    for (quit_items_browser, 0..) |a, i| {
        for (quit_items_browser[0..i]) |b| try testing.expect(a.key != b.key);
        try testing.expect(!a.direct);
    }
}

test "framerate menu: its keys act on this game and leave it open; the leader menu has no speed keys" {
    for ([_]Path{ .kitty, .legacy }) |path| {
        var h = openInGame(path, false);
        for ("+=-0") |c| try testing.expectEqual(0, h.key(press(c), 10).len);
        for (h.m.view().menu.?) |item| switch (item.action) {
            .faster, .slower, .reset_speed => return error.TestUnexpectedResult,
            else => {},
        };
        _ = h.key(press('f'), 20);
        try testing.expectEqualSlices(MenuItem, &framerate_items, h.m.view().menu.?);
        try testing.expectEqualStrings("framerate", h.m.view().menu_title.?);
        for ([_]struct { u21, Effect }{
            .{ '+', .{ .engine = .faster } },
            .{ '=', .{ .engine = .faster } },
            .{ '-', .{ .engine = .slower } },
            .{ '0', .{ .engine = .reset_speed } },
            .{ 'p', .{ .engine = .pause } },
            .{ '.', .{ .engine = .step } },
            .{ '.', .{ .engine = .step } },
            .{ 'p', .{ .engine = .@"resume" } },
        }) |c| {
            try testing.expect(has(h.key(press(c[0]), 30), c[1]));
            try testing.expectEqualSlices(MenuItem, &framerate_items, h.m.view().menu.?);
        }
        try testing.expect(!has(h.key(press('.'), 40), .{ .engine = .step }));
        _ = h.key(press('p'), 50);
        try testing.expect(has(h.key(kind('.', .repeat), 60), .{ .engine = .step }));
        try testing.expectEqual(0, h.key(kind('+', .repeat), 60).len);
        try testing.expectEqual(0, h.key(kind('.', .release), 60).len);
        try testing.expectEqual(0, h.key(press('m'), 70).len);
        _ = h.key(press(' '), 80);
        try testing.expect(h.m.view().menu == null);
        try testing.expectEqual(Mode.game, h.m.view().mode);
    }
}

test "sync menu: the same keys for every instance; Esc and the leader back out one layer" {
    const backs = [_]keys.Event{ named(.escape), press(' ') };
    for (backs) |back| {
        var h = openInGame(.kitty, true);
        _ = h.key(press('f'), 10);
        _ = h.key(press('s'), 20);
        try testing.expectEqualSlices(MenuItem, &sync_items, h.m.view().menu.?);
        for ([_]struct { u21, Sync.Op }{
            .{ '0', .normal_speed },
            .{ '=', .faster },
            .{ '+', .faster },
            .{ '-', .slower },
            .{ 'p', .toggle_pause },
            .{ '.', .step },
        }) |c| {
            try testing.expectEqualSlices(Effect, &.{.{ .sync = c[1] }}, h.key(press(c[0]), 30));
            try testing.expectEqualSlices(MenuItem, &sync_items, h.m.view().menu.?);
        }
        try testing.expectEqualSlices(Effect, &.{.{ .sync = .step }}, h.key(kind('.', .repeat), 40));
        try testing.expectEqual(0, h.key(kind('p', .repeat), 40).len);
        try testing.expectEqual(0, h.key(press('s'), 40).len);

        _ = h.key(back, 50);
        try testing.expectEqualSlices(MenuItem, &framerate_items, h.m.view().menu.?);
        _ = h.key(back, 60);
        try testing.expect(h.m.view().menu == null);
        try testing.expectEqual(Mode.game, h.m.view().mode);
    }
}

test "audio menu: leader a opens it in place of the leader menu; m, k, j and the arrows act and leave it open" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    try testing.expectEqual(0, h.key(press('a'), 1).len);
    try testing.expect(h.m.view().menu == null);
    _ = h.key(press(' '), 2);
    try testing.expect(!h.m.view().audio_menu);
    try testing.expect(has(h.key(press('a'), 3), .layers_changed));
    var v = h.m.view();
    try testing.expect(v.audio_menu);
    try testing.expectEqual(audio_items.len, v.menu.?.len);

    const cases = [_]struct { keys.Event, AudioCmd }{
        .{ press('m'), .toggle_mute }, .{ press('k'), .volume_up },     .{ press('j'), .volume_down },
        .{ named(.up), .volume_up },   .{ named(.down), .volume_down }, .{ press('M'), .toggle_mute },
    };
    for (cases, 4..) |c, t| {
        const fx = h.key(c[0], @intCast(t));
        try testing.expect(has(fx, .{ .audio = c[1] }));
        try testing.expect(h.m.view().audio_menu);
    }
    for ([_]u21{ 'p', 'q', 'r', 'o', 'z' }) |c| try testing.expectEqual(0, h.key(press(c), 20).len);
    try testing.expectEqual(0, h.key(ctrl('k'), 21).len);
    v = h.m.view();
    try testing.expect(v.audio_menu and v.box == null);
    try testing.expectEqual(Mode.tui, v.mode);

    _ = h.key(named(.escape), 22);
    v = h.m.view();
    try testing.expect(v.menu == null and !v.audio_menu);
    try testing.expectEqual(Mode.tui, v.mode);
    _ = h.key(press(' '), 23);
    _ = h.key(press('a'), 24);
    _ = h.key(press(' '), 25);
    try testing.expect(h.m.view().menu == null);
}

test "audio menu: Ctrl-C closes it for the prompt; a modal box closes it" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    _ = h.key(press(' '), 1);
    _ = h.key(press('a'), 2);
    _ = h.key(ctrl('c'), 3);
    var v = h.m.view();
    try testing.expect(v.menu == null and !v.audio_menu and v.box != null);

    const lv = logs.quiet();
    defer logs.restore(lv);
    var d: Harness = .init(.{ .path = .kitty });
    toTui(&d);
    _ = d.key(press(' '), 1);
    _ = d.key(press('a'), 2);
    d.m.switchToDisabled(false, &d.out);
    v = d.m.view();
    try testing.expect(v.menu == null and v.box.?.modal);
}

test "audio menu: in every menu variant, and under the browser" {
    for ([_][]const MenuItem{ &menu_items, &menu_items_disabled, &menu_items_browser, &menu_items_browser_disabled }) |items|
        try testing.expect(menuHas(items, .audio_menu));
}

fn menuHas(items: []const MenuItem, a: Action) bool {
    for (items) |item| if (item.action == a) return true;
    return false;
}

test "menu variants: e only under the browser, i only with game input" {
    try testing.expect(!menuHas(&menu_items, .browser));
    try testing.expect(!menuHas(&menu_items_disabled, .browser));
    try testing.expect(menuHas(&menu_items_browser, .browser));
    try testing.expect(menuHas(&menu_items_browser_disabled, .browser));
    for ([_][]const MenuItem{ &menu_items, &menu_items_disabled, &menu_items_browser, &menu_items_browser_disabled }) |items| {
        try testing.expect(menuHas(items, .reset));
        try testing.expect(menuHas(items, .quit_menu));
        try testing.expect(items.len <= max_menu_items);
    }
    try testing.expect(menuHas(&menu_items, .game) and menuHas(&menu_items_browser, .game));
    try testing.expect(!menuHas(&menu_items_disabled, .game) and !menuHas(&menu_items_browser_disabled, .game));
}

test "reset: r alone does nothing; Space r asks; Enter resets a running game" {
    var h: Harness = .init(.{ .path = .kitty, .game_name = "Super Metroid" });
    try testing.expectEqual(0, h.key(press('r'), 10).len);
    try testing.expect(h.m.view().box == null);
    _ = h.key(press(' '), 20);
    _ = h.key(press('r'), 30);
    const box = h.m.view().box.?;
    try testing.expect(box.modal);
    try testing.expectEqualStrings("Reset Super Metroid? Unsaved progress is lost.", box.lines[0]);
    try testing.expectEqualStrings(common.confirm_hint, box.lines[1]);
    try testing.expect(h.m.view().menu == null);
    const fx = h.key(named(.enter), 40);
    try testing.expect(has(fx, .{ .engine = .reset }));
    try testing.expect(!has(fx, .{ .engine = .step }));
    try testing.expect(!has(fx, .force_present));
    try testing.expect(h.m.view().box == null);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expect(!h.paused);
}

test "reset: any other key cancels" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    _ = h.key(press(' '), 10);
    _ = h.key(press('r'), 20);
    try testing.expectEqualStrings("Reset the game? Unsaved progress is lost.", h.m.view().box.?.lines[0]);
    for ([_]keys.Event{ press('y'), named(.escape), press(' ') }, 0..) |e, i| {
        if (i > 0) {
            _ = h.key(press(' '), 30);
            _ = h.key(press('r'), 31);
        }
        const fx = h.key(e, 40);
        try testing.expect(!has(fx, .{ .engine = .reset }));
        try testing.expect(h.m.view().box == null);
    }
}

test "reset: a paused game is stepped once and presented, and stays paused" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    h.paused = true;
    _ = h.key(press(' '), 10);
    _ = h.key(press('r'), 20);
    const fx = h.key(named(.enter), 30);
    try testing.expect(fx.len >= 3);
    var i: usize = 0;
    while (fx[i] != .engine or fx[i].engine != .reset) i += 1;
    try testing.expect(std.meta.eql(fx[i + 1], Effect{ .engine = .step }));
    try testing.expect(std.meta.eql(fx[i + 2], Effect.force_present));
    try testing.expect(!has(fx, .{ .engine = .@"resume" }));
    try testing.expect(h.paused);
}

test "reset: in the disabled path's menu too, which has no i" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    _ = h.key(press(' '), 0);
    const items = h.m.view().menu.?;
    try testing.expect(menuHas(items, .reset) and !menuHas(items, .game));
    _ = h.key(press('r'), 10);
    try testing.expect(has(h.key(named(.enter), 20), .{ .engine = .reset }));
}

test "reset: a long game name is cut without splitting a character" {
    var name_buf: [180]u8 = undefined;
    for (0..60) |i| @memcpy(name_buf[i * 3 ..][0..3], "ド");
    const name: []const u8 = &name_buf;
    var h: Harness = .init(.{ .path = .kitty, .game_name = name });
    toTui(&h);
    _ = h.key(press(' '), 10);
    _ = h.key(press('r'), 20);
    const line = h.m.view().box.?.lines[0];
    try testing.expect(std.unicode.utf8ValidateSlice(line));
    try testing.expect(std.mem.endsWith(u8, line, "? Unsaved progress is lost."));
}

test "browser: e opens it only with Config.browser, directly and from the menu" {
    var p: Harness = .init(.{ .path = .kitty });
    toTui(&p);
    try testing.expectEqual(0, p.key(press('e'), 10).len);
    _ = p.key(press(' '), 20);
    try testing.expect(!has(p.key(press('e'), 30), .open_browser));

    var h: Harness = .init(.{ .path = .kitty, .browser = true });
    toTui(&h);
    try testing.expect(has(h.key(press('e'), 10), .open_browser));
    _ = h.key(press(' '), 20);
    try testing.expect(menuHas(h.m.view().menu.?, .browser));
    try testing.expect(has(h.key(press('e'), 30), .open_browser));
    try testing.expect(h.m.view().menu == null);
}

test "controls: c opens it from the menu in every variant and both modes, never directly" {
    for ([_][]const MenuItem{ &menu_items, &menu_items_disabled, &menu_items_browser, &menu_items_browser_disabled }) |items|
        try testing.expect(menuHas(items, .controls));
    for ([_]bool{ false, true }) |browser| {
        var h: Harness = .init(.{ .path = .kitty, .browser = browser });
        toTui(&h);
        try testing.expectEqual(0, h.key(press('c'), 10).len);
        _ = h.key(press(' '), 20);
        var fx = h.key(press('c'), 30);
        try testing.expect(has(fx, .open_controls));
        try testing.expect(h.m.view().menu == null);
        try testing.expectEqual(Mode.tui, h.m.view().mode);

        var g: Harness = .init(.{ .path = .kitty, .browser = browser });
        _ = g.key(press('e'), 0);
        try testing.expect(g.down(.up));
        _ = g.key(press(' '), 10);
        try testing.expect(!g.anyDown());
        fx = g.key(press('c'), 20);
        try testing.expect(has(fx, .open_controls));
        try testing.expectEqual(Mode.game, g.m.view().mode);
        try testing.expect(g.m.view().menu == null and !g.anyDown());
        _ = g.key(kind('e', .repeat), 30);
        try testing.expect(!g.anyDown());
    }
}

test "prepareLaunch: a fresh game in game mode, or TUI mode when disabled" {
    var h: Harness = .init(.{ .path = .kitty, .browser = true });
    toTui(&h);
    _ = h.key(press(' '), 10);
    h.m.showNotice("of the game that was stopped", 10);
    var nes = map.System.nes.defaults();
    _ = nes.bind(.{ .port = 1, .button = .a }, .{ .char = 'm' });
    h.m.prepareLaunch("Other", &nes, false);
    var v = h.m.view();
    try testing.expectEqual(Mode.game, v.mode);
    try testing.expect(v.menu == null and v.box == null and v.notice == null);
    try testing.expect(!h.anyDown());
    try testing.expectEqualStrings("Other", h.m.config.game_name);
    _ = h.key(press('m'), 20);
    try testing.expect(h.m.buttons(1)[@backingInt(Button.a)]);
    _ = h.key(kind('m', .release), 21);
    try testing.expectEqual(0, h.key(press('i'), 22).len);

    const lv = logs.quiet();
    defer logs.restore(lv);
    var d: Harness = .init(.{ .path = .disabled, .browser = true });
    d.m.prepareLaunch("Other", &default_mapping, false);
    v = d.m.view();
    try testing.expectEqual(Mode.tui, v.mode);
    try testing.expectEqual(Flag.game_disabled, v.flag);
}

test "prepareLaunch keeps the path a recheck learned" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled, .browser = true });
    h.recheck = true;
    _ = h.key(press('i'), 0);
    try testing.expectEqual(Path.kitty, h.m.path);
    _ = h.key(named(.escape), 10);
    h.m.prepareLaunch("Next", &default_mapping, false);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expectEqual(Flag.none, h.m.view().flag);
}

fn openInGame(path: Path, browser: bool) Harness {
    var h: Harness = .init(.{ .path = path, .browser = browser });
    _ = h.key(press('e'), 0);
    std.debug.assert(h.down(.up));
    _ = h.key(press(' '), 10);
    return h;
}

test "game mode: Space opens the leader menu without leaving game mode, releases every button and hides i" {
    for ([_]Path{ .kitty, .console, .legacy }) |path| {
        var h: Harness = .init(.{ .path = path });
        _ = h.key(press('e'), 0);
        try testing.expect(h.down(.up));
        const fx = h.key(press(' '), 10);
        try testing.expect(has(fx, .layers_changed));
        try testing.expect(has(fx, .{ .engine = .{ .set_input = .{ .port = 0, .buttons = @splat(false) } } }));
        const v = h.m.view();
        try testing.expectEqual(Mode.game, v.mode);
        try testing.expect(!v.audio_menu and v.box == null);
        try testing.expectEqual(menu_items_disabled.len, v.menu.?.len);
        try testing.expect(!menuHas(v.menu.?, .game));
        try testing.expect(!h.anyDown());
        try testing.expect(!h.paused);
        try testing.expectEqual(@as(?i96, null), h.m.nextDeadline());
    }
}

test "game mode menu: game keys press nothing; the Space release and repeats are swallowed" {
    var h = openInGame(.kitty, false);
    try testing.expectEqual(0, h.key(kind(' ', .repeat), 20).len);
    try testing.expectEqual(0, h.key(kind(' ', .release), 30).len);
    try testing.expect(h.m.view().menu != null);
    for ("djkh;g") |c| try testing.expectEqual(0, h.key(press(c), 40).len);
    try testing.expectEqual(0, h.key(kind('e', .repeat), 50).len);
    try testing.expect(!h.anyDown());
    try testing.expect(h.m.view().menu != null);
    try testing.expectEqual(0, h.key(press('i'), 60).len);
    try testing.expect(h.m.view().menu != null);
}

test "game mode menu: Space and Esc close it in game mode; a key held through it acts only once re-pressed" {
    for ([_]Path{ .kitty, .console, .legacy }) |path| {
        for ([_]keys.Event{ press(' '), named(.escape) }) |close| {
            var h = openInGame(path, false);
            try testing.expect(has(h.key(close, 20), .layers_changed));
            var v = h.m.view();
            try testing.expect(v.menu == null);
            try testing.expectEqual(Mode.game, v.mode);
            const rel: keys.Event = .{ .key = close.key, .kind = .release };
            if (path != .legacy) try testing.expectEqual(0, h.key(rel, 25).len);
            try testing.expectEqual(Mode.game, h.m.view().mode);
            if (path != .legacy) {
                try testing.expectEqual(0, h.key(kind('e', .repeat), 30).len);
                try testing.expect(!h.anyDown());
                try testing.expectEqual(0, h.key(kind('e', .release), 40).len);
            }
            _ = h.key(press('e'), 50);
            try testing.expect(h.down(.up));
            _ = h.key(named(.escape), 60);
            v = h.m.view();
            try testing.expectEqual(if (path == .legacy) Mode.game else Mode.tui, v.mode);
        }
    }
}

test "game mode menu, legacy: Esc then Space (Alt+Space) opens it; a named Esc closes it" {
    var h: Harness = .init(.{ .path = .legacy });
    _ = h.key(.{ .key = .{ .char = ' ' }, .mods = .{ .alt = true } }, 0);
    try testing.expect(h.m.view().menu != null);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    _ = h.key(named(.escape), 10);
    try testing.expect(h.m.view().menu == null);
    try testing.expectEqual(Mode.game, h.m.view().mode);
}

test "game mode: Space with Ctrl or (kitty) Alt doesn't open the menu" {
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(.{ .key = .{ .char = ' ' }, .mods = .{ .alt = true } }, 0);
    _ = h.key(ctrl(' '), 1);
    try testing.expect(h.m.view().menu == null);
}

test "game mode menu: the mode key chord does nothing; Ctrl-C closes it for the prompt" {
    var h = openInGame(.kitty, false);
    try testing.expectEqual(0, h.key(ctrl(']'), 20).len);
    var v = h.m.view();
    try testing.expect(v.menu != null);
    try testing.expectEqual(Mode.game, v.mode);
    _ = h.key(ctrl('c'), 30);
    v = h.m.view();
    try testing.expect(v.menu == null and v.box != null and !v.box.?.modal);
    try testing.expectEqualStrings(common.ctrl_c_text[0], v.box.?.lines[0]);
    try testing.expectEqual(Mode.game, v.mode);
    try testing.expect(hasQuit(h.key(ctrl('c'), 40)));
}

test "game mode menu: p, . and o act, close the menu and stay in game mode" {
    const cases = [_]struct { u21, Effect }{
        .{ 'p', .{ .engine = .pause } },
        .{ 'o', .toggle_stats },
    };
    for ([_]Path{ .kitty, .legacy }) |path| {
        for (cases) |c| {
            var h = openInGame(path, false);
            const fx = h.key(press(c[0]), 20);
            try testing.expect(has(fx, c[1]));
            const v = h.m.view();
            try testing.expect(v.menu == null);
            try testing.expectEqual(Mode.game, v.mode);
        }
        var h = openInGame(path, false);
        try testing.expect(!has(h.key(press('.'), 20), .{ .engine = .step }));
        h.paused = true;
        _ = h.key(press(' '), 30);
        try testing.expect(has(h.key(press('.'), 40), .{ .engine = .step }));
        try testing.expectEqual(Mode.game, h.m.view().mode);
    }
}

test "game mode menu: a opens the audio menu over game mode; Esc returns to game mode with no menu" {
    for ([_]Path{ .kitty, .legacy }) |path| {
        for ([_]keys.Event{ named(.escape), press(' ') }) |close| {
            var h = openInGame(path, false);
            _ = h.key(press('a'), 20);
            var v = h.m.view();
            try testing.expect(v.audio_menu);
            try testing.expectEqual(Mode.game, v.mode);
            try testing.expect(has(h.key(press('k'), 30), .{ .audio = .volume_up }));
            try testing.expect(has(h.key(press('m'), 40), .{ .audio = .toggle_mute }));
            try testing.expect(!h.anyDown());
            _ = h.key(close, 50);
            v = h.m.view();
            try testing.expect(v.menu == null and !v.audio_menu);
            try testing.expectEqual(Mode.game, v.mode);
            _ = h.key(press('l'), 60);
            try testing.expect(h.down(.a));
        }
    }
}

test "game mode menu: the quit menu and the reset prompt end in game mode with no menu" {
    var h = openInGame(.kitty, false);
    _ = h.key(press('q'), 20);
    try testing.expect(h.m.view().menu != null and h.m.view().box == null);
    try testing.expect(!hasQuit(h.key(press('x'), 30)));
    try testing.expect(!hasQuit(h.key(named(.escape), 35)));
    var v = h.m.view();
    try testing.expect(v.box == null and v.menu == null);
    try testing.expectEqual(Mode.game, v.mode);
    _ = h.key(press('e'), 40);
    try testing.expect(h.down(.up));

    h = openInGame(.legacy, false);
    _ = h.key(press('r'), 20);
    try testing.expect(h.m.view().box.?.modal);
    try testing.expect(has(h.key(named(.enter), 30), .{ .engine = .reset }));
    v = h.m.view();
    try testing.expect(v.box == null and v.menu == null);
    try testing.expectEqual(Mode.game, v.mode);

    h = openInGame(.kitty, false);
    _ = h.key(press('q'), 20);
    try testing.expect(!hasQuit(h.key(named(.enter), 30)));
    try testing.expect(hasQuit(h.key(press('q'), 31)));
}

test "game mode menu over a browser game: e opens the browser and stays in game mode" {
    var h = openInGame(.kitty, true);
    const items = h.m.view().menu.?;
    try testing.expect(menuHas(items, .browser) and !menuHas(items, .game));
    try testing.expectEqual(menu_items_browser_disabled.len, items.len);
    try testing.expect(has(h.key(press('e'), 20), .open_browser));
    const v = h.m.view();
    try testing.expect(v.menu == null);
    try testing.expectEqual(Mode.game, v.mode);
}

test "disabled: Space in TUI mode still opens the menu as before" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    _ = h.key(press(' '), 0);
    try testing.expectEqual(menu_items_disabled.len, h.m.view().menu.?.len);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
}

test "leader: a configured leader opens and closes the menus in both modes, and Space reaches the game" {
    var table = default_mapping;
    try table.addController();
    _ = table.bind(.{ .port = 1, .button = .l }, .{ .char = ' ' });
    for ([_]leader.Key{ .{ .char = ',' }, .{ .function = 1 }, .{ .ctrl = 'g' }, .{ .ctrl_named = .tab } }) |lead| {
        var h: Harness = .init(.{ .path = .kitty, .keys = .{ .leader = lead }, .mapping = &table });
        const press_l = leader.event(lead);
        var release_l = press_l;
        release_l.kind = .release;

        _ = h.key(press_l, 1);
        try testing.expect(h.m.view().menu != null);
        try testing.expectEqual(Mode.game, h.m.view().mode);
        try testing.expectEqual(0, h.key(release_l, 2).len);
        _ = h.key(press_l, 3);
        try testing.expect(h.m.view().menu == null);
        _ = h.key(release_l, 4);
        _ = h.key(press(' '), 5);
        try testing.expect(h.downAt(1, .l));
        _ = h.key(kind(' ', .release), 6);
        try testing.expect(!h.downAt(1, .l));

        _ = h.key(ctrl(']'), 7);
        try testing.expectEqual(Mode.tui, h.m.view().mode);
        try testing.expectEqual(0, h.key(press(' '), 8).len);
        try testing.expect(h.m.view().menu == null);
        _ = h.key(press_l, 9);
        try testing.expect(h.m.view().menu != null);
        _ = h.key(press('a'), 10);
        try testing.expect(h.m.view().audio_menu);
        _ = h.key(press_l, 11);
        try testing.expect(h.m.view().menu == null);
        try testing.expectEqual(Mode.tui, h.m.view().mode);
    }
}

test "leader: it wins over a binding it shadows" {
    var h: Harness = .init(.{ .path = .kitty, .keys = .{ .leader = .{ .char = 'k' } } });
    _ = h.key(press('k'), 1);
    try testing.expect(h.m.view().menu != null);
    try testing.expect(!h.anyDown());
    _ = h.key(press('a'), 2);
    try testing.expect(has(h.key(named(.up), 3), .{ .audio = .volume_up }));
    const fx = h.key(press('k'), 4);
    try testing.expect(!has(fx, .{ .audio = .volume_up }));
    try testing.expect(h.m.view().menu == null);
}

test "notice: shows for its time and lets keys through" {
    var h: Harness = .init(.{ .path = .kitty });
    h.m.showNotice("Leader k shadows: b (game)", 0);
    try testing.expectEqualStrings("Leader k shadows: b (game)", h.m.view().notice.?);
    try testing.expectEqual(@as(?i96, status_notice_ns), h.m.nextDeadline());
    _ = h.key(press('e'), 1);
    try testing.expect(h.down(.up));
    try testing.expect(h.m.view().notice != null);
    try testing.expect(has(h.tickAt(@divExact(status_notice_ns, ms)), .layers_changed));
    try testing.expect(h.m.view().notice == null);
    try testing.expectEqual(@as(?i96, null), h.m.nextDeadline());
}

test "TUI mode pauses the game and game mode resumes it" {
    var h: Harness = .init(.{ .path = .kitty });
    try testing.expect(!h.paused);
    var fx = h.key(named(.escape), 0);
    try testing.expect(has(fx, .{ .engine = .pause }) and h.paused);
    try testing.expect(!h.m.view().held_pause);
    fx = h.key(named(.escape), 10);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expect(has(fx, .{ .engine = .@"resume" }) and !h.paused);
    _ = h.key(ctrl(']'), 20);
    try testing.expect(h.paused);
    _ = h.key(named(.enter), 30);
    try testing.expect(!h.paused);
    fx = h.key(press(' '), 40);
    try testing.expect(!has(fx, .{ .engine = .pause }) and !h.paused);
}

test "p in TUI mode holds the pause into game mode; Space p in game mode toggles both" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    _ = h.key(press('p'), 10);
    try testing.expect(h.m.view().held_pause);
    var fx = h.key(named(.escape), 20);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expect(!has(fx, .{ .engine = .@"resume" }) and h.paused);
    _ = h.key(press(' '), 30);
    fx = h.key(press('p'), 40);
    try testing.expect(has(fx, .{ .engine = .@"resume" }) and !h.paused and !h.m.view().held_pause);
    _ = h.key(press(' '), 50);
    fx = h.key(press('p'), 60);
    try testing.expect(has(fx, .{ .engine = .pause }) and h.paused and h.m.view().held_pause);
    fx = h.key(named(.escape), 70);
    try testing.expect(!has(fx, .{ .engine = .pause }));
    fx = h.key(named(.escape), 80);
    try testing.expect(!has(fx, .{ .engine = .@"resume" }) and h.paused);
    toTui(&h);
    _ = h.key(press('p'), 90);
    try testing.expect(!h.m.view().held_pause);
    _ = h.key(named(.escape), 100);
    try testing.expect(!h.paused);
}

test "a pause or resume from outside acts in either mode, and holds on the return to game mode" {
    var h: Harness = .init(.{ .path = .kitty });
    h.paused = true;
    h.out.clear();
    h.m.pausedOutside(true, &h.out);
    try testing.expect(has(h.out.slice(), .layers_changed) and h.m.view().held_pause);
    toTui(&h);
    var fx = h.key(named(.escape), 10);
    try testing.expect(!has(fx, .{ .engine = .@"resume" }) and h.paused);
    h.paused = false;
    h.m.pausedOutside(false, &h.out);
    try testing.expect(!h.m.view().held_pause);
    toTui(&h);
    try testing.expect(h.paused);
    h.paused = false;
    h.m.pausedOutside(false, &h.out);
    fx = h.key(named(.escape), 20);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expect(!has(fx, .{ .engine = .@"resume" }) and !h.paused and !h.m.view().held_pause);
    toTui(&h);
    h.m.pausedOutside(true, &h.out);
    _ = h.key(named(.escape), 30);
    try testing.expect(h.paused and h.m.view().held_pause);
}

test "p in TUI mode pauses at once a game resumed from outside" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    h.paused = false;
    h.m.pausedOutside(false, &h.out);
    const fx = h.key(press('p'), 10);
    try testing.expect(has(fx, .{ .engine = .pause }) and h.paused and h.m.view().held_pause);
}

test "p is never a direct key in game mode" {
    var h: Harness = .init(.{ .path = .kitty });
    const fx = h.key(press('p'), 0);
    try testing.expect(!has(fx, .{ .engine = .pause }) and !h.paused);
}

test "--paused holds the pause; a new game lets go of it" {
    var h: Harness = .init(.{ .path = .kitty, .paused = true });
    h.paused = true;
    try testing.expect(h.m.view().held_pause);
    toTui(&h);
    _ = h.key(named(.escape), 10);
    try testing.expect(h.paused);
    var m = map.System.retropad.defaults();
    h.m.prepareLaunch("next", &m, false);
    try testing.expect(!h.m.view().held_pause);
}

test "TUI mode: . steps on presses and repeats, not releases" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    try testing.expect(has(h.key(press('.'), 10), .{ .engine = .step }));
    const fx = h.key(kind('.', .repeat), 20);
    try testing.expect(has(fx, .{ .engine = .step }) and has(fx, .force_present));
    try testing.expectEqual(0, h.key(kind('.', .release), 30).len);
    try testing.expectEqual(0, h.key(kind('+', .repeat), 40).len);
}

test "game mode, paused: . steps, held buttons apply to the stepped frame, . never reaches the game" {
    var m = map.System.retropad.defaults();
    _ = m.bind(.{ .port = 0, .button = .a }, .{ .char = '.' });
    var h: Harness = .init(.{ .path = .kitty, .mapping = &m, .paused = true });
    h.paused = true;
    var fx = h.key(press('e'), 0);
    try testing.expect(h.down(.up));
    fx = h.key(press('.'), 10);
    try testing.expect(has(fx, .{ .engine = .step }) and has(fx, .force_present));
    try testing.expect(h.down(.up) and !h.down(.a));
    fx = h.key(kind('.', .repeat), 20);
    try testing.expect(has(fx, .{ .engine = .step }) and !h.down(.a));
    try testing.expectEqual(0, h.key(kind('.', .release), 30).len);
    _ = h.key(kind('e', .release), 40);
    try testing.expect(!h.down(.up));
    _ = h.key(press(' '), 50);
    _ = h.key(press('p'), 60);
    try testing.expect(!h.paused);
    fx = h.key(press('.'), 70);
    try testing.expect(!has(fx, .{ .engine = .step }) and h.down(.a));
    _ = h.key(press(' '), 80);
    _ = h.key(press('p'), 90);
    try testing.expect(h.paused);
    _ = h.key(press('.'), 100);
    try testing.expect(!h.down(.a));
    _ = h.key(kind('.', .release), 110);
    try testing.expect(!h.anyDown());
}

test "game mode, running: an unbound . does nothing" {
    var h: Harness = .init(.{ .path = .kitty });
    try testing.expectEqual(0, h.key(press('.'), 0).len);
}

test "disabled: TUI mode doesn't pause; p pauses and resumes the engine; . steps" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled });
    try testing.expect(!h.paused);
    var fx = h.key(press('p'), 0);
    try testing.expect(has(fx, .{ .engine = .pause }) and h.paused and h.m.view().held_pause);
    try testing.expect(has(h.key(press('.'), 10), .{ .engine = .step }));
    try testing.expect(has(h.key(kind('.', .repeat), 20), .{ .engine = .step }));
    fx = h.key(press('p'), 30);
    try testing.expect(has(fx, .{ .engine = .@"resume" }) and !h.paused and !h.m.view().held_pause);
    try testing.expect(!has(h.key(press('.'), 40), .{ .engine = .step }));
}

test "losing release events holds the pause; a recheck returns to game mode still paused" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .kitty });
    h.out.clear();
    h.m.switchToDisabled(h.paused, &h.out);
    h.apply();
    try testing.expect(h.paused and h.m.view().held_pause);
    _ = h.key(press('x'), 10);
    h.recheck = true;
    _ = h.key(press('i'), 20);
    try testing.expectEqual(Mode.game, h.m.view().mode);
    try testing.expect(h.paused);
}

fn stateFx(fx: []const Effect) ?StateCmd {
    for (fx) |e| if (e == .state) return e.state;
    return null;
}

test "state menus: Space s and Space l open them in both modes; a slot key acts and returns to the mode" {
    for ([_]Mode{ .game, .tui }) |mode| for ([_]StateDir{ .save, .load }) |dir| {
        var h: Harness = .init(.{ .path = .kitty });
        if (mode == .tui) toTui(&h);
        const was_paused = h.paused;
        _ = h.key(press(' '), 10);
        var fx = h.key(press(if (dir == .save) 's' else 'l'), 20);
        try testing.expect(has(fx, .{ .state = .read_slots }) and has(fx, .layers_changed));
        var v = h.m.view();
        try testing.expectEqual(dir, v.state_menu.?);
        try testing.expectEqual(state_items.len, v.menu.?.len);
        try testing.expect(!v.audio_menu);
        try testing.expectEqual(was_paused, h.paused);
        fx = h.key(press('3'), 30);
        try testing.expectEqual(if (dir == .save) StateCmd{ .save_slot = 3 } else StateCmd{ .load_slot = 3 }, stateFx(fx).?);
        v = h.m.view();
        try testing.expect(v.menu == null and v.state_menu == null);
        try testing.expectEqual(mode, v.mode);
        try testing.expectEqual(was_paused, h.paused);
    };
}

test "state menus: e opens the explorer; other keys do nothing and leave the menu open" {
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(press(' '), 0);
    _ = h.key(press('l'), 1);
    for ([_]keys.Event{ press('0'), press('p'), press('q'), ctrl('3'), named(.up) }) |e|
        try testing.expectEqual(0, h.key(e, 2).len);
    try testing.expectEqual(StateDir.load, h.m.view().state_menu.?);
    try testing.expectEqual(StateCmd{ .open_explorer = .load }, stateFx(h.key(press('e'), 3)).?);
    try testing.expect(h.m.view().menu == null);
    _ = h.key(press(' '), 4);
    _ = h.key(press('s'), 5);
    try testing.expectEqual(StateCmd{ .open_explorer = .save }, stateFx(h.key(press('E'), 6)).?);
}

test "state menus: Esc and the leader back out one layer; Ctrl-C closes them for the prompt" {
    for ([_]keys.Event{ named(.escape), press(' ') }) |back| {
        var h: Harness = .init(.{ .path = .kitty });
        toTui(&h);
        _ = h.key(press(' '), 10);
        _ = h.key(press('s'), 20);
        _ = h.key(back, 30);
        const v = h.m.view();
        try testing.expect(v.menu == null and v.state_menu == null);
        try testing.expectEqual(Mode.tui, v.mode);
    }
    var h: Harness = .init(.{ .path = .kitty });
    _ = h.key(press(' '), 0);
    _ = h.key(press('l'), 1);
    _ = h.key(ctrl('c'), 2);
    const v = h.m.view();
    try testing.expect(v.menu == null and v.state_menu == null and v.box != null);
}

test "state menus: s and l are menu-only, and in every menu variant" {
    var h: Harness = .init(.{ .path = .kitty });
    toTui(&h);
    try testing.expectEqual(0, h.key(press('s'), 10).len);
    try testing.expectEqual(0, h.key(press('l'), 20).len);
    try testing.expect(h.m.view().menu == null);
    for ([_][]const MenuItem{ &menu_items, &menu_items_disabled, &menu_items_browser, &menu_items_browser_disabled }) |items| {
        try testing.expect(menuHas(items, .save_menu) and menuHas(items, .load_menu));
    }
}

test "quick keys: act at once in game and TUI mode, on presses only, and never reach the game" {
    for ([_]Mode{ .game, .tui }) |mode| {
        var h: Harness = .init(.{ .path = .kitty });
        if (mode == .tui) toTui(&h);
        _ = h.key(press('e'), 5);
        var fx = h.key(ctrl('s'), 10);
        try testing.expectEqual(StateCmd.quick_save, stateFx(fx).?);
        try testing.expectEqual(mode == .game, h.down(.up));
        fx = h.key(ctrl('l'), 20);
        try testing.expectEqual(StateCmd.quick_load, stateFx(fx).?);
        try testing.expectEqual(0, h.key(ctrlAs('s', .repeat), 30).len);
        try testing.expectEqual(0, h.key(ctrlAs('s', .release), 40).len);
        try testing.expectEqual(mode, h.m.view().mode);
    }
}

test "quick keys: configurable; a modal box or an open menu takes them" {
    var h: Harness = .init(.{ .path = .kitty, .keys = .{ .quick_save = .{ .function = 5 }, .quick_load = .{ .function = 9 } } });
    try testing.expect(stateFx(h.key(ctrl('s'), 0)) == null);
    try testing.expectEqual(StateCmd.quick_save, stateFx(h.key(named(.f5), 1)).?);
    try testing.expectEqual(StateCmd.quick_load, stateFx(h.key(named(.f9), 2)).?);
    _ = h.key(press(' '), 3);
    _ = h.key(press('r'), 4);
    try testing.expect(stateFx(h.key(named(.f5), 5)) == null);
    try testing.expect(h.m.view().box == null);
    _ = h.key(press(' '), 6);
    try testing.expect(stateFx(h.key(named(.f5), 7)) == null);
    const lv = logs.quiet();
    defer logs.restore(lv);
    var d: Harness = .init(.{ .path = .disabled });
    try testing.expectEqual(StateCmd.quick_save, stateFx(d.key(ctrl('s'), 0)).?);
}

const of_session: Config = .{ .path = .kitty, .of_session = true };

test "of a session: a switch asks for the mode, and pauses nothing by itself" {
    var h: Harness = .init(of_session);
    _ = h.key(press('l'), 0);
    try testing.expect(h.down(.a));
    var fx = h.key(named(.escape), 1);
    try testing.expect(has(fx, .{ .set_mode = .{ .mode = .tui } }) and !Effects.hasTag(fx, .engine));
    try testing.expect(!h.anyDown());
    h.paused = true;
    fx = h.key(press('p'), 2);
    try testing.expect(has(fx, .{ .set_mode = .{ .mode = .tui, .stay_paused = true } }) and !Effects.hasTag(fx, .engine));
    fx = h.key(press('p'), 3);
    try testing.expect(has(fx, .{ .set_mode = .{ .mode = .tui, .stay_paused = false } }));
    fx = h.key(press('i'), 4);
    try testing.expect(has(fx, .{ .set_mode = .{ .mode = .game } }) and !Effects.hasTag(fx, .engine));
}

test "of a session: another client's switch releases the keys, which act once pressed again" {
    var h: Harness = .init(of_session);
    _ = h.key(press('l'), 0);
    h.m.follow(.tui, false);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    try testing.expect(!h.anyDown());
    h.m.follow(.game, true);
    try testing.expect(h.m.view().mode == .game and h.m.view().held_pause);
    try testing.expectEqual(0, h.key(kind('l', .repeat), 1).len);
    try testing.expectEqual(0, h.key(kind('l', .release), 2).len);
    _ = h.key(press('l'), 3);
    try testing.expect(h.down(.a));
}

test "of a session: without key releases it stays in TUI mode, whatever the session's is" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var h: Harness = .init(.{ .path = .disabled, .of_session = true });
    h.m.follow(.game, false);
    try testing.expectEqual(Mode.tui, h.m.view().mode);
    try testing.expect(has(h.key(press('p'), 0), .{ .engine = .pause }));

    h = .init(of_session);
    h.out.clear();
    h.m.switchToDisabled(false, &h.out);
    try testing.expect(has(h.out.slice(), .{ .can_play = false }) and !has(h.out.slice(), .{ .engine = .pause }));
    _ = h.key(press('z'), 1);
    h.recheck = true;
    const fx = h.key(press('i'), 2);
    try testing.expect(has(fx, .{ .can_play = true }) and has(fx, .{ .set_mode = .{ .mode = .game } }));
}

test "the prompt before ending a session that others show: only Enter ends it" {
    var h: Harness = .init(of_session);
    for ([_]struct { keys.Event, bool }{ .{ named(.escape), false }, .{ press('x'), false }, .{ named(.enter), true } }) |c| {
        h.out.clear();
        h.m.askEndForAll(2, &h.out);
        const box = h.m.view().box.?;
        try testing.expectEqualStrings("2 other clients show this session. End it for everyone?", box.lines[0]);
        try testing.expect(box.modal);
        try testing.expectEqual(c[1], has(h.key(c[0], 0), .end_for_all));
        try testing.expect(h.m.view().box == null and h.m.view().mode == .game);
    }
    h.m.askEndForAll(1, &h.out);
    try testing.expectEqualStrings("1 other client shows this session. End it for everyone?", h.m.view().box.?.lines[0]);
    _ = h.key(ctrl('c'), 1);
    try testing.expectEqualStrings(common.ctrl_c_text[0], h.m.view().box.?.lines[0]);
}

test "a held notice stays until it is taken away" {
    var h: Harness = .init(of_session);
    h.m.holdNotice("Saving…");
    try testing.expectEqual(null, h.m.nextDeadline());
    _ = h.tickAt(1000 * std.time.ms_per_s);
    try testing.expectEqualStrings("Saving…", h.m.view().notice.?);
    h.m.holdNotice(null);
    try testing.expectEqual(null, h.m.view().notice);
}

test "watching: no game mode, no key for the core, and only what applies in the menu" {
    var h: Harness = .init(of_session);
    h.m.watch();
    h.m.follow(.game, true);
    for ([_]keys.Event{ press('l'), press('i'), named(.enter), named(.escape), ctrl(']') }) |e| try testing.expectEqual(0, h.key(e, 0).len);
    try testing.expect(h.m.view().watching and !h.m.view().held_pause);
    try testing.expect(has(h.key(press('p'), 1), .{ .engine = .pause }));
    try testing.expect(has(h.key(press('p'), 2), .{ .engine = .@"resume" }));
    _ = h.key(press(' '), 3);
    try testing.expect(!h.paused);
    for (h.m.view().menu.?) |item| try testing.expect(item.action != .game and item.action != .controls and item.action != .save_menu and item.action != .reset);
    _ = h.key(press('q'), 4);
    try testing.expectEqual(session_items.len, h.m.view().menu.?.len);
    try testing.expect(has(h.key(press('x'), 5), .end_session));
    _ = h.key(press(' '), 6);
    _ = h.key(press('q'), 7);
    try testing.expect(has(h.key(press('d'), 8), .detach));
}
