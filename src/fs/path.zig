//! Logical paths for the browser, as a shell keeps them: `.` and `..` are
//! removed lexically and symlinks are never resolved, so `h` out of a
//! symlinked directory goes back where it came from. Pure, and parametrized
//! by OS so every branch is tested on any host.
//!
//! A normalized path is absolute, uses one separator (`/`, or `\` on
//! Windows), has no `.`, `..` or empty components, and no trailing separator
//! except in its root: `/`, `C:\` (drive letter upper-cased) or
//! `\\server\share\`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Os = std.Target.Os.Tag;

pub fn separator(os: Os) u8 {
    return if (os == .windows) '\\' else '/';
}

/// `/`, plus `\` on Windows.
pub fn isSeparator(c: u8, os: Os) bool {
    return c == '/' or (os == .windows and c == '\\');
}

/// `C:` and the like: a letter and a colon.
pub fn isDrive(p: []const u8) bool {
    return p.len >= 2 and std.ascii.isAlphabetic(p[0]) and p[1] == ':';
}

fn isUnc(p: []const u8, os: Os) bool {
    return os == .windows and p.len >= 2 and isSeparator(p[0], os) and isSeparator(p[1], os);
}

/// POSIX: a leading `/`. Windows: a drive letter (`C:`, `C:\…`; there is no
/// per-drive working directory, so `C:foo` means `C:\foo`) or a UNC prefix
/// (`\\server\share`).
pub fn isAbsolute(p: []const u8, os: Os) bool {
    if (os == .windows) return isDrive(p) or isUnc(p, os);
    return p.len > 0 and p[0] == '/';
}

/// The length of the root as it appears in `p` (not normalized): `/`, `C:`
/// or `C:\`, `\\server\share` (with its trailing separator if present).
/// 0 for a relative path.
fn rootLen(p: []const u8, os: Os) usize {
    if (os != .windows) return if (p.len > 0 and p[0] == '/') 1 else 0;
    if (isDrive(p)) return if (p.len > 2 and isSeparator(p[2], os)) 3 else 2;
    if (!isUnc(p, os)) return 0;
    // \\server\share\: skip the server, then the share.
    var i: usize = 2;
    var parts: u2 = 0;
    while (i < p.len) : (i += 1) {
        if (isSeparator(p[i], os)) {
            parts += 1;
            if (parts == 2) return i + 1;
        }
    }
    return p.len;
}

/// Appends the normalized root of absolute `p` to `out`.
fn appendRoot(out: *std.ArrayList(u8), gpa: Allocator, p: []const u8, os: Os) Allocator.Error!void {
    if (os != .windows) return out.append(gpa, '/');
    if (isDrive(p)) return out.appendSlice(gpa, &.{ std.ascii.toUpper(p[0]), ':', '\\' });
    // UNC: the server and share, each separator made `\`, ending in `\`.
    const n = rootLen(p, os);
    try out.appendSlice(gpa, "\\\\");
    var it = std.mem.tokenizeAny(u8, p[2..n], "\\/");
    while (it.next()) |part| {
        try out.appendSlice(gpa, part);
        try out.append(gpa, '\\');
    }
}

/// Normalizes absolute `p` (asserted): collapses separators, removes `.`
/// and `..` lexically (`..` at the root stays at the root) and keeps the
/// root. Allocated with `gpa`.
pub fn normalize(gpa: Allocator, p: []const u8, os: Os) Allocator.Error![]u8 {
    std.debug.assert(isAbsolute(p, os));
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try appendRoot(&out, gpa, p, os);
    const root_end = out.items.len;
    const sep = separator(os);
    const seps: []const u8 = if (os == .windows) "\\/" else "/";
    var it = std.mem.tokenizeAny(u8, p[rootLen(p, os)..], seps);
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (out.items.len > root_end) {
                const last = std.mem.lastIndexOfScalar(u8, out.items[root_end..], sep);
                out.items.len = if (last) |l| root_end + l else root_end;
            }
            continue;
        }
        if (out.items.len > root_end) try out.append(gpa, sep);
        try out.appendSlice(gpa, part);
    }
    return out.toOwnedSlice(gpa);
}

pub const Parent = struct {
    /// The parent directory, a slice of the path (normalized).
    dir: []const u8,
    /// The last component, which `h` selects in the parent.
    child_name: []const u8,
};

