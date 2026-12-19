//! End-to-end tests for `temui core` against a tmp cores dir (and, from
//! install on, a loopback server). Pins are written through `store`.

const std = @import("std");
const testing = std.testing;
const logs = @import("../testing/logs.zig");
const Io = std.Io;
const Context = @import("Context.zig");
const commands = @import("commands.zig");
const catalog = @import("catalog.zig");
const pin_mod = @import("pin.zig");
const sig = @import("sig.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
const builtin = @import("builtin");
const TestServer = @import("../testing/HttpServer.zig");
const zip_writer = @import("../testing/zip_writer.zig");
const store_mod = @import("store.zig");
const text = @import("text.zig");

/// A signed platform whose libraries the host can load: dlopen ignores the
/// extension, and Windows needs `.dll`.
const signed_platform: catalog.Platform = if (builtin.os.tag == .windows) .windows_x86_64 else .linux_x86_64;
/// The upstream build time the test server's `.sig` files carry (2026-11-27).
const build_time: u64 = 1795737600;
/// The test core, served under this core name.
const test_core = "temui_test";
const max_routes = 16;

const Harness = struct {
    tmp: testing.TmpDir,
    out: Io.Writer.Allocating,
    err: Io.Writer.Allocating,
    ctx: Context,
    cores_path: ?[:0]u8 = null,
    keys: [1]sig.Key = undefined,
    server: TestServer = undefined,
    serving: bool = false,
    routes: [max_routes]TestServer.Route = undefined,
    route_len: usize = 0,
    base_buf: [64]u8 = undefined,
    /// Test-core bytes and the zips and `.sig`s built from them.
    lib_bytes: ?[]u8 = null,
    owned: std.ArrayList([]u8) = .empty,
    /// Extra core names `serve` also serves the test core as.
    extra: [2][]const u8 = undefined,
    extra_len: usize = 0,
    log_level: std.log.Level = undefined,

    /// `h` must not move after `init`.
    fn init(h: *Harness, with_dir: bool) void {
        // The failure paths log warnings on purpose; keep the run quiet.
        h.log_level = logs.quiet();
        h.tmp = testing.tmpDir(.{ .iterate = true });
        h.out = .init(testing.allocator);
        h.err = .init(testing.allocator);
        h.cores_path = null;
        h.serving = false;
        h.route_len = 0;
        h.lib_bytes = null;
        h.owned = .empty;
        h.extra_len = 0;
        h.keys = .{sig.testKey()};
        h.ctx = .{
            .gpa = testing.allocator,
            .io = testing.io,
            .cores_dir = if (with_dir) h.tmp.dir else null,
            .cores_path = "cores",
            .source = .{
                .platform = .linux_x86_64,
                .base_url = "http://127.0.0.1:1",
                .keys = &h.keys,
                .fetch = .{},
            },
            .fixed_now = .fromNanoseconds(1_795_000_200 * std.time.ns_per_s),
            .out = &h.out.writer,
            .err = &h.err.writer,
            .stderr_tty = false,
        };
    }

    fn deinit(h: *Harness) void {
        logs.restore(h.log_level);
        if (h.serving) h.server.deinit();
        for (h.owned.items) |b| testing.allocator.free(b);
        h.owned.deinit(testing.allocator);
        if (h.lib_bytes) |b| testing.allocator.free(b);
        if (h.cores_path) |cp| testing.allocator.free(cp);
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

    /// Starts the loopback server for `platform`, serving the test core
    /// (zipped and signed with the test key) as `temui_test`.
    fn serve(h: *Harness, platform: catalog.Platform) !void {
        const gpa = testing.allocator;
        h.ctx.source.platform = platform;
        h.cores_path = try h.tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
        h.ctx.cores_path = h.cores_path.?;
        h.lib_bytes = try Io.Dir.cwd().readFileAlloc(testing.io, @import("test_options").test_core_path, gpa, .limited(64 << 20));
        try h.addCore(test_core);
        for (h.extra[0..h.extra_len]) |c| try h.addCore(c);
        try h.server.start(testing.io, h.routes[0..h.route_len]);
        h.serving = true;
        h.ctx.source.base_url = h.server.url(&h.base_buf, "");
    }

    /// Also serve the test core as `core` once `serve` runs.
    fn addCoreLater(h: *Harness, core: []const u8) !void {
        h.extra[h.extra_len] = core;
        h.extra_len += 1;
    }

    fn own(h: *Harness, b: []u8) ![]u8 {
        errdefer testing.allocator.free(b);
        try h.owned.append(testing.allocator, b);
        return b;
    }

    fn libName(h: *Harness, buf: *catalog.LibNameBuf, core: []const u8) []const u8 {
        return catalog.libFileName(buf, core, h.ctx.source.platform);
    }

    /// A zip holding `data` as `entry`.
    fn zip(h: *Harness, entry: []const u8, data: []const u8) ![]u8 {
        return h.own(try zip_writer.build(testing.allocator, &.{.{ .name = entry, .data = data }}));
    }

    /// A `.sig` naming `name` and signing `data`'s hash with the test key.
    fn signed(h: *Harness, name: []const u8, data: []const u8, time: u64) ![]u8 {
        var hash: [32]u8 = undefined;
        Sha256.hash(data, &hash, .{});
        return h.own(try sig.sign(testing.allocator, name, hash, time, sig.testKeyPair()));
    }

    /// Adds routes for the test core served as `core`: its zip and `.sig`.
    /// Call before `serve` starts the server (or from `serve`).
    fn addCore(h: *Harness, core: []const u8) !void {
        var lbuf: catalog.LibNameBuf = undefined;
        const lib = h.libName(&lbuf, core);
        const z = try h.zip(lib, h.lib_bytes.?);
        const sg = try h.signed(lib, h.lib_bytes.?, build_time);
        h.routes[h.route_len] = .{ .path = try h.urlPath(core, "zip"), .response = .{ .ok = .{ .body = z } } };
        h.routes[h.route_len + 1] = .{ .path = try h.urlPath(core, "sig"), .response = .{ .ok = .{ .body = sg } } };
        h.route_len += 2;
    }

    /// `/{dir}/latest/{core}_libretro.{ext}.{suffix}`.
    fn urlPath(h: *Harness, core: []const u8, suffix: []const u8) ![]u8 {
        var lbuf: catalog.LibNameBuf = undefined;
        return h.own(try std.fmt.allocPrint(testing.allocator, "/{s}/latest/{s}.{s}", .{ h.ctx.source.platform.buildbotDir() orelse "none", h.libName(&lbuf, core), suffix }));
    }

    /// Serves `lib` as `core`'s new upstream build, signed with build time `time`.
    fn setUpstream(h: *Harness, core: []const u8, lib: []const u8, time: u64) !void {
        var lbuf: catalog.LibNameBuf = undefined;
        const name = h.libName(&lbuf, core);
        h.route(core, "zip").response = .{ .ok = .{ .body = try h.zip(name, lib) } };
        h.route(core, "sig").response = .{ .ok = .{ .body = try h.signed(name, lib, time) } };
    }

    /// The test core with bytes appended: a different hash, still loadable.
    fn variant(h: *Harness, tag: []const u8) ![]u8 {
        return h.own(try std.mem.concat(testing.allocator, u8, &.{ h.lib_bytes.?, tag }));
    }

    fn route(h: *Harness, core: []const u8, suffix: []const u8) *TestServer.Route {
        var pbuf: [256]u8 = undefined;
        var lbuf: catalog.LibNameBuf = undefined;
        const path = std.fmt.bufPrint(&pbuf, "/{s}/latest/{s}.{s}", .{ h.ctx.source.platform.buildbotDir() orelse "none", h.libName(&lbuf, core), suffix }) catch unreachable;
        for (h.routes[0..h.route_len]) |*r| if (std.mem.eql(u8, r.path, path)) return r;
        unreachable;
    }

    fn hits(h: *Harness, core: []const u8, suffix: []const u8) u32 {
        return h.route(core, suffix).hits.load(.acquire);
    }

    fn totalHits(h: *Harness) u32 {
        var n: u32 = 0;
        for (h.routes[0..h.route_len]) |*r| n += r.hits.load(.acquire);
        return n;
    }

    fn reset(h: *Harness) void {
        h.out.clearRetainingCapacity();
        h.err.clearRetainingCapacity();
    }

    /// The files in the cores dir, sorted. Caller frees with `Store.freeList`.
    fn files(h: *Harness) ![][]u8 {
        const gpa = testing.allocator;
        var out: std.ArrayList([]u8) = .empty;
        errdefer store_mod.Store.freeList(gpa, out.items);
        defer out.deinit(gpa);
        var it = h.tmp.dir.iterate();
        while (try it.next(testing.io)) |e| try out.append(gpa, try gpa.dupe(u8, e.name));
        std.mem.sort([]u8, out.items, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        return out.toOwnedSlice(gpa);
    }

    /// Only the given files are in the cores dir (no temporary files).
    fn expectFiles(h: *Harness, want: []const []const u8) !void {
        const got = try h.files();
        defer store_mod.Store.freeList(testing.allocator, got);
        try testing.expectEqual(want.len, got.len);
        for (want, got) |w, g| try testing.expectEqualStrings(w, g);
    }

    fn exists(h: *Harness, name: []const u8) bool {
        h.tmp.dir.access(testing.io, name, .{}) catch return false;
        return true;
    }
};

/// `got` is the exit status; on a mismatch the command's output is shown.
fn expectCode(h: *Harness, want: u8, got: u8) !void {
    if (want == got) return;
    std.debug.print("exit {d}, want {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ got, want, h.out.written(), h.err.written() });
    return error.TestUnexpectedResult;
}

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
        try expectCode(&h, 0, try commands.list(&h.ctx));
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

    try expectCode(&h, 0, try commands.list(&h.ctx));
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
    try expectCode(&h, 0, try commands.list(&h.ctx));
}

test "remove" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.install("snes9x", "a", "1");
    try h.install("gambatte", "b", "1");
    // A system name removes its default core.
    try expectCode(&h, 0, try commands.remove(&h.ctx, &.{ "snes", "gambatte" }));
    try testing.expectEqualStrings("removed snes9x\nremoved gambatte\n", h.out.written());
    try testing.expect(!h.exists("snes9x.json") and !h.exists("snes9x_libretro.so"));
    try testing.expect(!h.exists("gambatte.json") and !h.exists("gambatte_libretro.so"));
}

test "remove: a name that isn't installed doesn't stop the rest" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.install("snes9x", "a", "1");
    try expectCode(&h, 1, try commands.remove(&h.ctx, &.{ "nestopia", "Bad/Name", "snes9x" }));
    try testing.expectEqualStrings("removed snes9x\n", h.out.written());
    try expectContains(h.err.written(), "temui: nestopia is not installed\n");
    try expectContains(h.err.written(), "temui: 'Bad/Name' is not a system");
    try testing.expect(!h.exists("snes9x.json"));
}

test "remove: no cores dir" {
    var h: Harness = undefined;
    h.init(false);
    defer h.deinit();
    try expectCode(&h, 1, try commands.remove(&h.ctx, &.{"snes"}));
    try testing.expectEqualStrings("temui: snes9x is not installed\n", h.err.written());
}

// ---- install -----------------------------------------------------------

fn libFile(h: *Harness, buf: *catalog.LibNameBuf) []const u8 {
    return h.libName(buf, test_core);
}

fn testKeyHex() [16]u8 {
    return std.fmt.bytesToHex(sig.testKey().id, .lower);
}

test "install: first install, then a no-op, even after upstream changes" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.serve(signed_platform);
    const gpa = testing.allocator;

    try expectCode(&h, 0, try commands.install(&h.ctx, &.{test_core}, .{}));
    var lib_hash: [32]u8 = undefined;
    Sha256.hash(h.lib_bytes.?, &lib_hash, .{});
    const key_hex = testKeyHex();
    const want = try std.fmt.allocPrint(gpa, "installed temui_test: temui test core 1, built 2026-11-27, signed (key {s}\u{2026}), sha256 {s}\n", .{ key_hex[0..8], &text.hexPrefix(lib_hash) });
    defer gpa.free(want);
    try testing.expectEqualStrings(want, h.out.written());
    try testing.expectEqualStrings("", h.err.written());
    try testing.expectEqual(1, h.hits(test_core, "zip"));
    try testing.expectEqual(1, h.hits(test_core, "sig"));

    // The pin record.
    {
        const p = try h.ctx.store().?.readPin(gpa, test_core);
        defer p.deinit();
        const v = p.value;
        try testing.expectEqualStrings(&key_hex, v.verification.signed);
        try testing.expectEqual(@as(?u64, build_time), v.build_time);
        try testing.expectEqualStrings(&pin_mod.hexHash(lib_hash), v.sha256);
        try testing.expectEqualStrings("temui test core", v.library_name);
        try testing.expectEqualStrings("1", v.library_version);
        try testing.expectEqual(@as(u64, 1_795_000_200), v.downloaded_at);
        try testing.expect(std.mem.endsWith(u8, v.source_url, h.route(test_core, "zip").path));
    }
    var lbuf: catalog.LibNameBuf = undefined;
    try h.expectFiles(&.{ "temui_test.json", libFile(&h, &lbuf) });
    try testing.expectEqual(store_mod.Status.ok, try h.ctx.store().?.status(gpa, test_core));

    // A second install is a no-op with no request.
    h.reset();
    try expectCode(&h, 0, try commands.install(&h.ctx, &.{test_core}, .{}));
    try testing.expectEqualStrings("temui_test is already installed (built 2026-11-27, signed)\n", h.out.written());
    try testing.expectEqual(2, h.totalHits());

    // Upstream changes are ignored until `update`.
    h.route(test_core, "zip").response = .{ .ok = .{ .body = try h.zip(libFile(&h, &lbuf), "new bytes") } };
    h.reset();
    try expectCode(&h, 0, try commands.install(&h.ctx, &.{test_core}, .{}));
    try testing.expectEqual(2, h.totalHits());
    try testing.expectEqual(lib_hash, try h.ctx.store().?.hashFile(libFile(&h, &lbuf)));
}

