//! The controls screen's state machine (item 11): `keys.Input` in, `Effect`s
//! out, in `Browser`'s style. A tree: the system list, then a system's view
//! (controllers as tabs, a row per button), with the binding prompt, a
//! confirmation, help or an error box over it.
//!
//! It edits the session's mappings in the `Store` it is given (pure: no
//! I/O) and says which system changed (`changed`), so the host applies it
//! to a running game and saves `controls.lua`.
//!
//! Layers, bottom to top (D15), each backed out of by Esc: the system list,
//! the system view, then at most one overlay (the binding prompt, a
//! confirmation, help, an error box). The leader closes the screen from
//! every layer but the prompt, where it is a key like any other (refused as
//! reserved). Ctrl-C closes the screen from every layer and is handed on,
//! so it reaches the quit confirmation of the layer beneath.
//!
//! Keys are dispatched only through the tables (`common_keys`, `list_keys`,
//! `view_keys`, `prompt_keys`, `help_keys`), which help is generated from.

const std = @import("std");
const Writer = std.Io.Writer;
const keys = @import("../term/keys.zig");
const keyname = @import("../config/keyname.zig");
const leader = @import("../play/leader.zig");
const Browser = @import("../browse/Browser.zig");
const map = @import("map.zig");
const Store = @import("Store.zig");

const log = std.log.scoped(.controls);

const Screen = @This();

pub const KeySpec = Browser.KeySpec;

pub const Config = struct {
    /// `input.leader`: closes the screen; never bindable.
    leader: leader.Key = .space,
    /// `input.mode_key`: never bindable.
    mode_key: leader.Key = .ctrl_bracket,
    /// `input.quick_save` and `input.quick_load`: never bindable.
    quick_save: leader.Key = .{ .ctrl = 's' },
    quick_load: leader.Key = .{ .ctrl = 'l' },

    fn reserved(c: Config) keyname.Reserved {
        return .{ .leader = c.leader, .mode_key = c.mode_key, .quick_save = c.quick_save, .quick_load = c.quick_load };
    }
};

pub const not_saved_text = "--no-config: remaps here last only until temui quits";
pub const not_required_text = "config.lua doesn't require \"controls\": remaps here last only until temui quits";
pub const overridden_text = "config.lua overrides controls.lua";
pub const chord_text = "chords can't be bound: press the key alone";

pub const Effect = union(enum) {
    /// Anything shown changed: redraw.
    redraw,
    /// The system's mapping changed in the store: apply it to a running
    /// game of the system, and save.
    changed: map.System,
    /// The screen closed: return to where it was opened.
    closed,
    /// Ctrl-C closed the screen: hand the key to the layer beneath.
    handoff: keys.Event,
};

pub const Effects = struct {
    buf: [8]Effect = undefined,
    len: usize = 0,

    pub fn push(e: *Effects, x: Effect) void {
        std.debug.assert(e.len < e.buf.len);
        e.buf[e.len] = x;
        e.len += 1;
    }

    pub fn slice(e: *const Effects) []const Effect {
        return e.buf[0..e.len];
    }

    pub fn clear(e: *Effects) void {
        e.len = 0;
    }
};

// ---- Key tables --------------------------------------------------------

pub const Action = enum {
    down,
    up,
    page_down,
    page_up,
    first,
    last,
    /// Into the selected system.
    open,
    /// Up to the system list.
    parent,
    prev_tab,
    next_tab,
    /// The binding prompt.
    bind,
    clear,
    add,
    remove,
    reset,
    help,
    /// The leader: close the screen.
    close,
    /// Esc: back out one layer.
    back,
    /// Enter in the prompt: move a key bound elsewhere here.
    accept,
    /// Ctrl-C: close, and hand it on.
    ctrl_c,
};

pub const Binding = struct {
    keys: []const KeySpec,
    label: []const u8,
    action: Action,

    /// The keys, as help lists them: `j ↓`.
    pub fn writeKeys(b: Binding, lead: leader.Key, w: *Writer) Writer.Error!void {
        for (b.keys, 0..) |k, i| {
            if (i > 0) try w.writeByte(' ');
            try k.write(lead, w);
        }
    }
};

/// Keys every layer takes, ahead of its own table.
pub const common_keys = [_]Binding{
    .{ .keys = &.{.{ .ctrl = 'c' }}, .label = "close, and quit (twice, or Enter at the prompt)", .action = .ctrl_c },
};

/// The system list.
pub const list_keys = [_]Binding{
    .{ .keys = &.{ .{ .char = 'j' }, .{ .named = .down } }, .label = "down", .action = .down },
    .{ .keys = &.{ .{ .char = 'k' }, .{ .named = .up } }, .label = "up", .action = .up },
    .{ .keys = &.{ .{ .char = 'l' }, .{ .named = .right }, .{ .named = .enter } }, .label = "open the system", .action = .open },
    .{ .keys = &.{.{ .char = '?' }}, .label = "help", .action = .help },
    .{ .keys = &.{.leader}, .label = "close", .action = .close },
    .{ .keys = &.{.{ .named = .escape }}, .label = "close", .action = .back },
};

/// A system's view: controller tabs and button rows.
pub const view_keys = [_]Binding{
    .{ .keys = &.{ .{ .char = 'j' }, .{ .named = .down } }, .label = "down", .action = .down },
    .{ .keys = &.{ .{ .char = 'k' }, .{ .named = .up } }, .label = "up", .action = .up },
    .{ .keys = &.{ .{ .char = 'H' }, .{ .shift_named = .tab } }, .label = "previous controller", .action = .prev_tab },
    .{ .keys = &.{ .{ .char = 'L' }, .{ .named = .tab } }, .label = "next controller", .action = .next_tab },
    .{ .keys = &.{.{ .named = .enter }}, .label = "bind the button to a key", .action = .bind },
    .{ .keys = &.{ .{ .named = .backspace }, .{ .named = .delete } }, .label = "unbind the button", .action = .clear },
    .{ .keys = &.{.{ .char = 'a' }}, .label = "add a controller", .action = .add },
    .{ .keys = &.{.{ .char = 'd' }}, .label = "remove the last controller", .action = .remove },
    .{ .keys = &.{.{ .char = 'R' }}, .label = "reset the system to the built-in controls", .action = .reset },
    .{ .keys = &.{ .{ .char = 'h' }, .{ .named = .left } }, .label = "the system list", .action = .parent },
    .{ .keys = &.{.{ .char = '?' }}, .label = "help", .action = .help },
    .{ .keys = &.{.leader}, .label = "close", .action = .close },
    .{ .keys = &.{.{ .named = .escape }}, .label = "the system list", .action = .back },
};

