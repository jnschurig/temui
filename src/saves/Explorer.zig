//! The named-state explorer's state machine (D15, roadmap 25): `keys.Input`
//! in, `Effect`s out, in `Browser`'s and the controls `Screen`'s style.
//! Pure: the host reads the listing (`States.listNamed`) and hands it over
//! on `open` and after a delete (`setListing`), and carries out the saves,
//! loads and deletes the effects ask for.
//!
//! It opens in one of two modes. **Load** opens in the list; Enter loads
//! the selected state and closes. **Save** opens with the name prompt
//! focused at the bottom, the list above it: Enter saves under the typed
//! name (asking first when the name exists), Esc leaves the prompt for the
//! list, where Enter saves over the selected state (asking first) and `n`
//! reopens the prompt.
//!
//! Layers, bottom to top, each backed out of by Esc: the list (a kept
//! filter, then closing), a prompt (the `/` filter, or the save name), then
//! at most one overlay (a confirmation, help). The leader closes the
//! explorer from every layer but the prompts, where a printable leader is
//! typed as text. Ctrl-C closes it from every layer and is handed off, so
//! it reaches the quit confirmation beneath. In the list, the quick keys
//! are handed off (the explorer stays open).
//!
//! Whether a typed name is an existing state is the filesystem's call,
//! through the `Exists` function the host passes to `open`
//! (`States.namedExists`): on a case-insensitive filesystem "Boss" asks to
//! overwrite "boss"; on a case-sensitive one they are two states. Tab
//! completion and the filter fold ASCII case.
//!
//! Keys are dispatched only through the tables (`common_keys`, `list_keys`,
//! `load_keys`, `save_keys`, `filter_keys`, `prompt_keys`, `help_keys`),
//! which help is generated from.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const keys = @import("../term/keys.zig");
const leader = @import("../play/leader.zig");
const Modes = @import("../play/Modes.zig");
const Browser = @import("../browse/Browser.zig");
const names = @import("names.zig");
const States = @import("States.zig");

const log = std.log.scoped(.saves);

const Explorer = @This();

pub const KeySpec = Browser.KeySpec;
pub const Mode = Modes.StateDir;
/// One named state: its name (owned by the listing) and save time.
pub const Entry = States.Named;

pub const empty_text = "No named states yet";
pub const no_matches_text = "no matches";

/// Whether a save under a name would replace a file (the filesystem's
/// answer, its case rules included).
pub const Exists = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, name: []const u8) bool,

    pub fn call(e: Exists, name: []const u8) bool {
        return e.func(e.ctx, name);
    }
};

pub const Config = struct {
    /// `input.leader`: closes the explorer (outside the prompts).
    leader: leader.Key = .space,
    /// `input.quick_save` and `input.quick_load`: handed off in the list.
    quick_save: leader.Key = .{ .ctrl = 's' },
    quick_load: leader.Key = .{ .ctrl = 'l' },
};

pub const Effect = union(enum) {
    /// Anything shown changed: redraw.
    redraw,
    /// Save the game under this name (then `closed` follows).
    save: []const u8,
    /// Load the named state (then `closed` follows).
    load: []const u8,
    /// Delete the named state; the host then calls `setListing`.
    delete: []const u8,
    /// The explorer closed: return to where it was opened.
    closed,
    /// A key for the layer beneath: Ctrl-C (after `closed`), or a quick key
    /// pressed in the list (the explorer stays open).
    handoff: keys.Event,
};

/// The names in effects slice the explorer's memory: valid until the next
/// call into it.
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
    /// Load mode's Enter: load the selected state.
    load,
    /// Save mode's Enter in the list: save over the selected state.
    overwrite,
    /// Save mode's `n`: the name prompt.
    name_prompt,
    filter,
    delete,
    help,
    /// The leader: close.
    close,
    /// Esc: back out one layer.
    back,
    type,
    backspace,
    clear,
    complete,
    complete_back,
    /// Enter in a prompt: keep the filter, or save under the name.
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

/// Load mode's list keys, ahead of `list_keys`.
pub const load_keys = [_]Binding{
    .{ .keys = &.{.{ .named = .enter }}, .label = "load the state", .action = .load },
};

/// Save mode's list keys, ahead of `list_keys`.
pub const save_keys = [_]Binding{
    .{ .keys = &.{.{ .named = .enter }}, .label = "save over the state", .action = .overwrite },
    .{ .keys = &.{.{ .char = 'n' }}, .label = "save under a new name", .action = .name_prompt },
};

/// The list's keys, in both modes.
pub const list_keys = [_]Binding{
    .{ .keys = &.{ .{ .char = 'j' }, .{ .named = .down } }, .label = "down", .action = .down },
    .{ .keys = &.{ .{ .char = 'k' }, .{ .named = .up } }, .label = "up", .action = .up },
    .{ .keys = &.{ .{ .char = 'g' }, .{ .named = .home } }, .label = "first", .action = .first },
    .{ .keys = &.{ .{ .char = 'G' }, .{ .named = .end } }, .label = "last", .action = .last },
    .{ .keys = &.{ .{ .named = .page_down }, .{ .ctrl = 'd' } }, .label = "page down", .action = .page_down },
    .{ .keys = &.{ .{ .named = .page_up }, .{ .ctrl = 'u' } }, .label = "page up", .action = .page_up },
    .{ .keys = &.{.{ .char = '/' }}, .label = "filter", .action = .filter },
    .{ .keys = &.{.{ .char = 'd' }}, .label = "delete the state", .action = .delete },
    .{ .keys = &.{.{ .char = '?' }}, .label = "help", .action = .help },
    .{ .keys = &.{.leader}, .label = "close", .action = .close },
    .{ .keys = &.{.{ .named = .escape }}, .label = "clear the filter / close", .action = .back },
};

/// The arrows and page keys, which pass through the prompts.
const passthrough_keys = [_]Binding{
    .{ .keys = &.{.{ .named = .down }}, .label = "down", .action = .down },
    .{ .keys = &.{.{ .named = .up }}, .label = "up", .action = .up },
    .{ .keys = &.{.{ .named = .page_down }}, .label = "page down", .action = .page_down },
    .{ .keys = &.{.{ .named = .page_up }}, .label = "page up", .action = .page_up },
};

/// The filter prompt's keys (`/`).
pub const filter_keys = [_]Binding{
    .{ .keys = &.{.printable}, .label = "type (Space separates terms)", .action = .type },
    .{ .keys = &.{.{ .named = .backspace }}, .label = "delete a character", .action = .backspace },
    .{ .keys = &.{.{ .ctrl = 'u' }}, .label = "clear", .action = .clear },
    .{ .keys = &.{.{ .named = .enter }}, .label = "keep the filter", .action = .accept },
    .{ .keys = &.{.{ .named = .escape }}, .label = "clear the filter", .action = .back },
} ++ passthrough_keys;

