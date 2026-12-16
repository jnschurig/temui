//! The ROM browser's state machine: `keys.Input` in, `Effect`s out, in
//! `Modes`' style. Pure: time is passed in, directories are read by the app
//! (through the `Reader`) and handed back with `listingReady` or
//! `readFailed`, and nothing here touches the terminal.
//!
//! It holds the current logical directory, what was read of it (a
//! `Listing`, or why it can't be read), the entries the filter leaves
//! visible, the selection and scroll, and at most one pending read. While a
//! read is pending the previous listing stays: moving still works, Esc
//! abandons the read, and keys that would start another read or a launch
//! are ignored until it ends. A read the path prompt asks for (Tab, or
//! Enter on a path) replaces a pending one instead.
//!
//! Layers, bottom to top (D15), each backed out of by Esc:
//!   - the pending read, then a kept search filter;
//!   - a prompt: search (`/`) or path (`:`), which takes every key but the
//!     arrows, PgUp/PgDn and Ctrl-C;
//!   - the leader menu (`input.leader`, Space by default): the leader is
//!     checked ahead of every table, but a printable leader is typed in
//!     the prompts;
//!   - at most one box (help, a confirmation, install progress, an error),
//!     which consumes every key.
//! A transient notice and the Ctrl-C prompt let keys through. Ctrl-C reaches
//! the quit confirmation from every layer.
//!
//! Keys are dispatched only through the tables (`common_keys`,
//! `browse_keys`, `search_keys`, `path_keys`, `help_keys`), which the help
//! overlay is generated from, so the help can't drift from the bindings.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Os = std.Target.Os.Tag;
const keys = @import("../term/keys.zig");
const text = @import("../term/text.zig");
const Modes = @import("../play/Modes.zig");
const common = @import("../ui/common.zig");
const leader = @import("../ui/leader.zig");
const path = @import("../fs/path.zig");
const pathinput = @import("pathinput.zig");
const Listing = @import("Listing.zig");
const catalog = @import("../cores/catalog.zig");

const log = std.log.scoped(.browse);

const Browser = @This();

/// How long a read runs before the list area says it is reading.
pub const reading_notice_ns: i96 = 250 * std.time.ns_per_ms;
/// How long a notice shows.
pub const notice_ns: i96 = 3 * std.time.ns_per_s;

pub const busy_text = "Still reading another directory; try again in a moment";
pub const truncated_text = std.fmt.comptimePrint(
    "This directory has too many entries; only the first {d} were read",
    .{(Listing.Options{}).max_entries},
);
pub const no_matches_text = "no matches";
pub const install_hint = "Enter installs, any other key cancels";
pub const installing_hint = "Esc cancels";
pub const unsigned_note = "macOS builds are unsigned: trusted on first download.";

pub const Config = struct {
    os: Os = builtin.os.tag,
    /// For `~` in the path prompt: `$HOME`, or `%USERPROFILE%` on Windows.
    home: ?[]const u8 = null,
    /// Opens and closes the menu (`input.leader`).
    leader: leader.Key = .space,
    /// `roms.dir`, absolute and logical: where `~` goes. Null: not set.
    roms_dir: ?[]const u8 = null,
};

pub const no_roms_dir_text = "No ROM directory: set roms.dir in config.lua, or pass --roms.dir <path>";

/// Which entry to select once a read is done.
pub const Select = union(enum) {
    first,
    /// The entry with this name, else the first. Owned by the browser.
    name: []const u8,
};

pub const Effect = union(enum) {
    /// Anything shown changed: redraw.
    redraw,
    /// Read this directory (absolute, logical) and answer with
    /// `listingReady` or `readFailed`, or `readBusy` if the reader can't
    /// start. Valid until the read ends. Enter in the path prompt asks for
    /// one too, to learn what the path is without a stat on the main loop.
    read_dir: []const u8,
    /// As `read_dir`, with hidden entries (`include_hidden`): the path
    /// prompt's Tab completion.
    complete: []const u8,
    /// Abandon the current read (Esc while reading, or a read the path
    /// prompt asks for in its place). Comes before the effect that replaces
    /// it.
    abandon_read,
    /// Launch this ROM (absolute, logical). Valid until the next call.
    launch: []const u8,
    /// Return to the loaded game.
    resume_game,
    /// Show the controls screen (leader `c`).
    open_controls,
    /// The install confirmation was accepted: install, then launch.
    install,
    /// The install confirmation was declined: drop the launch.
    install_declined,
    /// Esc on the install progress box: set the installer's cancel flag.
    cancel_install,
    /// Quit (confirmed).
    quit,
};

pub const Effects = struct {
    buf: [16]Effect = undefined,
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
    // Moving.
    down,
    up,
    first,
    last,
    page_down,
    page_up,
    // Navigating.
    enter_dir,
    open,
    parent,
    reread,
    /// `~`: the ROM directory (`roms.dir`).
    roms_dir,
    back_to_game,
    // Layers.
    search,
    path,
    help,
    menu,
    /// Space `c`: the controls screen.
    controls,
    /// Esc: back out one layer.
    back,
    /// Space `q`: the quit prompt.
    quit,
    /// Ctrl-C: the quit prompt's shortcut (twice).
    ctrl_c,
    // Prompts.
    type,
    backspace,
    clear,
    delete_word,
    accept,
    complete,
    complete_back,
};

/// One key as the tables name it.
pub const KeySpec = union(enum) {
    /// A character, as typed (`produced`), so `G` and `g` differ. No Ctrl,
    /// Alt or Super.
    char: u21,
    /// A named key, Shift ignored, no chord modifier.
    named: keys.Named,
    /// A named key with Shift (Shift-Tab), no chord modifier. Listed before
    /// the same key's `named` entry.
    shift_named: keys.Named,
    /// Ctrl plus this character.
    ctrl: u21,
    /// Any key that types a printable character, Space included.
    printable,
    /// The configured leader: dispatched ahead of the tables (`handle`),
    /// so it never matches here; listed for help.
    leader,

    pub fn matches(k: KeySpec, e: keys.Event) bool {
        return switch (k) {
            .leader => false,
            .char => |c| !e.mods.chord() and e.produced() == c,
            .named => |n| !e.mods.chord() and e.key == .named and e.key.named == n,
            .shift_named => |n| !e.mods.chord() and e.mods.shift and e.key == .named and e.key.named == n,
            .ctrl => |c| e.isChord(c),
            .printable => !e.mods.chord() and if (e.produced()) |c| printable(c) else false,
        };
    }

    /// How help names the key, with `lead` as the leader.
    pub fn write(k: KeySpec, lead: leader.Key, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (k) {
            .leader => try leader.format(lead, w),
            .char => |c| if (c == ' ') try w.writeAll("Space") else try w.print("{u}", .{c}),
            .named => |n| try w.writeAll(namedLabel(n)),
            .shift_named => |n| try w.print("Shift-{s}", .{namedLabel(n)}),
            .ctrl => |c| try w.print("Ctrl-{c}", .{std.ascii.toUpper(@intCast(c))}),
            .printable => try w.writeAll("text"),
        }
    }
};

fn printable(c: u21) bool {
    return c >= 0x20 and c != 0x7f and !(c >= 0x80 and c < 0xa0);
}

fn namedLabel(n: keys.Named) []const u8 {
    return switch (n) {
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
        .f1 => "F1",
        .f2 => "F2",
        .f3 => "F3",
        .f4 => "F4",
        .f5 => "F5",
        .f6 => "F6",
        .f7 => "F7",
        .f8 => "F8",
        .f9 => "F9",
        .f10 => "F10",
        .f11 => "F11",
        .f12 => "F12",
        else => @tagName(n),
    };
}

pub const Binding = struct {
    keys: []const KeySpec,
    label: []const u8,
    action: Action,

    /// The keys, as help lists them: `j ↓`.
    pub fn writeKeys(b: Binding, lead: leader.Key, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (b.keys, 0..) |k, i| {
            if (i > 0) try w.writeByte(' ');
            try k.write(lead, w);
        }
    }
};

/// Keys every context takes, ahead of its own table.
pub const common_keys = [_]Binding{
    .{ .keys = &.{.{ .ctrl = 'c' }}, .label = "quit (twice, or Enter at the prompt)", .action = .ctrl_c },
};

/// The browser's keys with no prompt or box open.
pub const browse_keys = [_]Binding{
    .{ .keys = &.{ .{ .char = 'j' }, .{ .named = .down } }, .label = "down", .action = .down },
    .{ .keys = &.{ .{ .char = 'k' }, .{ .named = .up } }, .label = "up", .action = .up },
    .{ .keys = &.{ .{ .char = 'g' }, .{ .named = .home } }, .label = "first entry", .action = .first },
    .{ .keys = &.{ .{ .char = 'G' }, .{ .named = .end } }, .label = "last entry", .action = .last },
    .{ .keys = &.{ .{ .named = .page_down }, .{ .ctrl = 'd' } }, .label = "page down", .action = .page_down },
    .{ .keys = &.{ .{ .named = .page_up }, .{ .ctrl = 'u' } }, .label = "page up", .action = .page_up },
    .{ .keys = &.{ .{ .char = 'l' }, .{ .named = .right } }, .label = "into directory", .action = .enter_dir },
    .{ .keys = &.{.{ .named = .enter }}, .label = "open directory / launch ROM", .action = .open },
    .{ .keys = &.{ .{ .char = 'h' }, .{ .named = .left } }, .label = "parent directory", .action = .parent },
    .{ .keys = &.{.{ .char = 'R' }}, .label = "re-read directory", .action = .reread },
    .{ .keys = &.{.{ .char = '~' }}, .label = "ROM directory (roms.dir)", .action = .roms_dir },
    .{ .keys = &.{.{ .char = '/' }}, .label = "search", .action = .search },
    .{ .keys = &.{.{ .char = ':' }}, .label = "go to path", .action = .path },
    .{ .keys = &.{.{ .char = 'i' }}, .label = "back to the loaded game", .action = .back_to_game },
    .{ .keys = &.{.{ .char = '?' }}, .label = "help", .action = .help },
    .{ .keys = &.{.leader}, .label = "menu", .action = .menu },
    .{ .keys = &.{.{ .named = .escape }}, .label = "clear the search / cancel a read / back to the game", .action = .back },
};

/// The arrows and page keys, which pass through the prompts.
const passthrough_keys = [_]Binding{
    .{ .keys = &.{.{ .named = .down }}, .label = "down", .action = .down },
    .{ .keys = &.{.{ .named = .up }}, .label = "up", .action = .up },
    .{ .keys = &.{.{ .named = .page_down }}, .label = "page down", .action = .page_down },
    .{ .keys = &.{.{ .named = .page_up }}, .label = "page up", .action = .page_up },
};

/// The search prompt's keys (`/`).
pub const search_keys = [_]Binding{
    .{ .keys = &.{.printable}, .label = "type (Space separates terms)", .action = .type },
    .{ .keys = &.{.{ .named = .backspace }}, .label = "delete a character", .action = .backspace },
    .{ .keys = &.{.{ .ctrl = 'u' }}, .label = "clear", .action = .clear },
    .{ .keys = &.{.{ .named = .enter }}, .label = "keep the filter", .action = .accept },
    .{ .keys = &.{.{ .named = .escape }}, .label = "clear the filter", .action = .back },
} ++ passthrough_keys;

/// The path prompt's keys (`:`).
pub const path_keys = [_]Binding{
    .{ .keys = &.{.printable}, .label = "type", .action = .type },
    .{ .keys = &.{.{ .named = .backspace }}, .label = "delete a character", .action = .backspace },
    .{ .keys = &.{.{ .ctrl = 'w' }}, .label = "delete a path component", .action = .delete_word },
    .{ .keys = &.{.{ .ctrl = 'u' }}, .label = "clear", .action = .clear },
    .{ .keys = &.{.{ .shift_named = .tab }}, .label = "previous completion", .action = .complete_back },
    .{ .keys = &.{.{ .named = .tab }}, .label = "complete / next completion", .action = .complete },
    .{ .keys = &.{.{ .named = .enter }}, .label = "go to the directory / launch the ROM", .action = .accept },
    .{ .keys = &.{.{ .named = .escape }}, .label = "cancel", .action = .back },
} ++ passthrough_keys;

/// The help box's keys: it scrolls, since it is taller than most windows.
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
    return if (bindingFor(table, e)) |b| b.action else null;
}

pub fn bindingFor(table: []const Binding, e: keys.Event) ?Binding {
    for (table) |b| for (b.keys) |k| if (k.matches(e)) return b;
    return null;
}

pub const HelpSection = struct {
    title: []const u8,
    bindings: []const Binding,
};

/// The help overlay's contents, in order.
pub const help_sections = [_]HelpSection{
    .{ .title = "Browse", .bindings = &(browse_keys ++ common_keys) },
    .{ .title = "Search (/)", .bindings = &search_keys },
    .{ .title = "Path (:)", .bindings = &path_keys },
    .{ .title = "Help (?)", .bindings = &help_keys },
};

pub const MenuItem = struct {
    key: u21,
    label: []const u8,
    action: Action,
};

const all_menu_items = [_]MenuItem{
    .{ .key = '/', .label = "search", .action = .search },
    .{ .key = ':', .label = "go to path", .action = .path },
    .{ .key = 'R', .label = "re-read directory", .action = .reread },
    .{ .key = '~', .label = "ROM directory", .action = .roms_dir },
    .{ .key = '?', .label = "help", .action = .help },
    .{ .key = 'c', .label = "controls", .action = .controls },
    .{ .key = 'i', .label = "back to game", .action = .back_to_game },
    .{ .key = 'q', .label = "quit", .action = .quit },
};