/// The binding prompt. Any other key is the one bound.
pub const prompt_keys = [_]Binding{
    .{ .keys = &.{.{ .named = .enter }}, .label = "move a key bound elsewhere here (when asked)", .action = .accept },
    .{ .keys = &.{.{ .named = .escape }}, .label = "cancel", .action = .back },
};

/// The help box: it scrolls.
pub const help_keys = [_]Binding{
    .{ .keys = &.{ .{ .char = 'j' }, .{ .named = .down } }, .label = "scroll down", .action = .down },
    .{ .keys = &.{ .{ .char = 'k' }, .{ .named = .up } }, .label = "scroll up", .action = .up },
    .{ .keys = &.{ .{ .named = .page_down }, .{ .ctrl = 'd' } }, .label = "page down", .action = .page_down },
    .{ .keys = &.{ .{ .named = .page_up }, .{ .ctrl = 'u' } }, .label = "page up", .action = .page_up },
    .{ .keys = &.{ .{ .char = 'g' }, .{ .named = .home } }, .label = "top", .action = .first },
    .{ .keys = &.{ .{ .char = 'G' }, .{ .named = .end } }, .label = "bottom", .action = .last },
    .{ .keys = &.{ .{ .char = '?' }, .{ .named = .escape }, .{ .named = .enter } }, .label = "close help", .action = .back },
};

pub fn actionFor(table: []const Binding, e: keys.Event) ?Action {
    for (table) |b| for (b.keys) |k| if (k.matches(e)) return b.action;
    return null;
}

pub const HelpSection = struct {
    title: []const u8,
    bindings: []const Binding,
};

/// The help box's contents, in order.
pub const help_sections = [_]HelpSection{
    .{ .title = "Systems", .bindings = &(list_keys ++ common_keys) },
    .{ .title = "Controllers", .bindings = &view_keys },
    .{ .title = "Binding prompt (Enter): press the key to bind", .bindings = &prompt_keys },
    .{ .title = "Help (?)", .bindings = &help_keys },
};

// ---- State -------------------------------------------------------------

pub const Layer = enum { list, view };

pub const Confirm = enum {
    /// Remove the last controller, which has bindings.
    remove,
    reset,
};

pub const Prompt = struct {
    slot: map.Slot,
    /// The key pressed is bound elsewhere in the system: Enter moves it.
    move: ?struct { key: keys.Key, from: map.Slot } = null,
};

pub const Overlay = union(enum) {
    prompt: Prompt,
    confirm: Confirm,
    help,
    /// `err_lines`; any key closes it.
    err,
};

const max_err_lines = 4;

config: Config,
store: *Store,
is_open: bool = false,
layer: Layer = .list,
/// The selected system in the list, and the view's system.
system: map.System = .snes,
/// The view's controller (0-based).
tab: u8 = 0,
/// The view's button row, an index into `system.buttons()`.
row: u8 = 0,
overlay: ?Overlay = null,
/// The help box's first line shown; the view clamps it.
help_scroll: usize = 0,
/// Rows a page of help scrolls.
page_rows: usize = 1,
/// A message for the status line (or the prompt's refusal), until the next
/// key.
msg_buf: [256]u8 = undefined,
msg_len: usize = 0,
err_buf: [1024]u8 = undefined,
err_lines: [max_err_lines][]const u8 = undefined,
err_len: usize = 0,

pub fn init(config: Config, store: *Store) Screen {
    return .{ .config = config, .store = store };
}

// ---- The host's calls --------------------------------------------------

/// Opens the screen: at `at`'s view (over a game), else at the system list.
pub fn open(s: *Screen, at: ?map.System, out: *Effects) void {
    s.is_open = true;
    s.overlay = null;
    s.msg_len = 0;
    s.layer = .list;
    if (at) |sys| s.openSystem(sys);
    log.info("controls opened at {s}", .{if (at) |sys| @tagName(sys) else "the system list"});
    out.push(.redraw);
}

/// An error box with `lines` (copied, cut to fit); any key closes it.
pub fn showError(s: *Screen, lines: []const []const u8, out: *Effects) void {
    var w: Writer = .fixed(&s.err_buf);
    var n: usize = 0;
    for (lines[0..@min(lines.len, max_err_lines)]) |l| {
        const start = w.end;
        const room = w.buffer.len - w.end;
        w.writeAll(l[0..utf8Cut(l, room)]) catch unreachable; // cut to fit
        s.err_lines[n] = w.buffered()[start..];
        n += 1;
    }
    s.err_len = n;
    s.overlay = .err;
    out.push(.redraw);
}

/// Help scrolls by `rows` a page.
pub fn setPageRows(s: *Screen, rows: usize) void {
    s.page_rows = @max(rows, 1);
}

/// The help box shows `max + 1` positions: keeps the scroll in them.
pub fn clampHelpScroll(s: *Screen, max: usize) void {
    s.help_scroll = @min(s.help_scroll, max);
}

// ---- What the view shows -----------------------------------------------

pub fn mapping(s: *const Screen) *const map.Mapping {
    return s.store.mapping(s.system);
}

pub fn slot(s: *const Screen) map.Slot {
    return .{ .port = s.tab, .button = s.system.buttons()[s.row] };
}

/// The message until the next key: a refusal, a note.
pub fn message(s: *const Screen) ?[]const u8 {
    return if (s.msg_len > 0) s.msg_buf[0..s.msg_len] else null;
}