/// The save name prompt's keys.
pub const prompt_keys = [_]Binding{
    .{ .keys = &.{.printable}, .label = "type the name", .action = .type },
    .{ .keys = &.{.{ .named = .backspace }}, .label = "delete a character", .action = .backspace },
    .{ .keys = &.{.{ .ctrl = 'u' }}, .label = "clear", .action = .clear },
    .{ .keys = &.{.{ .shift_named = .tab }}, .label = "previous completion", .action = .complete_back },
    .{ .keys = &.{.{ .named = .tab }}, .label = "complete / next completion", .action = .complete },
    .{ .keys = &.{.{ .named = .enter }}, .label = "save", .action = .accept },
    .{ .keys = &.{.{ .named = .escape }}, .label = "to the list", .action = .back },
} ++ passthrough_keys;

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

/// The help box's contents, per mode.
pub const load_help = [_]HelpSection{
    .{ .title = "Named states", .bindings = &(load_keys ++ list_keys ++ common_keys) },
    .{ .title = "Filter (/)", .bindings = &filter_keys },
    .{ .title = "Help (?)", .bindings = &help_keys },
};

pub const save_help = [_]HelpSection{
    .{ .title = "Name", .bindings = &prompt_keys },
    .{ .title = "Named states (Esc from the name)", .bindings = &(save_keys ++ list_keys ++ common_keys) },
    .{ .title = "Filter (/)", .bindings = &filter_keys },
    .{ .title = "Help (?)", .bindings = &help_keys },
};

pub fn helpSections(x: *const Explorer) []const HelpSection {
    return switch (x.mode) {
        .load => &load_help,
        .save => &save_help,
    };
}

// ---- State -------------------------------------------------------------

/// Where keys go with no overlay open.
pub const Context = enum { list, filter, name };

pub const Confirm = struct {
    kind: enum { overwrite, delete },
    /// Into `entries`; null: the typed name (`name`).
    entry: ?usize,
};

pub const Overlay = union(enum) {
    confirm: Confirm,
    help,
};

gpa: Allocator,
config: Config,
is_open: bool = false,
mode: Mode = .load,
/// Set by `open`.
exists: Exists = undefined,
context: Context = .list,
overlay: ?Overlay = null,
/// The listing, owned (`States.freeNamed`), newest first.
entries: []Entry = &.{},
/// Indexes into `entries` that the filter leaves.
visible: std.ArrayList(usize) = .empty,
/// Index into `visible`.
sel: usize = 0,
/// The first visible row shown.
scroll: usize = 0,
list_rows: usize = 1,
/// The filter, owned (empty: none).
filter: std.ArrayList(u8) = .empty,
/// The entry selected when the filter prompt opened, restored by its Esc.
filter_prev: ?usize = null,
/// The save name, owned.
name: std.ArrayList(u8) = .empty,
/// Tab's prefix while cycling through matches; any edit ends the cycle.
cycle: ?std.ArrayList(u8) = null,
/// The help box's first line shown; the view clamps it.
help_scroll: usize = 0,
/// A message for the prompt line, until the next key.
msg_buf: [256]u8 = undefined,
msg_len: usize = 0,

pub fn init(gpa: Allocator, config: Config) Explorer {
    return .{ .gpa = gpa, .config = config };
}

pub fn deinit(x: *Explorer) void {
    x.dropEntries();
    x.visible.deinit(x.gpa);
    x.filter.deinit(x.gpa);
    x.name.deinit(x.gpa);
    x.endCycle();
}

// ---- The host's calls --------------------------------------------------

/// Opens the explorer in `mode` over `listing` (owned from here on).
/// `exists` answers whether a typed name would replace a file.
pub fn open(x: *Explorer, mode: Mode, listing: []Entry, exists: Exists, out: *Effects) Allocator.Error!void {
    x.dropEntries();
    x.entries = listing;
    x.is_open = true;
    x.exists = exists;
    x.mode = mode;
    x.context = switch (mode) {
        .load => .list,
        .save => .name,
    };
    x.overlay = null;
    x.filter.clearRetainingCapacity();
    x.filter_prev = null;
    x.name.clearRetainingCapacity();
    x.endCycle();
    x.msg_len = 0;
    x.sel = 0;
    x.scroll = 0;
    try x.refilter();
    log.info("explorer opened to {t} ({d} named states)", .{ mode, listing.len });
    out.push(.redraw);
}

/// A fresh listing (owned from here on), after a delete: the selection
/// keeps its entry if it is still there, else its row.
pub fn setListing(x: *Explorer, listing: []Entry, out: *Effects) Allocator.Error!void {
    var keep_buf: [names.max_bytes]u8 = undefined;
    var keep: ?[]const u8 = null;
    if (x.selected()) |e| {
        @memcpy(keep_buf[0..e.name.len], e.name);
        keep = keep_buf[0..e.name.len];
    }
    x.dropEntries();
    x.entries = listing;
    x.filter_prev = null;
    if (x.overlay) |o| if (o == .confirm) {
        x.overlay = null;
    };
    try x.refilter();
    if (keep) |k| if (x.visibleIndexOf(k)) |v| {
        x.sel = v;
    };
    x.clampSel();
    out.push(.redraw);
}

/// A message on the prompt line until the next key (a failed delete).
pub fn setMessage(x: *Explorer, msg: []const u8, out: *Effects) void {
    x.setMsg("{s}", .{msg});
    out.push(.redraw);
}

/// Rows the list shows (page keys move by this).
pub fn setListRows(x: *Explorer, rows: usize) void {
    x.list_rows = @max(rows, 1);
    x.clampSel();
}

/// The help box shows `max + 1` positions: keeps the scroll in them.
pub fn clampHelpScroll(x: *Explorer, max: usize) void {
    x.help_scroll = @min(x.help_scroll, max);
}

// ---- What the view shows -----------------------------------------------

pub fn visibleCount(x: *const Explorer) usize {
    return x.visible.items.len;
}

pub fn visibleEntry(x: *const Explorer, i: usize) Entry {
    return x.entries[x.visible.items[i]];
}

pub fn selected(x: *const Explorer) ?Entry {
    if (x.visible.items.len == 0) return null;
    return x.visibleEntry(x.sel);
}

/// The prompt line's text: the save name, or the filter while it is typed.
pub fn promptText(x: *const Explorer) ?[]const u8 {
    return switch (x.context) {
        .list => null,
        .filter => x.filter.items,
        .name => x.name.items,
    };
}