test "install: a tampered library is detected and refused" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.serve(signed_platform);
    try expectCode(&h, 0, try commands.install(&h.ctx, &.{test_core}, .{}));
    var lbuf: catalog.LibNameBuf = undefined;
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = libFile(&h, &lbuf), .data = "tampered" });

    h.reset();
    try expectCode(&h, 0, try commands.list(&h.ctx));
    try expectContains(h.out.written(), "  modified\n");

    h.reset();
    try expectCode(&h, 1, try commands.install(&h.ctx, &.{test_core}, .{}));
    try testing.expectEqualStrings("temui: temui_test was modified since it was pinned (its sha256 no longer matches); run: temui core update temui_test\n", h.err.written());
    try testing.expectEqual(2, h.totalHits());
}

test "install: a missing .sig, with and without --allow-unsigned" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.serve(signed_platform);
    h.route(test_core, "sig").response = .not_found;

    try expectCode(&h, 1, try commands.install(&h.ctx, &.{test_core}, .{}));
    try expectContains(h.err.written(), "temui: temui_test: the buildbot publishes no signature for ");
    try expectContains(h.err.written(), "refusing (use --allow-unsigned to install it unsigned)\n");
    try h.expectFiles(&.{});

    h.reset();
    try expectCode(&h, 0, try commands.install(&h.ctx, &.{test_core}, .{ .allow_unsigned = true }));
    try expectContains(h.out.written(), ", build date unknown, unsigned, sha256 ");
    const p = try h.ctx.store().?.readPin(testing.allocator, test_core);
    defer p.deinit();
    try testing.expect(p.value.verification == .unsigned);
    try testing.expectEqual(null, p.value.build_time);
}

