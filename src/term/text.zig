const std = @import("std");
const builtin = @import("builtin");

fn cpWidth(cp: u21) u2 {
    if (cp < 0x1100) return 1;
    const wide = [_][2]u21{
        .{ 0x1100, 0x115F },   .{ 0x2E80, 0x303E },   .{ 0x3041, 0x33FF },
        .{ 0x3400, 0x4DBF },   .{ 0x4E00, 0x9FFF },   .{ 0xA000, 0xA4CF },
        .{ 0xAC00, 0xD7A3 },   .{ 0xF900, 0xFAFF },   .{ 0xFE30, 0xFE4F },
        .{ 0xFF00, 0xFF60 },   .{ 0xFFE0, 0xFFE6 },   .{ 0x1F300, 0x1F64F },
        .{ 0x1F900, 0x1F9FF }, .{ 0x20000, 0x3FFFD },
    };
    for (wide) |r| if (cp >= r[0] and cp <= r[1]) return 2;
    return 1;
}

pub fn decodeCodePoint(sequence: []const u8) ?u21 {
    return switch (sequence.len) {
        1 => sequence[0],
        2 => std.unicode.utf8Decode2(sequence[0..2].*) catch null,
        3 => std.unicode.utf8Decode3(sequence[0..3].*) catch null,
        4 => std.unicode.utf8Decode4(sequence[0..4].*) catch null,
        else => unreachable,
    };
}

fn isControl(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7f and cp < 0xa0);
}

const Unit = struct { len: usize, bytes: []const u8, cells: u2 };

fn unitAt(s: []const u8, i: usize) Unit {
    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return bad;
    if (i + n > s.len) return bad;
    const cp = decodeCodePoint(s[i .. i + n]) orelse return bad;
    if (isControl(cp)) return .{ .len = n, .bytes = "?", .cells = 1 };
    return .{ .len = n, .bytes = s[i .. i + n], .cells = cpWidth(cp) };
}

const bad: Unit = .{ .len = 1, .bytes = "?", .cells = 1 };

pub fn width(s: []const u8) usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) {
        const u = unitAt(s, i);
        i += u.len;
        n += u.cells;
    }
    return n;
}

pub fn writeClean(w: *std.Io.Writer, s: []const u8, max_cells: usize) std.Io.Writer.Error!usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) {
        const u = unitAt(s, i);
        if (n + u.cells > max_cells) break;
        try w.writeAll(u.bytes);
        i += u.len;
        n += u.cells;
    }
    return n;
}

pub fn writeCleanFit(w: *std.Io.Writer, s: []const u8, max_cells: usize) usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) {
        const u = unitAt(s, i);
        if (n + u.cells > max_cells or w.unusedCapacityLen() < u.bytes.len) break;
        w.writeAll(u.bytes) catch unreachable;
        i += u.len;
        n += u.cells;
    }
    return n;
}

pub const EscapeOptions = struct {
    plain: bool = false,
    from_left: bool = false,
    wtf8: bool = builtin.os.tag == .windows,
};

const dim_on = "\x1b[2m";
const dim_off = "\x1b[22m";
const ellipsis = "…";

pub fn displayWidth(cp: u21) u2 {
    if (cp >= 0x300 and isCombining(cp)) return 0;
    return cpWidth(cp);
}

fn isCombining(cp: u21) bool {
    const ranges = [_][2]u21{
        .{ 0x0300, 0x036F }, .{ 0x0483, 0x0489 },   .{ 0x0591, 0x05BD },
        .{ 0x05BF, 0x05BF }, .{ 0x05C1, 0x05C2 },   .{ 0x05C4, 0x05C5 },
        .{ 0x05C7, 0x05C7 }, .{ 0x0610, 0x061A },   .{ 0x064B, 0x065F },
        .{ 0x0670, 0x0670 }, .{ 0x06D6, 0x06DC },   .{ 0x06DF, 0x06E4 },
        .{ 0x06E7, 0x06E8 }, .{ 0x06EA, 0x06ED },   .{ 0x0900, 0x0902 },
        .{ 0x093A, 0x093A }, .{ 0x093C, 0x093C },   .{ 0x0941, 0x0948 },
        .{ 0x094D, 0x094D }, .{ 0x0951, 0x0957 },   .{ 0x0E31, 0x0E31 },
        .{ 0x0E34, 0x0E3A }, .{ 0x0E47, 0x0E4E },   .{ 0x1160, 0x11FF },
        .{ 0x1AB0, 0x1AFF }, .{ 0x1DC0, 0x1DFF },   .{ 0x20D0, 0x20FF },
        .{ 0x302A, 0x302D }, .{ 0x3099, 0x309A },   .{ 0xFE00, 0xFE0F },
        .{ 0xFE20, 0xFE2F }, .{ 0xE0100, 0xE01EF },
    };
    for (ranges) |r| if (cp >= r[0] and cp <= r[1]) return true;
    return false;
}