/// The filter once its prompt has closed and kept it.
pub fn keptFilter(x: *const Explorer) ?[]const u8 {
    if (x.context == .filter or x.filter.items.len == 0) return null;
    return x.filter.items;
}

/// The message until the next key: a refusal, "no matches".
pub fn message(x: *const Explorer) ?[]const u8 {
    return if (x.msg_len > 0) x.msg_buf[0..x.msg_len] else null;
}

fn confirmName(x: *const Explorer, c: Confirm) []const u8 {
    return if (c.entry) |i| x.entries[i].name else x.name.items;
}

/// The confirmation's question (`Modes.confirm_hint` follows it).
pub fn writeConfirm(x: *const Explorer, w: *Writer) Writer.Error!void {
    const c = x.overlay.?.confirm;
    const n = x.confirmName(c);
    switch (c.kind) {
        .overwrite => try w.print("Overwrite '{s}'?", .{n}),
        .delete => try w.print("Delete '{s}'?", .{n}),
    }
}

/// Under `empty_text` in load mode: how to make a named state.
pub fn writeEmptyHint(x: *const Explorer, w: *Writer) Writer.Error!void {
    try w.writeAll("Save one with ");
    try leader.format(x.config.leader, w);
    try w.writeAll(" s e, then type a name");
}

// ---- Input -------------------------------------------------------------

pub fn handle(x: *Explorer, input: keys.Input, out: *Effects) Allocator.Error!void {
    if (!x.is_open) return;
    const e = switch (input) {
        .focus => return,
        .key => |e| e,
    };
    if (e.kind == .release) return;
    if (e.key == .named and e.key.named.isModifier()) return;

    if (actionFor(&common_keys, e)) |_| {
        if (e.kind == .press) {
            log.info("explorer closed (Ctrl-C)", .{});
            x.close(out);
            out.push(.{ .handoff = e });
        }
        return;
    }

    const had_msg = x.msg_len > 0;
    if (e.kind == .press) x.msg_len = 0;
    defer if (had_msg and x.msg_len == 0) out.push(.redraw);

    // The leader, ahead of every table; in a prompt a printable leader is
    // typed instead.
    const lead = x.config.leader;
    const typing = x.overlay == null and x.context != .list;
    if (leader.matches(lead, e) and !(typing and leader.printable(lead))) {
        if (e.kind == .press) x.close(out);
        return;
    }
    if (x.overlay) |o| switch (o) {
        .help => return x.helpKey(e, out),
        .confirm => |c| return if (e.kind == .press) x.confirmKey(c, e, out),
    };

    const a = switch (x.context) {
        .list => blk: {
            if (leader.matches(x.config.quick_save, e) or leader.matches(x.config.quick_load, e)) {
                if (e.kind == .press) out.push(.{ .handoff = e });
                return;
            }
            const mode_table: []const Binding = switch (x.mode) {
                .load => &load_keys,
                .save => &save_keys,
            };
            break :blk actionFor(mode_table, e) orelse actionFor(&list_keys, e) orelse return;
        },
        .filter => actionFor(&filter_keys, e) orelse return,
        .name => actionFor(&prompt_keys, e) orelse return,
    };
    // A held key repeats moving and editing, never opening a layer.
    if (e.kind == .repeat and !repeats(a)) return;
    try x.run(a, e, out);
}

fn repeats(a: Action) bool {
    return switch (a) {
        .down, .up, .page_down, .page_up, .type, .backspace => true,
        else => false,
    };
}

fn run(x: *Explorer, a: Action, e: keys.Event, out: *Effects) Allocator.Error!void {
    switch (a) {
        .down => x.moveBy(1, out),
        .up => x.moveBy(-1, out),
        .first => x.moveTo(0, out),
        .last => x.moveTo(x.visible.items.len -| 1, out),
        .page_down => x.moveBy(@intCast(x.list_rows), out),
        .page_up => x.moveBy(-@as(isize, @intCast(x.list_rows)), out),
        .load => if (x.selected()) |s| {
            log.info("explorer: load '{s}'", .{s.name});
            out.push(.{ .load = s.name });
            x.close(out);
        },
        .overwrite => if (x.selectedIndex()) |i| x.openConfirm(.{ .kind = .overwrite, .entry = i }, out),
        .delete => if (x.selectedIndex()) |i| x.openConfirm(.{ .kind = .delete, .entry = i }, out),
        .name_prompt => {
            x.context = .name;
            out.push(.redraw);
        },
        .filter => {
            x.filter_prev = x.selectedIndex();
            x.context = .filter;
            out.push(.redraw);
        },
        .help => {
            x.help_scroll = 0;
            x.overlay = .help;
            out.push(.redraw);
        },
        .close => x.close(out),
        .back => try x.back(out),
        .type => try x.typeChar(e.produced().?, out),
        .backspace => try x.edit(.backspace, out),
        .clear => try x.edit(.clear, out),
        .complete => try x.complete(.forward, out),
        .complete_back => try x.complete(.back, out),
        .accept => switch (x.context) {
            .filter => {
                x.context = .list;
                x.filter_prev = null;
                log.debug("explorer filter kept: {d} of {d} shown", .{ x.visible.items.len, x.entries.len });
                out.push(.redraw);
            },
            .name => x.saveTyped(out),
            .list => unreachable,
        },
        .ctrl_c => unreachable, // `common_keys`
    }
}

/// Esc with no overlay: the filter prompt (clearing the filter), the name
/// prompt (to the list), a kept filter, then closing.
fn back(x: *Explorer, out: *Effects) Allocator.Error!void {
    switch (x.context) {
        .filter => {
            const prev = x.filter_prev;
            x.filter_prev = null;
            x.filter.clearRetainingCapacity();
            try x.refilter();
            x.sel = if (prev) |p| std.mem.indexOfScalar(usize, x.visible.items, p) orelse 0 else 0;
            x.clampSel();
            x.context = .list;
            out.push(.redraw);
        },
        .name => {
            x.endCycle();
            x.context = .list;
            out.push(.redraw);
        },
        .list => {
            if (x.filter.items.len > 0) {
                const keep = x.selectedIndex();
                x.filter.clearRetainingCapacity();
                try x.refilter();
                x.sel = if (keep) |k| std.mem.indexOfScalar(usize, x.visible.items, k) orelse 0 else 0;
                x.clampSel();
                out.push(.redraw);
                return;
            }
            x.close(out);
        },
    }
}