test "install: the zip's Last-Modified is the build time when unsigned" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.serve(.macos_aarch64);
    h.route(test_core, "zip").response.ok.last_modified = "Fri, 27 Nov 2026 03:00:00 GMT";
    try expectCode(&h, 0, try commands.install(&h.ctx, &.{test_core}, .{}));
    try expectContains(h.out.written(), ", built 2026-11-27, unsigned, ");
}

test "install: signature failures are fatal, even with --allow-unsigned" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.serve(signed_platform);
    var lbuf: catalog.LibNameBuf = undefined;
    const lib = libFile(&h, &lbuf);
    const good = h.route(test_core, "sig").response.ok.body;

    const flipped = try h.own(try testing.allocator.dupe(u8, good));
    flipped[flipped.len - 1] ^= 1;
    const other_kp = try std.crypto.sign.ecdsa.EcdsaP256Sha256.KeyPair.generateDeterministic(@splat(7));
    var lib_hash: [32]u8 = undefined;
    Sha256.hash(h.lib_bytes.?, &lib_hash, .{});
    const unknown = try h.own(try sig.sign(testing.allocator, lib, lib_hash, build_time, other_kp));

    const cases = [_]struct { []const u8, []const u8 }{
        .{ flipped, "does not verify (bad signature); refusing\n" },
        .{ try h.signed("other_libretro.so", h.lib_bytes.?, build_time), ".sig signs other_libretro.so, not " },
        .{ try h.signed(lib, "some other library", build_time), " does not match its signature (sha256 " },
        .{ unknown, ".sig is signed with an unknown key " },
        .{ good[0 .. good.len - 1], ".sig is malformed; refusing\n" },
    };
    for (cases) |c| {
        h.route(test_core, "sig").response = .{ .ok = .{ .body = c[0] } };
        for ([_]bool{ false, true }) |allow| {
            h.reset();
            try expectCode(&h, 1, try commands.install(&h.ctx, &.{test_core}, .{ .allow_unsigned = allow }));
            try expectContains(h.err.written(), c[1]);
            try h.expectFiles(&.{});
        }
    }
}

