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
//! are ignored until it ends.
//!
//! Keys are dispatched through `browse_keys`, the table the help overlay
//! is generated from.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Os = std.Target.Os.Tag;
const keys = @import("../term/keys.zig");
const text = @import("../play/text.zig");
const Modes = @import("../play/Modes.zig");
const path = @import("path.zig");
const Listing = @import("Listing.zig");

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

pub const Config = struct {
    os: Os = builtin.os.tag,
};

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
    /// start. Valid until the read ends.
    read_dir: []const u8,
    /// Abandon the current read (Esc while reading).
    abandon_read,
    /// Launch this ROM (absolute, logical). Valid until the next call.
    launch: []const u8,
    /// Return to the loaded game.
    resume_game,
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
    first,
    last,
    page_down,
    page_up,
    enter_dir,
    open,
    parent,
    reread,
};

/// One key as the tables name it.
pub const KeySpec = union(enum) {
    /// A character, as typed (`produced`), so `G` and `g` differ. No Ctrl,
    /// Alt or Super.
    char: u21,
    /// A named key, Shift ignored, no chord modifier.
    named: keys.Named,
    /// Ctrl plus this character.
    ctrl: u21,

    pub fn matches(k: KeySpec, e: keys.Event) bool {
        return switch (k) {
            .char => |c| !e.mods.chord() and e.produced() == c,
            .named => |n| !e.mods.chord() and e.key == .named and e.key.named == n,
            .ctrl => |c| e.isChord(c),
        };
    }
};

pub const Binding = struct {
    keys: []const KeySpec,
    label: []const u8,
    action: Action,
};

/// The browser's keys with no prompt or box open. Help is generated from
/// this table.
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
};

pub fn actionFor(table: []const Binding, e: keys.Event) ?Action {
    for (table) |b| for (b.keys) |k| if (k.matches(e)) return b.action;
    return null;
}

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
};

const Notice = struct {
    text: []const u8,
    until: i96,
};

/// The loaded game, if any.
pub const Loaded = struct {
    /// The ROM's logical path. Owned.
    path: []u8,
    /// Its name, for the switch confirmation. Owned.
    name: []u8,
};

const Confirm = struct {
    /// The ROM to launch. Owned.
    target: []u8,
    /// The box text. Owned.
    lines: [2][]const u8,
    buf: []u8,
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
loaded: ?Loaded = null,
confirm: ?Confirm = null,
/// The path of the last `launch` effect.
launch_path: ?[]u8 = null,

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
    b.dropConfirm();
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

/// The pending read is done: `listing` (now owned by the browser) replaces
/// what was shown, and the pending selection is applied.
pub fn listingReady(b: *Browser, listing: Listing, out: *Effects) Allocator.Error!void {
    const p = b.pending.?;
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
        b.notice = .{ .text = truncated_text, .until = p.since + notice_ns };
    }
    out.push(.redraw);
}

/// The pending read failed: the directory becomes current, showing why it
/// can't be read. `h` still goes up from it.
pub fn readFailed(b: *Browser, err: anyerror, out: *Effects) void {
    const p = b.pending.?;
    b.pending = null;
    b.freeSelect(p.select);
    log.warn("cannot read {f}: {s}", .{ text.escaped(p.path), Listing.reason(err) });
    b.setDir(p.path, b.isCurrentDir(p.path));
    b.dropContent();
    b.content = .{ .failed = err };
    b.visible.clearRetainingCapacity();
    b.sel = 0;
    b.scroll = 0;
    out.push(.redraw);
}

/// The reader couldn't start the pending read: it is dropped, and a notice
/// says so.
pub fn readBusy(b: *Browser, now: i96, out: *Effects) void {
    log.info("reader busy: not reading {f}", .{text.escaped(b.pending.?.path)});
    b.dropPending();
    b.notice = .{ .text = busy_text, .until = now + notice_ns };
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

    if (b.confirm != null) {
        if (e.kind == .press) try b.answerConfirm(e, out);
        return;
    }
    if (e.key == .named and e.key.named == .escape and !e.mods.chord()) {
        if (b.pending != null) {
            log.info("read abandoned: {f}", .{text.escaped(b.pending.?.path)});
            b.dropPending();
            out.push(.abandon_read);
            out.push(.redraw);
        }
        return;
    }
    const action = actionFor(&browse_keys, e) orelse return;
    try b.run(action, now, out);
}