fn close(x: *Explorer, out: *Effects) void {
    x.is_open = false;
    x.overlay = null;
    x.msg_len = 0;
    x.endCycle();
    log.info("explorer closed", .{});
    out.push(.closed);
}

fn openConfirm(x: *Explorer, c: Confirm, out: *Effects) void {
    x.overlay = .{ .confirm = c };
    out.push(.redraw);
}

fn confirmKey(x: *Explorer, c: Confirm, e: keys.Event, out: *Effects) void {
    x.overlay = null;
    out.push(.redraw);
    const enter = e.key == .named and e.key.named == .enter and !e.mods.chord();
    const n = x.confirmName(c);
    if (!enter) {
        log.info("explorer: {t} of '{s}' cancelled", .{ c.kind, n });
        return;
    }
    switch (c.kind) {
        .overwrite => {
            log.info("explorer: save over '{s}'", .{n});
            out.push(.{ .save = n });
            x.close(out);
        },
        .delete => {
            log.info("explorer: delete '{s}'", .{n});
            out.push(.{ .delete = n });
        },
    }
}

fn helpKey(x: *Explorer, e: keys.Event, out: *Effects) void {
    const a = actionFor(&help_keys, e) orelse return;
    if (e.kind == .repeat and !repeats(a)) return;
    const old = x.help_scroll;
    switch (a) {
        .down => x.help_scroll +|= 1,
        .up => x.help_scroll -|= 1,
        .page_down => x.help_scroll +|= x.list_rows,
        .page_up => x.help_scroll -|= x.list_rows,
        .first => x.help_scroll = 0,
        // The view clamps it to the last page.
        .last => x.help_scroll = std.math.maxInt(usize),
        .back => {
            x.overlay = null;
            out.push(.redraw);
            return;
        },
        else => unreachable,
    }
    if (x.help_scroll != old) out.push(.redraw);
}

fn moveBy(x: *Explorer, delta: isize, out: *Effects) void {
    const n = x.visible.items.len;
    if (n == 0) return;
    const target: isize = @as(isize, @intCast(x.sel)) + delta;
    x.moveTo(@intCast(std.math.clamp(target, 0, @as(isize, @intCast(n - 1)))), out);
}

fn moveTo(x: *Explorer, i: usize, out: *Effects) void {
    if (x.visible.items.len == 0 or i == x.sel) return;
    x.sel = i;
    x.clampSel();
    out.push(.redraw);
}

// ---- Prompts -----------------------------------------------------------

fn typeChar(x: *Explorer, c: u21, out: *Effects) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(c, &buf) catch return;
    switch (x.context) {
        .filter => {
            try x.filter.appendSlice(x.gpa, buf[0..n]);
            try x.applyFilter(out);
        },
        .name => {
            out.push(.redraw);
            if (names.refusedChar(c)) |why| return x.setMsg("{s}", .{why});
            if (x.name.items.len == 0 and c == '.') return x.setMsg("{s}", .{names.Problem.leading_dot.message()});
            if (!names.fits(x.name.items, c)) return x.setMsg("{s}", .{names.Problem.too_long.message()});
            x.endCycle();
            try x.name.appendSlice(x.gpa, buf[0..n]);
        },
        .list => unreachable,
    }
}

fn edit(x: *Explorer, how: enum { backspace, clear }, out: *Effects) Allocator.Error!void {
    const buf = switch (x.context) {
        .filter => &x.filter,
        .name => &x.name,
        .list => unreachable,
    };
    const keep = switch (how) {
        .backspace => lastCodePointStart(buf.items),
        .clear => 0,
    };
    if (keep == buf.items.len) return;
    buf.shrinkRetainingCapacity(keep);
    if (x.context == .filter) return x.applyFilter(out);
    x.endCycle();
    out.push(.redraw);
}

/// Enter in the name prompt: refuses a bad name with the reason, asks
/// before replacing a file (the filesystem decides which names are one),
/// else saves and closes.
fn saveTyped(x: *Explorer, out: *Effects) void {
    const n = x.name.items;
    out.push(.redraw);
    if (names.validate(n)) |p| return x.setMsg("{s}", .{p.message()});
    if (x.exists.call(n)) return x.openConfirm(.{ .kind = .overwrite, .entry = null }, out);
    log.info("explorer: save '{s}'", .{n});
    out.push(.{ .save = n });
    x.close(out);
}

/// Tab (`forward`) or Shift-Tab (`back`) in the name prompt: the typed
/// text (or, while cycling, the text Tab started from) completes to the
/// next shown name starting with it, case-insensitively: from the
/// selected entry on when starting, after it when cycling. The name is
/// selected.
fn complete(x: *Explorer, dir: enum { forward, back }, out: *Effects) Allocator.Error!void {
    const n = x.visible.items.len;
    const starting = x.cycle == null;
    if (starting) {
        var prefix: std.ArrayList(u8) = .empty;
        try prefix.appendSlice(x.gpa, x.name.items);
        x.cycle = prefix;
    }
    const prefix = x.cycle.?.items;
    var found: ?usize = null;
    for (0..n) |k| {
        // At most `n` away, so one `n` added keeps it from going negative.
        const step = (if (starting) k else k + 1) % n;
        const i = switch (dir) {
            .forward => (x.sel + step) % n,
            .back => (x.sel + n - step) % n,
        };
        if (names.startsWithIgnoreCase(x.visibleEntry(i).name, prefix)) {
            found = i;
            break;
        }
    }
    out.push(.redraw);
    const i = found orelse {
        x.endCycle();
        return x.setMsg(no_matches_text, .{});
    };
    x.sel = i;
    x.clampSel();
    x.name.clearRetainingCapacity();
    try x.name.appendSlice(x.gpa, x.visibleEntry(i).name);
}

fn endCycle(x: *Explorer) void {
    if (x.cycle) |*c| c.deinit(x.gpa);
    x.cycle = null;
}

/// After a filter edit: refilter, keeping the selected entry if it still
/// shows, else the first.
fn applyFilter(x: *Explorer, out: *Effects) Allocator.Error!void {
    const keep = x.selectedIndex();
    try x.refilter();
    x.sel = if (keep) |k| std.mem.indexOfScalar(usize, x.visible.items, k) orelse 0 else 0;
    x.clampSel();
    out.push(.redraw);
}

// ---- Internals ---------------------------------------------------------

fn dropEntries(x: *Explorer) void {
    if (x.entries.len > 0) States.freeNamed(x.gpa, x.entries);
    x.entries = &.{};
}

fn selectedIndex(x: *const Explorer) ?usize {
    if (x.visible.items.len == 0) return null;
    return x.visible.items[x.sel];
}

