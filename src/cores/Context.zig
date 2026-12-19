//! Everything a `temui core` command touches, injected so tests can point
//! it at a tmp cores dir, a loopback server, a test key and another platform.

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
/// The cores directory, opened for iteration, or null when it doesn't exist
/// (`list` and `remove` treat that as nothing installed).
cores_dir: ?Io.Dir,
cores_path: []const u8,
source: Source,
/// A fixed clock for tests; null is the real clock.
fixed_now: ?Io.Timestamp = null,
/// Results.
out: *Writer,
/// Errors, notes and the progress line.
err: *Writer,
/// Whether `err` is a terminal, so a progress line may be drawn on it.
stderr_tty: bool,
/// Download progress for another thread to read (install on launch). When
/// set, no progress line is drawn on `err`.
counters: ?*Fetcher.Counters = null,

/// Where cores come from and how they are checked: the same for
/// `temui core` and the browser's install on launch (`Source.fromProcess`).
pub const Source = struct {
    platform: catalog.Platform,
    /// The buildbot's nightly root, without a trailing `/`.
    base_url: []const u8,
    keys: []const sig.Key,
    fetch: Fetcher.Options,
    /// Size caps, counted as bytes stream; tests lower them.
    limits: Limits = .{},

    /// The real process: the base URL (`chooseBaseUrl`, with `configured`
    /// the config's `cores.buildbot_url`), the native platform, libretro's
    /// keys and the environment's proxies. `InvalidBaseUrl`: `badBaseUrl`
    /// explains.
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

pub const default_base_url = "https://buildbot.libretro.com/nightly";
pub const base_url_env = "TEMUI_BUILDBOT_URL";

pub fn now(c: *const Context) Io.Timestamp {
    return c.fixed_now orelse Io.Timestamp.now(c.io, .real);
}

/// The store over `cores_dir`, or null when there is no cores dir.
pub fn store(c: *const Context) ?Store {
    const dir = c.cores_dir orelse return null;
    return .{ .io = c.io, .dir = dir, .path = c.cores_path, .platform = c.source.platform };
}

pub const FromProcessError = error{
    /// `TEMUI_BUILDBOT_URL` fails `fetch.checkUrl`; `badBaseUrl` explains.
    InvalidBaseUrl,
} || Io.Dir.OpenError || Io.Dir.CreateDirPathOpenError || Io.Cancelable;

/// The real process: `Source.fromProcess`. With `create`, the cores dir is
/// created if missing (install, update); otherwise a missing one is
/// `cores_dir = null`. Call `deinit`.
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
    // Before the dir is opened, so a failure here can't leak it.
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

/// The base URL from `TEMUI_BUILDBOT_URL` (unset or empty means the
/// default), with trailing slashes dropped.
pub fn baseUrl(env_value: ?[]const u8) error{InvalidBaseUrl}![]const u8 {
    const v = env_value orelse return default_base_url;
    if (v.len == 0) return default_base_url;
    const trimmed = std.mem.trimEnd(u8, v, "/");
    Fetcher.checkUrl(trimmed) catch return error.InvalidBaseUrl;
    return trimmed;
}

/// `TEMUI_BUILDBOT_URL` when set and not empty (checked here), else
/// `configured` (the config's `cores.buildbot_url`, checked when the config
/// was read), else the default.
pub fn chooseBaseUrl(env_value: ?[]const u8, configured: ?[]const u8) error{InvalidBaseUrl}![]const u8 {
    if (env_value) |v| if (v.len > 0) return baseUrl(v);
    return configured orelse default_base_url;
}

/// The message for `InvalidBaseUrl`, with `{f}`: `env_value` (the
/// environment's `TEMUI_BUILDBOT_URL`) redacted, no `temui: ` prefix and no
/// newline.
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
    // A bad environment value is an error, never a fallback to the config.
    try testing.expectError(error.InvalidBaseUrl, chooseBaseUrl("http://env.example", "https://cfg.example"));
}

test "badBaseUrl redacts credentials" {
    var buf: [256]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try w.print("{f}", .{badBaseUrl("http://u:p@mirror.example/x")});
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "u:p") == null);
    try testing.expect(std.mem.startsWith(u8, w.buffered(), "TEMUI_BUILDBOT_URL=http://mirror.example/x is not allowed: only https://"));
}