test "install: a core the buildbot doesn't build, with the system's alternative" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.serve(signed_platform);
    try expectCode(&h, 1, try commands.install(&h.ctx, &.{ "gb", "nestopia" }, .{}));
    const want = try std.fmt.allocPrint(testing.allocator,
        \\temui: gambatte is not available for {0s} on the buildbot; try: temui core install sameboy
        \\temui: nestopia is not available for {0s} on the buildbot
        \\
    , .{h.ctx.source.platform.name()});
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, h.err.written());
    try h.expectFiles(&.{});
}

test "install: a zip without the library, and an oversized library" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.serve(signed_platform);
    const z = h.route(test_core, "zip");
    const good = z.response.ok.body;

    z.response = .{ .ok = .{ .body = try h.zip("x/temui_test_libretro.so", h.lib_bytes.?) } };
    try expectCode(&h, 1, try commands.install(&h.ctx, &.{test_core}, .{}));
    try expectContains(h.err.written(), " has no temui_test_libretro.");
    try h.expectFiles(&.{});

    z.response = .{ .ok = .{ .body = good } };
    h.ctx.source.limits.lib_bytes = 1024;
    h.reset();
    try expectCode(&h, 1, try commands.install(&h.ctx, &.{test_core}, .{}));
    try expectContains(h.err.written(), " is larger than 1024 bytes; refusing\n");
    try h.expectFiles(&.{});
    // The signature is never fetched for a library that failed to extract.
    try testing.expectEqual(0, h.hits(test_core, "sig"));
}