fn visibleIndexOf(x: *const Explorer, name: []const u8) ?usize {
    for (x.visible.items, 0..) |i, v| if (std.mem.eql(u8, x.entries[i].name, name)) return v;
    return null;
}

fn refilter(x: *Explorer) Allocator.Error!void {
    x.visible.clearRetainingCapacity();
    for (x.entries, 0..) |e, i| {
        if (matches(x.filter.items, e.name)) try x.visible.append(x.gpa, i);
    }
    x.clampSel();
}

/// Every space-separated term of `query` is in `name`, case-insensitively
/// (as the browser's search).
fn matches(query: []const u8, name: []const u8) bool {
    var terms = std.mem.tokenizeAny(u8, query, " \t");
    while (terms.next()) |t| {
        if (std.ascii.findIgnoreCase(name, t) == null) return false;
    }
    return true;
}

/// Keeps the selection in range and on screen.
fn clampSel(x: *Explorer) void {
    const n = x.visible.items.len;
    if (n == 0) {
        x.sel = 0;
        x.scroll = 0;
        return;
    }
    x.sel = @min(x.sel, n - 1);
    if (x.sel < x.scroll) x.scroll = x.sel;
    if (x.sel >= x.scroll + x.list_rows) x.scroll = x.sel + 1 - x.list_rows;
    x.scroll = @min(x.scroll, n -| x.list_rows);
}

fn setMsg(x: *Explorer, comptime fmt: []const u8, args: anytype) void {
    var w: Writer = .fixed(&x.msg_buf);
    // The messages are short; one cut short is still shown.
    w.print(fmt, args) catch {};
    x.msg_len = w.end;
}

fn lastCodePointStart(s: []const u8) usize {
    if (s.len == 0) return 0;
    var i = s.len - 1;
    while (i > 0 and s[i] & 0xC0 == 0x80) i -= 1;
    return i;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const Harness = struct {
    x: Explorer,
    out: Effects = .{},
    /// The fake filesystem folds case (as macOS's and Windows' do).
    folds: bool = false,

    /// Heap-allocated: `Exists` points at it.
    fn create(config: Config) !*Harness {
        const h = try testing.allocator.create(Harness);
        h.* = .{ .x = .init(testing.allocator, config) };
        return h;
    }

    fn destroy(h: *Harness) void {
        h.x.deinit();
        testing.allocator.destroy(h);
    }

    /// The files are the listing's entries.
    fn exists(ctx: *anyopaque, name: []const u8) bool {
        const h: *Harness = @ptrCast(@alignCast(ctx));
        for (h.x.entries) |e| {
            if (if (h.folds) std.ascii.eqlIgnoreCase(e.name, name) else std.mem.eql(u8, e.name, name)) return true;
        }
        return false;
    }

    fn listing(ns: []const []const u8) ![]Entry {
        const list = try testing.allocator.alloc(Entry, ns.len);
        for (list, ns, 0..) |*e, n, i| e.* = .{ .name = try testing.allocator.dupe(u8, n), .time = @intCast(1000 - i) };
        return list;
    }

    fn open(h: *Harness, mode: Mode, ns: []const []const u8) !void {
        h.out.clear();
        try h.x.open(mode, try listing(ns), .{ .ctx = h, .func = exists }, &h.out);
    }

    fn setListing(h: *Harness, ns: []const []const u8) !void {
        h.out.clear();
        try h.x.setListing(try listing(ns), &h.out);
    }

    fn press(h: *Harness, e: keys.Event) ![]const Effect {
        h.out.clear();
        try h.x.handle(.{ .key = e }, &h.out);
        return h.out.slice();
    }

    fn char(h: *Harness, c: u21) ![]const Effect {
        const e: keys.Event = if (c >= 'A' and c <= 'Z')
            .{ .key = .{ .char = keys.lower(c) }, .shifted = c, .mods = .{ .shift = true } }
        else
            keys.Event.char(c);
        return h.press(e);
    }

    fn named(h: *Harness, n: keys.Named) ![]const Effect {
        return h.press(keys.Event.named(n));
    }

    fn ctrl(h: *Harness, c: u21) ![]const Effect {
        return h.press(.{ .key = .{ .char = c }, .mods = .{ .ctrl = true } });
    }

    fn typeText(h: *Harness, s: []const u8) !void {
        const view = try std.unicode.Utf8View.init(s);
        var it = view.iterator();
        while (it.nextCodepoint()) |c| _ = try h.char(c);
    }

    fn selName(h: *Harness) []const u8 {
        return if (h.x.selected()) |e| e.name else "";
    }

    fn msg(h: *Harness) []const u8 {
        return h.x.message() orelse "";
    }

    fn confirmText(h: *Harness) ![]const u8 {
        const S = struct {
            var buf: [256]u8 = undefined;
        };
        var w: Writer = .fixed(&S.buf);
        try h.x.writeConfirm(&w);
        return w.buffered();
    }
};

fn expectEffects(want: []const Effect, got: []const Effect) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqual(std.meta.activeTag(w), std.meta.activeTag(g));
        switch (w) {
            .save => |n| try testing.expectEqualStrings(n, g.save),
            .load => |n| try testing.expectEqualStrings(n, g.load),
            .delete => |n| try testing.expectEqualStrings(n, g.delete),
            .handoff => |e| try testing.expect(e.eql(g.handoff)),
            .redraw, .closed => {},
        }
    }
}

fn hasEffect(effects: []const Effect, tag: std.meta.Tag(Effect)) bool {
    for (effects) |e| if (e == tag) return true;
    return false;
}

const four = [_][]const u8{ "boss 2", "alpha", "Boss 1", "bonus" };

test "load mode: opens in the list; the list keys move; Enter loads and closes" {
    const h = try Harness.create(.{});
    defer h.destroy();
    h.x.setListRows(2);
    try h.open(.load, &four);
    try testing.expect(h.x.is_open);
    try testing.expectEqual(Context.list, h.x.context);
    try testing.expectEqual(@as(?[]const u8, null), h.x.promptText());
    try testing.expectEqualStrings("boss 2", h.selName());

    _ = try h.char('j');
    try testing.expectEqualStrings("alpha", h.selName());
    _ = try h.named(.down);
    try testing.expectEqualStrings("Boss 1", h.selName());
    try testing.expectEqual(@as(usize, 1), h.x.scroll); // kept on screen
    _ = try h.char('k');
    _ = try h.named(.up);
    try testing.expectEqualStrings("boss 2", h.selName());
    try testing.expectEqual(@as(usize, 0), (try h.named(.up)).len); // at the top: nothing changes
    _ = try h.char('G');
    try testing.expectEqualStrings("bonus", h.selName());
    _ = try h.char('g');
    try testing.expectEqualStrings("boss 2", h.selName());
    _ = try h.named(.end);
    _ = try h.named(.home);
    try testing.expectEqualStrings("boss 2", h.selName());
    _ = try h.named(.page_down);
    try testing.expectEqualStrings("Boss 1", h.selName());
    _ = try h.ctrl('u');
    try testing.expectEqualStrings("boss 2", h.selName());
    _ = try h.ctrl('d');
    _ = try h.named(.page_up);
    try testing.expectEqualStrings("boss 2", h.selName());

    _ = try h.char('j');
    try expectEffects(&.{ .{ .load = "alpha" }, .closed }, try h.named(.enter));
    try testing.expect(!h.x.is_open);
    // Closed: keys do nothing.
    try testing.expectEqual(@as(usize, 0), (try h.char('j')).len);
}