/// The parent of normalized `p`, or null at a root (`/`, `C:\`, a UNC share
/// root). Slices `p`; allocates nothing.
pub fn parent(p: []const u8, os: Os) ?Parent {
    const root = rootLen(p, os);
    if (p.len <= root) return null;
    const sep = separator(os);
    const i = std.mem.lastIndexOfScalar(u8, p[root..], sep) orelse
        return .{ .dir = p[0..root], .child_name = p[root..] };
    return .{ .dir = p[0 .. root + i], .child_name = p[root + i + 1 ..] };
}

/// `rel` resolved against normalized `dir`, normalized. An absolute `rel`
/// replaces `dir`. On Windows a rooted `rel` (`\foo`) keeps `dir`'s drive or
/// share. Allocated with `gpa`.
pub fn join(gpa: Allocator, dir: []const u8, rel: []const u8, os: Os) Allocator.Error![]u8 {
    if (isAbsolute(rel, os)) return normalize(gpa, rel, os);
    const base = if (os == .windows and rel.len > 0 and isSeparator(rel[0], os))
        dir[0..rootLen(dir, os)]
    else
        dir;
    const joined = try std.mem.concat(gpa, u8, &.{ base, &.{separator(os)}, rel });
    defer gpa.free(joined);
    return normalize(gpa, joined, os);
}

/// Expands `~` alone or followed by a separator to `home`. `~user` and
/// anything else is returned as is, as is everything when `home` is null or
/// empty. Always allocated with `gpa`.
pub fn expandHome(gpa: Allocator, text: []const u8, home: ?[]const u8, os: Os) Allocator.Error![]u8 {
    const h = home orelse "";
    const expand = h.len > 0 and text.len > 0 and text[0] == '~' and
        (text.len == 1 or isSeparator(text[1], os));
    if (!expand) return gpa.dupe(u8, text);
    return std.mem.concat(gpa, u8, &.{ h, text[1..] });
}