fn menuFor(comptime loaded: bool) []const MenuItem {
    comptime {
        var out: [all_menu_items.len]MenuItem = undefined;
        var n: usize = 0;
        for (all_menu_items) |item| {
            if (item.action == .back_to_game and !loaded) continue;
            out[n] = item;
            n += 1;
        }
        const final = out[0..n].*;
        return &final;
    }
}

/// The leader menu, without and with a loaded game.
pub const menu_items = menuFor(false)[0..].*;
pub const menu_items_loaded = menuFor(true)[0..].*;

// ---- State -------------------------------------------------------------

pub const Content = union(enum) {
    /// Nothing read yet.
    none,
    listing: Listing,
    /// The directory couldn't be read.
    failed: anyerror,
};

const Pending = struct {
    /// Owned.
    path: []u8,
    select: Select,
    since: i96,
    /// Entries seen so far (`readProgress`).
    entries: u32 = 0,
    /// The reading notice is due (250 ms in) and has been drawn.
    shown: bool = false,
    /// A completion read (`complete`): the prompt text it completes (owned)
    /// and the length of its last component.
    completion: ?struct { text: []u8, prefix_len: usize } = null,
    /// Enter in the path prompt: `path` is what was entered. A directory
    /// becomes current; `error.NotDir` means a file, launched if it is a
    /// ROM; anything else is said in the prompt.
    path_enter: bool = false,

    /// The path prompt asked for it: Esc cancels the read, not the prompt.
    fn forPrompt(p: Pending) bool {
        return p.completion != null or p.path_enter;
    }
};

const Notice = struct {
    len: usize,
    until: i96,
};

/// The loaded game, if any.
pub const Loaded = struct {
    /// The ROM's logical path. Owned.
    path: []u8,
    /// Its name, for the switch confirmation. Owned.
    name: []u8,
};

pub const BoxKind = enum {
    help,
    quit,
    switch_game,
    install,
    installing,
    err,
    /// The Ctrl-C prompt (transient: keys pass).
    ctrl_c,
};

const Box = union(BoxKind) {
    help,
    quit,
    /// The ROM to launch. Owned.
    switch_game: []u8,
    install,
    installing: struct { received: u64 = 0, total: ?u64 = null },
    err,
    ctrl_c,
};

pub const BoxView = struct {
    kind: BoxKind,
    /// The text. Empty for help, which `help_sections` describes.
    lines: []const []const u8,
    /// Consumes every key.
    modal: bool,
};

const max_box_lines = 6;

pub const Context = enum { browse, search, path };

const Search = struct {
    /// The entry selected before the search, restored by Esc. Owned.
    prev: ?[]u8,
};

const PathPrompt = struct {
    text: std.ArrayList(u8) = .empty,
    /// Several candidates from the last Tab.
    cycle: ?pathinput.Cycle = null,
    /// "no matches", or why Enter or Tab failed. Owned.
    msg: ?[]u8 = null,
};

gpa: Allocator,
config: Config,
/// The current directory (logical, owned); null before the first read ends.
dir: ?[]u8 = null,
content: Content = .none,
/// Indexes into the listing's entries that the filter leaves.
visible: std.ArrayList(usize) = .empty,
/// Index into `visible`.
sel: usize = 0,
/// The first visible row shown.
scroll: usize = 0,
list_rows: usize = 1,
/// The search filter, owned (empty: none).
filter: std.ArrayList(u8) = .empty,
pending: ?Pending = null,
notice: ?Notice = null,
notice_buf: [512]u8 = undefined,
loaded: ?Loaded = null,
/// The path of the last `launch` effect.
launch_path: ?[]u8 = null,
search: ?Search = null,
path_prompt: ?PathPrompt = null,
menu_open: bool = false,
box: ?Box = null,
/// The box's text: `box_lines` slice `box_buf` (owned) or static text.
box_buf: ?[]u8 = null,
box_lines: [max_box_lines][]const u8 = undefined,
box_len: usize = 0,
/// When the Ctrl-C prompt goes away, while it shows.
ctrl_c_until: ?i96 = null,
/// The help box's first line shown. The view clamps it to the help's
/// length (`clampHelpScroll`), which depends on the window.
help_scroll: usize = 0,

pub fn init(gpa: Allocator, config: Config) Browser {
    return .{ .gpa = gpa, .config = config };
}

pub fn deinit(b: *Browser) void {
    if (b.dir) |d| b.gpa.free(d);
    b.dropContent();
    b.visible.deinit(b.gpa);
    b.filter.deinit(b.gpa);
    b.dropPending();
    b.clearLoaded();
    b.dropBox();
    b.dropSearch();
    b.dropPathPrompt();
    if (b.launch_path) |p| b.gpa.free(p);
    b.* = undefined;
}

// ---- The app's calls ---------------------------------------------------

/// Reads `dir` (absolute, logical) and selects `select` there: startup,
/// and the return from a game. Ignored while a read is pending.
pub fn open(b: *Browser, dir: []const u8, select: Select, now: i96, out: *Effects) Allocator.Error!void {
    if (b.pending != null) return;
    try b.requestRead(try b.gpa.dupe(u8, dir), select, now, out);
}

/// The pending read is done, and `listing` is now owned by the browser. A
/// directory read replaces what was shown and applies the pending
/// selection; a completion read completes the path prompt's text; the path
/// prompt's Enter on a directory closes the prompt and goes there.
pub fn listingReady(b: *Browser, listing: Listing, out: *Effects) Allocator.Error!void {
    const p = b.pending.?;
    if (p.completion != null) return b.completionReady(listing, out);
    if (p.path_enter) {
        log.info("path prompt: directory {f}", .{text.escaped(p.path)});
        b.dropPathPrompt();
    }
    b.pending = null;
    defer b.freeSelect(p.select);
    const same_dir = b.isCurrentDir(p.path);
    const prev_sel = b.sel;
    b.setDir(p.path, same_dir);
    b.dropContent();
    b.content = .{ .listing = listing };
    try b.refilter();
    b.sel = switch (p.select) {
        .first => 0,
        .name => |n| b.visibleIndexOf(n) orelse if (same_dir) prev_sel else 0,
    };
    b.clampSel();
    if (listing.truncated) {
        log.warn("{f}: too many entries, read the first {d}", .{ text.escaped(b.dir.?), listing.entries.len });
        b.setNotice(truncated_text, p.since);
    }
    out.push(.redraw);
}

/// The pending read failed. A directory read makes the directory current,
/// showing why it can't be read (`h` still goes up from it); a completion
/// read says so in the path prompt; the path prompt's Enter launches a ROM
/// file or says why it can't go there.
pub fn readFailed(b: *Browser, err: anyerror, out: *Effects) Allocator.Error!void {
    const p = b.pending.?;
    if (p.path_enter) return b.pathEnterFailed(err, out);
    log.warn("cannot read {f}: {s}", .{ text.escaped(p.path), Listing.reason(err) });
    if (p.completion != null) {
        defer b.dropPending();
        if (b.path_prompt != null) try b.setPromptMsg("cannot read {s}: {s}", .{ p.path, Listing.reason(err) });
        out.push(.redraw);
        return;
    }
    b.pending = null;
    b.freeSelect(p.select);
    b.setDir(p.path, b.isCurrentDir(p.path));
    b.dropContent();
    b.content = .{ .failed = err };
    b.visible.clearRetainingCapacity();
    b.sel = 0;
    b.scroll = 0;
    out.push(.redraw);
}

/// The app gave up on the pending read (the startup fallback): it is
/// dropped, and what was shown stays. The app abandons it in the `Reader`.
pub fn dropRead(b: *Browser, out: *Effects) void {
    if (b.pending == null) return;
    b.dropPending();
    out.push(.redraw);
}

/// The reader couldn't start the pending read: it is dropped, and a notice
/// says so.
pub fn readBusy(b: *Browser, now: i96, out: *Effects) void {
    log.info("reader busy: not reading {f}", .{text.escaped(b.pending.?.path)});
    b.dropPending();
    b.setNotice(busy_text, now);
    out.push(.redraw);
}

/// The pending read has seen `entries` entries so far.
pub fn readProgress(b: *Browser, entries: u32, now: i96, out: *Effects) void {
    const p = &(b.pending orelse return);
    if (p.entries == entries) return;
    p.entries = entries;
    b.tick(now, out);
    if (p.shown) out.push(.redraw);
}

/// Enter in the path prompt on something that isn't a readable directory.
/// A file (`error.NotDir`) is launched if its extension is a ROM's, as Enter
/// in the list does; anything else keeps the prompt open and says why. A
/// path whose parent is a file is `NotDir` too, and fails at launch.
fn pathEnterFailed(b: *Browser, err: anyerror, out: *Effects) Allocator.Error!void {
    const p = b.pending.?;
    b.pending = null;
    b.freeSelect(p.select);
    const entered = p.path;
    var owned = true;
    defer if (owned) b.gpa.free(entered);
    out.push(.redraw);
    if (b.path_prompt == null) return;
    switch (err) {
        error.NotDir => {
            if (catalog.systemForRom(entered) == null)
                return b.setPromptMsg("not a known ROM type: {s}", .{entered});
            log.info("path prompt: ROM {f}", .{text.escaped(entered)});
            b.dropPathPrompt();
            owned = false;
            try b.launchOrSwitch(entered, romStem(entered, b.config.os), out);
        },
        error.FileNotFound => try b.setPromptMsg("no such file or directory: {s}", .{entered}),
        else => {
            log.info("path prompt: cannot open {f}: {t}", .{ text.escaped(entered), err });
            try b.setPromptMsg("cannot open {s}: {s}", .{ entered, Listing.reason(err) });
        },
    }
}

/// Shows `msg` as a notice for 3 s from `now` (cut to fit its buffer).
pub fn setNotice(b: *Browser, msg: []const u8, now: i96) void {
    b.setNoticeFor(msg, now, notice_ns);
}

/// Shows `msg` as a notice for `duration` from `now`.
pub fn setNoticeFor(b: *Browser, msg: []const u8, now: i96, duration: i96) void {
    const n = utf8Cut(msg, b.notice_buf.len);
    @memcpy(b.notice_buf[0..n], msg[0..n]);
    b.notice = .{ .len = n, .until = now + duration };
}

/// Asks before installing `core` for a launch: Enter emits `install`, any
/// other key `install_declined`. `unsigned` adds the macOS note (D4).
pub fn askInstall(b: *Browser, core: []const u8, unsigned: bool, out: *Effects) Allocator.Error!void {
    const first = try std.fmt.allocPrint(b.gpa, "Install {s} from the libretro buildbot?", .{core});
    if (unsigned) {
        b.openBox(.install, &.{ first, unsigned_note, install_hint }, first, out);
    } else b.openBox(.install, &.{ first, install_hint }, first, out);
}

/// The install has started: a progress box until `installEnded`. Esc on it
/// emits `cancel_install` and closes it at once.
pub fn installStarted(b: *Browser, core: []const u8, out: *Effects) Allocator.Error!void {
    const first = try std.fmt.allocPrint(b.gpa, "Installing {s}", .{core});
    b.openBox(.{ .installing = .{} }, &.{ first, "", installing_hint }, first, out);
    try b.formatProgress();
}

/// The install has downloaded `received` of `total` bytes.
pub fn installProgress(b: *Browser, received: u64, total: ?u64, out: *Effects) Allocator.Error!void {
    const box = if (b.box) |*x| x else return;
    if (box.* != .installing) return;
    const p = &box.installing;
    if (p.received == received and std.meta.eql(p.total, total)) return;
    p.* = .{ .received = received, .total = total };
    try b.formatProgress();
    out.push(.redraw);
}

/// The install has ended, either way: the progress box closes.
pub fn installEnded(b: *Browser, out: *Effects) void {
    const box = b.box orelse return;
    if (box != .installing) return;
    b.closeBox(out);
}

/// An error box with `lines` (copied); any key closes it.
pub fn showError(b: *Browser, lines: []const []const u8, out: *Effects) Allocator.Error!void {
    std.debug.assert(lines.len <= max_box_lines);
    const buf = try std.mem.concat(b.gpa, u8, lines);
    var slices: [max_box_lines][]const u8 = undefined;
    var at: usize = 0;
    for (lines, 0..) |l, i| {
        slices[i] = buf[at..][0..l.len];
        at += l.len;
    }
    b.openBox(.err, slices[0..lines.len], buf, out);
}

/// The list area's height in rows.
pub fn setListRows(b: *Browser, rows: usize) void {
    b.list_rows = @max(rows, 1);
    b.clampSel();
}

/// A game is loaded from `rom` (logical path), named `name`.
pub fn setLoaded(b: *Browser, rom: []const u8, name: []const u8) Allocator.Error!void {
    const p = try b.gpa.dupe(u8, rom);
    errdefer b.gpa.free(p);
    const n = try b.gpa.dupe(u8, name);
    b.clearLoaded();
    b.loaded = .{ .path = p, .name = n };
}

pub fn clearLoaded(b: *Browser) void {
    const l = b.loaded orelse return;
    b.gpa.free(l.path);
    b.gpa.free(l.name);
    b.loaded = null;
}

// ---- Input -------------------------------------------------------------