test "held keys repeat moving and typing, never opening a layer; releases do nothing" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try h.open(.load, &four);
    var e = keys.Event.char('j');
    e.kind = .repeat;
    _ = try h.press(e);
    try testing.expectEqualStrings("alpha", h.selName());
    e = keys.Event.char('d');
    e.kind = .repeat;
    _ = try h.press(e);
    try testing.expectEqual(@as(?Overlay, null), h.x.overlay);
    e = keys.Event.char('?');
    e.kind = .release;
    try testing.expectEqual(@as(usize, 0), (try h.press(e)).len);

    try h.open(.save, &four);
    e = keys.Event.char('a');
    _ = try h.press(e);
    e.kind = .repeat;
    _ = try h.press(e);
    try testing.expectEqualStrings("aa", h.x.promptText().?);
}

test "save mode: opens in the name prompt; Enter saves a new name and closes" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try h.open(.save, &four);
    try testing.expectEqual(Context.name, h.x.context);
    try h.typeText("Zelda — dungeon 3");
    try testing.expectEqualStrings("Zelda — dungeon 3", h.x.promptText().?);
    _ = try h.named(.backspace);
    try testing.expectEqualStrings("Zelda — dungeon ", h.x.promptText().?);
    _ = try h.char('4');
    // The arrows move the selection from the prompt.
    _ = try h.named(.down);
    try testing.expectEqualStrings("alpha", h.selName());
    try testing.expectEqual(Context.name, h.x.context);
    try expectEffects(&.{ .redraw, .{ .save = "Zelda — dungeon 4" }, .closed }, try h.named(.enter));
    try testing.expect(!h.x.is_open);

    // Opening again starts afresh.
    try h.open(.save, &four);
    try testing.expectEqualStrings("", h.x.promptText().?);
    _ = try h.char('x');
    _ = try h.ctrl('u');
    try testing.expectEqualStrings("", h.x.promptText().?);
}

test "save mode: an existing name asks first; the filesystem decides which names are one" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try h.open(.save, &four);
    try h.typeText("alpha");
    try testing.expect(!hasEffect(try h.named(.enter), .save));
    try testing.expectEqualStrings("Overwrite 'alpha'?", try h.confirmText());
    // Any key but Enter cancels, back to the prompt with the name kept.
    try testing.expect(!hasEffect(try h.char('y'), .save));
    try testing.expectEqual(@as(?Overlay, null), h.x.overlay);
    try testing.expectEqualStrings("alpha", h.x.promptText().?);
    _ = try h.named(.enter);
    try expectEffects(&.{ .redraw, .{ .save = "alpha" }, .closed }, try h.named(.enter));

    // Case-sensitive: "ALPHA" is another state.
    try h.open(.save, &four);
    try h.typeText("ALPHA");
    try expectEffects(&.{ .redraw, .{ .save = "ALPHA" }, .closed }, try h.named(.enter));

    // Case-insensitive: "ALPHA" is alpha's file, and the question says so
    // in the name typed.
    h.folds = true;
    try h.open(.save, &four);
    try h.typeText("ALPHA");
    _ = try h.named(.enter);
    try testing.expectEqualStrings("Overwrite 'ALPHA'?", try h.confirmText());
    try expectEffects(&.{ .redraw, .{ .save = "ALPHA" }, .closed }, try h.named(.enter));
}

test "save mode: names are refused at typing time with the reason, and checked at Enter" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try h.open(.save, &.{});
    _ = try h.char('.');
    try testing.expectEqualStrings("", h.x.promptText().?);
    try testing.expectEqualStrings(names.Problem.leading_dot.message(), h.msg());
    _ = try h.char('a');
    try testing.expectEqualStrings("", h.msg()); // the next key clears it
    for ("/\\:*?\"<>|") |c| {
        _ = try h.char(c);
        try testing.expectEqualStrings("a", h.x.promptText().?);
        try testing.expectEqualStrings(names.refusedChar(c).?, h.msg());
    }
    _ = try h.char('.'); // not leading: fine while typing…
    try testing.expect(!hasEffect(try h.named(.enter), .save)); // …refused at Enter
    try testing.expectEqualStrings(names.Problem.trailing_space_or_dot.message(), h.msg());
    try testing.expect(h.x.is_open);

    _ = try h.ctrl('u');
    try testing.expect(!hasEffect(try h.named(.enter), .save));
    try testing.expectEqualStrings(names.Problem.empty.message(), h.msg());

    for (0..names.max_chars) |_| _ = try h.char('x');
    _ = try h.char('y');
    try testing.expectEqual(names.max_chars, h.x.promptText().?.len);
    try testing.expectEqualStrings(names.Problem.too_long.message(), h.msg());
}