/// Whether `p` can be stored in JSON: valid UTF-8, or WTF-8 on Windows
/// (where paths may hold unpaired surrogates).
pub fn storable(p: []const u8, os: Os) bool {
    return if (os == .windows) std.unicode.wtf8ValidateSlice(p) else std.unicode.utf8ValidateSlice(p);
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;

fn expectNormalized(os: Os, in: []const u8, want: []const u8) !void {
    const got = try normalize(testing.allocator, in, os);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "normalize (POSIX)" {
    for ([_]Os{ .linux, .macos }) |os| {
        try expectNormalized(os, "/", "/");
        try expectNormalized(os, "//", "/");
        try expectNormalized(os, "/a/b/", "/a/b");
        try expectNormalized(os, "/a//b///c", "/a/b/c");
        try expectNormalized(os, "/a/./b/.", "/a/b");
        try expectNormalized(os, "/a/b/../c", "/a/c");
        try expectNormalized(os, "/a/b/../..", "/");
        try expectNormalized(os, "/..", "/");
        try expectNormalized(os, "/../../a", "/a");
        try expectNormalized(os, "/a/..b/b..", "/a/..b/b..");
        // Backslash is an ordinary character on POSIX.
        try expectNormalized(os, "/a\\b/c", "/a\\b/c");
    }
}

test "normalize (Windows)" {
    const w: Os = .windows;
    try expectNormalized(w, "C:\\", "C:\\");
    try expectNormalized(w, "c:", "C:\\");
    try expectNormalized(w, "c:/roms//snes/", "C:\\roms\\snes");
    try expectNormalized(w, "C:roms", "C:\\roms");
    try expectNormalized(w, "C:\\a\\..\\..", "C:\\");
    try expectNormalized(w, "C:\\a\\.\\b", "C:\\a\\b");
    try expectNormalized(w, "\\\\server\\share", "\\\\server\\share\\");
    try expectNormalized(w, "//server/share/", "\\\\server\\share\\");
    try expectNormalized(w, "\\\\server\\share\\a\\..\\..", "\\\\server\\share\\");
    try expectNormalized(w, "\\\\server\\share\\roms/gb", "\\\\server\\share\\roms\\gb");
}

fn expectParent(os: Os, p: []const u8, dir: []const u8, child: []const u8) !void {
    const got = parent(p, os) orelse return error.TestExpectedParent;
    try testing.expectEqualStrings(dir, got.dir);
    try testing.expectEqualStrings(child, got.child_name);
}

test "parent" {
    try testing.expectEqual(null, parent("/", .linux));
    try expectParent(.linux, "/a", "/", "a");
    try expectParent(.linux, "/a/b", "/a", "b");
    try expectParent(.macos, "/a/b c/日本", "/a/b c", "日本");

    try testing.expectEqual(null, parent("C:\\", .windows));
    try testing.expectEqual(null, parent("\\\\server\\share\\", .windows));
    try expectParent(.windows, "C:\\roms", "C:\\", "roms");
    try expectParent(.windows, "C:\\roms\\gb", "C:\\roms", "gb");
    try expectParent(.windows, "\\\\server\\share\\roms", "\\\\server\\share\\", "roms");
    try expectParent(.windows, "\\\\server\\share\\roms\\gb", "\\\\server\\share\\roms", "gb");
}

fn expectJoin(os: Os, dir: []const u8, rel: []const u8, want: []const u8) !void {
    const got = try join(testing.allocator, dir, rel, os);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "join" {
    try expectJoin(.linux, "/roms", "snes", "/roms/snes");
    try expectJoin(.linux, "/", "roms", "/roms");
    try expectJoin(.linux, "/roms/snes", "../gb/", "/roms/gb");
    try expectJoin(.linux, "/roms", "/other/./x", "/other/x");
    try expectJoin(.linux, "/roms", "", "/roms");
    try expectJoin(.linux, "/roms", ".", "/roms");

    try expectJoin(.windows, "C:\\roms", "snes/usa", "C:\\roms\\snes\\usa");
    try expectJoin(.windows, "C:\\roms", "D:\\x", "D:\\x");
    try expectJoin(.windows, "C:\\roms\\snes", "\\other", "C:\\other");
    try expectJoin(.windows, "\\\\nas\\games\\roms", "\\gb", "\\\\nas\\games\\gb");
    try expectJoin(.windows, "C:\\roms", "\\\\nas\\games", "\\\\nas\\games\\");
    try expectJoin(.windows, "C:\\", "..", "C:\\");
}

fn expectExpanded(os: Os, text_in: []const u8, home: ?[]const u8, want: []const u8) !void {
    const got = try expandHome(testing.allocator, text_in, home, os);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "expandHome" {
    try expectExpanded(.linux, "~", "/home/u", "/home/u");
    try expectExpanded(.linux, "~/roms", "/home/u", "/home/u/roms");
    try expectExpanded(.linux, "~user/roms", "/home/u", "~user/roms");
    try expectExpanded(.linux, "a/~", "/home/u", "a/~");
    try expectExpanded(.linux, "~/roms", null, "~/roms");
    try expectExpanded(.linux, "~/roms", "", "~/roms");
    try expectExpanded(.linux, "~\\roms", "/home/u", "~\\roms");
    try expectExpanded(.windows, "~\\roms", "C:\\Users\\u", "C:\\Users\\u\\roms");
    try expectExpanded(.windows, "~/roms", "C:\\Users\\u", "C:\\Users\\u/roms");
}

test "isAbsolute and isSeparator" {
    try testing.expect(isAbsolute("/a", .linux));
    try testing.expect(!isAbsolute("a", .linux));
    try testing.expect(!isAbsolute("", .linux));
    try testing.expect(!isAbsolute("C:\\a", .linux));
    try testing.expect(isAbsolute("C:\\a", .windows));
    try testing.expect(isAbsolute("c:", .windows));
    try testing.expect(isAbsolute("\\\\server\\share", .windows));
    try testing.expect(isAbsolute("//server/share", .windows));
    try testing.expect(!isAbsolute("\\a", .windows));
    try testing.expect(!isAbsolute("a\\b", .windows));
    try testing.expect(isSeparator('/', .linux));
    try testing.expect(!isSeparator('\\', .macos));
    try testing.expect(isSeparator('\\', .windows));
    try testing.expect(isSeparator('/', .windows));
}

test "storable" {
    try testing.expect(storable("/roms/日本", .linux));
    try testing.expect(!storable("/roms/\xff", .linux));
    // An unpaired surrogate (WTF-8) is a valid Windows path, not valid UTF-8.
    try testing.expect(storable("C:\\a\xed\xa0\x80", .windows));
    try testing.expect(!storable("/a\xed\xa0\x80", .macos));
    try testing.expect(!storable("C:\\\xff", .windows));
}