pub fn handle(b: *Browser, input: keys.Input, now: i96, out: *Effects) Allocator.Error!void {
    b.tick(now, out);
    const e = switch (input) {
        .focus => return,
        .key => |e| e,
    };
    if (e.kind == .release) return;
    if (e.key == .named and e.key.named.isModifier()) return;

    if (actionFor(&common_keys, e)) |a| {
        if (e.kind == .press) try b.run(a, e, now, out);
        return;
    }
    if (b.box != null) {
        if (b.box.? == .help) return b.helpKey(e, out);
        if (e.kind == .press) try b.boxKey(e, out);
        return;
    }
    if (b.menu_open) {
        if (e.kind == .press) try b.menuKey(e, now, out);
        return;
    }
    // The leader, ahead of every table; in a prompt a printable leader is
    // typed instead. Its repeats do nothing.
    const lead = b.config.leader;
    if (leader.matches(lead, e) and (b.context() == .browse or !leader.printable(lead))) {
        if (e.kind == .press) try b.run(.menu, e, now, out);
        return;
    }
    const table: []const Binding = switch (b.context()) {
        .browse => &browse_keys,
        .search => &search_keys,
        .path => &path_keys,
    };
    const action = actionFor(table, e) orelse return;
    // A held key repeats moving and editing, never opening a layer.
    if (e.kind == .repeat and !repeats(action)) return;
    try b.run(action, e, now, out);
}

fn repeats(a: Action) bool {
    return switch (a) {
        .down, .up, .page_down, .page_up, .type, .backspace, .delete_word => true,
        else => false,
    };
}

/// Expires the notice and the Ctrl-C prompt, and shows the reading notice
/// once it is due.
pub fn tick(b: *Browser, now: i96, out: *Effects) void {
    if (b.notice) |n| if (now >= n.until) {
        b.notice = null;
        out.push(.redraw);
    };
    if (b.ctrl_c_until) |u| if (now >= u) {
        b.ctrl_c_until = null;
        out.push(.redraw);
    };
    if (b.pending) |*p| if (!p.shown and now >= p.since + reading_notice_ns) {
        p.shown = true;
        out.push(.redraw);
    };
}

/// When `tick` next has work, if ever.
pub fn nextDeadline(b: *const Browser) ?i96 {
    var d: ?i96 = if (b.notice) |n| n.until else null;
    if (b.ctrl_c_until) |u| d = if (d) |x| @min(x, u) else u;
    if (b.pending) |p| if (!p.shown) {
        const due = p.since + reading_notice_ns;
        d = if (d) |x| @min(x, due) else due;
    };
    return d;
}

fn run(b: *Browser, a: Action, e: keys.Event, now: i96, out: *Effects) Allocator.Error!void {
    switch (a) {
        .down => b.moveBy(1, out),
        .up => b.moveBy(-1, out),
        .first => b.moveTo(0, out),
        .last => b.moveTo(b.visible.items.len -| 1, out),
        .page_down => b.moveBy(@intCast(b.list_rows), out),
        .page_up => b.moveBy(-@as(isize, @intCast(b.list_rows)), out),
        .enter_dir, .open, .parent, .reread, .roms_dir => {
            // One read at a time; a launch waits for the read too.
            if (b.pending != null) return;
            switch (a) {
                .enter_dir => try b.enterSelected(false, now, out),
                .open => try b.enterSelected(true, now, out),
                .parent => try b.goParent(now, out),
                .reread => try b.reread(now, out),
                .roms_dir => try b.goRomsDir(now, out),
                else => unreachable,
            }
        },
        .back_to_game => if (b.loaded != null) {
            log.info("back to the loaded game", .{});
            out.push(.resume_game);
        },
        .search => if (b.context() != .search) {
            b.leavePrompt(out);
            try b.openSearch(out);
        },
        .path => if (b.context() != .path) {
            b.leavePrompt(out);
            b.path_prompt = .{};
            log.debug("path prompt opened", .{});
            out.push(.redraw);
        },
        .help => {
            b.help_scroll = 0;
            b.openBox(.help, &.{}, null, out);
        },
        .menu => {
            b.menu_open = true;
            log.info("menu opened", .{});
            out.push(.redraw);
        },
        .controls => {
            log.info("controls opened", .{});
            out.push(.open_controls);
        },
        .back => try b.back(out),
        .quit => b.openBox(.quit, &common.quit_prompt_text, null, out),
        .ctrl_c => try b.ctrlC(now, out),
        .type => try b.typeChar(e.produced().?, out),
        .backspace => try b.editPrompt(.backspace, out),
        .clear => try b.editPrompt(.clear, out),
        .delete_word => try b.editPrompt(.delete_word, out),
        .accept => try b.accept(now, out),
        .complete => try b.complete(.forward, now, out),
        .complete_back => try b.complete(.back, now, out),
    }
}

/// Esc with no box or menu open: the prompt, then the kept filter, then
/// the pending read, then back to the loaded game (as `i`). With nothing
/// open and no game loaded it does nothing (D15).
fn back(b: *Browser, out: *Effects) Allocator.Error!void {
    switch (b.context()) {
        .search => {
            const prev = b.search.?.prev;
            b.search.?.prev = null;
            defer if (prev) |p| b.gpa.free(p);
            b.dropSearch();
            b.filter.clearRetainingCapacity();
            try b.refilter();
            b.sel = if (prev) |p| b.visibleIndexOf(p) orelse 0 else 0;
            b.clampSel();
            log.debug("search cancelled", .{});
            out.push(.redraw);
        },
        .path => {
            if (b.pending) |p| if (p.forPrompt()) {
                // A completion or Enter read belongs to the prompt: Esc
                // cancels it first, and the prompt stays.
                b.abandonPending(out);
                return;
            };
            b.dropPathPrompt();
            log.debug("path prompt closed", .{});
            out.push(.redraw);
        },
        .browse => {
            if (b.filter.items.len > 0) {
                const keep = b.selectedIndex();
                b.filter.clearRetainingCapacity();
                try b.refilter();
                b.sel = if (keep) |k| std.mem.indexOfScalar(usize, b.visible.items, k) orelse 0 else 0;
                b.clampSel();
                log.debug("filter cleared", .{});
                out.push(.redraw);
                return;
            }
            if (b.pending != null) return b.abandonPending(out);
            if (b.loaded != null) {
                log.info("back to the loaded game (Esc)", .{});
                out.push(.resume_game);
            }
        },
    }
}

/// The menu (opened in a prompt by a leader that isn't printable) asked
/// for the other prompt: the search keeps its filter, as Enter does, and
/// the path prompt goes with its read.
fn leavePrompt(b: *Browser, out: *Effects) void {
    switch (b.context()) {
        .browse => {},
        .search => b.dropSearch(),
        .path => {
            if (b.pending) |p| if (p.forPrompt()) b.abandonPending(out);
            b.dropPathPrompt();
        },
    }
}

fn abandonPending(b: *Browser, out: *Effects) void {
    log.info("read abandoned: {f}", .{text.escaped(b.pending.?.path)});
    b.dropPending();
    out.push(.abandon_read);
    out.push(.redraw);
}

/// A read the path prompt asks for replaces a pending one.
fn supersedePending(b: *Browser, out: *Effects) void {
    if (b.pending != null) b.abandonPending(out);
}

fn ctrlC(b: *Browser, now: i96, out: *Effects) Allocator.Error!void {
    if (b.box) |box| if (box == .quit) {
        log.info("quit confirmed (Ctrl-C at the prompt)", .{});
        out.push(.quit);
        return;
    };
    if (b.ctrl_c_until) |u| if (now < u) {
        log.info("quit confirmed (second Ctrl-C)", .{});
        out.push(.quit);
        return;
    };
    // Closes the menu and any box but the install's progress, which the
    // prompt covers while it shows. A confirmation counts as declined.
    b.menu_open = false;
    if (b.box) |box| switch (box) {
        .installing, .ctrl_c => {},
        .install => {
            log.info("install declined (Ctrl-C)", .{});
            b.closeBox(out);
            out.push(.install_declined);
        },
        else => b.closeBox(out),
    };
    b.ctrl_c_until = now + common.ctrl_c_window_ns;
    out.push(.redraw);
}

fn boxKey(b: *Browser, e: keys.Event, out: *Effects) Allocator.Error!void {
    const named: ?keys.Named = if (e.key == .named and !e.mods.chord()) e.key.named else null;
    const enter = named == .enter;
    switch (b.box.?) {
        .help => unreachable, // `helpKey`
        .quit => if (common.confirmsQuit(e)) {
            log.info("quit confirmed", .{});
            out.push(.quit);
        } else {
            log.info("quit cancelled", .{});
            b.closeBox(out);
        },
        .switch_game => |target| {
            // `target` is ours now; `closeBox` frees the empty rest.
            b.box.?.switch_game = target[0..0];
            b.closeBox(out);
            if (!enter) {
                log.info("switch cancelled", .{});
                b.gpa.free(target);
                return;
            }
            log.info("switch confirmed", .{});
            b.emitLaunch(target, out);
        },
        .install => {
            b.closeBox(out);
            if (enter) {
                log.info("install confirmed", .{});
                out.push(.install);
            } else {
                log.info("install declined", .{});
                out.push(.install_declined);
            }
        },
        .installing => if (named == .escape) {
            log.info("install cancelled", .{});
            b.closeBox(out);
            out.push(.cancel_install);
        },
        .err => b.closeBox(out),
        .ctrl_c => unreachable, // never in `box`
    }
}

/// The help box: scrolling (held keys repeat) and closing.
fn helpKey(b: *Browser, e: keys.Event, out: *Effects) void {
    const a = actionFor(&help_keys, e) orelse return;
    if (e.kind == .repeat and !repeats(a)) return;
    const page = b.list_rows;
    const old = b.help_scroll;
    switch (a) {
        .down => b.help_scroll +|= 1,
        .up => b.help_scroll -|= 1,
        .page_down => b.help_scroll +|= page,
        .page_up => b.help_scroll -|= page,
        .first => b.help_scroll = 0,
        // The view clamps it to the last page.
        .last => b.help_scroll = std.math.maxInt(usize),
        .back => return b.closeBox(out),
        else => unreachable,
    }
    if (b.help_scroll != old) out.push(.redraw);
}

/// The help box shows `max + 1` positions (`0..max`): keeps the scroll in
/// them. Called by the view, which knows how many lines fit.
pub fn clampHelpScroll(b: *Browser, max: usize) void {
    b.help_scroll = @min(b.help_scroll, max);
}

fn menuKey(b: *Browser, e: keys.Event, now: i96, out: *Effects) Allocator.Error!void {
    if (leader.matches(b.config.leader, e)) return b.closeMenu(out);
    if (e.mods.chord()) return;
    switch (e.key) {
        .named => |n| if (n == .escape) b.closeMenu(out),
        .char => {
            const c = e.produced().?;
            for (b.menu()) |item| if (item.key == c) {
                b.closeMenu(out);
                return b.run(item.action, e, now, out);
            };
        },
    }
}

fn closeMenu(b: *Browser, out: *Effects) void {
    b.menu_open = false;
    out.push(.redraw);
}

fn moveBy(b: *Browser, delta: isize, out: *Effects) void {
    const n = b.visible.items.len;
    if (n == 0) return;
    const target: isize = @as(isize, @intCast(b.sel)) + delta;
    b.moveTo(@intCast(std.math.clamp(target, 0, @as(isize, @intCast(n - 1)))), out);
}

fn moveTo(b: *Browser, i: usize, out: *Effects) void {
    if (b.visible.items.len == 0 or i == b.sel) return;
    b.sel = i;
    b.clampSel();
    out.push(.redraw);
}

/// `l` (dirs only) or Enter (`launch_roms`) on the selected entry.
fn enterSelected(b: *Browser, launch_roms: bool, now: i96, out: *Effects) Allocator.Error!void {
    const e = b.selected() orelse return;
    const dir = b.dir.?;
    if (e.isDir()) {
        return b.requestRead(try path.join(b.gpa, dir, e.name, b.config.os), .first, now, out);
    }
    if (!launch_roms) return;
    try b.launchOrSwitch(try path.join(b.gpa, dir, e.name, b.config.os), e.stem(), out);
}

/// Launches `rom` (owned), or returns to it if it is the loaded game, or
/// asks first if another game is loaded.
fn launchOrSwitch(b: *Browser, rom: []u8, stem: []const u8, out: *Effects) Allocator.Error!void {
    if (b.loaded) |l| {
        if (std.mem.eql(u8, l.path, rom)) {
            b.gpa.free(rom);
            log.info("back to the loaded game", .{});
            out.push(.resume_game);
            return;
        }
        return b.openSwitchConfirm(rom, stem, out);
    }
    b.emitLaunch(rom, out);
}

fn goParent(b: *Browser, now: i96, out: *Effects) Allocator.Error!void {
    const dir = b.dir orelse return;
    const p = path.parent(dir, b.config.os) orelse return;
    const parent_dir = try b.gpa.dupe(u8, p.dir);
    errdefer b.gpa.free(parent_dir);
    const child = try b.gpa.dupe(u8, p.child_name);
    try b.requestRead(parent_dir, .{ .name = child }, now, out);
}

fn reread(b: *Browser, now: i96, out: *Effects) Allocator.Error!void {
    const dir = b.dir orelse return;
    const again = try b.gpa.dupe(u8, dir);
    errdefer b.gpa.free(again);
    const select: Select = if (b.selected()) |e| .{ .name = try b.gpa.dupe(u8, e.name) } else .first;
    try b.requestRead(again, select, now, out);
}

/// `~`: reads `roms.dir`; a missing one fails as any read does. Unset, a
/// notice says how to set it.
fn goRomsDir(b: *Browser, now: i96, out: *Effects) Allocator.Error!void {
    const dir = b.config.roms_dir orelse {
        log.info("~: no roms.dir set", .{});
        b.setNotice(no_roms_dir_text, now);
        out.push(.redraw);
        return;
    };
    log.info("~: the ROM directory {f}", .{text.escaped(dir)});
    try b.requestRead(try b.gpa.dupe(u8, dir), .first, now, out);
}