pub fn errLines(s: *const Screen) []const []const u8 {
    return s.err_lines[0..s.err_len];
}

/// The warning line: remaps won't be saved, or won't apply next start.
pub fn warning(s: *const Screen) ?[]const u8 {
    if (s.store.path == null) return not_saved_text;
    if (!s.store.required) return not_required_text;
    return null;
}

/// The prompt box's first line: "Press a key for controller 1 A · Esc
/// cancels", or the move question.
pub fn writePrompt(s: *const Screen, w: *Writer) Writer.Error!void {
    const p = s.overlay.?.prompt;
    if (p.move) |m| {
        try writeKeyQuoted(m.key, w);
        try w.writeAll(" is ");
        try writeSlot(m.from, w);
        try w.writeAll(". Enter: move it here · Esc: cancel");
        return;
    }
    try w.writeAll("Press a key for ");
    try writeSlot(p.slot, w);
    try w.writeAll(" · Esc cancels");
}

/// The confirmation's question (`Modes.confirm_hint` follows it).
pub fn writeConfirm(s: *const Screen, w: *Writer) Writer.Error!void {
    switch (s.overlay.?.confirm) {
        .remove => try w.print("Remove controller {d} and its bindings?", .{s.mapping().len}),
        .reset => try w.print("Reset {s} to the built-in controls, taking it out of controls.lua?", .{systemLabel(s.system)}),
    }
}

pub fn systemLabel(sys: map.System) []const u8 {
    return switch (sys) {
        .snes => "SNES",
        .nes => "NES",
        .gb => "Game Boy",
        .retropad => "RetroPad",
    };
}

pub fn buttonLabel(b: map.Button) []const u8 {
    return switch (b) {
        .up => "Up",
        .down => "Down",
        .left => "Left",
        .right => "Right",
        .a => "A",
        .b => "B",
        .x => "X",
        .y => "Y",
        .l => "L",
        .r => "R",
        .start => "Start",
        .select => "Select",
        .l2 => "L2",
        .r2 => "R2",
        .l3 => "L3",
        .r3 => "R3",
    };
}

/// "controller 1 A".
pub fn writeSlot(sl: map.Slot, w: *Writer) Writer.Error!void {
    try w.print("controller {d} {s}", .{ sl.port + 1, buttonLabel(sl.button) });
}

/// How a button row names its key: `l`, `;`, `Space`, `Enter`, `↑`, `F5`,
/// `Left Shift`.
pub fn writeKey(k: keys.Key, w: *Writer) Writer.Error!void {
    switch (k) {
        .char => |c| if (c == ' ')
            try w.writeAll("Space")
        else if (c > ' ' and c != 0x7f and !(c >= 0x80 and c < 0xa0))
            try w.print("{u}", .{c})
        else
            try w.print("U+{X:0>4}", .{c}),
        .named => |n| try w.writeAll(switch (n) {
            .enter => "Enter",
            .tab => "Tab",
            .backspace => "Backspace",
            .escape => "Esc",
            .up => "↑",
            .down => "↓",
            .left => "←",
            .right => "→",
            .home => "Home",
            .end => "End",
            .page_up => "PgUp",
            .page_down => "PgDn",
            .insert => "Insert",
            .delete => "Delete",
            .left_shift => "Left Shift",
            .right_shift => "Right Shift",
            .left_ctrl => "Left Ctrl",
            .right_ctrl => "Right Ctrl",
            .left_alt => "Left Alt",
            .right_alt => "Right Alt",
            .left_super => "Left Super",
            .right_super => "Right Super",
            .caps_lock => "Caps Lock",
            else => {
                const i = @backingInt(n) - @backingInt(keys.Named.f1);
                return w.print("F{d}", .{i + 1});
            },
        }),
    }
}

/// As `writeKey`, a single character in quotes, for messages: `"k"`.
pub fn writeKeyQuoted(k: keys.Key, w: *Writer) Writer.Error!void {
    if (k == .char and k.char != ' ') {
        try w.writeByte('"');
        try writeKey(k, w);
        return w.writeByte('"');
    }
    try writeKey(k, w);
}

// ---- Input -------------------------------------------------------------

pub fn handle(s: *Screen, input: keys.Input, out: *Effects) void {
    if (!s.is_open) return;
    const e = switch (input) {
        .focus => return,
        .key => |e| e,
    };
    if (e.kind == .release) return;

    if (actionFor(&common_keys, e)) |_| {
        if (e.kind == .press) s.ctrlC(e, out);
        return;
    }
    if (s.overlay) |o| if (o == .prompt) return s.promptKey(e, out);
    if (e.key == .named and e.key.named.isModifier()) return;

    const had_msg = s.msg_len > 0;
    if (e.kind == .press) s.msg_len = 0;
    defer if (had_msg and s.msg_len == 0) out.push(.redraw);

    if (leader.matches(s.config.leader, e)) {
        if (e.kind == .press) s.close(out);
        return;
    }
    if (s.overlay) |o| switch (o) {
        .help => return s.helpKey(e, out),
        .confirm => |c| return if (e.kind == .press) s.confirmKey(c, e, out),
        .err => return if (e.kind == .press) s.closeOverlay(out),
        .prompt => unreachable,
    };
    const table: []const Binding = switch (s.layer) {
        .list => &list_keys,
        .view => &view_keys,
    };
    const a = actionFor(table, e) orelse return;
    if (e.kind == .repeat and !repeats(a)) return;
    s.run(a, out);
}

fn repeats(a: Action) bool {
    return switch (a) {
        .down, .up, .page_down, .page_up => true,
        else => false,
    };
}

