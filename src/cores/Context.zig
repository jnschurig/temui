const std = @import("std");
const Io = std.Io;
const Writer = Io.Writer;
const catalog = @import("catalog.zig");
const sig = @import("sig.zig");
const Fetcher = @import("Fetcher.zig");
const text = @import("text.zig");
const Store = @import("store.zig").Store;

const Context = @This();

gpa: std.mem.Allocator,
io: Io,
cores_dir: ?Io.Dir,
cores_path: []const u8,
source: Source,
fixed_now: ?Io.Timestamp = null,
out: *Writer,
err: *Writer,
stderr_tty: bool,
counters: ?*Fetcher.Counters = null,

pub const Source = struct {
    platform: catalog.Platform,
    base_url: []const u8,
    keys: []const sig.Key,
    fetch: Fetcher.Options,
    limits: Limits = .{},

    pub fn fromProcess(environ_map: *const std.process.Environ.Map, configured: ?[]const u8) error{InvalidBaseUrl}!Source {
        return .{
            .platform = .native(),
            .base_url = try chooseBaseUrl(environ_map.get(base_url_env), configured),
            .keys = &sig.libretro_keys,
            .fetch = .{ .proxy_env = environ_map },
        };
    }
};

pub const Limits = struct {
    zip_bytes: u64 = 256 * 1024 * 1024,
    lib_bytes: u64 = 256 * 1024 * 1024,
    sig_bytes: u64 = 4 * 1024,
};

const default_base_url = "https://buildbot.libretro.com/nightly";
pub const base_url_env = "TEMUI_BUILDBOT_URL";

pub fn now(c: *const Context) Io.Timestamp {
    return c.fixed_now orelse Io.Timestamp.now(c.io, .real);
}

pub fn store(c: *const Context) ?Store {
    const dir = c.cores_dir orelse return null;
    return .{ .io = c.io, .dir = dir, .path = c.cores_path, .platform = c.source.platform };
}

pub const FromProcessError = error{
    InvalidBaseUrl,
} || Io.Dir.OpenError || Io.Dir.CreateDirPathOpenError || Io.Cancelable;

pub fn fromProcess(
    gpa: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    cores_path: []const u8,
    configured: ?[]const u8,
    create: bool,
    out: *Writer,
    err: *Writer,
) FromProcessError!Context {
    const source = try Source.fromProcess(environ_map, configured);
    const stderr_tty = try Io.File.stderr().isTty(io);
    const cwd = Io.Dir.cwd();
    const dir: ?Io.Dir = if (create)
        try cwd.createDirPathOpen(io, cores_path, .{ .open_options = .{ .iterate = true } })
    else
        cwd.openDir(io, cores_path, .{ .iterate = true }) catch |e| switch (e) {
            error.FileNotFound => null,
            else => return e,
        };
    return .{
        .gpa = gpa,
        .io = io,
        .cores_dir = dir,
        .cores_path = cores_path,
        .source = source,
        .out = out,
        .err = err,
        .stderr_tty = stderr_tty,
    };
}

pub fn deinit(c: *Context) void {
    if (c.cores_dir) |d| d.close(c.io);
    c.cores_dir = null;
}

pub fn baseUrl(env_value: ?[]const u8) error{InvalidBaseUrl}![]const u8 {
    const v = env_value orelse return default_base_url;
    if (v.len == 0) return default_base_url;
    const trimmed = std.mem.trimEnd(u8, v, "/");
    Fetcher.checkUrl(trimmed) catch return error.InvalidBaseUrl;
    return trimmed;
}

pub fn chooseBaseUrl(env_value: ?[]const u8, configured: ?[]const u8) error{InvalidBaseUrl}![]const u8 {
    if (env_value) |v| if (v.len > 0) return baseUrl(v);
    return configured orelse default_base_url;
}

pub fn badBaseUrl(env_value: []const u8) BadBaseUrl {
    return .{ .env_value = env_value };
}

pub const BadBaseUrl = struct {
    env_value: []const u8,

    pub fn format(b: BadBaseUrl, w: *Writer) Writer.Error!void {
        try w.print("{s}={f} is not allowed: {s}", .{ base_url_env, text.redacted(b.env_value), Fetcher.url_rule });
    }
};

const testing = std.testing;

test "baseUrl" {
    try testing.expectEqualStrings(default_base_url, try baseUrl(null));
    try testing.expectEqualStrings(default_base_url, try baseUrl(""));
    try testing.expectEqualStrings("https://mirror.example/nightly", try baseUrl("https://mirror.example/nightly/"));
    try testing.expectEqualStrings("http://127.0.0.1:8080", try baseUrl("http://127.0.0.1:8080"));
    try testing.expectError(error.InvalidBaseUrl, baseUrl("http://mirror.example/nightly"));
    try testing.expectError(error.InvalidBaseUrl, baseUrl("http://localhost:8080"));
    try testing.expectError(error.InvalidBaseUrl, baseUrl("ftp://x"));
    try testing.expectError(error.InvalidBaseUrl, baseUrl("not a url"));
}

test "chooseBaseUrl: the environment, then the config, then the default" {
    try testing.expectEqualStrings("https://env.example", try chooseBaseUrl("https://env.example/", "https://cfg.example"));
    try testing.expectEqualStrings("https://cfg.example", try chooseBaseUrl(null, "https://cfg.example"));
    try testing.expectEqualStrings("https://cfg.example", try chooseBaseUrl("", "https://cfg.example"));
    try testing.expectEqualStrings(default_base_url, try chooseBaseUrl(null, null));
    try testing.expectError(error.InvalidBaseUrl, chooseBaseUrl("http://env.example", "https://cfg.example"));
}

test "badBaseUrl redacts credentials" {
    var buf: [256]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try w.print("{f}", .{badBaseUrl("http://u:p@mirror.example/x")});
    try testing.expect(std.mem.find(u8, w.buffered(), "u:p") == null);
    try testing.expect(std.mem.startsWith(u8, w.buffered(), "TEMUI_BUILDBOT_URL=http://mirror.example/x is not allowed: only https://"));
}