test "Tab completes from the selected entry on, cycles, and Shift-Tab goes back" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try h.open(.save, &four);
    try h.typeText("bo");
    _ = try h.named(.tab);
    try testing.expectEqualStrings("boss 2", h.x.promptText().?); // the selected entry matches
    _ = try h.named(.tab);
    try testing.expectEqualStrings("Boss 1", h.x.promptText().?); // case-insensitive
    try testing.expectEqualStrings("Boss 1", h.selName());
    _ = try h.named(.tab);
    try testing.expectEqualStrings("bonus", h.x.promptText().?);
    _ = try h.named(.tab);
    try testing.expectEqualStrings("boss 2", h.x.promptText().?); // wraps
    const shift_tab: keys.Event = .{ .key = .{ .named = .tab }, .mods = .{ .shift = true } };
    _ = try h.press(shift_tab);
    try testing.expectEqualStrings("bonus", h.x.promptText().?);

    // An edit ends the cycle: Tab completes what is typed now.
    _ = try h.named(.backspace);
    try testing.expectEqualStrings("bonu", h.x.promptText().?);
    _ = try h.named(.tab);
    try testing.expectEqualStrings("bonus", h.x.promptText().?);
    _ = try h.named(.tab);
    try testing.expectEqualStrings("bonus", h.x.promptText().?); // the only match

    // Starting at the selection: from "alpha" on, "bo" finds "Boss 1".
    try h.open(.save, &four);
    _ = try h.named(.down);
    try h.typeText("bo");
    _ = try h.named(.tab);
    try testing.expectEqualStrings("Boss 1", h.x.promptText().?);
    // Shift-Tab first: at or before the selection.
    try h.open(.save, &four);
    _ = try h.named(.down);
    try h.typeText("bo");
    _ = try h.press(shift_tab);
    try testing.expectEqualStrings("boss 2", h.x.promptText().?);

    try h.open(.save, &four);
    try h.typeText("zz");
    _ = try h.named(.tab);
    try testing.expectEqualStrings("zz", h.x.promptText().?);
    try testing.expectEqualStrings(no_matches_text, h.msg());
    // An empty prompt cycles through every name.
    _ = try h.ctrl('u');
    _ = try h.named(.tab);
    try testing.expectEqualStrings("boss 2", h.x.promptText().?);
    _ = try h.named(.tab);
    try testing.expectEqualStrings("alpha", h.x.promptText().?);
}

test "save mode: Esc leaves the prompt for the list; Enter there overwrites, n goes back" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try h.open(.save, &four);
    try h.typeText("new");
    _ = try h.named(.escape);
    try testing.expectEqual(Context.list, h.x.context);
    try testing.expect(h.x.is_open);
    _ = try h.char('j');
    _ = try h.named(.enter);
    try testing.expectEqualStrings("Overwrite 'alpha'?", try h.confirmText());
    _ = try h.named(.escape);
    try testing.expectEqual(@as(?Overlay, null), h.x.overlay);
    _ = try h.named(.enter);
    try expectEffects(&.{ .redraw, .{ .save = "alpha" }, .closed }, try h.named(.enter));

    try h.open(.save, &four);
    try h.typeText("new");
    _ = try h.named(.escape);
    _ = try h.char('n');
    try testing.expectEqual(Context.name, h.x.context);
    try testing.expectEqualStrings("new", h.x.promptText().?); // the name stays
    // `n` in load mode does nothing.
    try h.open(.load, &four);
    _ = try h.char('n');
    try testing.expectEqual(Context.list, h.x.context);
    // Esc in the list closes.
    try expectEffects(&.{.closed}, try h.named(.escape));
}

test "the filter: incremental, Enter keeps it, Esc clears it" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try h.open(.load, &four);
    _ = try h.char('j'); // alpha
    _ = try h.char('/');
    try testing.expectEqual(Context.filter, h.x.context);
    try h.typeText("BO");
    try testing.expectEqual(@as(usize, 3), h.x.visibleCount());
    try testing.expectEqualStrings("boss 2", h.selName()); // alpha is gone: the first
    _ = try h.char(' ');
    _ = try h.char('1'); // terms
    try testing.expectEqual(@as(usize, 1), h.x.visibleCount());
    try testing.expectEqualStrings("Boss 1", h.selName());
    _ = try h.named(.backspace);
    try testing.expectEqual(@as(usize, 3), h.x.visibleCount());
    // `j` is text here; the arrows still move.
    _ = try h.char('j');
    try testing.expectEqualStrings("BO j", h.x.promptText().?);
    try testing.expectEqual(@as(usize, 0), h.x.visibleCount());
    _ = try h.named(.backspace);
    _ = try h.named(.backspace);
    _ = try h.named(.down);
    try testing.expectEqualStrings("Boss 1", h.selName());

    // Esc in the prompt clears it and restores the selection.
    _ = try h.named(.escape);
    try testing.expectEqual(Context.list, h.x.context);
    try testing.expectEqual(@as(usize, 4), h.x.visibleCount());
    try testing.expectEqualStrings("alpha", h.selName());

    // Enter keeps it; Esc in the list clears it, then closes.
    _ = try h.char('/');
    try h.typeText("bo");
    _ = try h.named(.down);
    _ = try h.named(.enter);
    try testing.expectEqual(Context.list, h.x.context);
    try testing.expectEqualStrings("bo", h.x.keptFilter().?);
    try testing.expectEqualStrings("Boss 1", h.selName());
    try testing.expect(!hasEffect(try h.named(.escape), .closed));
    try testing.expectEqual(@as(?[]const u8, null), h.x.keptFilter());
    try testing.expectEqual(@as(usize, 4), h.x.visibleCount());
    try testing.expectEqualStrings("Boss 1", h.selName()); // kept
    try testing.expect(hasEffect(try h.named(.escape), .closed));
}

test "Tab completes among the names the filter leaves" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try h.open(.save, &four);
    _ = try h.named(.escape);
    _ = try h.char('/');
    _ = try h.char('1');
    _ = try h.named(.enter);
    _ = try h.char('n');
    try h.typeText("b");
    _ = try h.named(.tab);
    try testing.expectEqualStrings("Boss 1", h.x.promptText().?);
    _ = try h.named(.tab);
    try testing.expectEqualStrings("Boss 1", h.x.promptText().?);
}

test "delete asks first, then the host's new listing keeps the selection" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try h.open(.load, &four);
    _ = try h.char('j');
    _ = try h.char('d');
    try testing.expectEqualStrings("Delete 'alpha'?", try h.confirmText());
    try testing.expect(!hasEffect(try h.char('d'), .delete)); // cancelled
    _ = try h.char('d');
    try expectEffects(&.{ .redraw, .{ .delete = "alpha" } }, try h.named(.enter));
    try testing.expect(h.x.is_open);
    try h.setListing(&.{ "boss 2", "Boss 1", "bonus" });
    try testing.expectEqualStrings("Boss 1", h.selName()); // alpha's row

    _ = try h.char('G');
    try h.setListing(&.{ "new", "boss 2", "Boss 1", "bonus" });
    try testing.expectEqualStrings("bonus", h.selName()); // the same entry
    try h.setListing(&.{"new"});
    try testing.expectEqualStrings("new", h.selName());
    try h.setListing(&.{});
    try testing.expectEqual(@as(?Entry, null), h.x.selected());

    // A failed delete: the host's message shows until the next key.
    h.out.clear();
    h.x.setMessage("could not delete 'x': AccessDenied", &h.out);
    try testing.expectEqualStrings("could not delete 'x': AccessDenied", h.msg());
    _ = try h.char('j');
    try testing.expectEqualStrings("", h.msg());
}

