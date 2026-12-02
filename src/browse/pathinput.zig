//! The path prompt's text handling (`:`): expanding what was typed into a
//! logical path, Tab completion of the last component, cycling through
//! several candidates, Ctrl-W, and classifying the path Enter is pressed on.
//!
//! Completion is split in two so no directory is read on the main loop:
//! `completionDir` names the directory to read, the app reads it through
//! the `Reader` (with `include_hidden`), and `complete` matches the typed
//! prefix against that `Listing`. Everything but `classify` is pure and
//! parametrized by OS.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Os = std.Target.Os.Tag;
const path = @import("path.zig");
const Listing = @import("Listing.zig");
const catalog = @import("../cores/catalog.zig");

/// The logical path `text` names: `~` expanded, resolved against
/// `current_dir` (normalized, absolute), then normalized. Empty text is
/// `current_dir`. Allocated with `gpa`.
pub fn expand(gpa: Allocator, text: []const u8, current_dir: []const u8, home: ?[]const u8, os: Os) Allocator.Error![]u8 {
    const home_expanded = try path.expandHome(gpa, text, home, os);
    defer gpa.free(home_expanded);
    return path.join(gpa, current_dir, home_expanded, os);
}

/// Where the last component of `text` starts: after its last separator, or
/// after a bare drive letter (`C:`) on Windows.
fn componentStart(text: []const u8, os: Os) usize {
    var i = text.len;
    while (i > 0) : (i -= 1) {
        if (path.isSeparator(text[i - 1], os)) return i;
    }
    if (os == .windows and text.len >= 2 and std.ascii.isAlphabetic(text[0]) and text[1] == ':') return 2;
    return 0;
}

pub const CompletionDir = struct {
    /// The directory to read (normalized, absolute; owned).
    dir: []u8,
    /// The typed part of the last component, a slice of the text.
    prefix: []const u8,
};

/// The directory whose entries complete `text`'s last component, and the
/// prefix typed so far. `~` and `~user` with no separator are a prefix, not
/// a directory: only `~/` names the home directory.
pub fn completionDir(gpa: Allocator, text: []const u8, current_dir: []const u8, home: ?[]const u8, os: Os) Allocator.Error!CompletionDir {
    const start = componentStart(text, os);
    const dir = if (start == 0) try gpa.dupe(u8, current_dir) else try expand(gpa, text[0..start], current_dir, home, os);
    return .{ .dir = dir, .prefix = text[start..] };
}

pub const Candidate = struct {
    name: []const u8,
    is_dir: bool,
};

/// The result of one Tab: the new prompt text and the matching entries
/// (several when the match isn't unique; none when nothing matches, and the
/// text is then unchanged). Owns its memory.
pub const Completion = struct {
    arena: std.heap.ArenaAllocator,
    text: []const u8,
    /// The text before the completed component, kept as typed.
    head: []const u8,
    candidates: []const Candidate,
    os: Os,

    pub fn deinit(c: *Completion) void {
        c.arena.deinit();
        c.* = undefined;
    }

    /// The text that picks candidate `i`: the head, its name, and a
    /// separator for a directory. Allocated with `gpa`.
    pub fn candidateText(c: *const Completion, gpa: Allocator, i: usize) Allocator.Error![]u8 {
        const cand = c.candidates[i];
        const sep: []const u8 = if (cand.is_dir) &.{path.separator(c.os)} else "";
        return std.mem.concat(gpa, u8, &.{ c.head, cand.name, sep });
    }
};

fn startsWith(name: []const u8, prefix: []const u8, os: Os) bool {
    if (os != .windows) return std.mem.startsWith(u8, name, prefix);
    return name.len >= prefix.len and std.ascii.eqlIgnoreCase(name[0..prefix.len], prefix);
}

fn sameByte(a: u8, b: u8, os: Os) bool {
    return if (os == .windows) std.ascii.toLower(a) == std.ascii.toLower(b) else a == b;
}

/// The length of the prefix all `cands` share, never splitting a UTF-8
/// sequence. Case-insensitive (ASCII) on Windows.
fn commonPrefixLen(cands: []const Candidate, os: Os) usize {
    const first = cands[0].name;
    var n = first.len;
    for (cands[1..]) |c| {
        var i: usize = 0;
        while (i < n and i < c.name.len and sameByte(first[i], c.name[i], os)) i += 1;
        n = i;
    }
    // Back off to a code point boundary.
    while (n > 0 and n < first.len and first[n] & 0xC0 == 0x80) n -= 1;
    return n;
}