test "install: unsigned macOS, with its note once per run" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    h.ctx.source.platform = .macos_aarch64;
    try h.addCoreLater("temui_test2");
    try h.serve(.macos_aarch64);
    try expectCode(&h, 0, try commands.install(&h.ctx, &.{ test_core, "temui_test2" }, .{}));
    try testing.expectEqualStrings("temui: note: " ++ commands.macos_note ++ "\n", h.err.written());
    try expectContains(h.out.written(), "installed temui_test: ");
    try expectContains(h.out.written(), "installed temui_test2: ");
    try expectContains(h.out.written(), ", unsigned, sha256 ");
    try testing.expectEqual(0, h.hits(test_core, "sig"));
}

test "install: windows-aarch64 fails with no network access" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.serve(.windows_aarch64);
    try expectCode(&h, 1, try commands.install(&h.ctx, &.{ "snes", test_core }, .{}));
    try testing.expectEqualStrings("temui: " ++ commands.windows_aarch64_msg ++ "\n", h.err.written());
    try testing.expectEqual(0, h.totalHits());
}

test "install: stale temporary files are swept, fresh ones kept" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.serve(signed_platform);
    const s = h.ctx.store().?;
    var old = try s.createTemp("snes9x_libretro.so");
    try old.close();
    var fresh = try s.createTemp("gambatte.json");
    try fresh.close();
    {
        const f = try h.tmp.dir.openFile(testing.io, old.name(), .{ .mode = .read_write });
        defer f.close(testing.io);
        try f.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = h.ctx.now().subDuration(.fromSeconds(2 * 60 * 60)) } });
    }
    try expectCode(&h, 0, try commands.install(&h.ctx, &.{test_core}, .{}));
    try testing.expect(!h.exists(old.name()));
    try testing.expect(h.exists(fresh.name()));
}

