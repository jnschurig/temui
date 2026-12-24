const std = @import("std");

pub const Named = enum {
    enter,
    tab,
    backspace,
    escape,
    up,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
    insert,
    delete,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    left_shift,
    right_shift,
    left_ctrl,
    right_ctrl,
    left_alt,
    right_alt,
    left_super,
    right_super,
    caps_lock,

    pub fn isModifier(n: Named) bool {
        return @backingInt(n) >= @backingInt(Named.left_shift);
    }

    pub fn f(i: u8) Named {
        std.debug.assert(i < 12);
        return @fromBackingInt(@intCast(@backingInt(Named.f1) + i));
    }
};

pub const Key = union(enum) {
    char: u21,
    named: Named,

    pub fn eql(a: Key, b: Key) bool {
        return std.meta.eql(a, b);
    }
};

pub const Mods = packed struct(u4) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    super: bool = false,

    pub const none: Mods = .{};

    pub fn chord(m: Mods) bool {
        return m.ctrl or m.alt or m.super;
    }

    pub fn eql(a: Mods, b: Mods) bool {
        return a == b;
    }
};

pub const Kind = enum { press, repeat, release };

pub const Event = struct {
    key: Key,
    shifted: ?u21 = null,
    mods: Mods = .none,
    kind: Kind = .press,

    pub fn char(c: u21) Event {
        return .{ .key = .{ .char = c } };
    }

    pub fn named(n: Named) Event {
        return .{ .key = .{ .named = n } };
    }

    pub fn typed(c: u21) Event {
        if (c >= 'A' and c <= 'Z') return .{ .key = .{ .char = lower(c) }, .shifted = c, .mods = .{ .shift = true } };
        return char(c);
    }

    pub fn isModifierKey(e: Event) bool {
        return e.key == .named and e.key.named.isModifier();
    }

    pub fn produced(e: Event) ?u21 {
        const c = switch (e.key) {
            .char => |c| c,
            .named => return null,
        };
        if (e.mods.shift) if (e.shifted) |s| return s;
        return c;
    }

    pub fn isCtrlC(e: Event) bool {
        return isChord(e, 'c');
    }

    pub fn isChord(e: Event, c: u21) bool {
        if (!e.mods.ctrl or e.mods.super) return false;
        const k = switch (e.key) {
            .char => |k| k,
            .named => return false,
        };
        const want = lower(c);
        return k == want or (e.shifted != null and lower(e.shifted.?) == want);
    }

    pub fn eql(a: Event, b: Event) bool {
        return std.meta.eql(a, b);
    }

    pub fn format(e: Event, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (e.mods.ctrl) try w.writeAll("ctrl-");
        if (e.mods.alt) try w.writeAll("alt-");
        if (e.mods.super) try w.writeAll("super-");
        if (e.mods.shift) try w.writeAll("shift-");
        switch (e.key) {
            .char => |c| if (c > 0x20 and c < 0x7f) try w.writeByte(@intCast(c)) else try w.print("U+{X:0>4}", .{c}),
            .named => |n| try w.writeAll(@tagName(n)),
        }
        if (e.kind != .press) try w.print(" ({t})", .{e.kind});
    }
};

pub const Input = union(enum) {
    key: Event,
    focus: bool,
};

pub fn lower(c: u21) u21 {
    return if (c >= 'A' and c <= 'Z') c + ('a' - 'A') else c;
}

const testing = std.testing;

test "produced: shifted only with shift" {
    try testing.expectEqual(@as(?u21, '='), (Event{ .key = .{ .char = '=' }, .shifted = '+' }).produced());
    try testing.expectEqual(@as(?u21, '+'), (Event{ .key = .{ .char = '=' }, .shifted = '+', .mods = .{ .shift = true } }).produced());
    try testing.expectEqual(@as(?u21, '+'), Event.char('+').produced());
    try testing.expectEqual(@as(?u21, null), Event.named(.enter).produced());
}

test "typed: an uppercase letter arrives as its key with Shift" {
    try testing.expectEqual(Event{ .key = .{ .char = 'g' }, .shifted = 'G', .mods = .{ .shift = true } }, Event.typed('G'));
    try testing.expectEqual(@as(?u21, 'G'), Event.typed('G').produced());
    try testing.expectEqual(Event.char('g'), Event.typed('g'));
    try testing.expectEqual(Event.char('?'), Event.typed('?'));
}

test "isModifierKey: a modifier on its own, not a key held with one" {
    try testing.expect(Event.named(.left_shift).isModifierKey());
    try testing.expect(Event.named(.caps_lock).isModifierKey());
    try testing.expect(!Event.named(.f12).isModifierKey());
    try testing.expect(!(Event{ .key = .{ .char = 'a' }, .mods = .{ .shift = true } }).isModifierKey());
}

test "isChord and isCtrlC" {
    const ctrl: Mods = .{ .ctrl = true };
    try testing.expect((Event{ .key = .{ .char = 'c' }, .mods = ctrl }).isCtrlC());
    try testing.expect((Event{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true, .shift = true } }).isCtrlC());
    try testing.expect(!Event.char('c').isCtrlC());
    try testing.expect(!(Event{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true, .super = true } }).isCtrlC());
    try testing.expect((Event{ .key = .{ .char = '^' }, .mods = ctrl }).isChord('^'));
    try testing.expect((Event{ .key = .{ .char = '6' }, .shifted = '^', .mods = .{ .ctrl = true, .shift = true } }).isChord('^'));
    try testing.expect((Event{ .key = .{ .char = ']' }, .mods = ctrl }).isChord(']'));
    try testing.expect(!(Event{ .key = .{ .named = .escape }, .mods = ctrl }).isChord('['));
}

test "event format" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f} {f} {f}", .{
        Event{ .key = .{ .char = ']' }, .mods = .{ .ctrl = true } },
        Event{ .key = .{ .named = .up }, .kind = .release },
        Event.char(' '),
    });
    try testing.expectEqualStrings("ctrl-] up (release) U+0020", w.buffered());
}