/// Completes `text`, whose last component is `prefix` (from
/// `completionDir`), against `listing`, read with `include_hidden`. The
/// listing holds only directories and ROM files, so those are the only
/// candidates. Hidden entries are offered only when `prefix` starts with
/// `.`. Prefix matching is case-sensitive, except on Windows.
pub fn complete(gpa: Allocator, text: []const u8, prefix: []const u8, listing: *const Listing, os: Os) Allocator.Error!Completion {
    std.debug.assert(std.mem.endsWith(u8, text, prefix));
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const head = try a.dupe(u8, text[0 .. text.len - prefix.len]);
    const want_hidden = prefix.len > 0 and prefix[0] == '.';
    var cands: std.ArrayList(Candidate) = .empty;
    for (listing.entries) |e| {
        if (!want_hidden and e.name.len > 0 and e.name[0] == '.') continue;
        if (!startsWith(e.name, prefix, os)) continue;
        try cands.append(a, .{ .name = try a.dupe(u8, e.name), .is_dir = e.isDir() });
    }

    var c: Completion = .{ .arena = undefined, .text = text, .head = head, .candidates = cands.items, .os = os };
    if (cands.items.len == 1) {
        c.text = try c.candidateText(a, 0);
    } else if (cands.items.len > 1) {
        // A common prefix no longer than the typed one adds nothing; keep
        // the typed text then, rather than recasing it (Windows).
        const n = commonPrefixLen(cands.items, os);
        if (n > prefix.len) c.text = try std.mem.concat(a, u8, &.{ head, cands.items[0].name[0..n] });
    }
    if (c.text.ptr == text.ptr) c.text = try a.dupe(u8, text);
    c.arena = arena;
    return c;
}

/// Repeated Tab and Shift-Tab over a completion's candidates. Holds the
/// `Completion`; the first Tab picks the first candidate, the first
/// Shift-Tab the last, and both wrap.
pub const Cycle = struct {
    completion: Completion,
    index: ?usize = null,
    /// The text last produced, owned; the prompt text it belongs to.
    shown: ?[]u8 = null,

    pub fn init(completion: Completion) Cycle {
        std.debug.assert(completion.candidates.len > 1);
        return .{ .completion = completion };
    }

    pub fn deinit(c: *Cycle, gpa: Allocator) void {
        if (c.shown) |s| gpa.free(s);
        c.completion.deinit();
        c.* = undefined;
    }

    /// Whether `text` is still the completion's or the cycle's own output,
    /// so a Tab continues the cycle rather than starting a new completion.
    pub fn continues(c: *const Cycle, text: []const u8) bool {
        const own = c.shown orelse c.completion.text;
        return std.mem.eql(u8, own, text);
    }

    pub const Direction = enum { forward, back };

    /// Moves to the next or previous candidate and returns its text, valid
    /// until the next `step` or `deinit`.
    pub fn step(c: *Cycle, gpa: Allocator, dir: Direction) Allocator.Error![]const u8 {
        const n = c.completion.candidates.len;
        const i: usize = if (c.index) |cur| switch (dir) {
            .forward => (cur + 1) % n,
            .back => (cur + n - 1) % n,
        } else switch (dir) {
            .forward => 0,
            .back => n - 1,
        };
        const text = try c.completion.candidateText(gpa, i);
        if (c.shown) |s| gpa.free(s);
        c.shown = text;
        c.index = i;
        return text;
    }
};

/// Ctrl-W: the length `text` keeps after deleting back to the previous
/// separator. Trailing separators go with the component before them, so
/// `/a/b/` and `/a/b` both become `/a/`.
pub fn deleteWord(text: []const u8, os: Os) usize {
    var end = text.len;
    while (end > 0 and path.isSeparator(text[end - 1], os)) end -= 1;
    return componentStart(text[0..end], os);
}

pub const Kind = enum { rom_file, other_file, directory, missing };