fn run(s: *Screen, a: Action, out: *Effects) void {
    switch (a) {
        .down => s.move(1, out),
        .up => s.move(-1, out),
        .open => {
            s.openSystem(s.system);
            out.push(.redraw);
        },
        .parent => s.toList(out),
        .back => switch (s.layer) {
            .list => s.close(out),
            .view => s.toList(out),
        },
        .prev_tab => if (s.tab > 0) {
            s.tab -= 1;
            out.push(.redraw);
        },
        .next_tab => if (s.tab + 1 < s.mapping().len) {
            s.tab += 1;
            out.push(.redraw);
        },
        .bind => {
            s.overlay = .{ .prompt = .{ .slot = s.slot() } };
            out.push(.redraw);
        },
        .clear => s.clearSelected(out),
        .add => s.add(out),
        .remove => s.remove(out),
        .reset => {
            s.overlay = .{ .confirm = .reset };
            out.push(.redraw);
        },
        .help => {
            s.help_scroll = 0;
            s.overlay = .help;
            out.push(.redraw);
        },
        .close => s.close(out),
        .page_down, .page_up, .first, .last, .accept, .ctrl_c => unreachable, // not in these tables
    }
}

fn openSystem(s: *Screen, sys: map.System) void {
    if (s.layer != .view or s.system != sys) {
        s.tab = 0;
        s.row = 0;
    }
    s.system = sys;
    s.layer = .view;
}

fn toList(s: *Screen, out: *Effects) void {
    s.layer = .list;
    out.push(.redraw);
}

fn close(s: *Screen, out: *Effects) void {
    s.is_open = false;
    s.overlay = null;
    s.msg_len = 0;
    log.info("controls closed", .{});
    out.push(.closed);
}

fn closeOverlay(s: *Screen, out: *Effects) void {
    s.overlay = null;
    out.push(.redraw);
}

fn ctrlC(s: *Screen, e: keys.Event, out: *Effects) void {
    log.info("controls closed (Ctrl-C)", .{});
    s.close(out);
    out.push(.{ .handoff = e });
}

fn move(s: *Screen, delta: i8, out: *Effects) void {
    switch (s.layer) {
        .list => {
            const n: i8 = @intCast(std.enums.values(map.System).len);
            const i = std.math.clamp(@as(i8, @intCast(@backingInt(s.system))) + delta, 0, n - 1);
            const next: map.System = @fromBackingInt(@intCast(i));
            if (next == s.system) return;
            s.system = next;
        },
        .view => {
            const n: i8 = @intCast(s.system.buttons().len);
            const i = std.math.clamp(@as(i8, @intCast(s.row)) + delta, 0, n - 1);
            if (i == s.row) return;
            s.row = @intCast(i);
        },
    }
    out.push(.redraw);
}

fn helpKey(s: *Screen, e: keys.Event, out: *Effects) void {
    const a = actionFor(&help_keys, e) orelse return;
    if (e.kind == .repeat and !repeats(a)) return;
    const old = s.help_scroll;
    switch (a) {
        .down => s.help_scroll +|= 1,
        .up => s.help_scroll -|= 1,
        .page_down => s.help_scroll +|= s.page_rows,
        .page_up => s.help_scroll -|= s.page_rows,
        .first => s.help_scroll = 0,
        // The view clamps it to the last page.
        .last => s.help_scroll = std.math.maxInt(usize),
        .back => return s.closeOverlay(out),
        else => unreachable,
    }
    if (s.help_scroll != old) out.push(.redraw);
}

fn confirmKey(s: *Screen, c: Confirm, e: keys.Event, out: *Effects) void {
    s.overlay = null;
    out.push(.redraw);
    const enter = e.key == .named and e.key.named == .enter and !e.mods.chord();
    if (!enter) {
        log.info("{t} cancelled", .{c});
        return;
    }
    switch (c) {
        .remove => s.removeNow(out),
        .reset => s.resetNow(out),
    }
}

// ---- Edits -------------------------------------------------------------

fn apply(s: *Screen, m: map.Mapping, out: *Effects) void {
    s.store.set(s.system, m);
    out.push(.{ .changed = s.system });
    out.push(.redraw);
}

fn clearSelected(s: *Screen, out: *Effects) void {
    const sl = s.slot();
    if (s.mapping().get(sl) == null) return;
    var m = s.mapping().*;
    m.clear(sl);
    log.info("{t}: controller {d} {t} unbound", .{ s.system, sl.port + 1, sl.button });
    s.apply(m, out);
}

fn add(s: *Screen, out: *Effects) void {
    var m = s.mapping().*;
    m.addController() catch {
        s.setMsg("{s} has at most {d} controllers", .{ systemLabel(s.system), s.system.maxCount() });
        out.push(.redraw);
        return;
    };
    s.tab = m.len - 1;
    log.info("{t}: controller {d} added", .{ s.system, m.len });
    s.apply(m, out);
}

fn remove(s: *Screen, out: *Effects) void {
    const m = s.mapping();
    if (m.len <= 1) {
        s.setMsg("controller 1 can't be removed", .{});
        out.push(.redraw);
        return;
    }
    if (m.controllers[m.len - 1].bound()) {
        s.overlay = .{ .confirm = .remove };
        out.push(.redraw);
        return;
    }
    s.removeNow(out);
}

fn removeNow(s: *Screen, out: *Effects) void {
    var m = s.mapping().*;
    m.removeLast() catch return;
    if (s.tab >= m.len) s.tab = m.len - 1;
    log.info("{t}: controller {d} removed", .{ s.system, m.len + 1 });
    s.apply(m, out);
}

fn resetNow(s: *Screen, out: *Effects) void {
    const config_sets = s.store.reset(s.system);
    if (s.tab >= s.mapping().len) s.tab = s.mapping().len - 1;
    log.info("{t}: reset", .{s.system});
    if (config_sets)
        s.setMsg("config.lua sets {s} itself: its value applies from the next start", .{systemLabel(s.system)})
    else
        s.setMsg("{s}: back to the built-in controls", .{systemLabel(s.system)});
    out.push(.{ .changed = s.system });
    out.push(.redraw);
}

// ---- The binding prompt ------------------------------------------------

