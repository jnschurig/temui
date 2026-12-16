//! `zig build check-tests`, which `test` and `bench-test` depend on. Zig runs
//! a file's tests only when the test root reaches it, and the roots keep
//! their import lists by hand, so a file left off is silently untested. This
//! walks each root's directory and fails naming every file that has a
//! top-level `test` but isn't imported, with the line to add.
//!
//!     check_tests <root.zig>...    (paths relative to the repo root)
//!
//! A file counts as imported when a top-level `test` block of its root has
//! `_ = @import("<path>");`, or `_ = <name>;` for a top-level
//! `const <name> = @import("<path>");`, or calls `refAllDecls(@This())`,
//! which reaches every top-level import. Sources are read as `zig fmt`
//! writes them: top-level declarations start at column 0.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var stderr_buf: [1024]u8 = undefined;
    var stderr_fw: Io.File.Writer = .initStreaming(.stderr(), io, &stderr_buf);
    const stderr = &stderr_fw.interface;

    var missing: usize = 0;
    for (args[1..]) |root| missing += try check(io, arena, stderr, root);
    try stderr.flush();
    return if (missing == 0) 0 else 1;
}

/// Reports each untested file under `root`'s directory; returns how many.
fn check(io: Io, arena: Allocator, w: *Io.Writer, root: []const u8) !usize {
    const cwd = Io.Dir.cwd();
    const imported = try testedImports(arena, try cwd.readFileAlloc(io, root, arena, .unlimited));
    const dir_path = Io.Dir.path.dirname(root) orelse ".";
    const root_name = Io.Dir.path.basename(root);

    var dir = try cwd.openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();

    var missing: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.basename, ".zig")) continue;
        // Import paths use `/` on every OS.
        const rel = try arena.dupe(u8, e.path);
        std.mem.replaceScalar(u8, rel, '\\', '/');
        if (std.mem.eql(u8, rel, root_name)) continue;
        if (!hasTopLevelTest(try e.dir.readFileAlloc(io, e.basename, arena, .unlimited))) continue;
        if (!imported.contains(rel)) try missing.append(arena, rel);
    }

    std.mem.sort([]const u8, missing.items, {}, lessThan);
    for (missing.items) |rel| {
        try w.print(
            \\{s}/{s} has tests that never run: {s} doesn't import it.
            \\Add this line to the `test {{}}` block in {s}:
            \\    _ = @import("{s}");
            \\
        , .{ dir_path, rel, root, root, rel });
    }
    return missing.items.len;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn hasTopLevelTest(src: []const u8) bool {
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "test ")) return true;
    }
    return false;
}

/// The paths a root's top-level `test` blocks import, as written in it.
fn testedImports(arena: Allocator, src: []const u8) !std.StringHashMapUnmanaged(void) {
    // Top-level `const name = @import("path");`, by name.
    var consts: std.StringHashMapUnmanaged([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const decl = cut(line, "pub const ") orelse cut(line, "const ") orelse continue;
        const eq = std.mem.indexOf(u8, decl, " = ") orelse continue;
        const path = importPath(decl[eq + " = ".len ..]) orelse continue;
        try consts.put(arena, decl[0..eq], path);
    }

    var imported: std.StringHashMapUnmanaged(void) = .empty;
    var in_test = false;
    lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!in_test) {
            in_test = std.mem.startsWith(u8, line, "test ");
            continue;
        }
        if (std.mem.eql(u8, line, "}")) {
            in_test = false;
            continue;
        }
        const stmt = std.mem.trim(u8, line, " ");
        if (std.mem.indexOf(u8, stmt, "refAllDecls(@This())") != null) {
            var it = consts.valueIterator();
            while (it.next()) |path| try imported.put(arena, path.*, {});
            continue;
        }
        const operand = cut(stmt, "_ = ") orelse continue;
        if (importPath(operand)) |path| {
            try imported.put(arena, path, {});
        } else if (std.mem.endsWith(u8, operand, ";")) {
            if (consts.get(operand[0 .. operand.len - 1])) |path| try imported.put(arena, path, {});
        }
    }
    return imported;
}

/// `path` from `@import("path");`, or null.
fn importPath(s: []const u8) ?[]const u8 {
    const rest = cut(s, "@import(\"") orelse return null;
    const end = std.mem.indexOf(u8, rest, "\");") orelse return null;
    return rest[0..end];
}

/// `s` without `prefix`, or null if it doesn't start with it.
fn cut(s: []const u8, prefix: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, s, prefix)) s[prefix.len..] else null;
}
