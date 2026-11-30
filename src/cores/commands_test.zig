//! End-to-end tests for `temui core` against a tmp cores dir (and, from
//! install on, a loopback server). Pins are written through `store`.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Context = @import("Context.zig");
const commands = @import("commands.zig");
const catalog = @import("catalog.zig");
const pin_mod = @import("pin.zig");
const sig = @import("sig.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

const Harness = struct {
    tmp: testing.TmpDir,
    out: Io.Writer.Allocating,
    err: Io.Writer.Allocating,
    ctx: Context,

    /// `h` must not move after `init`.
    fn init(h: *Harness, with_dir: bool) void {
        // The failure paths log warnings on purpose; keep the run quiet.
        testing.log_level = .err;
        h.tmp = testing.tmpDir(.{ .iterate = true });
        h.out = .init(testing.allocator);
        h.err = .init(testing.allocator);
        h.ctx = .{
            .gpa = testing.allocator,
            .io = testing.io,
            .cores_dir = if (with_dir) h.tmp.dir else null,
            .cores_path = "cores",
            .platform = .linux_x86_64,
            .base_url = "http://127.0.0.1:1",
            .keys = &.{sig.testKey()},
            .fetch = .{},
            .fixed_now = .fromNanoseconds(1_795_000_200 * std.time.ns_per_s),
            .out = &h.out.writer,
            .err = &h.err.writer,
            .stderr_tty = false,
        };
    }

    fn deinit(h: *Harness) void {
        testing.log_level = .warn;
        h.out.deinit();
        h.err.deinit();
        h.tmp.cleanup();
    }

    /// Installs `core` with library bytes `lib` and a matching pin.
    fn install(h: *Harness, core: []const u8, lib: []const u8, version: []const u8) !void {
        const s = h.ctx.store().?;
        var lbuf: catalog.LibNameBuf = undefined;
        try s.writeAtomic(s.libName(&lbuf, core), lib);
        var hash: [32]u8 = undefined;
        Sha256.hash(lib, &hash, .{});
        const hex = pin_mod.hexHash(hash);
        var p = pin_mod.testPin(&hex);
        p.core = core;
        p.library_version = version;
        try s.writePin(testing.allocator, p);
    }

    fn exists(h: *Harness, name: []const u8) bool {
        h.tmp.dir.access(testing.io, name, .{}) catch return false;
        return true;
    }
};

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("expected to find '{s}' in:\n{s}\n", .{ needle, haystack });
        return error.TestUnexpectedResult;
    }
}

test "list: nothing installed" {
    for ([_]bool{ false, true }) |with_dir| {
        var h: Harness = undefined;
        h.init(with_dir);
        defer h.deinit();
        try testing.expectEqual(0, try commands.list(&h.ctx));
        try testing.expectEqualStrings("No cores installed. To install one: temui core install snes\n", h.out.written());
        try testing.expectEqualStrings("", h.err.written());
    }
}

test "list: every status, aligned, version sanitized" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.install("snes9x", "snes lib", "1.63 abc123");
    try h.install("gambatte", "gb lib", "v0.5.0\x1b[2J");
    try h.install("fceumm", "nes lib", "(SVN)");
    try h.install("mgba", "gba lib", "0.11");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "gambatte_libretro.so", .data = "tampered" });
    try h.tmp.dir.deleteFile(testing.io, "fceumm_libretro.so");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "mgba.json", .data = "{" });

    try testing.expectEqual(0, try commands.list(&h.ctx));
    const out = h.out.written();
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(testing.allocator);
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out, "\n"), '\n');
    while (it.next()) |l| try lines.append(testing.allocator, l);
    try testing.expectEqual(5, lines.items.len);

    // Sorted by name, after the header.
    try testing.expect(std.mem.startsWith(u8, lines.items[0], "core "));
    try testing.expect(std.mem.startsWith(u8, lines.items[1], "fceumm "));
    try testing.expect(std.mem.startsWith(u8, lines.items[2], "gambatte "));
    try testing.expect(std.mem.startsWith(u8, lines.items[3], "mgba "));
    try testing.expect(std.mem.startsWith(u8, lines.items[4], "snes9x "));
    try testing.expect(std.mem.endsWith(u8, lines.items[1], "  missing"));
    try testing.expect(std.mem.endsWith(u8, lines.items[2], "  modified"));
    try testing.expect(std.mem.endsWith(u8, lines.items[3], "  broken record"));
    try testing.expect(std.mem.endsWith(u8, lines.items[4], "  ok"));

    // snes9x's row: systems, version, build date, verification, hash prefix.
    var want_hash: [32]u8 = undefined;
    Sha256.hash("snes lib", &want_hash, .{});
    const row = lines.items[4];
    try expectContains(row, " snes ");
    try expectContains(row, " 1.63 abc123 ");
    try expectContains(row, " 2026-11-18 ");
    try expectContains(row, " signed ");
    try expectContains(row, &@import("text.zig").hexPrefix(want_hash));
    try expectContains(lines.items[2], " gb,gbc ");
    try expectContains(lines.items[1], " nes ");

    // The escape is replaced, so nothing reaches the terminal raw.
    try testing.expect(std.mem.indexOfScalar(u8, out, 0x1b) == null);
    try expectContains(lines.items[2], "v0.5.0?[2J");

    // Columns line up: every row's status starts where the header's does.
    const col = std.mem.indexOf(u8, lines.items[0], "status").?;
    for (lines.items[1..]) |l| try testing.expect(l[col - 1] == ' ' and l[col] != ' ');
    // A broken record has no pin to show.
    try testing.expect(std.mem.indexOf(u8, lines.items[3], "signed") == null);
}

test "list: no network" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    // The base URL points at a closed port; list never touches it.
    try h.install("snes9x", "lib", "1");
    try testing.expectEqual(0, try commands.list(&h.ctx));
}

test "remove" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.install("snes9x", "a", "1");
    try h.install("gambatte", "b", "1");
    // A system name removes its default core.
    try testing.expectEqual(0, try commands.remove(&h.ctx, &.{ "snes", "gambatte" }));
    try testing.expectEqualStrings("removed snes9x\nremoved gambatte\n", h.out.written());
    try testing.expect(!h.exists("snes9x.json") and !h.exists("snes9x_libretro.so"));
    try testing.expect(!h.exists("gambatte.json") and !h.exists("gambatte_libretro.so"));
}

test "remove: a name that isn't installed doesn't stop the rest" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.install("snes9x", "a", "1");
    try testing.expectEqual(1, try commands.remove(&h.ctx, &.{ "nestopia", "Bad/Name", "snes9x" }));
    try testing.expectEqualStrings("removed snes9x\n", h.out.written());
    try expectContains(h.err.written(), "temui: nestopia is not installed\n");
    try expectContains(h.err.written(), "temui: 'Bad/Name' is not a system");
    try testing.expect(!h.exists("snes9x.json"));
}

test "remove: no cores dir" {
    var h: Harness = undefined;
    h.init(false);
    defer h.deinit();
    try testing.expectEqual(1, try commands.remove(&h.ctx, &.{"snes"}));
    try testing.expectEqualStrings("temui: snes9x is not installed\n", h.err.written());
}