fn promptKey(s: *Screen, e: keys.Event, out: *Effects) void {
    // Repeats are of a key held into the prompt (the Enter that opened it).
    if (e.kind != .press) return;
    const p = &s.overlay.?.prompt;
    if (actionFor(&prompt_keys, e)) |a| switch (a) {
        .back => {
            s.msg_len = 0;
            return s.closeOverlay(out);
        },
        .accept => if (p.move) |m| {
            s.msg_len = 0;
            return s.bindNow(p.slot, m.key, out);
        },
        else => unreachable,
    };
    s.capture(e, out);
}

/// A key pressed in the prompt: bound, refused with the reason, or asked
/// about when it is bound elsewhere.
fn capture(s: *Screen, e: keys.Event, out: *Effects) void {
    const p = &s.overlay.?.prompt;
    out.push(.redraw);
    p.move = null;
    s.msg_len = 0;
    const k: keys.Key = switch (e.key) {
        .char => |c| .{ .char = keys.lower(c) },
        .named => e.key,
    };
    const modifier = k == .named and k.named.isModifier();
    if (e.mods.chord() and !modifier) return s.setMsg(chord_text, .{});
    if (keyname.bindable(k)) |why| return s.setMsg("{f}: {s}", .{ quoted(k), why });
    if (keyname.reservedWhy(k, s.config.reserved())) |why|
        return s.setMsg("{f} can't be bound: it is {s}", .{ quoted(k), why });
    if (s.mapping().find(k)) |at| {
        if (at.port == p.slot.port and at.button == p.slot.button) {
            s.overlay = null;
            return;
        }
        p.move = .{ .key = k, .from = at };
        return;
    }
    s.bindNow(p.slot, k, out);
}

fn bindNow(s: *Screen, sl: map.Slot, k: keys.Key, out: *Effects) void {
    var m = s.mapping().*;
    const displaced = m.bind(sl, k);
    s.overlay = null;
    log.info("{t}: controller {d} {t} bound to {f}{s}", .{ s.system, sl.port + 1, sl.button, keyname.gameFmt(k), if (displaced != null) " (moved)" else "" });
    s.apply(m, out);
}

fn quoted(k: keys.Key) std.fmt.Alt(keys.Key, writeKeyQuoted) {
    return .{ .data = k };
}

fn setMsg(s: *Screen, comptime fmt: []const u8, args: anytype) void {
    var w: Writer = .fixed(&s.msg_buf);
    // The messages are short; one cut short is still shown.
    w.print(fmt, args) catch {};
    s.msg_len = w.end;
}

/// The longest prefix of `str` of at most `max` bytes that ends on a code
/// point boundary.
fn utf8Cut(str: []const u8, max: usize) usize {
    if (str.len <= max) return str.len;
    var n = max;
    while (n > 0 and (str[n] & 0xc0) == 0x80) n -= 1;
    return n;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const ConfigFile = @import("../config/Config.zig");

const Harness = struct {
    cfg: ConfigFile = .{},
    store: Store = undefined,
    screen: Screen = undefined,
    out: Effects = .{},

    /// Heap-allocated: the screen points into it.
    fn create(config: Config) !*Harness {
        const h = try testing.allocator.create(Harness);
        h.* = .{};
        h.store = .init(&h.cfg, "/nonexistent/controls.lua");
        h.store.required = true;
        h.screen = .init(config, &h.store);
        return h;
    }

    fn destroy(h: *Harness) void {
        testing.allocator.destroy(h);
    }

    fn press(h: *Harness, e: keys.Event) []const Effect {
        h.out.clear();
        h.screen.handle(.{ .key = e }, &h.out);
        return h.out.slice();
    }

    fn char(h: *Harness, c: u21) []const Effect {
        const e: keys.Event = if (c >= 'A' and c <= 'Z')
            .{ .key = .{ .char = keys.lower(c) }, .shifted = c, .mods = .{ .shift = true } }
        else
            keys.Event.char(c);
        return h.press(e);
    }

    fn named(h: *Harness, n: keys.Named) []const Effect {
        return h.press(keys.Event.named(n));
    }

    fn openAt(h: *Harness, at: ?map.System) void {
        h.out.clear();
        h.screen.open(at, &h.out);
    }

    fn get(h: *Harness, port: u8, b: map.Button) ?keys.Key {
        return h.store.mapping(h.screen.system).get(.{ .port = port, .button = b });
    }

    fn msg(h: *Harness) []const u8 {
        return h.screen.message() orelse "";
    }

    fn promptText(h: *Harness) ![]const u8 {
        const S = struct {
            var buf: [256]u8 = undefined;
        };
        var w: Writer = .fixed(&S.buf);
        try h.screen.writePrompt(&w);
        return w.buffered();
    }

    /// Selects the row of button `b` in the view.
    fn selectRow(h: *Harness, b: map.Button) void {
        h.screen.row = @intCast(std.mem.indexOfScalar(map.Button, h.screen.system.buttons(), b).?);
    }
};

fn has(effects: []const Effect, want: Effect) bool {
    for (effects) |e| if (std.meta.eql(e, want)) return true;
    return false;
}

test "opens at the system list or at a system; Esc backs out one layer, then closes" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(null);
    try testing.expect(h.screen.is_open);
    try testing.expectEqual(Layer.list, h.screen.layer);
    try testing.expect(has(h.out.slice(), .redraw));

    _ = h.char('j');
    try testing.expectEqual(map.System.nes, h.screen.system);
    _ = h.named(.down);
    _ = h.named(.down);
    _ = h.named(.down); // stops at the last
    try testing.expectEqual(map.System.retropad, h.screen.system);
    _ = h.char('k');
    _ = h.named(.up);
    try testing.expectEqual(map.System.nes, h.screen.system);

    for ([_]keys.Event{ keys.Event.char('l'), keys.Event.named(.right), keys.Event.named(.enter) }) |e| {
        h.screen.layer = .list;
        _ = h.press(e);
        try testing.expectEqual(Layer.view, h.screen.layer);
    }
    // h and ← go up as Esc does.
    _ = h.char('h');
    try testing.expectEqual(Layer.list, h.screen.layer);
    _ = h.named(.right);
    _ = h.named(.left);
    try testing.expectEqual(Layer.list, h.screen.layer);
    _ = h.named(.right);
    _ = h.named(.escape);
    try testing.expectEqual(Layer.list, h.screen.layer);
    try testing.expectEqual(map.System.nes, h.screen.system);
    try testing.expect(has(h.named(.escape), .closed));
    try testing.expect(!h.screen.is_open);

    // Over a game: at its system's view.
    h.openAt(.gb);
    try testing.expectEqual(Layer.view, h.screen.layer);
    try testing.expectEqual(map.System.gb, h.screen.system);
    try testing.expectEqual(0, h.screen.tab);
    try testing.expectEqual(0, h.screen.row);
    _ = h.named(.escape);
    try testing.expectEqual(Layer.list, h.screen.layer);
    try testing.expectEqual(map.System.gb, h.screen.system);
    _ = h.named(.escape);
    try testing.expect(!h.screen.is_open);
    // Closed, it takes nothing.
    try testing.expectEqual(0, h.char('j').len);
}