/// What Enter on `expanded` (absolute, from `expand`) acts on. Symlinks are
/// followed; a broken one is `missing`. Other errors (permission denied)
/// are returned for the prompt to show.
///
/// This stats on the calling thread. It runs once per Enter, not per key,
/// and a directory is then read through the `Reader`.
pub fn classify(io: Io, expanded: []const u8) Io.Dir.StatFileError!Kind {
    const st = Io.Dir.cwd().statFile(io, expanded, .{}) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => .missing,
        else => err,
    };
    return switch (st.kind) {
        .directory => .directory,
        .file => if (catalog.systemForRom(expanded) != null) .rom_file else .other_file,
        else => .other_file,
    };
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;
const builtin = @import("builtin");
const native = builtin.os.tag;

fn expectExpand(os: Os, text: []const u8, cur: []const u8, home: ?[]const u8, want: []const u8) !void {
    const got = try expand(testing.allocator, text, cur, home, os);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "expand" {
    try expectExpand(.linux, "", "/roms", null, "/roms");
    try expectExpand(.linux, "snes/../gb", "/roms", null, "/roms/gb");
    try expectExpand(.linux, "/a/./b/", "/roms", null, "/a/b");
    try expectExpand(.linux, "~/roms", "/x", "/home/u", "/home/u/roms");
    try expectExpand(.linux, "~", "/x", "/home/u", "/home/u");
    try expectExpand(.linux, "~u", "/x", "/home/u", "/x/~u");
    try expectExpand(.windows, "~\\roms", "D:\\", "C:\\Users\\u", "C:\\Users\\u\\roms");
    try expectExpand(.windows, "gb/x", "C:\\roms", null, "C:\\roms\\gb\\x");
}

fn expectCompletionDir(os: Os, text: []const u8, cur: []const u8, home: ?[]const u8, dir: []const u8, prefix: []const u8) !void {
    const got = try completionDir(testing.allocator, text, cur, home, os);
    defer testing.allocator.free(got.dir);
    try testing.expectEqualStrings(dir, got.dir);
    try testing.expectEqualStrings(prefix, got.prefix);
}

test "completionDir" {
    try expectCompletionDir(.linux, "", "/roms", null, "/roms", "");
    try expectCompletionDir(.linux, "sn", "/roms", null, "/roms", "sn");
    try expectCompletionDir(.linux, "snes/Ma", "/roms", null, "/roms/snes", "Ma");
    try expectCompletionDir(.linux, "/", "/roms", null, "/", "");
    try expectCompletionDir(.linux, "/us", "/roms", null, "/", "us");
    try expectCompletionDir(.linux, "../", "/roms/snes", null, "/roms", "");
    try expectCompletionDir(.linux, "~/r", "/x", "/home/u", "/home/u", "r");
    try expectCompletionDir(.linux, "~", "/x", "/home/u", "/x", "~");
    try expectCompletionDir(.windows, "C:ro", "D:\\", null, "C:\\", "ro");
    try expectCompletionDir(.windows, "sub/Ma", "C:\\roms", null, "C:\\roms\\sub", "Ma");
    try expectCompletionDir(.windows, "\\\\nas\\games\\g", "C:\\", null, "\\\\nas\\games\\", "g");
}

test "deleteWord" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "", "" },
        .{ "abc", "" },
        .{ "/", "" },
        .{ "/a/bc", "/a/" },
        .{ "/a/b/", "/a/" },
        .{ "/a/b//", "/a/" },
        .{ "~/", "" },
        .{ "~/roms", "~/" },
        .{ "a b/c d", "a b/" },
    };
    for (cases) |c| try testing.expectEqualStrings(c[1], c[0][0..deleteWord(c[0], .linux)]);
    try testing.expectEqualStrings("C:\\roms\\", "C:\\roms\\gb"[0..deleteWord("C:\\roms\\gb", .windows)]);
    try testing.expectEqualStrings("C:/", "C:/roms/"[0..deleteWord("C:/roms/", .windows)]);
    try testing.expectEqualStrings("C:", "C:roms"[0..deleteWord("C:roms", .windows)]);
    try testing.expectEqualStrings("a\\", "a\\b"[0..deleteWord("a\\b", .windows)]);
    try testing.expectEqualStrings("", "a\\b"[0..deleteWord("a\\b", .linux)]);
}