test "printInstalled sanitizes the core's strings" {
    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    const info: @import("../libretro/host.zig").ProbeInfo = .{ .library_name = "Evil\x1b]52;c;x\x07", .library_version = "1\x1b[2J\u{9b}" };
    try commands.printInstalled(&w, "installed", "evil", info, null, null, @splat(0));
    try testing.expectEqualStrings("installed evil: Evil?]52;c;x? 1?[2J?, build date unknown, unsigned, sha256 000000000000\n", w.buffered());
}

// ---- update ------------------------------------------------------------

const day = 24 * 60 * 60;

fn hashOf(b: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Sha256.hash(b, &out, .{});
    return out;
}

fn installed(h: *Harness) !void {
    try expectCode(h, 0, try commands.install(&h.ctx, &.{test_core}, .{}));
    h.reset();
}

fn libHash(h: *Harness) ![32]u8 {
    var lbuf: catalog.LibNameBuf = undefined;
    return h.ctx.store().?.hashFile(libFile(h, &lbuf));
}

test "update: up to date" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.serve(signed_platform);
    try installed(&h);
    try expectCode(&h, 0, try commands.update(&h.ctx, &.{}, .{}));
    try testing.expectEqualStrings("temui_test is up to date (built 2026-11-27)\n", h.out.written());
    try testing.expectEqualStrings("", h.err.written());
}

test "update: replaces the library and rewrites the pin" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.serve(signed_platform);
    try installed(&h);
    const v2 = try h.variant("v2");
    try h.setUpstream(test_core, v2, build_time + day);

    try expectCode(&h, 0, try commands.update(&h.ctx, &.{test_core}, .{}));
    const want = try std.fmt.allocPrint(testing.allocator, "updated temui_test: 2026-11-27 {s} \u{2192} 2026-11-28 {s}\n", .{
        &text.hexPrefix(hashOf(h.lib_bytes.?)), &text.hexPrefix(hashOf(v2)),
    });
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, h.out.written());
    try testing.expectEqual(hashOf(v2), try libHash(&h));
    const p = try h.ctx.store().?.readPin(testing.allocator, test_core);
    defer p.deinit();
    try testing.expectEqual(@as(?u64, build_time + day), p.value.build_time);
    try testing.expectEqual(hashOf(v2), p.value.hash());
    var lbuf: catalog.LibNameBuf = undefined;
    try h.expectFiles(&.{ "temui_test.json", libFile(&h, &lbuf) });
}

test "update --check: only the .sig is fetched, and nothing changes" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.serve(signed_platform);
    try installed(&h);
    const zip_hits = h.hits(test_core, "zip");

    try expectCode(&h, 0, try commands.update(&h.ctx, &.{}, .{ .check = true }));
    try testing.expectEqualStrings("temui_test is up to date (built 2026-11-27)\n", h.out.written());

    const v2 = try h.variant("v2");
    try h.setUpstream(test_core, v2, build_time + day);
    h.reset();
    try expectCode(&h, 10, try commands.update(&h.ctx, &.{}, .{ .check = true }));
    try expectContains(h.out.written(), "temui_test: update available: 2026-11-27 ");
    try expectContains(h.out.written(), " \u{2192} 2026-11-28 ");
    try testing.expectEqual(zip_hits, h.hits(test_core, "zip"));
    try testing.expectEqual(3, h.hits(test_core, "sig"));
    try testing.expectEqual(hashOf(h.lib_bytes.?), try libHash(&h));
}

test "update --check on an unsigned pin downloads but doesn't replace" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.serve(signed_platform);
    const good_sig = h.route(test_core, "sig").response;
    h.route(test_core, "sig").response = .not_found;
    try expectCode(&h, 0, try commands.install(&h.ctx, &.{test_core}, .{ .allow_unsigned = true }));
    h.route(test_core, "sig").response = good_sig;
    try h.setUpstream(test_core, try h.variant("v2"), build_time + day);
    h.reset();

    try expectCode(&h, 10, try commands.update(&h.ctx, &.{test_core}, .{ .check = true }));
    try expectContains(h.out.written(), "temui_test: update available: unknown ");
    try testing.expectEqual(2, h.hits(test_core, "zip"));
    try testing.expectEqual(hashOf(h.lib_bytes.?), try libHash(&h));
    var lbuf: catalog.LibNameBuf = undefined;
    try h.expectFiles(&.{ "temui_test.json", libFile(&h, &lbuf) });
}