/// Expires the notice, and shows the reading notice once it is due.
pub fn tick(b: *Browser, now: i96, out: *Effects) void {
    if (b.notice) |n| if (now >= n.until) {
        b.notice = null;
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
    if (b.pending) |p| if (!p.shown) {
        const due = p.since + reading_notice_ns;
        d = if (d) |x| @min(x, due) else due;
    };
    return d;
}

fn run(b: *Browser, a: Action, now: i96, out: *Effects) Allocator.Error!void {
    switch (a) {
        .down => b.moveBy(1, out),
        .up => b.moveBy(-1, out),
        .first => b.moveTo(0, out),
        .last => b.moveTo(b.visible.items.len -| 1, out),
        .page_down => b.moveBy(@intCast(b.list_rows), out),
        .page_up => b.moveBy(-@as(isize, @intCast(b.list_rows)), out),
        .enter_dir, .open, .parent, .reread => {
            // One read at a time; a launch waits for the read too.
            if (b.pending != null) return;
            switch (a) {
                .enter_dir => try b.enterSelected(false, now, out),
                .open => try b.enterSelected(true, now, out),
                .parent => try b.goParent(now, out),
                .reread => try b.reread(now, out),
                else => unreachable,
            }
        },
    }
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
    const rom = try path.join(b.gpa, dir, e.name, b.config.os);
    if (b.loaded) |l| {
        if (std.mem.eql(u8, l.path, rom)) {
            b.gpa.free(rom);
            log.info("back to the loaded game", .{});
            out.push(.resume_game);
            return;
        }
        return b.openSwitchConfirm(rom, e.stem(), out);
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
    b.confirm = .{ .target = rom, .buf = buf, .lines = .{ buf, Modes.confirm_hint } };
    log.info("box: switch game", .{});
    out.push(.redraw);
}

fn answerConfirm(b: *Browser, e: keys.Event, out: *Effects) Allocator.Error!void {
    const c = b.confirm.?;
    b.confirm = null;
    b.gpa.free(c.buf);
    out.push(.redraw);
    const enter = e.key == .named and e.key.named == .enter and !e.mods.chord();
    if (!enter) {
        log.info("switch cancelled", .{});
        b.gpa.free(c.target);
        return;
    }
    log.info("switch confirmed", .{});
    b.emitLaunch(c.target, out);
}

// ---- Queries -----------------------------------------------------------

/// The selected entry, if any is visible.
pub fn selected(b: *const Browser) ?Listing.Entry {
    const l = switch (b.content) {
        .listing => |*l| l,
        else => return null,
    };
    if (b.visible.items.len == 0) return null;
    return l.entries[b.visible.items[b.sel]];
}

/// The entry count for the reading notice, once `tick` has found it due
/// (250 ms into the read).
pub fn readingNotice(b: *const Browser) ?u32 {
    const p = b.pending orelse return null;
    return if (p.shown) p.entries else null;
}

/// The switch confirmation's lines, while it is open.
pub fn confirmLines(b: *const Browser) ?[]const []const u8 {
    return if (b.confirm) |*c| &c.lines else null;
}

// ---- Internals ---------------------------------------------------------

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
    b.pending = null;
}

fn dropConfirm(b: *Browser) void {
    const c = b.confirm orelse return;
    b.gpa.free(c.target);
    b.gpa.free(c.buf);
    b.confirm = null;
}

fn freeSelect(b: *Browser, s: Select) void {
    switch (s) {
        .first => {},
        .name => |n| b.gpa.free(n),
    }
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;
const catalog = @import("../cores/catalog.zig");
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
    const lines = h.b.confirmLines().?;
    try testing.expectEqualStrings("Stop Mario and launch Tetris? Unsaved progress is lost.", lines[0]);
    try testing.expectEqualStrings(Modes.confirm_hint, lines[1]);

    // Any other key cancels, and is consumed.
    try testing.expect(!has(try h.char('j'), .launch));
    try testing.expectEqual(@as(?[]const []const u8, null), h.b.confirmLines());
    try h.expectSelected("Tetris.gb");

    _ = try h.named(.enter);
    try testing.expectEqualStrings("/roms/Tetris.gb", launched(try h.named(.enter)).?);
    try testing.expectEqual(@as(?[]const []const u8, null), h.b.confirmLines());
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

test "a failed read shows the directory as unreadable; h still goes up" {
    var h: Harness = .init();
    defer h.deinit();
    try h.start("/roms", &.{"locked/"});
    _ = try h.char('l');
    h.out.clear();
    const prev = testing.log_level;
    testing.log_level = .err;
    h.b.readFailed(error.AccessDenied, &h.out);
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
    // With nothing pending, Esc does nothing.
    try testing.expectEqual(@as(usize, 0), (try h.key(.named(.escape), 1600)).len);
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
    try testing.expectEqualStrings(busy_text, h.b.notice.?.text);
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
    try testing.expectEqualStrings(truncated_text, h.b.notice.?.text);
}