test "an empty list: Enter and d do nothing" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try h.open(.load, &.{});
    try testing.expectEqual(@as(usize, 0), h.x.visibleCount());
    try testing.expectEqual(@as(usize, 0), (try h.named(.enter)).len);
    try testing.expectEqual(@as(usize, 0), (try h.char('d')).len);
    try testing.expectEqual(@as(usize, 0), (try h.char('j')).len);
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try h.x.writeEmptyHint(&w);
    try testing.expectEqualStrings("Save one with Space s e, then type a name", w.buffered());

    try h.open(.save, &.{});
    _ = try h.named(.escape);
    try testing.expectEqual(@as(usize, 0), (try h.named(.enter)).len);
    _ = try h.char('n');
    try h.typeText("first");
    try expectEffects(&.{ .redraw, .{ .save = "first" }, .closed }, try h.named(.enter));
}

test "the leader closes from every layer but the prompts, where a printable one is typed" {
    const h = try Harness.create(.{});
    defer h.destroy();
    try h.open(.load, &four);
    try expectEffects(&.{.closed}, try h.char(' '));

    try h.open(.load, &four);
    _ = try h.char('?');
    try expectEffects(&.{.closed}, try h.char(' '));

    try h.open(.load, &four);
    _ = try h.char('d');
    try expectEffects(&.{.closed}, try h.char(' '));
    try testing.expectEqual(@as(?Overlay, null), h.x.overlay);

    try h.open(.save, &four);
    _ = try h.char('a');
    _ = try h.char(' ');
    try testing.expectEqualStrings("a ", h.x.promptText().?);
    try testing.expect(h.x.is_open);
    _ = try h.named(.escape);
    _ = try h.char('/');
    _ = try h.char(' ');
    try testing.expectEqualStrings(" ", h.x.promptText().?);
    try testing.expect(h.x.is_open);

    // A leader that isn't printable closes from the prompts too.
    const g = try Harness.create(.{ .leader = .{ .ctrl = 'g' } });
    defer g.destroy();
    try g.open(.save, &four);
    try expectEffects(&.{.closed}, try g.ctrl('g'));
    try g.open(.load, &four);
    _ = try g.char('/');
    try expectEffects(&.{.closed}, try g.ctrl('g'));
    // …and Space is just a key in the list.
    try g.open(.load, &four);
    try testing.expectEqual(@as(usize, 0), (try g.char(' ')).len);
}

test "Ctrl-C closes from every layer and is handed off" {
    const h = try Harness.create(.{});
    defer h.destroy();
    const cc: keys.Event = .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } };
    const setups = [_][]const keys.Event{
        &.{}, // the list
        &.{keys.Event.char('?')}, // help
        &.{keys.Event.char('d')}, // a confirmation
        &.{keys.Event.char('/')}, // the filter
    };
    for (setups) |s| {
        try h.open(.load, &four);
        for (s) |e| _ = try h.press(e);
        try expectEffects(&.{ .closed, .{ .handoff = cc } }, try h.press(cc));
        try testing.expect(!h.x.is_open);
    }
    try h.open(.save, &four); // the name prompt
    try expectEffects(&.{ .closed, .{ .handoff = cc } }, try h.press(cc));
}

test "the quick keys are handed off in the list only; the explorer stays open" {
    const h = try Harness.create(.{ .quick_save = .{ .function = 5 }, .quick_load = .{ .ctrl = 'l' } });
    defer h.destroy();
    try h.open(.load, &four);
    const f5 = keys.Event.named(.f5);
    const cl: keys.Event = .{ .key = .{ .char = 'l' }, .mods = .{ .ctrl = true } };
    try expectEffects(&.{.{ .handoff = f5 }}, try h.press(f5));
    try expectEffects(&.{.{ .handoff = cl }}, try h.press(cl));
    try testing.expect(h.x.is_open);
    var rep = f5;
    rep.kind = .repeat;
    try testing.expectEqual(@as(usize, 0), (try h.press(rep)).len);

    // Not in a prompt or an overlay.
    _ = try h.char('/');
    try testing.expect(!hasEffect(try h.press(f5), .handoff));
    _ = try h.named(.enter);
    _ = try h.char('?');
    try testing.expect(!hasEffect(try h.press(cl), .handoff));
    try h.open(.save, &four);
    try testing.expect(!hasEffect(try h.press(f5), .handoff));
}

test "help: opens, scrolls, closes; its sections cover every key table" {
    const h = try Harness.create(.{});
    defer h.destroy();
    h.x.setListRows(5);
    try h.open(.load, &four);
    _ = try h.char('?');
    try testing.expectEqual(Overlay.help, h.x.overlay.?);
    // Help's keys, not the list's: `d` does nothing.
    try testing.expectEqual(@as(usize, 0), (try h.char('d')).len);
    _ = try h.char('j');
    _ = try h.named(.page_down);
    try testing.expectEqual(@as(usize, 6), h.x.help_scroll);
    _ = try h.char('G');
    h.x.clampHelpScroll(20);
    try testing.expectEqual(@as(usize, 20), h.x.help_scroll);
    _ = try h.char('g');
    try testing.expectEqual(@as(usize, 0), h.x.help_scroll);
    _ = try h.named(.escape);
    try testing.expectEqual(@as(?Overlay, null), h.x.overlay);
    try testing.expect(h.x.is_open);
    try testing.expect(h.x.helpSections().ptr == &load_help);

    // In save mode, `?` is typed in the prompt; it opens help from the list.
    try h.open(.save, &four);
    _ = try h.char('?');
    try testing.expectEqual(@as(?Overlay, null), h.x.overlay);
    try testing.expectEqualStrings("", h.x.promptText().?); // `?` is refused in names
    _ = try h.named(.escape);
    _ = try h.char('?');
    try testing.expectEqual(Overlay.help, h.x.overlay.?);
    try testing.expect(h.x.helpSections().ptr == &save_help);

    // Every binding of every table is in its mode's help.
    for ([_]struct { []const HelpSection, []const []const Binding }{
        .{ &load_help, &.{ &load_keys, &list_keys, &common_keys, &filter_keys, &help_keys } },
        .{ &save_help, &.{ &save_keys, &list_keys, &common_keys, &filter_keys, &prompt_keys, &help_keys } },
    }) |c| for (c[1]) |table| for (table) |b| try testing.expect(inHelp(c[0], b));
}

fn inHelp(sections: []const HelpSection, b: Binding) bool {
    for (sections) |s| for (s.bindings) |hb| {
        if (hb.action == b.action and std.mem.eql(u8, hb.label, b.label)) return true;
    };
    return false;
}