fn isBidiControl(cp: u21) bool {
    return (cp >= 0x202A and cp <= 0x202E) or (cp >= 0x2066 and cp <= 0x2069);
}

const EscUnit = struct {
    len: usize,
    cells: usize,
    text: []const u8 = "",
    esc_buf: [8]u8 = undefined,
    esc_len: u8 = 0,

    fn isEscape(u: *const EscUnit) bool {
        return u.esc_len > 0;
    }

    fn escape(u: *const EscUnit) []const u8 {
        return u.esc_buf[0..u.esc_len];
    }
};

fn escText(bytes: []const u8, cells: usize) EscUnit {
    return .{ .len = bytes.len, .cells = cells, .text = bytes };
}

fn escFixed(len: usize, e: []const u8) EscUnit {
    var u: EscUnit = .{ .len = len, .cells = e.len, .esc_len = @intCast(e.len) };
    @memcpy(u.esc_buf[0..e.len], e);
    return u;
}

fn escByte(len: usize, b: u8) EscUnit {
    var buf: [4]u8 = undefined;
    const e = std.mem.print(&buf, "\\x{x:0>2}", .{b}) catch unreachable;
    return escFixed(len, e);
}

fn escCodePoint(len: usize, cp: u21) EscUnit {
    var buf: [8]u8 = undefined;
    const e = std.mem.print(&buf, "\\u{{{X:0>4}}}", .{cp}) catch unreachable;
    return escFixed(len, e);
}

fn escUnitAt(s: []const u8, i: usize, wtf8: bool) EscUnit {
    const b = s[i];
    if (b < 0x80) return switch (b) {
        0x20...0x7e => escText(s[i .. i + 1], 1),
        0x1b => escFixed(1, "\\e"),
        '\n' => escFixed(1, "\\n"),
        '\t' => escFixed(1, "\\t"),
        '\r' => escFixed(1, "\\r"),
        else => escByte(1, b),
    };
    const n = std.unicode.utf8ByteSequenceLength(b) catch return escByte(1, b);
    if (i + n > s.len) return escByte(1, b);
    const seq = s[i .. i + n];
    if (wtf8 and n == 3 and b == 0xED and seq[1] >= 0xA0 and seq[1] <= 0xBF and seq[2] >= 0x80 and seq[2] <= 0xBF) {
        const cp: u21 = (@as(u21, b & 0x0F) << 12) | (@as(u21, seq[1] & 0x3F) << 6) | (seq[2] & 0x3F);
        return escCodePoint(3, cp);
    }
    const cp = decodeCodePoint(seq) orelse return escByte(1, b);
    if (cp < 0xA0) return escByte(n, @intCast(cp));
    if (isBidiControl(cp)) return escCodePoint(n, cp);
    return escText(seq, displayWidth(cp));
}

pub fn escapedWidth(s: []const u8, opts: EscapeOptions) usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) {
        const u = escUnitAt(s, i, opts.wtf8);
        i += u.len;
        n += u.cells;
    }
    return n;
}

fn writeEscapedRange(w: *std.Io.Writer, s: []const u8, start: usize, end: usize, opts: EscapeOptions) std.Io.Writer.Error!void {
    var i = start;
    var dim = false;
    while (i < end) {
        const u = escUnitAt(s, i, opts.wtf8);
        if (u.isEscape()) {
            if (!opts.plain and !dim) try w.writeAll(dim_on);
            dim = true;
            try w.writeAll(u.escape());
        } else {
            if (dim and !opts.plain) try w.writeAll(dim_off);
            dim = false;
            try w.writeAll(u.text);
        }
        i += u.len;
    }
    if (dim and !opts.plain) try w.writeAll(dim_off);
}