/// Takes ownership of `dir` and of `select`'s name.
fn requestRead(b: *Browser, dir: []u8, select: Select, now: i96, out: *Effects) Allocator.Error!void {
    std.debug.assert(b.pending == null);
    b.pending = .{ .path = dir, .select = select, .since = now };
    log.debug("read {f}", .{text.escaped(dir)});
    out.push(.{ .read_dir = dir });
}

/// Takes ownership of `rom`.
fn emitLaunch(b: *Browser, rom: []u8, out: *Effects) void {
    if (b.launch_path) |p| b.gpa.free(p);
    b.launch_path = rom;
    log.info("launch {f}", .{text.escaped(rom)});
    out.push(.{ .launch = rom });
}

/// Takes ownership of `rom`.
fn openSwitchConfirm(b: *Browser, rom: []u8, other: []const u8, out: *Effects) Allocator.Error!void {
    errdefer b.gpa.free(rom);
    const buf = try std.fmt.allocPrint(b.gpa, "Stop {s} and launch {s}? Unsaved progress is lost.", .{ b.loaded.?.name, other });
    b.openBox(.{ .switch_game = rom }, &.{ buf, common.confirm_hint }, buf, out);
}

// ---- Prompts -----------------------------------------------------------

fn openSearch(b: *Browser, out: *Effects) Allocator.Error!void {
    const prev: ?[]u8 = if (b.selected()) |e| try b.gpa.dupe(u8, e.name) else null;
    b.search = .{ .prev = prev };
    log.debug("search opened", .{});
    out.push(.redraw);
}

fn typeChar(b: *Browser, c: u21, out: *Effects) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(c, &buf) catch return;
    switch (b.context()) {
        .search => {
            try b.filter.appendSlice(b.gpa, buf[0..n]);
            try b.applyFilter(out);
        },
        .path => {
            const pp = &b.path_prompt.?;
            try pp.text.appendSlice(b.gpa, buf[0..n]);
            b.promptEdited(pp);
            out.push(.redraw);
        },
        .browse => unreachable,
    }
}

const Edit = enum { backspace, clear, delete_word };

fn editPrompt(b: *Browser, edit: Edit, out: *Effects) Allocator.Error!void {
    const buf = switch (b.context()) {
        .search => &b.filter,
        .path => &b.path_prompt.?.text,
        .browse => unreachable,
    };
    const keep = switch (edit) {
        .backspace => lastCodePointStart(buf.items),
        .clear => 0,
        .delete_word => pathinput.deleteWord(buf.items, b.config.os),
    };
    if (keep == buf.items.len) return;
    buf.shrinkRetainingCapacity(keep);
    if (b.path_prompt) |*pp| {
        b.promptEdited(pp);
        out.push(.redraw);
    } else try b.applyFilter(out);
}

/// The path prompt's text changed by hand: the cycle and message go.
fn promptEdited(b: *Browser, pp: *PathPrompt) void {
    if (pp.cycle) |*c| c.deinit(b.gpa);
    pp.cycle = null;
    if (pp.msg) |m| b.gpa.free(m);
    pp.msg = null;
}

/// Enter in a prompt: search keeps the filter, the path prompt reads what
/// was entered (see `Pending.path_enter`).
fn accept(b: *Browser, now: i96, out: *Effects) Allocator.Error!void {
    switch (b.context()) {
        .search => {
            b.dropSearch();
            log.debug("search kept: {d} of {d} shown", .{ b.visible.items.len, b.entryCount() });
            out.push(.redraw);
        },
        .path => {
            const pp = &b.path_prompt.?;
            const base = b.baseDir() orelse return b.noBaseDir(out);
            const expanded = try pathinput.expand(b.gpa, pp.text.items, base, b.config.home, b.config.os);
            b.supersedePending(out);
            b.pending = .{ .path = expanded, .select = .first, .since = now, .path_enter = true };
            log.debug("path prompt: read {f}", .{text.escaped(expanded)});
            out.push(.{ .read_dir = expanded });
            out.push(.redraw);
        },
        .browse => unreachable,
    }
}

/// Tab (`forward`) or Shift-Tab (`back`) in the path prompt: the next
/// candidate while cycling, else a completion read of the directory the
/// text names.
fn complete(b: *Browser, dir: pathinput.Cycle.Direction, now: i96, out: *Effects) Allocator.Error!void {
    const pp = &b.path_prompt.?;
    if (pp.cycle) |*c| if (c.continues(pp.text.items)) {
        const t = try c.step(b.gpa, dir);
        pp.text.clearRetainingCapacity();
        try pp.text.appendSlice(b.gpa, t);
        out.push(.redraw);
        return;
    };
    b.promptEdited(pp);
    const base = b.baseDir() orelse return b.noBaseDir(out);
    const cd = try pathinput.completionDir(b.gpa, pp.text.items, base, b.config.home, b.config.os);
    errdefer b.gpa.free(cd.dir);
    const snapshot = try b.gpa.dupe(u8, pp.text.items);
    errdefer b.gpa.free(snapshot);
    b.supersedePending(out);
    b.pending = .{
        .path = cd.dir,
        .select = .first,
        .since = now,
        .completion = .{ .text = snapshot, .prefix_len = cd.prefix.len },
    };
    log.debug("complete in {f}", .{text.escaped(cd.dir)});
    out.push(.{ .complete = cd.dir });
    out.push(.redraw);
}

fn completionReady(b: *Browser, listing: Listing, out: *Effects) Allocator.Error!void {
    var l = listing;
    defer l.deinit();
    const req = b.pending.?.completion.?;
    defer b.dropPending();
    const pp = if (b.path_prompt) |*x| x else return;
    // Typed over meanwhile: the result is stale.
    if (!std.mem.eql(u8, pp.text.items, req.text)) return;

    var c = try pathinput.complete(b.gpa, req.text, req.text[req.text.len - req.prefix_len ..], &l, b.config.os);
    out.push(.redraw);
    if (c.candidates.len == 0) {
        c.deinit();
        return b.setPromptMsg("{s}", .{no_matches_text});
    }
    pp.text.clearRetainingCapacity();
    pp.text.appendSlice(b.gpa, c.text) catch |err| {
        c.deinit();
        return err;
    };
    if (c.candidates.len == 1) return c.deinit();
    pp.cycle = .init(c);
}

/// The directory a relative path in the prompt is resolved against: the
/// current one, or the one being read before the first read ends.
fn baseDir(b: *const Browser) ?[]const u8 {
    if (b.dir) |d| return d;
    if (b.pending) |p| if (!p.forPrompt()) return p.path;
    return null;
}

fn noBaseDir(b: *Browser, out: *Effects) Allocator.Error!void {
    try b.setPromptMsg("no current directory: type an absolute path", .{});
    out.push(.redraw);
}

fn setPromptMsg(b: *Browser, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    const pp = &b.path_prompt.?;
    const m = try std.fmt.allocPrint(b.gpa, fmt, args);
    if (pp.msg) |old| b.gpa.free(old);
    pp.msg = m;
}

/// After a search edit: refilter, keeping the selected entry if it still
/// matches, else selecting the first match.
fn applyFilter(b: *Browser, out: *Effects) Allocator.Error!void {
    const keep = b.selectedIndex();
    try b.refilter();
    b.sel = if (keep) |k| std.mem.indexOfScalar(usize, b.visible.items, k) orelse 0 else 0;
    b.scroll = @min(b.scroll, b.sel);
    b.clampSel();
    out.push(.redraw);
}

// ---- Queries -----------------------------------------------------------

/// Which keys apply: the open prompt's, else the browser's.
pub fn context(b: *const Browser) Context {
    if (b.path_prompt != null) return .path;
    if (b.search != null) return .search;
    return .browse;
}

/// The selected entry, if any is visible.
pub fn selected(b: *const Browser) ?Listing.Entry {
    const l = switch (b.content) {
        .listing => |*l| l,
        else => return null,
    };
    if (b.visible.items.len == 0) return null;
    return l.entries[b.visible.items[b.sel]];
}

/// The directory's entry count (the status line's total).
pub fn entryCount(b: *const Browser) usize {
    return switch (b.content) {
        .listing => |l| l.entries.len,
        else => 0,
    };
}

/// The entry count for the reading notice, once `tick` has found it due
/// (250 ms into the read).
pub fn readingNotice(b: *const Browser) ?u32 {
    const p = b.pending orelse return null;
    return if (p.shown) p.entries else null;
}

pub fn noticeText(b: *const Browser) ?[]const u8 {
    const n = b.notice orelse return null;
    return b.notice_buf[0..n.len];
}

/// The leader menu's items while it is open.
pub fn menu(b: *const Browser) []const MenuItem {
    return if (b.loaded != null) &menu_items_loaded else &menu_items;
}

/// The box to draw: the Ctrl-C prompt while it shows, else the open box.
pub fn boxView(b: *const Browser) ?BoxView {
    if (b.ctrl_c_until != null) return .{ .kind = .ctrl_c, .lines = &common.ctrl_c_text, .modal = false };
    const box = b.box orelse return null;
    return .{ .kind = box, .lines = b.box_lines[0..b.box_len], .modal = true };
}

/// The directory the header shows: the current one, or the one being read
/// before the first read ends.
pub fn headerDir(b: *const Browser) ?[]const u8 {
    return b.baseDir();
}

/// The search filter once the search prompt has closed and kept it.
pub fn keptFilter(b: *const Browser) ?[]const u8 {
    if (b.search != null or b.filter.items.len == 0) return null;
    return b.filter.items;
}

/// The entries the filter leaves, in order.
pub fn visibleCount(b: *const Browser) usize {
    return b.visible.items.len;
}

pub fn visibleEntry(b: *const Browser, i: usize) Listing.Entry {
    return b.content.listing.entries[b.visible.items[i]];
}

/// The selection's index into the visible entries, and the first one shown.
pub fn selection(b: *const Browser) struct { sel: usize, scroll: usize } {
    return .{ .sel = b.sel, .scroll = b.scroll };
}

pub fn loadedName(b: *const Browser) ?[]const u8 {
    const l = b.loaded orelse return null;
    return l.name;
}

/// The path prompt's text, or the search query while searching.
pub fn promptText(b: *const Browser) ?[]const u8 {
    return switch (b.context()) {
        .path => b.path_prompt.?.text.items,
        .search => b.filter.items,
        .browse => null,
    };
}

/// The path prompt's message: "no matches", or why Tab or Enter failed.
pub fn promptMessage(b: *const Browser) ?[]const u8 {
    const pp = b.path_prompt orelse return null;
    return pp.msg;
}

/// The completion candidates the list area shows, and the one picked by
/// cycling, if any.
pub fn candidates(b: *const Browser) ?struct { items: []const pathinput.Candidate, current: ?usize } {
    const pp = b.path_prompt orelse return null;
    const c = pp.cycle orelse return null;
    return .{ .items = c.completion.candidates, .current = c.index };
}

// ---- Internals ---------------------------------------------------------

/// The listing index of the selected entry.
fn selectedIndex(b: *const Browser) ?usize {
    if (b.content != .listing or b.visible.items.len == 0) return null;
    return b.visible.items[b.sel];
}

fn isCurrentDir(b: *const Browser, p: []const u8) bool {
    return if (b.dir) |d| std.mem.eql(u8, d, p) else false;
}

/// Takes ownership of `p`. A different directory clears the filter.
fn setDir(b: *Browser, p: []u8, same: bool) void {
    if (b.dir) |d| b.gpa.free(d);
    b.dir = p;
    if (!same) {
        b.filter.clearRetainingCapacity();
        b.scroll = 0;
        // Nothing from before the search is left to restore.
        if (b.search) |*s| if (s.prev) |prev| {
            b.gpa.free(prev);
            s.prev = null;
        };
    }
}

fn refilter(b: *Browser) Allocator.Error!void {
    b.visible.clearRetainingCapacity();
    const l = switch (b.content) {
        .listing => |*l| l,
        else => return,
    };
    for (l.entries, 0..) |e, i| {
        if (Listing.matches(b.filter.items, e)) try b.visible.append(b.gpa, i);
    }
}

fn visibleIndexOf(b: *const Browser, name: []const u8) ?usize {
    const l = switch (b.content) {
        .listing => |*l| l,
        else => return null,
    };
    for (b.visible.items, 0..) |i, v| if (std.mem.eql(u8, l.entries[i].name, name)) return v;
    return null;
}

/// Keeps the selection in range and on screen.
fn clampSel(b: *Browser) void {
    const n = b.visible.items.len;
    if (n == 0) {
        b.sel = 0;
        b.scroll = 0;
        return;
    }
    b.sel = @min(b.sel, n - 1);
    if (b.sel < b.scroll) b.scroll = b.sel;
    if (b.sel >= b.scroll + b.list_rows) b.scroll = b.sel + 1 - b.list_rows;
    // No empty rows below the last entry while entries are scrolled off.
    b.scroll = @min(b.scroll, n -| b.list_rows);
}

/// Opens `box` with `lines` (copied into `box_lines`; they slice `buf`,
/// which the box takes ownership of, or static text). Closes the menu.
fn openBox(b: *Browser, box: Box, lines: []const []const u8, buf: ?[]u8, out: *Effects) void {
    std.debug.assert(lines.len <= max_box_lines);
    b.dropBox();
    b.box = box;
    b.box_buf = buf;
    @memcpy(b.box_lines[0..lines.len], lines);
    b.box_len = lines.len;
    b.menu_open = false;
    log.info("box: {s}", .{@tagName(box)});
    out.push(.redraw);
}

