//! The test core served as the buildbot serves a core: zipped and signed
//! with the test key (`sig.testKeyPair`) on a loopback `HttpServer`, at
//! `/{dir}/latest/{core}_libretro.{ext}.zip` and `.sig`. For tests of
//! `temui core` and the browser's installer.
//!
//!     var sc: ServedCore = try .init(gpa, .linux_x86_64);
//!     defer sc.deinit();
//!     try sc.addCore("temui_test", build_time);
//!     try sc.start();
//!     // fetch from sc.url()

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const catalog = @import("../cores/catalog.zig");
const sig = @import("../cores/sig.zig");
const HttpServer = @import("HttpServer.zig");
const zip_writer = @import("zip_writer.zig");

const ServedCore = @This();

const max_routes = 16;

gpa: std.mem.Allocator,
/// Whose buildbot directory and library names are served.
platform: catalog.Platform,
/// The test core's library bytes.
lib: []u8,
routes: [max_routes]HttpServer.Route = undefined,
route_len: usize = 0,
server: HttpServer = undefined,
serving: bool = false,
base_buf: [64]u8 = undefined,
/// Bytes the routes (and tests) point at, freed by `deinit`.
owned: std.ArrayList([]u8) = .empty,

pub fn init(gpa: std.mem.Allocator, platform: catalog.Platform) !ServedCore {
    const io = std.testing.io;
    const path = @import("test_options").test_core_path;
    return .{
        .gpa = gpa,
        .platform = platform,
        .lib = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20)),
    };
}

pub fn deinit(s: *ServedCore) void {
    if (s.serving) s.server.deinit();
    for (s.owned.items) |b| s.gpa.free(b);
    s.owned.deinit(s.gpa);
    s.gpa.free(s.lib);
}

/// Adds the routes serving the test core as `core`, its `.sig` carrying
/// build time `time`. Call before `start`.
pub fn addCore(s: *ServedCore, core: []const u8, time: u64) !void {
    std.debug.assert(!s.serving and s.route_len + 2 <= max_routes);
    var lbuf: catalog.LibNameBuf = undefined;
    const name = s.libName(&lbuf, core);
    const z = try s.zip(name, s.lib);
    const sg = try s.signed(name, s.lib, time);
    var pbuf: PathBuf = undefined;
    s.routes[s.route_len] = .{ .path = try s.own(try s.gpa.dupe(u8, s.routePath(&pbuf, core, "zip"))), .response = .{ .ok = .{ .body = z } } };
    s.routes[s.route_len + 1] = .{ .path = try s.own(try s.gpa.dupe(u8, s.routePath(&pbuf, core, "sig"))), .response = .{ .ok = .{ .body = sg } } };
    s.route_len += 2;
}

/// Starts the server. `s` must not move from here on.
pub fn start(s: *ServedCore) !void {
    try s.server.start(std.testing.io, s.routes[0..s.route_len]);
    s.serving = true;
}

/// The base URL to fetch from (`http://127.0.0.1:<port>`).
pub fn url(s: *ServedCore) []const u8 {
    return s.server.url(&s.base_buf, "");
}

pub fn libName(s: *const ServedCore, buf: *catalog.LibNameBuf, core: []const u8) []const u8 {
    return catalog.libFileName(buf, core, s.platform);
}

pub const PathBuf = [256]u8;

/// `/{dir}/latest/{core}_libretro.{ext}.{suffix}`.
pub fn routePath(s: *const ServedCore, buf: *PathBuf, core: []const u8, suffix: []const u8) []const u8 {
    var lbuf: catalog.LibNameBuf = undefined;
    return std.fmt.bufPrint(buf, "/{s}/latest/{s}.{s}", .{ s.platform.buildbotDir() orelse "none", s.libName(&lbuf, core), suffix }) catch unreachable;
}

/// The route serving `core`'s `suffix` (`"zip"` or `"sig"`), to change its
/// response or count its hits.
pub fn route(s: *ServedCore, core: []const u8, suffix: []const u8) *HttpServer.Route {
    var pbuf: PathBuf = undefined;
    const path = s.routePath(&pbuf, core, suffix);
    for (s.routes[0..s.route_len]) |*r| if (std.mem.eql(u8, r.path, path)) return r;
    unreachable;
}

pub fn hits(s: *ServedCore, core: []const u8, suffix: []const u8) u32 {
    return s.route(core, suffix).hits.load(.acquire);
}

pub fn totalHits(s: *const ServedCore) u32 {
    var n: u32 = 0;
    for (s.routes[0..s.route_len]) |*r| n += r.hits.load(.acquire);
    return n;
}

/// Serves `lib` as `core`'s new upstream build, signed with build time `time`.
pub fn setUpstream(s: *ServedCore, core: []const u8, lib: []const u8, time: u64) !void {
    var lbuf: catalog.LibNameBuf = undefined;
    const name = s.libName(&lbuf, core);
    s.route(core, "zip").response = .{ .ok = .{ .body = try s.zip(name, lib) } };
    s.route(core, "sig").response = .{ .ok = .{ .body = try s.signed(name, lib, time) } };
}

/// A zip holding `data` as `entry`.
pub fn zip(s: *ServedCore, entry: []const u8, data: []const u8) ![]u8 {
    return s.own(try zip_writer.build(s.gpa, &.{.{ .name = entry, .data = data }}));
}

/// A `.sig` naming `name` and signing `data`'s hash with the test key.
pub fn signed(s: *ServedCore, name: []const u8, data: []const u8, time: u64) ![]u8 {
    var hash: [32]u8 = undefined;
    Sha256.hash(data, &hash, .{});
    return s.own(try sig.sign(s.gpa, name, hash, time, sig.testKeyPair()));
}

/// The test core with `tag` appended: a different hash, still loadable.
pub fn variant(s: *ServedCore, tag: []const u8) ![]u8 {
    return s.own(try std.mem.concat(s.gpa, u8, &.{ s.lib, tag }));
}

/// Takes `b` (allocated with `gpa`), to free at `deinit`.
pub fn own(s: *ServedCore, b: []u8) ![]u8 {
    errdefer s.gpa.free(b);
    try s.owned.append(s.gpa, b);
    return b;
}