pub fn writeEscaped(w: *std.Io.Writer, s: []const u8, max_cells: usize, opts: EscapeOptions) std.Io.Writer.Error!usize {
    const total = escapedWidth(s, opts);
    if (total <= max_cells) {
        try writeEscapedRange(w, s, 0, s.len, opts);
        return total;
    }
    if (max_cells == 0) return 0;
    const budget = max_cells - 1;
    if (!opts.from_left) {
        var i: usize = 0;
        var n: usize = 0;
        while (i < s.len) {
            const u = escUnitAt(s, i, opts.wtf8);
            if (n + u.cells > budget) break;
            i += u.len;
            n += u.cells;
        }
        try writeEscapedRange(w, s, 0, i, opts);
        try w.writeAll(ellipsis);
        return n + 1;
    }
    var i: usize = 0;
    var rest = total;
    while (i < s.len and rest > budget) {
        const u = escUnitAt(s, i, opts.wtf8);
        i += u.len;
        rest -= u.cells;
    }
    while (i < s.len) {
        const u = escUnitAt(s, i, opts.wtf8);
        if (u.isEscape() or u.cells != 0) break;
        i += u.len;
    }
    try w.writeAll(ellipsis);
    try writeEscapedRange(w, s, i, s.len, opts);
    return rest + 1;
}

pub const Escaped = struct {
    s: []const u8,
    wtf8: bool,

    pub fn format(self: Escaped, w: *std.Io.Writer) std.Io.Writer.Error!void {
        _ = try writeEscaped(w, self.s, std.math.maxInt(usize), .{ .plain = true, .wtf8 = self.wtf8 });
    }
};

pub fn escaped(s: []const u8) Escaped {
    return .{ .s = s, .wtf8 = builtin.os.tag == .windows };
}

pub fn matches(query: []const u8, name: []const u8) bool {
    var terms = std.mem.tokenizeAny(u8, query, " \t");
    while (terms.next()) |t| {
        if (std.ascii.findIgnoreCase(name, t) == null) return false;
    }
    return true;
}

pub fn lastCodePointStart(s: []const u8) usize {
    if (s.len == 0) return 0;
    var i = s.len - 1;
    while (i > 0 and s[i] & 0xC0 == 0x80) i -= 1;
    return i;
}

pub fn utf8Cut(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
    return s[0..n];
}

pub fn Message(comptime size: usize) type {
    return struct {
        buf: [size]u8 = undefined,
        len: usize = 0,

        const Self = @This();

        pub fn set(m: *Self, comptime fmt: []const u8, args: anytype) void {
            var w: std.Io.Writer = .fixed(&m.buf);
            w.print(fmt, args) catch {
                const s = w.buffered();
                const last = lastCodePointStart(s);
                const n = std.unicode.utf8ByteSequenceLength(s[last]) catch 1;
                m.len = if (last + n > s.len) last else s.len;
                return;
            };
            m.len = w.end;
        }

        pub fn message(m: *const Self) []const u8 {
            return m.buf[0..m.len];
        }

        pub fn clear(m: *Self) void {
            m.len = 0;
        }
    };
}

pub fn joinList(comptime names: []const []const u8, comptime last: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (names, 0..) |n, i| out = out ++ (if (i == 0) "" else if (i == names.len - 1) last else ", ") ++ n;
        return out;
    }
}

pub fn quoted(comptime names: []const []const u8) []const []const u8 {
    comptime {
        var out: [names.len][]const u8 = undefined;
        for (names, &out) |n, *o| o.* = "\"" ++ n ++ "\"";
        const final = out;
        return &final;
    }
}

const testing = std.testing;

fn esc(buf: []u8, s: []const u8, max: usize, opts: EscapeOptions) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    _ = writeEscaped(&w, s, max, opts) catch unreachable;
    return w.buffered();
}

const plain: EscapeOptions = .{ .plain = true, .wtf8 = false };