test "view: rows and tabs move without wrapping; held keys repeat moves only" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.snes);
    _ = h.char('k');
    try testing.expectEqual(0, h.screen.row);
    for (0..20) |_| _ = h.char('j');
    try testing.expectEqual(11, h.screen.row);
    _ = h.named(.up);
    try testing.expectEqual(10, h.screen.row);
    _ = h.press(.{ .key = .{ .char = 'k' }, .kind = .repeat });
    try testing.expectEqual(9, h.screen.row);

    _ = h.char('H');
    try testing.expectEqual(0, h.screen.tab);
    _ = h.char('L');
    try testing.expectEqual(1, h.screen.tab);
    _ = h.char('L'); // SNES has 2 controllers by default
    try testing.expectEqual(1, h.screen.tab);
    _ = h.press(.{ .key = .{ .named = .tab }, .mods = .{ .shift = true } });
    try testing.expectEqual(0, h.screen.tab);
    _ = h.named(.tab);
    try testing.expectEqual(1, h.screen.tab);
    // Opening another system starts at its first row and controller.
    _ = h.named(.escape);
    _ = h.char('j');
    _ = h.named(.enter);
    try testing.expectEqual(map.System.nes, h.screen.system);
    try testing.expectEqual(0, h.screen.tab);
    try testing.expectEqual(0, h.screen.row);
    // A held Enter doesn't open the prompt.
    _ = h.press(.{ .key = .{ .named = .enter }, .kind = .repeat });
    try testing.expectEqual(null, h.screen.overlay);
}

test "prompt: a free key is bound, applied and saved" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.snes);
    h.selectRow(.a);
    _ = h.named(.enter);
    try testing.expectEqualStrings("Press a key for controller 1 A · Esc cancels", try h.promptText());
    // The Enter's repeat and release don't bind it.
    _ = h.press(.{ .key = .{ .named = .enter }, .kind = .repeat });
    _ = h.press(.{ .key = .{ .named = .enter }, .kind = .release });
    try testing.expect(h.screen.overlay != null);

    const fx = h.char('M'); // Shift ignored: binds m
    try testing.expect(has(fx, .{ .changed = .snes }));
    try testing.expect(has(fx, .redraw));
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expect(h.get(0, .a).?.eql(.{ .char = 'm' }));
    try testing.expectEqual(ConfigFile.ControlsFrom.@"controls.lua", h.store.get(.snes).source);
    try testing.expect(h.store.get(.snes).saved != null);

    // A named key on controller 2, and Left Shift (bindable).
    _ = h.char('L');
    _ = h.named(.enter);
    _ = h.named(.up);
    try testing.expect(h.get(1, .a).?.eql(.{ .named = .up }));
    h.selectRow(.b);
    _ = h.named(.enter);
    _ = h.press(.{ .key = .{ .named = .left_shift }, .mods = .{ .shift = true } });
    try testing.expect(h.get(1, .b).?.eql(.{ .named = .left_shift }));
}

test "prompt: Esc cancels; the leader and ? are keys like any other" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.snes);
    h.selectRow(.a);
    _ = h.named(.enter);
    const fx = h.named(.escape);
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expect(!has(fx, .{ .changed = .snes }));
    try testing.expect(h.get(0, .a).?.eql(.{ .char = 'l' }));
    try testing.expect(h.screen.is_open);

    _ = h.named(.enter);
    _ = h.char(' ');
    try testing.expect(h.screen.is_open);
    try testing.expectEqualStrings("Space can't be bound: it is the leader", h.msg());
    // `?` is bindable in the prompt.
    _ = h.char('?');
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expect(h.get(0, .a).?.eql(.{ .char = '?' }));
}

test "prompt: refusals keep it waiting and say why" {
    var h = try Harness.create(.{ .leader = .{ .char = ',' }, .mode_key = .{ .ctrl = 'i' } });
    defer h.destroy();
    h.openAt(.snes);
    h.selectRow(.a);
    _ = h.named(.enter);
    const cases = [_]struct { keys.Event, []const u8 }{
        .{ keys.Event.char(','), "\",\" can't be bound: it is the leader" },
        .{ keys.Event.named(.escape), "" }, // Esc cancels; reopened below
        .{ keys.Event.char('+'), "\"+\" can't be bound: it is a speed key" },
        .{ keys.Event.char('0'), "\"0\" can't be bound: it is a speed key" },
        .{ keys.Event.named(.tab), "Tab can't be bound: it is the mode key, as it arrives without the kitty keyboard protocol" },
        .{ .{ .key = .{ .char = 'x' }, .mods = .{ .ctrl = true } }, chord_text },
        .{ .{ .key = .{ .char = 'x' }, .mods = .{ .alt = true } }, chord_text },
        .{ .{ .key = .{ .char = 'x' }, .mods = .{ .super = true } }, chord_text },
        .{ .{ .key = .{ .named = .left_ctrl }, .mods = .{ .ctrl = true } }, "Left Ctrl: Ctrl, Alt, Super and Caps Lock can't be bound: holding one turns every other key into a chord, which never reaches the game" },
        .{ keys.Event.named(.caps_lock), "Caps Lock: Ctrl, Alt, Super and Caps Lock can't be bound: holding one turns every other key into a chord, which never reaches the game" },
    };
    for (cases) |c| {
        if (h.screen.overlay == null) _ = h.named(.enter);
        const fx = h.press(c[0]);
        try testing.expect(!has(fx, .{ .changed = .snes }));
        if (c[1].len == 0) continue;
        try testing.expect(h.screen.overlay.? == .prompt);
        try testing.expectEqualStrings(c[1], h.msg());
    }
    // The quick keys, as configured.
    var q = try Harness.create(.{ .quick_save = .{ .function = 5 }, .quick_load = .{ .ctrl = 'h' } });
    defer q.destroy();
    q.openAt(.snes);
    q.selectRow(.a);
    _ = q.named(.enter);
    _ = q.named(.f5);
    try testing.expectEqualStrings("F5 can't be bound: it is the quick-save key", q.msg());
    _ = q.named(.backspace);
    try testing.expectEqualStrings("Backspace can't be bound: it is the quick-load key, as it arrives without the kitty keyboard protocol", q.msg());

    // Space is free with a `,` leader; the refusal message goes.
    _ = h.char(' ');
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expectEqual(null, h.screen.message());
    try testing.expect(h.get(0, .a).?.eql(.{ .char = ' ' }));
}