fn closeBox(b: *Browser, out: *Effects) void {
    b.dropBox();
    out.push(.redraw);
}

/// Rewrites the progress box's second line.
fn formatProgress(b: *Browser) Allocator.Error!void {
    const p = b.box.?.installing;
    var tmp: [64]u8 = undefined;
    const progress = (if (p.total) |t|
        std.fmt.bufPrint(&tmp, "{d} KiB of {d} KiB", .{ p.received / 1024, t / 1024 })
    else
        std.fmt.bufPrint(&tmp, "{d} KiB", .{p.received / 1024})) catch unreachable; // u64s fit
    // The first line slices the old buffer: copy it before freeing.
    const first = b.box_lines[0];
    const buf = try std.mem.concat(b.gpa, u8, &.{ first, progress });
    b.gpa.free(b.box_buf.?);
    b.box_buf = buf;
    b.box_lines[0] = buf[0..first.len];
    b.box_lines[1] = buf[first.len..];
}

fn dropBox(b: *Browser) void {
    if (b.box) |box| switch (box) {
        .switch_game => |t| b.gpa.free(t),
        else => {},
    };
    if (b.box_buf) |buf| b.gpa.free(buf);
    b.box = null;
    b.box_buf = null;
    b.box_len = 0;
}

fn dropSearch(b: *Browser) void {
    const s = b.search orelse return;
    if (s.prev) |p| b.gpa.free(p);
    b.search = null;
}

fn dropPathPrompt(b: *Browser) void {
    const pp = if (b.path_prompt) |*x| x else return;
    b.promptEdited(pp);
    pp.text.deinit(b.gpa);
    b.path_prompt = null;
}

fn dropContent(b: *Browser) void {
    switch (b.content) {
        .listing => |*l| l.deinit(),
        .none, .failed => {},
    }
    b.content = .none;
}

fn dropPending(b: *Browser) void {
    const p = b.pending orelse return;
    b.gpa.free(p.path);
    b.freeSelect(p.select);
    if (p.completion) |c| b.gpa.free(c.text);
    b.pending = null;
}

fn freeSelect(b: *Browser, s: Select) void {
    switch (s) {
        .first => {},
        .name => |n| b.gpa.free(n),
    }
}

/// Where the last code point of `s` starts.
fn lastCodePointStart(s: []const u8) usize {
    if (s.len == 0) return 0;
    var i = s.len - 1;
    while (i > 0 and s[i] & 0xC0 == 0x80) i -= 1;
    return i;
}

/// The longest prefix of `s` that fits `max` bytes, not splitting a UTF-8
/// sequence.
fn utf8Cut(s: []const u8, max: usize) usize {
    var n = @min(s.len, max);
    while (n < s.len and n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
    return n;
}

/// The ROM's name without its directory or extension.
fn romStem(rom: []const u8, os: Os) []const u8 {
    const name = if (path.parent(rom, os)) |p| p.child_name else rom;
    return name[0 .. name.len - std.fs.path.extension(name).len];
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;
const ms = std.time.ns_per_ms;

/// A listing of `names`, in the order given: a trailing `/` makes a
/// directory (the `/` is dropped), anything else a ROM.
fn fakeListing(names: []const []const u8) !Listing {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const entries = try a.alloc(Listing.Entry, names.len);
    var dirs: usize = 0;
    for (names, entries) |n, *e| {
        if (std.mem.endsWith(u8, n, "/")) {
            e.* = .{ .name = try a.dupe(u8, n[0 .. n.len - 1]), .system = null };
            dirs += 1;
        } else e.* = .{ .name = try a.dupe(u8, n), .system = catalog.systemForRom(n).? };
    }
    return .{ .arena = arena, .entries = entries, .dir_count = dirs, .truncated = false };
}

const Harness = struct {
    b: Browser,
    out: Effects = .{},
    t: i96 = 0,
    /// The last `read_dir` asked for, owned by the harness.
    asked: ?[]u8 = null,

    fn init() Harness {
        var h: Harness = .{ .b = .init(testing.allocator, .{ .os = .linux }) };
        h.b.setListRows(5);
        return h;
    }

    fn deinit(h: *Harness) void {
        if (h.asked) |a| testing.allocator.free(a);
        h.b.deinit();
    }

    fn record(h: *Harness) !void {
        for (h.out.slice()) |e| switch (e) {
            .read_dir => |p| {
                if (h.asked) |a| testing.allocator.free(a);
                h.asked = try testing.allocator.dupe(u8, p);
            },
            else => {},
        };
    }

    fn key(h: *Harness, e: keys.Event, t_ms: i96) ![]const Effect {
        h.t = t_ms * ms;
        h.out.clear();
        try h.b.handle(.{ .key = e }, h.t, &h.out);
        try h.record();
        return h.out.slice();
    }

    fn char(h: *Harness, c: u21) ![]const Effect {
        return h.key(.char(c), @divTrunc(h.t, ms));
    }

    fn named(h: *Harness, n: keys.Named) ![]const Effect {
        return h.key(.named(n), @divTrunc(h.t, ms));
    }

    /// Opens `dir` with `names` in it, as at startup.
    fn start(h: *Harness, dir: []const u8, names: []const []const u8) !void {
        h.out.clear();
        try h.b.open(dir, .first, h.t, &h.out);
        try h.record();
        try h.ready(names);
    }

    /// Answers the pending read with `names`.
    fn ready(h: *Harness, names: []const []const u8) !void {
        h.out.clear();
        try h.b.listingReady(try fakeListing(names), &h.out);
    }

    fn expectAsked(h: *const Harness, want: []const u8) !void {
        try testing.expectEqualStrings(want, h.asked orelse return error.TestNoRead);
    }

    fn expectSelected(h: *const Harness, want: []const u8) !void {
        try testing.expectEqualStrings(want, (h.b.selected() orelse return error.TestNoSelection).name);
    }
};

fn has(effects: []const Effect, tag: std.meta.Tag(Effect)) bool {
    for (effects) |e| if (e == tag) return true;
    return false;
}

fn launched(effects: []const Effect) ?[]const u8 {
    for (effects) |e| switch (e) {
        .launch => |p| return p,
        else => {},
    };
    return null;
}

fn ctrl(c: u21) keys.Event {
    return .{ .key = .{ .char = c }, .mods = .{ .ctrl = true } };
}

const ten = [_][]const u8{ "d0/", "d1/", "a.gb", "b.gb", "c.gb", "d.gb", "e.gb", "f.gb", "g.gb", "h.gb" };

test "moving: bounds, first and last, paging, and scroll" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &ten);
    try h.expectSelected("d0");

    // Bounds: up at the top does nothing.
    try testing.expect(!has(try h.char('k'), .redraw));
    try testing.expect(has(try h.char('j'), .redraw));
    try h.expectSelected("d1");
    _ = try h.named(.down);
    try h.expectSelected("a.gb");
    _ = try h.named(.up);
    try h.expectSelected("d1");

    // G and g are told apart by the produced character.
    _ = try h.key(.{ .key = .{ .char = 'g' }, .shifted = 'G', .mods = .{ .shift = true } }, 0);
    try h.expectSelected("h.gb");
    try testing.expectEqual(@as(usize, 5), h.b.scroll); // the last 5 rows show
    try testing.expect(!has(try h.char('j'), .redraw));
    _ = try h.char('g');
    try h.expectSelected("d0");
    try testing.expectEqual(@as(usize, 0), h.b.scroll);
    _ = try h.named(.end);
    try h.expectSelected("h.gb");
    _ = try h.named(.home);
    try h.expectSelected("d0");

    // A page is the list's height (5), clamped at the ends.
    _ = try h.named(.page_down);
    try h.expectSelected("d.gb");
    try testing.expectEqual(@as(usize, 1), h.b.scroll);
    _ = try h.key(ctrl('d'), 0);
    try h.expectSelected("h.gb");
    _ = try h.key(ctrl('u'), 0);
    try h.expectSelected("c.gb");
    try testing.expectEqual(@as(usize, 4), h.b.scroll);
    _ = try h.named(.page_up);
    try h.expectSelected("d0");

    // Repeats move; releases don't.
    _ = try h.key(.{ .key = .{ .char = 'j' }, .kind = .repeat }, 0);
    try h.expectSelected("d1");
    _ = try h.key(.{ .key = .{ .char = 'j' }, .kind = .release }, 0);
    try h.expectSelected("d1");

    // A smaller list keeps the selection on screen.
    _ = try h.named(.end);
    h.b.setListRows(2);
    try testing.expectEqual(@as(usize, 8), h.b.scroll);
    h.b.setListRows(20);
    try testing.expectEqual(@as(usize, 0), h.b.scroll);
}

test "moving in an empty directory does nothing" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/empty", &.{});
    for ([_]u21{ 'j', 'k', 'g', 'G', 'l' }) |c| try testing.expectEqual(@as(usize, 0), (try h.char(c)).len);
    try testing.expectEqual(@as(usize, 0), (try h.named(.enter)).len);
    try testing.expectEqual(@as(?Listing.Entry, null), h.b.selected());
}

test "l and Enter go into a directory and select its first entry" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &.{ "gb/", "snes/", "x.gb" });
    _ = try h.char('j');
    try testing.expect(has(try h.char('l'), .read_dir));
    try h.expectAsked("/roms/snes");
    // Still showing /roms until the read is done.
    try testing.expectEqualStrings("/roms", h.b.dir.?);
    try h.ready(&.{ "a.sfc", "b.sfc" });
    try testing.expectEqualStrings("/roms/snes", h.b.dir.?);
    try h.expectSelected("a.sfc");

    _ = try h.named(.left);
    try h.expectAsked("/roms");
    try h.ready(&.{ "gb/", "snes/", "x.gb" });
    try h.expectSelected("snes");
    _ = try h.char('k');
    _ = try h.named(.enter);
    try h.expectAsked("/roms/gb");
    try h.ready(&.{"t.gb"});
    try h.expectSelected("t.gb");
    _ = try h.named(.left);
    try h.ready(&.{ "gb/", "snes/", "x.gb" });
    _ = try h.named(.right);
    try h.expectAsked("/roms/gb");
}

test "l on a ROM does nothing" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &.{"x.gb"});
    try testing.expectEqual(@as(usize, 0), (try h.char('l')).len);
    try testing.expectEqual(@as(usize, 0), (try h.named(.right)).len);
}

test "h selects the directory left, and does nothing at the root" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms/snes", &.{"a.sfc"});
    _ = try h.char('h');
    try h.expectAsked("/roms");
    try h.ready(&.{ "gb/", "nes/", "snes/", "z.gb" });
    try h.expectSelected("snes");
    _ = try h.char('h');
    try h.expectAsked("/");
    try h.ready(&.{ "roms/", "usr/" });
    try h.expectSelected("roms");
    try testing.expectEqual(@as(usize, 0), (try h.char('h')).len);
    try testing.expectEqual(@as(usize, 0), (try h.named(.left)).len);

    // The child may be gone by then: the first entry is selected.
    try h.start("/roms/snes", &.{"a.sfc"});
    _ = try h.char('h');
    try h.ready(&.{ "gb/", "nes/" });
    try h.expectSelected("gb");
}

test "h at a Windows drive root does nothing" {
    var h: Harness = .init();
    defer h.deinit();
    h.b.config.os = .windows;
    try h.start("C:\\roms", &.{"a.sfc"});
    _ = try h.char('h');
    try h.expectAsked("C:\\");
    try h.ready(&.{"roms/"});
    try testing.expectEqual(@as(usize, 0), (try h.char('h')).len);
}

test "Enter on a ROM launches it" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &.{ "gb/", "Tetris.gb" });
    _ = try h.char('j');
    try testing.expectEqualStrings("/roms/Tetris.gb", launched(try h.named(.enter)).?);
}

test "Enter on the loaded ROM resumes it; on another it asks first" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &.{ "Mario.sfc", "Tetris.gb" });
    try h.b.setLoaded("/roms/Mario.sfc", "Mario");

    const fx = try h.named(.enter);
    try testing.expect(has(fx, .resume_game));
    try testing.expectEqual(@as(?[]const u8, null), launched(fx));

    _ = try h.char('j');
    const ask = try h.named(.enter);
    try testing.expectEqual(@as(?[]const u8, null), launched(ask));
    const lines = h.b.boxView().?.lines;
    try testing.expectEqualStrings("Stop Mario and launch Tetris? Unsaved progress is lost.", lines[0]);
    try testing.expectEqualStrings(common.confirm_hint, lines[1]);

    // Any other key cancels, and is consumed.
    try testing.expect(!has(try h.char('j'), .launch));
    try testing.expect(h.b.boxView() == null);
    try h.expectSelected("Tetris.gb");

    _ = try h.named(.enter);
    try testing.expectEqualStrings("/roms/Tetris.gb", launched(try h.named(.enter)).?);
    try testing.expect(h.b.boxView() == null);
}

test "R re-reads, keeping the selection by name" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &.{ "a.gb", "b.gb", "c.gb" });
    _ = try h.char('j');
    _ = try h.key(.{ .key = .{ .char = 'r' }, .shifted = 'R', .mods = .{ .shift = true } }, 0);
    try h.expectAsked("/roms");
    try h.ready(&.{ "0.gb", "a.gb", "b.gb", "c.gb" });
    try h.expectSelected("b.gb");
    // `r` alone isn't R.
    try testing.expectEqual(@as(usize, 0), (try h.char('r')).len);

    // The selected entry gone: the selection stays where it was.
    _ = try h.char('R');
    try h.ready(&.{ "0.gb", "a.gb", "c.gb" });
    try h.expectSelected("c.gb");
}