test "escape: each class" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("a\\e[2Jb", esc(&buf, "a\x1b[2Jb", 99, plain));
    try testing.expectEqualStrings("a\\nb\\tc\\rd", esc(&buf, "a\nb\tc\rd", 99, plain));
    try testing.expectEqualStrings("\\x00\\x7f", esc(&buf, "\x00\x7f", 99, plain));
    try testing.expectEqualStrings("\\x9b", esc(&buf, "\u{9b}", 99, plain));
    try testing.expectEqualStrings("\\xffx\\xc2", esc(&buf, "\xffx\xc2", 99, plain));
    try testing.expectEqualStrings("\\x80\\x80", esc(&buf, "\x80\x80", 99, plain));
    try testing.expectEqualStrings("a\\u{202E}b\\u{2066}", esc(&buf, "a\u{202E}b\u{2066}", 99, plain));
    try testing.expectEqualStrings("C:\\roms", esc(&buf, "C:\\roms", 99, plain));
    try testing.expectEqualStrings("ドラ🎮é", esc(&buf, "ドラ🎮é", 99, plain));
}

test "escape: lone surrogate in WTF-8, and as plain invalid bytes" {
    var buf: [64]u8 = undefined;
    const lone = "a\xed\xa0\x80b";
    try testing.expectEqualStrings("a\\u{D800}b", esc(&buf, lone, 99, .{ .plain = true, .wtf8 = true }));
    try testing.expectEqualStrings("a\\xed\\xa0\\x80b", esc(&buf, lone, 99, plain));
    try testing.expectEqual(10, escapedWidth(lone, .{ .wtf8 = true }));
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{Escaped{ .s = "x\ny", .wtf8 = false }});
    try testing.expectEqualStrings("x\\ny", w.buffered());
}

test "escape: widths of CJK, emoji and combining marks" {
    try testing.expectEqual(6, escapedWidth("ドラab", plain));
    try testing.expectEqual(2, escapedWidth("🎮", plain));
    try testing.expectEqual(1, escapedWidth("e\u{301}", plain));
    try testing.expectEqual(2, escapedWidth("か\u{3099}", plain));
    try testing.expectEqual(4, escapedWidth("\x1b\n", plain));
    try testing.expectEqual(8, escapedWidth("\u{202E}", plain));
}

test "escape: dim runs wrap escapes, merged when adjacent" {
    var buf: [128]u8 = undefined;
    const o: EscapeOptions = .{ .wtf8 = false };
    try testing.expectEqualStrings("a\x1b[2m\\e\\n\x1b[22mb", esc(&buf, "a\x1b\nb", 99, o));
    try testing.expectEqualStrings("\x1b[2m\\t\x1b[22m", esc(&buf, "\t", 99, o));
    try testing.expectEqualStrings("plain", esc(&buf, "plain", 99, o));
}

test "escape: truncation from the right at every width" {
    var buf: [128]u8 = undefined;
    const s = "ab\x1bドc";
    const want = [_][]const u8{
        "",
        "…",
        "a…",
        "ab…",
        "ab…",
        "ab\\e…",
        "ab\\e…",
        "ab\\eドc",
    };
    for (want, 0..) |wnt, max| {
        try testing.expectEqualStrings(wnt, esc(&buf, s, max, plain));
    }
    try testing.expectEqualStrings("ab\\eドc", esc(&buf, s, 99, plain));
}

test "escape: truncation from the left at every width" {
    var buf: [128]u8 = undefined;
    const s = "/a\x1bドc";
    const want = [_][]const u8{
        "",
        "…",
        "…c",
        "…c",
        "…ドc",
        "…ドc",
        "…\\eドc",
        "/a\\eドc",
    };
    for (want, 0..) |wnt, max| {
        var w: std.Io.Writer = .fixed(&buf);
        const cells = try writeEscaped(&w, s, max, .{ .plain = true, .from_left = true, .wtf8 = false });
        try testing.expectEqualStrings(wnt, w.buffered());
        try testing.expect(cells <= max);
    }
    try testing.expectEqualStrings("…x", esc(&buf, "abe\u{301}x", 2, .{ .plain = true, .from_left = true, .wtf8 = false }));
}