/// A tmp tree, read with `Listing.read` the way the app reads completion
/// directories.
const Tree = struct {
    tmp: testing.TmpDir,
    path: [:0]u8,

    fn init() !Tree {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const p = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        return .{ .tmp = tmp, .path = p };
    }

    fn deinit(t: *Tree) void {
        testing.allocator.free(t.path);
        t.tmp.cleanup();
    }

    fn files(t: *Tree, names: []const []const u8) !void {
        for (names) |n| try t.tmp.dir.writeFile(testing.io, .{ .sub_path = n, .data = "" });
    }

    fn dirs(t: *Tree, names: []const []const u8) !void {
        for (names) |n| try t.tmp.dir.createDirPath(testing.io, n);
    }

    fn sub(t: *Tree, rel: []const u8) ![]u8 {
        return path.join(testing.allocator, t.path, rel, native);
    }

    /// Tab on `text`, typed with the tree as the current directory.
    fn tab(t: *Tree, text: []const u8, home: ?[]const u8) !Completion {
        const cd = try completionDir(testing.allocator, text, t.path, home, native);
        defer testing.allocator.free(cd.dir);
        var progress: std.atomic.Value(u32) = .init(0);
        var cancel: std.atomic.Value(bool) = .init(false);
        var listing = switch (Listing.read(testing.io, testing.allocator, cd.dir, .{ .include_hidden = true }, &progress, &cancel)) {
            .done => |l| l,
            .failed => |err| return err,
            .canceled => return error.Canceled,
        };
        defer listing.deinit();
        return complete(testing.allocator, text, cd.prefix, &listing, native);
    }
};

fn expectTab(t: *Tree, text: []const u8, want_text: []const u8, want_cands: []const []const u8) !void {
    var c = try t.tab(text, null);
    defer c.deinit();
    try testing.expectEqualStrings(want_text, c.text);
    try testing.expectEqual(want_cands.len, c.candidates.len);
    for (want_cands, c.candidates) |w, got| try testing.expectEqualStrings(w, got.name);
}

const sep_str = std.fs.path.sep_str;

test "unique dir, unique file, common prefix and no match" {
    var t = try Tree.init();
    defer t.deinit();
    try t.dirs(&.{ "snes", "gb/Pokemon" });
    try t.files(&.{ "Mario World.sfc", "Mario Kart.sfc", "Zelda.nes", "gb/Tetris.gb" });

    try expectTab(&t, "sn", "snes" ++ sep_str, &.{"snes"});
    try expectTab(&t, "Z", "Zelda.nes", &.{"Zelda.nes"});
    try expectTab(&t, "M", "Mario ", &.{ "Mario Kart.sfc", "Mario World.sfc" });
    try expectTab(&t, "q", "q", &.{});
    // The empty prefix offers everything visible.
    try expectTab(&t, "", "", &.{ "gb", "snes", "Mario Kart.sfc", "Mario World.sfc", "Zelda.nes" });
    // Into a subdirectory, keeping what was typed before the component.
    try expectTab(&t, "gb" ++ sep_str ++ "T", "gb" ++ sep_str ++ "Tetris.gb", &.{"Tetris.gb"});
    try expectTab(&t, "gb" ++ sep_str, "gb" ++ sep_str, &.{ "Pokemon", "Tetris.gb" });
}

test "a completion keeps a UTF-8 sequence whole" {
    var t = try Tree.init();
    defer t.deinit();
    // é is C3 A9, è is C3 A8: they share their first byte.
    try t.files(&.{ "caf\xc3\xa9.gb", "caf\xc3\xa8.gb" });
    try expectTab(&t, "c", "caf", &.{ "caf\xc3\xa8.gb", "caf\xc3\xa9.gb" });
}

test "hidden entries only for a typed dot" {
    var t = try Tree.init();
    defer t.deinit();
    try t.dirs(&.{ ".config", "roms" });
    try t.files(&.{ ".hidden.gb", "real.gb" });
    try expectTab(&t, "", "r", &.{ "roms", "real.gb" });
    try expectTab(&t, "r", "r", &.{ "roms", "real.gb" });
    try expectTab(&t, ".", ".", &.{ ".config", ".hidden.gb" });
    try expectTab(&t, ".c", ".config" ++ sep_str, &.{".config"});
}

test "non-ROM files are not offered" {
    var t = try Tree.init();
    defer t.deinit();
    try t.files(&.{ "notes.txt", "game.zip", "game.sfc", "readme" });
    try expectTab(&t, "", "game.sfc", &.{"game.sfc"});
    try expectTab(&t, "n", "n", &.{});
}