test "update: an error and an update together exit 1" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.addCoreLater("temui_test2");
    try h.serve(signed_platform);
    try expectCode(&h, 0, try commands.install(&h.ctx, &.{ test_core, "temui_test2" }, .{}));
    const v2 = try h.variant("v2");
    try h.setUpstream(test_core, v2, build_time + day);
    h.route("temui_test2", "zip").response = .not_found;
    h.reset();

    try expectCode(&h, 1, try commands.update(&h.ctx, &.{}, .{}));
    try expectContains(h.out.written(), "updated temui_test: ");
    try expectContains(h.err.written(), "temui: temui_test2 is not available for ");
    try testing.expectEqual(hashOf(v2), try libHash(&h));

    // --check too: the error wins over the available update. (It reads
    // only the `.sig`, so that is what fails.)
    try h.setUpstream(test_core, try h.variant("v3"), build_time + 2 * day);
    h.route("temui_test2", "sig").response = .not_found;
    h.reset();
    try expectCode(&h, 1, try commands.update(&h.ctx, &.{}, .{ .check = true }));
}

test "update: a downgrade is refused, then allowed" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.serve(signed_platform);
    try installed(&h);
    const old = try h.variant("old");
    try h.setUpstream(test_core, old, build_time - 7 * day);

    for ([_]bool{ false, true }) |check| {
        h.reset();
        try expectCode(&h, 1, try commands.update(&h.ctx, &.{test_core}, .{ .check = check }));
        try testing.expectEqualStrings("temui: temui_test: buildbot offers 2026-11-20, older than pinned 2026-11-27; refusing (use --allow-downgrade)\n", h.err.written());
    }
    try testing.expectEqual(hashOf(h.lib_bytes.?), try libHash(&h));

    h.reset();
    try expectCode(&h, 0, try commands.update(&h.ctx, &.{test_core}, .{ .allow_downgrade = true }));
    try expectContains(h.out.written(), "updated temui_test: 2026-11-27 ");
    try testing.expectEqual(hashOf(old), try libHash(&h));
}

test "update repairs modified, missing and broken records" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.serve(signed_platform);
    try installed(&h);
    var lbuf: catalog.LibNameBuf = undefined;
    const lib = libFile(&h, &lbuf);
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "modified", " (replaces a modified library)\n" },
        .{ "missing", " (replaces a missing library)\n" },
        .{ "broken record", "updated temui_test: broken record \u{2192} 2026-11-27 " },
    };
    for (cases) |c| {
        if (std.mem.eql(u8, c[0], "modified")) {
            try h.tmp.dir.writeFile(testing.io, .{ .sub_path = lib, .data = "tampered" });
        } else if (std.mem.eql(u8, c[0], "missing")) {
            try h.tmp.dir.deleteFile(testing.io, lib);
        } else {
            try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "temui_test.json", .data = "{" });
        }
        // --check says so without changing anything.
        h.reset();
        try expectCode(&h, 10, try commands.update(&h.ctx, &.{test_core}, .{ .check = true }));
        const want = try std.fmt.allocPrint(testing.allocator, "temui_test: {s}; temui core update temui_test would reinstall it\n", .{c[0]});
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, h.out.written());

        h.reset();
        try expectCode(&h, 0, try commands.update(&h.ctx, &.{test_core}, .{}));
        try expectContains(h.out.written(), c[1]);
        try testing.expectEqual(store_mod.Status.ok, try h.ctx.store().?.status(testing.allocator, test_core));
    }
}

test "update: a name that isn't installed, nothing installed, windows-aarch64" {
    var h: Harness = undefined;
    h.init(true);
    defer h.deinit();
    try h.serve(signed_platform);
    try expectCode(&h, 0, try commands.update(&h.ctx, &.{}, .{}));
    try testing.expectEqualStrings("No cores installed. To install one: temui core install snes\n", h.out.written());
    h.reset();
    try expectCode(&h, 1, try commands.update(&h.ctx, &.{"nes"}, .{}));
    try testing.expectEqualStrings("temui: fceumm is not installed; run: temui core install fceumm\n", h.err.written());
    try testing.expectEqual(0, h.totalHits());

    h.ctx.source.platform = .windows_aarch64;
    h.reset();
    try expectCode(&h, 1, try commands.update(&h.ctx, &.{}, .{}));
    try testing.expectEqualStrings("temui: " ++ commands.windows_aarch64_msg ++ "\n", h.err.written());
}