test "~ goes to roms.dir, from the keys and the menu; unset, a notice says how to set it; missing, the read fails" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms/gb", &.{"a.gb"});
    const tilde = shifted('`', '~');

    // Unset: no read, a notice.
    const none = try h.key(tilde, 0);
    try testing.expect(!has(none, .read_dir));
    try testing.expectEqualStrings(no_roms_dir_text, h.b.noticeText().?);

    h.b.config.roms_dir = "/home/u/roms";
    try testing.expect(has(try h.key(tilde, 10), .read_dir));
    try h.expectAsked("/home/u/roms");
    try h.ready(&.{ "gb/", "snes/" });
    try testing.expectEqualStrings("/home/u/roms", h.b.dir.?);
    try h.expectSelected("gb");

    // From the menu.
    _ = try h.char('l');
    try h.ready(&.{"a.gb"});
    _ = try h.char(' ');
    try testing.expect(has(try h.key(tilde, 20), .read_dir));
    try testing.expect(!h.b.menu_open);
    try h.expectAsked("/home/u/roms");

    // Missing: shown as unreadable, as any failed read.
    h.out.clear();
    const prev = testing.log_level;
    testing.log_level = .err;
    try h.b.readFailed(error.FileNotFound, &h.out);
    testing.log_level = prev;
    try testing.expectEqualStrings("/home/u/roms", h.b.dir.?);
    try testing.expectEqual(@as(anyerror, error.FileNotFound), h.b.content.failed);

    // Typed in the prompts.
    _ = try h.char(':');
    _ = try h.key(tilde, 30);
    try testing.expectEqualStrings("~", h.b.path_prompt.?.text.items);
}

test "a failed read shows the directory as unreadable; h still goes up" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &.{"locked/"});
    _ = try h.char('l');
    h.out.clear();
    const prev = testing.log_level;
    testing.log_level = .err;
    try h.b.readFailed(error.AccessDenied, &h.out);
    testing.log_level = prev;
    try testing.expectEqualStrings("/roms/locked", h.b.dir.?);
    try testing.expectEqual(@as(anyerror, error.AccessDenied), h.b.content.failed);
    try testing.expectEqual(@as(?Listing.Entry, null), h.b.selected());
    _ = try h.char('h');
    try h.expectAsked("/roms");
    try h.ready(&.{"locked/"});
    try h.expectSelected("locked");
}

test "reading: the notice after 250 ms, Esc abandons and keeps the listing" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &.{ "slow/", "a.gb" });
    _ = try h.key(.char('l'), 1000);
    h.out.clear();
    h.b.tick(1100 * ms, &h.out);
    try testing.expectEqual(@as(?u32, null), h.b.readingNotice());
    try testing.expectEqual(@as(?i96, 1250 * ms), h.b.nextDeadline());
    h.out.clear();
    h.b.tick(1250 * ms, &h.out);
    try testing.expect(has(h.out.slice(), .redraw));
    try testing.expectEqual(@as(?i96, null), h.b.nextDeadline());
    h.out.clear();
    h.b.readProgress(42, 1300 * ms, &h.out);
    try testing.expect(has(h.out.slice(), .redraw));
    try testing.expectEqual(@as(?u32, 42), h.b.readingNotice());

    // Moving works meanwhile; another read or a launch waits.
    _ = try h.key(.char('j'), 1400);
    try h.expectSelected("a.gb");
    try testing.expectEqual(@as(usize, 0), (try h.key(.named(.enter), 1400)).len);
    try testing.expectEqual(@as(usize, 0), (try h.key(.char('h'), 1400)).len);

    const esc = try h.key(.named(.escape), 1500);
    try testing.expect(has(esc, .abandon_read));
    try testing.expectEqual(@as(?u32, null), h.b.readingNotice());
    try testing.expectEqualStrings("/roms", h.b.dir.?);
    try h.expectSelected("a.gb");
    // With nothing pending and no game loaded, Esc does nothing.
    try testing.expectEqual(@as(usize, 0), (try h.key(.named(.escape), 1600)).len);
    // With a game loaded it goes back to it, as `i` does.
    try h.b.setLoaded("/roms/a.gb", "a");
    try testing.expect(has(try h.key(.named(.escape), 1650), .resume_game));
    h.b.clearLoaded();
    // And reads work again.
    _ = try h.key(.char('k'), 1700);
    try testing.expect(has(try h.key(.char('l'), 1700), .read_dir));
}

test "busy: the read is dropped and a notice shows for 3 s" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &.{"d/"});
    _ = try h.key(.char('l'), 0);
    h.out.clear();
    h.b.readBusy(0, &h.out);
    try testing.expectEqualStrings(busy_text, h.b.noticeText().?);
    try testing.expectEqual(@as(?u32, null), h.b.readingNotice());
    try testing.expectEqualStrings("/roms", h.b.dir.?);
    try testing.expect(has(try h.key(.char('l'), 1000), .read_dir));
    h.out.clear();
    h.b.tick(3000 * ms, &h.out);
    try testing.expectEqual(@as(?Notice, null), h.b.notice);
}

test "a directory change clears the filter; a re-read keeps it" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &.{ "sub/", "mario.gb", "zelda.gb" });
    try h.b.filter.appendSlice(testing.allocator, "zel");
    try h.b.refilter();
    try testing.expectEqual(@as(usize, 1), h.b.visible.items.len);
    _ = try h.char('R');
    try h.ready(&.{ "sub/", "mario.gb", "zelda.gb" });
    try testing.expectEqualStrings("zel", h.b.filter.items);
    try h.expectSelected("zelda.gb");
    try h.b.open("/roms/sub", .first, 0, &h.out);
    try h.ready(&.{"x.gb"});
    try testing.expectEqualStrings("", h.b.filter.items);
}

test "a truncated listing shows a notice" {
    var h: Harness = .init();
    defer h.deinit();
    try h.b.open("/big", .first, 0, &h.out);
    var l = try fakeListing(&.{"a.gb"});
    l.truncated = true;
    const prev = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = prev;
    try h.b.listingReady(l, &h.out);
    try testing.expectEqualStrings(truncated_text, h.b.noticeText().?);
}

// ---- Step 7b: prompts, overlays, key tables and help -------------------

fn typeStr(h: *Harness, s: []const u8) !void {
    var it = (try std.unicode.Utf8View.init(s)).iterator();
    while (it.nextCodepoint()) |c| _ = try h.char(c);
}

/// A key typed with Shift: `?` and `:` on a US layout.
fn shifted(base: u21, c: u21) keys.Event {
    return .{ .key = .{ .char = base }, .shifted = c, .mods = .{ .shift = true } };
}

fn completeAsked(effects: []const Effect) ?[]const u8 {
    for (effects) |e| switch (e) {
        .complete => |p| return p,
        else => {},
    };
    return null;
}

fn visibleNames(h: *const Harness, buf: [][]const u8) [][]const u8 {
    const l = h.b.content.listing;
    for (h.b.visible.items, 0..) |i, n| buf[n] = l.entries[i].name;
    return buf[0..h.b.visible.items.len];
}

fn expectVisible(h: *const Harness, want: []const []const u8) !void {
    var buf: [16][]const u8 = undefined;
    const got = visibleNames(h, &buf);
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

const games = [_][]const u8{ "saves/", "Mario Kart.sfc", "Super Mario.sfc", "Tetris.gb", "Zelda.sfc" };

test "search: every edit refilters; the selection keeps its entry or takes the first match" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &games);
    _ = try h.char('j');
    _ = try h.char('j');
    try h.expectSelected("Super Mario.sfc");

    try testing.expect(has(try h.char('/'), .redraw));
    try testing.expectEqual(Context.search, h.b.context());
    // `m` matches the selected entry: it stays.
    _ = try h.char('m');
    try expectVisible(&h, &.{ "Mario Kart.sfc", "Super Mario.sfc" });
    try h.expectSelected("Super Mario.sfc");
    // j, k, ? and Space are typed; terms are ANDed, case-insensitively.
    try typeStr(&h, "ario k");
    try testing.expectEqualStrings("mario k", h.b.promptText().?);
    try expectVisible(&h, &.{"Mario Kart.sfc"});
    try h.expectSelected("Mario Kart.sfc");
    _ = try h.key(shifted('/', '?'), 0);
    try testing.expectEqualStrings("mario k?", h.b.promptText().?);
    try testing.expectEqual(@as(usize, 0), h.b.visible.items.len);
    try testing.expectEqual(@as(?Listing.Entry, null), h.b.selected());
    // Backspace deletes a character; Ctrl-U clears.
    _ = try h.named(.backspace);
    try expectVisible(&h, &.{"Mario Kart.sfc"});
    _ = try h.key(ctrl('u'), 0);
    try testing.expectEqualStrings("", h.b.promptText().?);
    try testing.expectEqual(@as(usize, 5), h.b.visible.items.len);
    try h.expectSelected("Mario Kart.sfc");
    // Backspace on nothing does nothing.
    try testing.expectEqual(@as(usize, 0), (try h.named(.backspace)).len);

    // The arrows still move.
    _ = try h.named(.down);
    try h.expectSelected("Super Mario.sfc");
    // A multi-byte character is one Backspace.
    try typeStr(&h, "é");
    try testing.expectEqualStrings("é", h.b.promptText().?);
    _ = try h.named(.backspace);
    try testing.expectEqualStrings("", h.b.promptText().?);

    // Held keys repeat typing and Backspace; a held Enter doesn't close it.
    _ = try h.key(.{ .key = .{ .char = 'x' }, .kind = .repeat }, 0);
    _ = try h.key(.{ .key = .{ .char = 'x' }, .kind = .repeat }, 0);
    try testing.expectEqualStrings("xx", h.b.promptText().?);
    _ = try h.key(.{ .key = .{ .named = .backspace }, .kind = .repeat }, 0);
    _ = try h.key(.{ .key = .{ .named = .enter }, .kind = .repeat }, 0);
    try testing.expectEqualStrings("x", h.b.promptText().?);
    try testing.expectEqual(Context.search, h.b.context());
}

test "search: Enter keeps the filter, Esc in the prompt restores the selection" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &games);
    _ = try h.char('G');
    try h.expectSelected("Zelda.sfc");

    // Esc in the prompt: the filter goes, and so does the selection made.
    _ = try h.char('/');
    try typeStr(&h, "tet");
    try h.expectSelected("Tetris.gb");
    _ = try h.named(.escape);
    try testing.expectEqual(Context.browse, h.b.context());
    try testing.expectEqualStrings("", h.b.filter.items);
    try h.expectSelected("Zelda.sfc");

    // Enter keeps it; the query is still there for the header.
    _ = try h.char('/');
    try typeStr(&h, "sfc");
    _ = try h.named(.enter);
    try testing.expectEqual(Context.browse, h.b.context());
    try testing.expectEqualStrings("sfc", h.b.filter.items);
    try expectVisible(&h, &.{ "Mario Kart.sfc", "Super Mario.sfc", "Zelda.sfc" });
    // Browse keys work again on the filtered list.
    _ = try h.char('g');
    try h.expectSelected("Mario Kart.sfc");
    // `/` again edits the kept query.
    _ = try h.char('/');
    try testing.expectEqualStrings("sfc", h.b.promptText().?);
    _ = try h.named(.enter);

    // Esc on a kept filter clears it and keeps the selected entry.
    _ = try h.char('j');
    try h.expectSelected("Super Mario.sfc");
    _ = try h.named(.escape);
    try testing.expectEqualStrings("", h.b.filter.items);
    try testing.expectEqual(@as(usize, 5), h.b.visible.items.len);
    try h.expectSelected("Super Mario.sfc");
}

test "search: changing directory clears a kept filter" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &games);
    _ = try h.char('/');
    try typeStr(&h, "sav");
    _ = try h.named(.enter);
    try h.expectSelected("saves");
    _ = try h.char('l');
    try h.ready(&.{"a.gb"});
    try testing.expectEqualStrings("", h.b.filter.items);
    try h.expectSelected("a.gb");
}

test "path prompt: editing, and only the arrows and page keys pass through" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &ten);
    _ = try h.key(shifted(';', ':'), 0);
    try testing.expectEqual(Context.path, h.b.context());
    try typeStr(&h, "/a b/jk?h l/");
    try testing.expectEqualStrings("/a b/jk?h l/", h.b.promptText().?);
    try h.expectSelected("d0"); // j and k were typed
    _ = try h.key(ctrl('w'), 0);
    try testing.expectEqualStrings("/a b/", h.b.promptText().?);
    _ = try h.named(.backspace);
    try testing.expectEqualStrings("/a b", h.b.promptText().?);
    _ = try h.key(ctrl('u'), 0);
    try testing.expectEqualStrings("", h.b.promptText().?);
    // Home, G and Ctrl-D don't move; the arrows and PgDn do.
    try testing.expectEqual(@as(usize, 0), (try h.named(.home)).len);
    try testing.expectEqual(@as(usize, 0), (try h.key(ctrl('d'), 0)).len);
    _ = try h.named(.down);
    try h.expectSelected("d1");
    _ = try h.named(.page_down);
    try h.expectSelected("e.gb");
    _ = try h.named(.up);
    try h.expectSelected("d.gb");
    // Esc closes it, changing nothing.
    _ = try h.named(.escape);
    try testing.expectEqual(Context.browse, h.b.context());
    try testing.expectEqualStrings("/roms", h.b.dir.?);
}