test "relative to the current dir, and ~" {
    var t = try Tree.init();
    defer t.deinit();
    try t.dirs(&.{ "home/roms", "cur" });
    const cur = try t.sub("cur");
    defer testing.allocator.free(cur);
    const home = try t.sub("home");
    defer testing.allocator.free(home);

    // `../h` from `cur` reads the tree's root.
    const rel = ".." ++ sep_str ++ "h";
    const cd = try completionDir(testing.allocator, rel, cur, null, native);
    defer testing.allocator.free(cd.dir);
    try testing.expectEqualStrings(t.path, cd.dir);
    try testing.expectEqualStrings("h", cd.prefix);

    var c = try t.tab("~" ++ sep_str ++ "r", home);
    defer c.deinit();
    try testing.expectEqualStrings("~" ++ sep_str ++ "roms" ++ sep_str, c.text);
}

test "Windows matches without case and keeps typed text" {
    var t = try Tree.init();
    defer t.deinit();
    try t.files(&.{ "Mario.sfc", "MARS.nes", "metroid.gb" });
    var progress: std.atomic.Value(u32) = .init(0);
    var cancel: std.atomic.Value(bool) = .init(false);
    var listing = (Listing.read(testing.io, testing.allocator, t.path, .{ .include_hidden = true }, &progress, &cancel)).done;
    defer listing.deinit();

    var c = try complete(testing.allocator, "mar", "mar", &listing, .windows);
    defer c.deinit();
    try testing.expectEqual(@as(usize, 2), c.candidates.len);
    try testing.expectEqualStrings("mar", c.text);

    var p = try complete(testing.allocator, "mar", "mar", &listing, .linux);
    defer p.deinit();
    try testing.expectEqual(@as(usize, 0), p.candidates.len);

    var u = try complete(testing.allocator, "x\\ME", "ME", &listing, .windows);
    defer u.deinit();
    try testing.expectEqualStrings("x\\metroid.gb", u.text);
}

test "cycling forward and back" {
    var t = try Tree.init();
    defer t.deinit();
    try t.dirs(&.{"Mega"});
    try t.files(&.{ "Mario.sfc", "Metroid.gb" });
    var cy: Cycle = .init(try t.tab("M", null));
    defer cy.deinit(testing.allocator);
    try testing.expect(cy.continues("M"));
    try testing.expect(!cy.continues("Ma"));

    try testing.expectEqualStrings("Mega" ++ sep_str, try cy.step(testing.allocator, .forward));
    try testing.expect(cy.continues("Mega" ++ sep_str));
    try testing.expect(!cy.continues("M"));
    try testing.expectEqualStrings("Mario.sfc", try cy.step(testing.allocator, .forward));
    try testing.expectEqualStrings("Metroid.gb", try cy.step(testing.allocator, .forward));
    try testing.expectEqualStrings("Mega" ++ sep_str, try cy.step(testing.allocator, .forward));
    try testing.expectEqualStrings("Metroid.gb", try cy.step(testing.allocator, .back));

    var back: Cycle = .init(try t.tab("M", null));
    defer back.deinit(testing.allocator);
    try testing.expectEqualStrings("Metroid.gb", try back.step(testing.allocator, .back));
}

test "classify" {
    var t = try Tree.init();
    defer t.deinit();
    try t.dirs(&.{"dir"});
    try t.files(&.{ "game.GB", "notes.txt" });
    const cases = [_]struct { []const u8, Kind }{
        .{ "dir", .directory },
        .{ "game.GB", .rom_file },
        .{ "notes.txt", .other_file },
        .{ "nope", .missing },
        .{ "notes.txt/x", .missing },
    };
    for (cases) |c| {
        const p = try t.sub(c[0]);
        defer testing.allocator.free(p);
        try testing.expectEqual(c[1], try classify(testing.io, p));
    }
    if (native == .windows) return;
    try t.tmp.dir.symLink(testing.io, "dir", "linkdir", .{ .is_directory = true });
    try t.tmp.dir.symLink(testing.io, "missing.gb", "broken.gb", .{});
    for ([_]struct { []const u8, Kind }{ .{ "linkdir", .directory }, .{ "broken.gb", .missing } }) |c| {
        const p = try t.sub(c[0]);
        defer testing.allocator.free(p);
        try testing.expectEqual(c[1], try classify(testing.io, p));
    }
}