test "prompt: a key bound elsewhere is moved after Enter, or left by Esc" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.snes);
    _ = h.char('L'); // controller 2
    h.selectRow(.a);
    _ = h.named(.enter);
    const fx = h.char('k');
    try testing.expect(!has(fx, .{ .changed = .snes }));
    try testing.expectEqualStrings("\"k\" is controller 1 B. Enter: move it here · Esc: cancel", try h.promptText());
    _ = h.named(.escape);
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expect(h.get(0, .b).?.eql(.{ .char = 'k' }));
    try testing.expectEqual(null, h.get(1, .a));

    _ = h.named(.enter);
    _ = h.char('k');
    // Another key replaces the question with its own outcome.
    _ = h.char('m');
    try testing.expect(h.get(1, .a).?.eql(.{ .char = 'm' }));
    try testing.expect(h.get(0, .b).?.eql(.{ .char = 'k' }));

    _ = h.named(.enter);
    _ = h.char('k');
    try testing.expect(has(h.named(.enter), .{ .changed = .snes }));
    try testing.expect(h.get(1, .a).?.eql(.{ .char = 'k' }));
    try testing.expectEqual(null, h.get(0, .b));

    // The key the button already has: nothing changes.
    _ = h.named(.enter);
    const same = h.char('k');
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expect(!has(same, .{ .changed = .snes }));
}

test "Backspace and Delete unbind; an unbound row does nothing" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.nes);
    h.selectRow(.a);
    try testing.expect(has(h.named(.backspace), .{ .changed = .nes }));
    try testing.expectEqual(null, h.get(0, .a));
    try testing.expect(!has(h.named(.delete), .{ .changed = .nes }));
    h.selectRow(.b);
    try testing.expect(has(h.named(.delete), .{ .changed = .nes }));
    try testing.expectEqual(null, h.get(0, .b));
}

test "a adds a controller up to the maximum, saying so" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.gb);
    try testing.expect(has(h.char('a'), .{ .changed = .gb }));
    try testing.expectEqual(2, h.screen.mapping().len);
    try testing.expectEqual(1, h.screen.tab);
    const fx = h.char('a');
    try testing.expect(!has(fx, .{ .changed = .gb }));
    try testing.expectEqualStrings("Game Boy has at most 2 controllers", h.msg());
    // The next key clears the message.
    try testing.expect(has(h.char('j'), .redraw));
    try testing.expectEqual(null, h.screen.message());
}

test "d removes the last controller: at once when unbound, after a confirmation when bound; refused at 1" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.snes);
    _ = h.char('L');
    try testing.expect(has(h.char('d'), .{ .changed = .snes }));
    try testing.expectEqual(1, h.screen.mapping().len);
    try testing.expectEqual(0, h.screen.tab);
    try testing.expect(!has(h.char('d'), .{ .changed = .snes }));
    try testing.expectEqualStrings("controller 1 can't be removed", h.msg());

    _ = h.char('a');
    _ = h.named(.enter);
    _ = h.char('m');
    _ = h.char('d');
    try testing.expectEqual(Confirm.remove, h.screen.overlay.?.confirm);
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try h.screen.writeConfirm(&w);
    try testing.expectEqualStrings("Remove controller 2 and its bindings?", w.buffered());
    // Any other key cancels.
    try testing.expect(!has(h.char('y'), .{ .changed = .snes }));
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expectEqual(2, h.screen.mapping().len);
    _ = h.char('d');
    try testing.expect(has(h.named(.enter), .{ .changed = .snes }));
    try testing.expectEqual(1, h.screen.mapping().len);
}

test "R resets after a confirmation, and says when config.lua sets the system" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.snes);
    _ = h.named(.backspace);
    _ = h.char('L');
    _ = h.char('R');
    try testing.expectEqual(Confirm.reset, h.screen.overlay.?.confirm);
    _ = h.named(.escape);
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expectEqual(null, h.get(0, .up));

    _ = h.char('R');
    try testing.expect(has(h.named(.enter), .{ .changed = .snes }));
    const def = map.System.snes.defaults();
    try testing.expect(h.screen.mapping().eql(&def));
    try testing.expectEqual(null, h.store.get(.snes).saved);
    try testing.expectEqualStrings("SNES: back to the built-in controls", h.msg());

    h.store.systems.getPtr(.nes).config_sets = true;
    _ = h.named(.escape);
    _ = h.char('j');
    _ = h.named(.enter);
    _ = h.char('a');
    _ = h.char('L'); // already at the last tab
    try testing.expectEqual(2, h.screen.tab);
    _ = h.char('R');
    _ = h.named(.enter);
    // The tab is kept within the reset system's controllers.
    try testing.expectEqual(1, h.screen.tab);
    try testing.expectEqualStrings("config.lua sets NES itself: its value applies from the next start", h.msg());
}