test "path prompt: Tab completes through a read; several candidates cycle" {
    var h: Harness = .init();
    defer h.deinit();
    h.b.config.home = "/home/u";
    try h.start("/roms", &ten);
    _ = try h.char(':');
    try typeStr(&h, "snes/Ma");
    const fx = try h.named(.tab);
    try testing.expectEqualStrings("/roms/snes", completeAsked(fx).?);
    // The read is a completion read: it changes nothing in the list.
    try h.ready(&.{ "Mario Kart.sfc", "Mario World.sfc", "Metroid.sfc" });
    try testing.expectEqualStrings("/roms", h.b.dir.?);
    try testing.expectEqualStrings("snes/Mario ", h.b.promptText().?);
    const c = h.b.candidates().?;
    try testing.expectEqual(@as(usize, 2), c.items.len);
    try testing.expectEqual(@as(?usize, null), c.current);

    // Tab cycles forward, Shift-Tab back, both wrap.
    try testing.expectEqual(@as(?[]const u8, null), completeAsked(try h.named(.tab)));
    try testing.expectEqualStrings("snes/Mario Kart.sfc", h.b.promptText().?);
    _ = try h.named(.tab);
    try testing.expectEqualStrings("snes/Mario World.sfc", h.b.promptText().?);
    _ = try h.named(.tab);
    try testing.expectEqualStrings("snes/Mario Kart.sfc", h.b.promptText().?);
    _ = try h.key(.{ .key = .{ .named = .tab }, .mods = .{ .shift = true } }, 0);
    try testing.expectEqualStrings("snes/Mario World.sfc", h.b.promptText().?);
    try testing.expectEqual(@as(?usize, 1), h.b.candidates().?.current);

    // An edit ends the cycle; the next Tab reads again.
    _ = try h.named(.backspace);
    try testing.expect(h.b.candidates() == null);
    try testing.expect(completeAsked(try h.named(.tab)) != null);
    try h.ready(&.{ "Mario Kart.sfc", "Mario World.sfc" });
    try testing.expectEqualStrings("snes/Mario World.sfc", h.b.promptText().?);

    // A unique directory completes with a separator; `~/` is home.
    _ = try h.key(ctrl('u'), 0);
    try typeStr(&h, "~/r");
    try testing.expectEqualStrings("/home/u", completeAsked(try h.named(.tab)).?);
    try h.ready(&.{ "roms/", "x.gb" });
    try testing.expectEqualStrings("~/roms/", h.b.promptText().?);
    try testing.expect(h.b.candidates() == null);

    // No match: the text stays and the prompt says so.
    try typeStr(&h, "zz");
    _ = try h.named(.tab);
    try h.ready(&.{"a.gb"});
    try testing.expectEqualStrings("~/roms/zz", h.b.promptText().?);
    try testing.expectEqualStrings(no_matches_text, h.b.promptMessage().?);
    // Typing clears the message.
    _ = try h.char('z');
    try testing.expect(h.b.promptMessage() == null);
}

test "path prompt: a completion read that fails, is stale, or is cancelled with Esc" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &ten);
    _ = try h.char(':');
    try typeStr(&h, "/locked/x");
    _ = try h.named(.tab);
    h.out.clear();
    const prev = testing.log_level;
    testing.log_level = .err;
    try h.b.readFailed(error.AccessDenied, &h.out);
    testing.log_level = prev;
    try testing.expectEqualStrings("cannot read /locked: permission denied", h.b.promptMessage().?);
    try testing.expectEqualStrings("/roms", h.b.dir.?);
    try testing.expect(h.b.content == .listing);

    // Typed over while reading: the result is dropped.
    _ = try h.named(.tab);
    _ = try h.char('y');
    try h.ready(&.{"x1.gb"});
    try testing.expectEqualStrings("/locked/xy", h.b.promptText().?);
    try testing.expect(h.b.pending == null);

    // The reading notice shows, and Esc cancels the read but keeps the
    // prompt; a second Esc closes it.
    _ = try h.key(.named(.tab), 1000);
    h.out.clear();
    h.b.tick(1250 * ms, &h.out);
    try testing.expectEqual(@as(?u32, 0), h.b.readingNotice());
    try testing.expect(has(try h.key(.named(.escape), 1300), .abandon_read));
    try testing.expectEqual(Context.path, h.b.context());
    try testing.expectEqualStrings("/locked/xy", h.b.promptText().?);
    try testing.expect(!has(try h.key(.named(.escape), 1300), .abandon_read));
    try testing.expectEqual(Context.browse, h.b.context());
}

test "path prompt: Enter goes to a directory or launches a ROM; anything else stays open" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &ten);

    // A directory, relative to the current one: read through the reader,
    // with the prompt open until it is.
    _ = try h.char(':');
    try typeStr(&h, "snes/../gb");
    _ = try h.named(.enter);
    try h.expectAsked("/roms/gb");
    try testing.expectEqual(Context.path, h.b.context());
    try h.ready(&.{"t.gb"});
    try testing.expectEqual(Context.browse, h.b.context());
    try testing.expectEqualStrings("/roms/gb", h.b.dir.?);
    try h.expectSelected("t.gb");

    // Not a ROM, missing, or unreadable: a message, and the prompt stays.
    _ = try h.char(':');
    try typeStr(&h, "/etc/passwd");
    _ = try h.named(.enter);
    try h.expectAsked("/etc/passwd");
    h.out.clear();
    try h.b.readFailed(error.NotDir, &h.out);
    try testing.expectEqualStrings("not a known ROM type: /etc/passwd", h.b.promptMessage().?);
    try testing.expectEqual(Context.path, h.b.context());
    try testing.expectEqualStrings("/roms/gb", h.b.dir.?);
    _ = try h.named(.enter);
    try h.b.readFailed(error.FileNotFound, &h.out);
    try testing.expectEqualStrings("no such file or directory: /etc/passwd", h.b.promptMessage().?);
    _ = try h.named(.enter);
    const prev = testing.log_level;
    testing.log_level = .err;
    try h.b.readFailed(error.AccessDenied, &h.out);
    testing.log_level = prev;
    try testing.expectEqualStrings("cannot open /etc/passwd: permission denied", h.b.promptMessage().?);
    try testing.expectEqual(@as(?u32, null), h.b.readingNotice());

    // A ROM file launches.
    _ = try h.key(ctrl('u'), 0);
    try typeStr(&h, "/x/Tetris.gb");
    _ = try h.named(.enter);
    h.out.clear();
    try h.b.readFailed(error.NotDir, &h.out);
    try testing.expectEqualStrings("/x/Tetris.gb", launched(h.out.slice()).?);
    try testing.expectEqual(Context.browse, h.b.context());

    // With another game loaded, it asks first, naming the ROM.
    try h.b.setLoaded("/roms/Mario.sfc", "Mario");
    _ = try h.char(':');
    try typeStr(&h, "/x/Tetris.gb");
    _ = try h.named(.enter);
    h.out.clear();
    try h.b.readFailed(error.NotDir, &h.out);
    try testing.expectEqualStrings("Stop Mario and launch Tetris? Unsaved progress is lost.", h.b.boxView().?.lines[0]);
}

test "path prompt: Enter on a slow path shows the reading notice, and Esc cancels the read, not the prompt" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &ten);
    _ = try h.char(':');
    try typeStr(&h, "/mnt/stuck");
    _ = try h.key(.named(.enter), 1000);
    try h.expectAsked("/mnt/stuck");
    h.out.clear();
    h.b.tick(1300 * ms, &h.out);
    try testing.expectEqual(@as(?u32, 0), h.b.readingNotice());
    try testing.expect(has(try h.key(.named(.escape), 1400), .abandon_read));
    try testing.expectEqual(Context.path, h.b.context());
    try testing.expectEqualStrings("/mnt/stuck", h.b.promptText().?);
    try testing.expectEqualStrings("/roms", h.b.dir.?);
    try testing.expect(!has(try h.key(.named(.escape), 1500), .abandon_read));
    try testing.expectEqual(Context.browse, h.b.context());
}

test "path prompt: a typed path replaces a pending read" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &.{"slow/"});
    _ = try h.char('l');
    try h.expectAsked("/roms/slow");
    _ = try h.char(':');
    try typeStr(&h, "/other");
    const fx = try h.named(.enter);
    try testing.expect(fx[0] == .abandon_read);
    try h.expectAsked("/other");
    try h.ready(&.{"a.gb"});
    try testing.expectEqualStrings("/other", h.b.dir.?);
}

test "Esc backs out one layer: box, menu, prompt, filter, then the read" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &games);
    _ = try h.char('/');
    try typeStr(&h, "a");
    _ = try h.named(.enter);
    _ = try h.char('G');
    _ = try h.char('g');
    _ = try h.char('l');
    try h.expectAsked("/roms/saves");

    _ = try h.key(shifted('/', '?'), 0);
    try testing.expectEqual(BoxKind.help, h.b.boxView().?.kind);
    _ = try h.named(.escape);
    try testing.expect(h.b.boxView() == null);
    _ = try h.char(' ');
    try testing.expect(h.b.menu_open);
    _ = try h.named(.escape);
    try testing.expect(!h.b.menu_open);
    try testing.expectEqualStrings("a", h.b.filter.items);
    _ = try h.char(':');
    _ = try h.named(.escape);
    try testing.expectEqual(Context.browse, h.b.context());
    try testing.expect(h.b.pending != null);
    try testing.expect(!has(try h.named(.escape), .abandon_read)); // the filter
    try testing.expectEqualStrings("", h.b.filter.items);
    try testing.expect(has(try h.named(.escape), .abandon_read));
    try testing.expectEqual(@as(usize, 0), (try h.named(.escape)).len);
}

test "quit: Space q asks; Enter or q quits, any other key cancels" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &ten);
    _ = try h.char(' ');
    _ = try h.char('q');
    const v = h.b.boxView().?;
    try testing.expectEqual(BoxKind.quit, v.kind);
    try testing.expect(v.modal);
    try testing.expectEqualStrings(common.quit_prompt_text[0], v.lines[0]);
    try testing.expect(!has(try h.char('j'), .quit));
    try testing.expect(h.b.boxView() == null);
    try h.expectSelected("d0"); // consumed
    _ = try h.char(' ');
    _ = try h.char('q');
    try testing.expect(has(try h.named(.enter), .quit));
}

test "quit: q in the quit prompt quits, so Space q q does" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &ten);
    _ = try h.char(' ');
    _ = try h.char('q');
    try testing.expect(has(try h.char('q'), .quit));
}

test "Ctrl-C reaches the quit confirmation from every layer" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &ten);

    // A transient prompt; keys keep working; a second Ctrl-C within 3 s quits.
    _ = try h.key(ctrl('c'), 0);
    const v = h.b.boxView().?;
    try testing.expectEqual(BoxKind.ctrl_c, v.kind);
    try testing.expect(!v.modal);
    _ = try h.key(.char('j'), 100);
    try h.expectSelected("d1");
    try testing.expect(has(try h.key(ctrl('c'), 2000), .quit));

    // Past the window it starts over.
    h.out.clear();
    h.b.tick(3000 * ms, &h.out);
    try testing.expect(h.b.boxView() == null);
    try testing.expect(!has(try h.key(ctrl('c'), 3100), .quit));
    try testing.expectEqual(@as(?i96, 6100 * ms), h.b.nextDeadline());
    h.out.clear();
    h.b.tick(6100 * ms, &h.out);

    // From the search prompt: it stays open.
    _ = try h.key(.char('/'), 7000);
    _ = try h.key(ctrl('c'), 7000);
    try testing.expectEqual(Context.search, h.b.context());
    try testing.expect(has(try h.key(ctrl('c'), 7100), .quit));
    _ = try h.key(.named(.escape), 7100);

    // From the menu and help: they close.
    _ = try h.key(.char(' '), 20_000);
    _ = try h.key(ctrl('c'), 20_000);
    try testing.expect(!h.b.menu_open);
    _ = try h.key(.char('?'), 30_000);
    _ = try h.key(ctrl('c'), 30_000);
    try testing.expectEqual(BoxKind.ctrl_c, h.b.boxView().?.kind);
    h.out.clear();
    h.b.tick(40_000 * ms, &h.out);
    try testing.expect(h.b.boxView() == null);

    // At the quit prompt: quits at once.
    _ = try h.key(.char(' '), 50_000);
    _ = try h.key(.char('q'), 50_000);
    try testing.expect(has(try h.key(ctrl('c'), 50_000), .quit));
}

test "Ctrl-C declines an install, and covers the progress box" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &ten);
    h.out.clear();
    try h.b.askInstall("snes9x", false, &h.out);
    try testing.expect(has(try h.key(ctrl('c'), 0), .install_declined));
    h.out.clear();
    h.b.tick(5000 * ms, &h.out);

    h.out.clear();
    try h.b.installStarted("snes9x", &h.out);
    _ = try h.key(ctrl('c'), 6000);
    try testing.expectEqual(BoxKind.ctrl_c, h.b.boxView().?.kind);
    h.out.clear();
    h.b.tick(9000 * ms, &h.out);
    try testing.expectEqual(BoxKind.installing, h.b.boxView().?.kind);
}