test "escape: the returned cell count" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try testing.expectEqual(5, try writeEscaped(&w, "ab\x1bc", 99, plain));
    w = .fixed(&buf);
    try testing.expectEqual(3, try writeEscaped(&w, "ab\x1bc", 3, plain));
    w = .fixed(&buf);
    try testing.expectEqual(4, try writeEscaped(&w, "ab\x1bdef", 5, .{ .plain = true, .from_left = true, .wtf8 = false }));
    try testing.expectEqualStrings("…def", w.buffered());
}

fn clean(buf: []u8, s: []const u8, max: usize) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    _ = writeClean(&w, s, max) catch unreachable;
    return w.buffered();
}

test "control characters and bad UTF-8 become ?" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("a?[2Jb", clean(&buf, "a\x1b[2Jb", 99));
    try testing.expectEqualStrings("?x?", clean(&buf, "\xffx\xc2", 99));
    try testing.expectEqualStrings("?", clean(&buf, "\u{9b}", 99));
    try testing.expectEqual(6, width("a\x1b[2Jb"));
}

test "wide characters take two cells and are never split" {
    var buf: [64]u8 = undefined;
    try testing.expectEqual(6, width("ドラab"));
    try testing.expectEqualStrings("ド", clean(&buf, "ドラ", 3));
    try testing.expectEqualStrings("é·×", clean(&buf, "é·×", 3));
}

test "the plain variant grows an allocating writer" {
    var aw: std.Io.Writer.Allocating = try .initCapacity(testing.allocator, 1);
    defer aw.deinit();
    try testing.expectEqual(26, try writeClean(&aw.writer, "Press Ctrl-C again to quit", 99));
    try testing.expectEqualStrings("Press Ctrl-C again to quit", aw.written());
}

test "the fit variant stops when the fixed writer is full" {
    var buf: [6]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try testing.expectEqual(3, writeCleanFit(&w, "aドラ", 99));
    try testing.expectEqualStrings("aド", w.buffered());
}

test "search terms" {
    const name = "Super Mario World (USA).sfc";
    try testing.expect(matches("", name));
    try testing.expect(matches("  ", name));
    try testing.expect(matches("mario", name));
    try testing.expect(matches("WORLD mar", name));
    try testing.expect(matches("usa .sfc", name));
    try testing.expect(!matches("mario zelda", name));
    try testing.expect(!matches("mariow", name));
}

test "lastCodePointStart steps back over a whole UTF-8 sequence" {
    try testing.expectEqual(0, lastCodePointStart(""));
    try testing.expectEqual(1, lastCodePointStart("ab"));
    try testing.expectEqual(1, lastCodePointStart("aé"));
    try testing.expectEqual(1, lastCodePointStart("a→"));
}

test "joinList" {
    try testing.expectEqualStrings("a, b or c", comptime joinList(&.{ "a", "b", "c" }, " or "));
    try testing.expectEqualStrings("a and b", comptime joinList(&.{ "a", "b" }, " and "));
    try testing.expectEqualStrings("a", comptime joinList(&.{"a"}, " or "));
    try testing.expectEqualStrings("\"a\", \"b\"", comptime joinList(quoted(&.{ "a", "b" }), ", "));
}

test "utf8Cut never splits a sequence" {
    try testing.expectEqualStrings("abc", utf8Cut("abc", 5));
    try testing.expectEqualStrings("ab", utf8Cut("abc", 2));
    try testing.expectEqualStrings("a", utf8Cut("aé", 2));
    try testing.expectEqualStrings("aé", utf8Cut("aéb", 3));
    try testing.expectEqualStrings("", utf8Cut("→", 2));
}

test "Message cuts a long message at a code point" {
    var m: Message(4) = .{};
    m.set("{s}", .{"ab"});
    try testing.expectEqualStrings("ab", m.message());
    m.set("{s}", .{"abc→"});
    try testing.expectEqualStrings("abc", m.message());
    m.set("{s}", .{"ab→"});
    try testing.expectEqualStrings("ab", m.message());
    m.set("{s}", .{"a→b"});
    try testing.expectEqualStrings("a→", m.message());
    m.clear();
    try testing.expectEqualStrings("", m.message());
}