test "the leader closes from every layer but the prompt" {
    var h = try Harness.create(.{});
    defer h.destroy();
    const Setup = enum { list, view, help, confirm, err };
    for (std.enums.values(Setup)) |setup| {
        h.openAt(null);
        switch (setup) {
            .list => {},
            .view => _ = h.named(.enter),
            .help => _ = h.char('?'),
            .confirm => {
                _ = h.named(.enter);
                _ = h.char('R');
            },
            .err => h.screen.showError(&.{"boom"}, &h.out),
        }
        const fx = h.char(' ');
        try testing.expect(has(fx, .closed));
        try testing.expect(!h.screen.is_open);
        try testing.expectEqual(null, h.screen.overlay);
    }
    // A held leader doesn't close.
    h.openAt(null);
    try testing.expect(!has(h.press(.{ .key = .{ .char = ' ' }, .kind = .repeat }), .closed));
    // A configured leader.
    var g = try Harness.create(.{ .leader = .{ .function = 1 } });
    defer g.destroy();
    g.openAt(.snes);
    try testing.expect(!has(g.char(' '), .closed));
    try testing.expect(has(g.named(.f1), .closed));
}

test "Ctrl-C closes from every layer, the prompt included, and is handed on" {
    var h = try Harness.create(.{});
    defer h.destroy();
    const ctrl_c: keys.Event = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
    const Setup = enum { list, view, prompt, move, help, confirm, err };
    for (std.enums.values(Setup)) |setup| {
        h.openAt(.snes);
        switch (setup) {
            .list => _ = h.named(.escape),
            .view => {},
            .prompt => _ = h.named(.enter),
            .move => {
                _ = h.named(.enter);
                _ = h.char('k');
            },
            .help => _ = h.char('?'),
            .confirm => _ = h.char('R'),
            .err => h.screen.showError(&.{"boom"}, &h.out),
        }
        const fx = h.press(ctrl_c);
        try testing.expectEqual(2, fx.len);
        try testing.expectEqual(Effect.closed, fx[0]);
        try testing.expect(fx[1].handoff.eql(ctrl_c));
        try testing.expect(!h.screen.is_open);
        try testing.expect(h.get(0, .up).?.eql(.{ .char = 'e' }));
    }
}

test "help: ? opens it, it scrolls and closes" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.snes);
    h.screen.setPageRows(5);
    _ = h.char('?');
    try testing.expect(h.screen.overlay.? == .help);
    _ = h.char('j');
    _ = h.press(.{ .key = .{ .named = .down }, .kind = .repeat });
    try testing.expectEqual(2, h.screen.help_scroll);
    _ = h.named(.page_down);
    try testing.expectEqual(7, h.screen.help_scroll);
    _ = h.char('k');
    try testing.expectEqual(6, h.screen.help_scroll);
    _ = h.char('G');
    h.screen.clampHelpScroll(9);
    try testing.expectEqual(9, h.screen.help_scroll);
    _ = h.char('g');
    try testing.expectEqual(0, h.screen.help_scroll);
    // View keys don't act under help.
    _ = h.named(.backspace);
    try testing.expect(h.get(0, .up).?.eql(.{ .char = 'e' }));
    _ = h.named(.escape);
    for ([_]keys.Event{ keys.Event.char('?'), keys.Event.named(.escape), keys.Event.named(.enter) }) |e| {
        _ = h.char('?');
        _ = h.press(e);
        try testing.expectEqual(null, h.screen.overlay);
        try testing.expectEqual(Layer.view, h.screen.layer);
    }
}

test "help is generated from the tables" {
    // Every view action has a line, and the leader is named as configured.
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    for (view_keys) |b| if (b.action == .close) try b.writeKeys(.{ .function = 2 }, &w);
    try testing.expectEqualStrings("F2", w.buffered());
    w = .fixed(&buf);
    try view_keys[2].writeKeys(.space, &w);
    try testing.expectEqualStrings("H Shift-Tab", w.buffered());
    var n: usize = 0;
    for (help_sections) |sec| n += sec.bindings.len;
    try testing.expect(n > 20);
}

test "an error box closes on any key" {
    var h = try Harness.create(.{});
    defer h.destroy();
    h.openAt(.snes);
    var long: [2000]u8 = @splat('x');
    h.screen.showError(&.{ "could not save controls.lua: AccessDenied", "kept until temui quits", &long }, &h.out);
    try testing.expectEqual(3, h.screen.errLines().len);
    try testing.expectEqualStrings("kept until temui quits", h.screen.errLines()[1]);
    try testing.expect(h.screen.errLines()[2].len < long.len);
    _ = h.char('j');
    try testing.expectEqual(null, h.screen.overlay);
    try testing.expectEqual(0, h.screen.row); // the key only closed it
}

test "warnings: not saved, not required; none when both hold" {
    var h = try Harness.create(.{});
    defer h.destroy();
    try testing.expectEqual(null, h.screen.warning());
    h.store.required = false;
    try testing.expectEqualStrings(not_required_text, h.screen.warning().?);
    h.store.path = null;
    try testing.expectEqualStrings(not_saved_text, h.screen.warning().?);
}

test "key labels" {
    const cases = [_]struct { keys.Key, []const u8 }{
        .{ .{ .char = 'l' }, "l" },
        .{ .{ .char = ' ' }, "Space" },
        .{ .{ .char = ';' }, ";" },
        .{ .{ .named = .up }, "↑" },
        .{ .{ .named = .f5 }, "F5" },
        .{ .{ .named = .f12 }, "F12" },
        .{ .{ .named = .right_shift }, "Right Shift" },
        .{ .{ .named = .page_down }, "PgDn" },
    };
    for (cases) |c| {
        var buf: [32]u8 = undefined;
        var w: Writer = .fixed(&buf);
        try writeKey(c[0], &w);
        try testing.expectEqualStrings(c[1], w.buffered());
    }
}