test "confirmations: install, progress, errors" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &ten);

    // Install: Enter installs, any other key declines; macOS adds a note.
    h.out.clear();
    try h.b.askInstall("snes9x", true, &h.out);
    var v = h.b.boxView().?;
    try testing.expectEqual(BoxKind.install, v.kind);
    try testing.expectEqualStrings("Install snes9x from the libretro buildbot?", v.lines[0]);
    try testing.expectEqualStrings(unsigned_note, v.lines[1]);
    try testing.expectEqualStrings(install_hint, v.lines[2]);
    const declined = try h.char('j');
    try testing.expect(has(declined, .install_declined) and !has(declined, .install));
    try h.expectSelected("d0");
    h.out.clear();
    try h.b.askInstall("gambatte", false, &h.out);
    try testing.expectEqual(@as(usize, 2), h.b.boxView().?.lines.len);
    try testing.expect(has(try h.named(.enter), .install));
    try testing.expect(h.b.boxView() == null);

    // Progress: updates redraw, other keys are consumed, Esc cancels.
    h.out.clear();
    try h.b.installStarted("gambatte", &h.out);
    v = h.b.boxView().?;
    try testing.expectEqualStrings("Installing gambatte", v.lines[0]);
    try testing.expectEqualStrings("0 KiB", v.lines[1]);
    h.out.clear();
    try h.b.installProgress(2048, 8192, &h.out);
    try testing.expect(has(h.out.slice(), .redraw));
    try testing.expectEqualStrings("2 KiB of 8 KiB", h.b.boxView().?.lines[1]);
    try testing.expectEqualStrings("Installing gambatte", h.b.boxView().?.lines[0]);
    h.out.clear();
    try h.b.installProgress(2048, 8192, &h.out);
    try testing.expectEqual(@as(usize, 0), h.out.len);
    try testing.expectEqual(@as(usize, 0), (try h.char('j')).len);
    try testing.expectEqual(@as(usize, 0), (try h.named(.enter)).len);
    try testing.expect(has(try h.named(.escape), .cancel_install));
    try testing.expect(h.b.boxView() == null);
    // Ended: the box closes.
    h.out.clear();
    try h.b.installStarted("gambatte", &h.out);
    h.out.clear();
    h.b.installEnded(&h.out);
    try testing.expect(h.b.boxView() == null);

    // An error box: lines copied, any key closes it.
    var line = "cannot load x.gb: bad ROM".*;
    h.out.clear();
    try h.b.showError(&.{ "Launch failed", &line }, &h.out);
    line[0] = 'X';
    v = h.b.boxView().?;
    try testing.expectEqual(BoxKind.err, v.kind);
    try testing.expectEqualStrings("cannot load x.gb: bad ROM", v.lines[1]);
    _ = try h.char('j');
    try testing.expect(h.b.boxView() == null);
    try h.expectSelected("d0");
}

test "help: ? opens it, ? Esc or Enter close it, and ? is typed in prompts" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &ten);
    for ([_]keys.Event{ shifted('/', '?'), .named(.escape), .named(.enter) }) |close| {
        _ = try h.key(shifted('/', '?'), 0);
        const v = h.b.boxView().?;
        try testing.expectEqual(BoxKind.help, v.kind);
        try testing.expectEqual(@as(usize, 0), v.lines.len);
        try testing.expectEqual(@as(usize, 0), (try h.char('x')).len); // consumed
        try testing.expectEqual(@as(usize, 0), (try h.char(' ')).len);
        try testing.expectEqual(@as(usize, 0), (try h.char('k')).len); // at the top
        _ = try h.key(close, 0);
        try testing.expect(h.b.boxView() == null);
    }
    try h.expectSelected("d0");

    _ = try h.char('/');
    _ = try h.char('?');
    try testing.expectEqualStrings("?", h.b.promptText().?);
    try testing.expect(h.b.boxView() == null);
    _ = try h.named(.escape);
    _ = try h.char(':');
    _ = try h.char('?');
    try testing.expectEqualStrings("?", h.b.promptText().?);
    try testing.expect(h.b.boxView() == null);
}

test "help scrolls: j/k by a line, pages, g/G; reopening starts at the top" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &ten);
    _ = try h.key(shifted('/', '?'), 0);
    try testing.expect(has(try h.char('j'), .redraw));
    try testing.expect(has(try h.named(.down), .redraw));
    try testing.expectEqual(@as(usize, 2), h.b.help_scroll);
    _ = try h.char('k');
    try testing.expectEqual(@as(usize, 1), h.b.help_scroll);
    _ = try h.named(.page_down);
    try testing.expectEqual(@as(usize, 6), h.b.help_scroll);
    _ = try h.key(ctrl('u'), 0);
    try testing.expectEqual(@as(usize, 1), h.b.help_scroll);
    _ = try h.key(shifted('g', 'G'), 0);
    h.b.clampHelpScroll(30);
    try testing.expectEqual(@as(usize, 30), h.b.help_scroll);
    _ = try h.char('k');
    try testing.expectEqual(@as(usize, 29), h.b.help_scroll);
    // Held keys repeat the scroll.
    _ = try h.key(.{ .key = .{ .char = 'j' }, .kind = .repeat }, 0);
    try testing.expectEqual(@as(usize, 30), h.b.help_scroll);
    _ = try h.char('g');
    try testing.expectEqual(@as(usize, 0), h.b.help_scroll);
    _ = try h.char('G');
    _ = try h.named(.escape);
    _ = try h.key(shifted('/', '?'), 0);
    try testing.expectEqual(@as(usize, 0), h.b.help_scroll);
    // The list underneath didn't move.
    _ = try h.named(.enter);
    try h.expectSelected("d0");
}

test "the menu: browser actions, back to game when loaded, and q" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &ten);
    _ = try h.char(' ');
    try testing.expectEqual(@as(usize, menu_items.len), h.b.menu().len);
    for (h.b.menu()) |item| try testing.expect(item.action != .back_to_game);
    // An unbound key leaves it open; Space closes it.
    _ = try h.char('x');
    try testing.expect(h.b.menu_open);
    _ = try h.char(' ');
    try testing.expect(!h.b.menu_open);
    // An item runs and closes it.
    _ = try h.char(' ');
    _ = try h.char('/');
    try testing.expect(!h.b.menu_open);
    try testing.expectEqual(Context.search, h.b.context());
    _ = try h.named(.escape);

    // `i` only with a game loaded, directly or from the menu.
    try testing.expectEqual(@as(usize, 0), (try h.char('i')).len);
    try h.b.setLoaded("/roms/a.gb", "a");
    try testing.expect(has(try h.char('i'), .resume_game));
    _ = try h.char(' ');
    try testing.expectEqual(@as(usize, menu_items_loaded.len), h.b.menu().len);
    try testing.expect(has(try h.char('i'), .resume_game));

    // `c`: the controls screen, from the menu only, with or without a game.
    try testing.expectEqual(@as(usize, 0), (try h.char('c')).len);
    for ([_][]const MenuItem{ &menu_items, &menu_items_loaded }) |items| {
        try testing.expect(for (items) |item| {
            if (item.key == 'c' and item.action == .controls) break true;
        } else false);
    }
    _ = try h.char(' ');
    try testing.expect(has(try h.char('c'), .open_controls));
    try testing.expect(!h.b.menu_open);
}

/// An event that `spec` matches.
fn eventFor(spec: KeySpec) keys.Event {
    return switch (spec) {
        .char => |c| if (c >= 'A' and c <= 'Z') shifted(keys.lower(c), c) else .char(c),
        .named => |n| .named(n),
        .shift_named => |n| .{ .key = .{ .named = n }, .mods = .{ .shift = true } },
        .ctrl => |c| ctrl(c),
        .printable => .char('x'),
        .leader => .char(' '),
    };
}

test "key tables: each entry dispatches to its action, and help lists it" {
    const tables = [_][]const Binding{ &(browse_keys ++ common_keys), &(common_keys ++ search_keys), &(common_keys ++ path_keys), &(common_keys ++ help_keys) };
    for (tables, help_sections) |table, section| {
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();
        for (section.bindings) |b| {
            try b.writeKeys(.space, &buf.writer);
            try buf.writer.print("  {s}\n", .{b.label});
        }
        const help = buf.written();
        for (table) |b| {
            for (b.keys) |k| {
                // Not shadowed by an earlier entry. The leader is
                // dispatched ahead of the tables.
                if (k == .leader)
                    try testing.expectEqual(Action.menu, b.action)
                else
                    try testing.expectEqual(b.action, actionFor(table, eventFor(k)).?);
                var name: [32]u8 = undefined;
                var w: std.Io.Writer = .fixed(&name);
                try k.write(.space, &w);
                const is_common = actionFor(&common_keys, eventFor(k)) != null;
                if (!is_common) try testing.expect(std.mem.indexOf(u8, help, w.buffered()) != null);
            }
            const is_common = b.action == .ctrl_c;
            if (!is_common) try testing.expect(std.mem.indexOf(u8, help, b.label) != null);
        }
    }
}

test "key tables: a key no table has does nothing in any context" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &ten);
    _ = try h.char('j');

    var universe: std.ArrayList(keys.Event) = .empty;
    defer universe.deinit(testing.allocator);
    var c: u21 = 0x20;
    while (c < 0x7f) : (c += 1) {
        try universe.append(testing.allocator, .char(c));
        if (c >= 'a' and c <= 'z') {
            try universe.append(testing.allocator, shifted(c, c - 32));
            try universe.append(testing.allocator, ctrl(c));
            try universe.append(testing.allocator, .{ .key = .{ .char = c }, .mods = .{ .alt = true } });
        }
    }
    for (std.enums.values(keys.Named)) |n| {
        if (n.isModifier()) continue;
        try universe.append(testing.allocator, .named(n));
        try universe.append(testing.allocator, .{ .key = .{ .named = n }, .mods = .{ .shift = true } });
        try universe.append(testing.allocator, .{ .key = .{ .named = n }, .mods = .{ .ctrl = true } });
    }

    const contexts = [_]struct { open: ?u21, table: []const Binding }{
        .{ .open = null, .table = &browse_keys },
        .{ .open = '/', .table = &search_keys },
        .{ .open = ':', .table = &path_keys },
    };
    for (contexts) |ctx| {
        if (ctx.open) |o| _ = try h.char(o);
        for (universe.items) |e| {
            if (actionFor(&common_keys, e) != null or actionFor(ctx.table, e) != null) continue;
            // The leader goes ahead of the tables (Space, typed in a prompt).
            if (ctx.open == null and leader.matches(h.b.config.leader, e)) continue;
            const fx = try h.key(e, 0);
            if (fx.len != 0) {
                std.debug.print("{t}: {f} dispatched outside the table\n", .{ h.b.context(), e });
                return error.TestUnexpectedResult;
            }
        }
        if (ctx.open != null) _ = try h.named(.escape);
    }
}

test "leader: a configured leader opens and closes the menu; Space does nothing; a printable one is typed in the prompts" {
    var h: Harness = .init();
    defer h.deinit();
    h.b.config.leader = .{ .char = ',' };
    try h.start("/roms", &ten);

    try testing.expectEqual(@as(usize, 0), (try h.char(' ')).len);
    try testing.expect(!h.b.menu_open);
    _ = try h.char(',');
    try testing.expect(h.b.menu_open);
    // A repeat of the leader neither closes it nor reaches anything.
    try testing.expectEqual(@as(usize, 0), (try h.key(.{ .key = .{ .char = ',' }, .kind = .repeat }, 0)).len);
    _ = try h.char(',');
    try testing.expect(!h.b.menu_open);

    // In the search prompt it is text, as Space is.
    _ = try h.char('/');
    _ = try h.char(',');
    _ = try h.char(' ');
    try testing.expect(!h.b.menu_open);
    try testing.expectEqualStrings(", ", h.b.filter.items);
}

test "leader: a chord or function key opens the menu from a prompt too; its prompt items switch prompts" {
    for ([_]leader.Key{ .{ .ctrl = 'g' }, .{ .function = 1 } }) |lead| {
        var h: Harness = .init();
        defer h.deinit();
        h.b.config.leader = lead;
        try h.start("/roms", &ten);
        const press = leader.event(lead);

        _ = try h.char('/');
        _ = try h.char('b');
        _ = try h.key(press, 0);
        try testing.expect(h.b.menu_open);
        try testing.expectEqual(Context.search, h.b.context());
        // `/` again: already searching, the prompt stays as it was.
        _ = try h.char('/');
        try testing.expect(!h.b.menu_open);
        try testing.expectEqualStrings("b", h.b.filter.items);
        try testing.expectEqual(Context.search, h.b.context());

        // `:` keeps the filter (as Enter does) and opens the path prompt.
        _ = try h.key(press, 0);
        _ = try h.char(':');
        try testing.expectEqual(Context.path, h.b.context());
        try testing.expectEqualStrings("b", h.b.filter.items);
        try testing.expect(h.b.search == null);
        _ = try h.char('x');

        // `/` from the path prompt drops it for a new search.
        _ = try h.key(press, 0);
        try testing.expect(h.b.menu_open);
        _ = try h.key(press, 0);
        try testing.expect(!h.b.menu_open);
        try testing.expectEqual(Context.path, h.b.context());
        _ = try h.key(press, 0);
        _ = try h.char('/');
        try testing.expectEqual(Context.search, h.b.context());
        try testing.expect(h.b.path_prompt == null);
        _ = try h.named(.escape);
        _ = try h.named(.escape);
        try testing.expectEqual(Context.browse, h.b.context());
    }
}

test "leader: help names the configured leader" {
    var buf: [16]u8 = undefined;
    for (browse_keys) |b| if (b.action == .menu) {
        for ([_]struct { leader.Key, []const u8 }{ .{ .space, "Space" }, .{ .{ .char = ',' }, "," }, .{ .{ .function = 1 }, "F1" }, .{ .{ .ctrl = 'g' }, "Ctrl-G" } }) |c| {
            var w: std.Io.Writer = .fixed(&buf);
            try b.writeKeys(c[0], &w);
            try testing.expectEqualStrings(c[1], w.buffered());
        }
    };
}
