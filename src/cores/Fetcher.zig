//! HTTPS downloads for core acquisition, over `std.http.Client` with the
//! system certificate store (D1, D4).
//!
//! temui follows redirects itself (std's automatic handling accepts a switch
//! from HTTPS to HTTP): at most 3 hops, each keeping the original scheme and
//! passing `checkUrl`. The request runs as a concurrent task while the caller
//! polls its progress, so a connect timeout or a stalled body cancels it
//! without cutting off a slow but steady download. Bodies go through `Capped`,
//! so a size cap counts bytes actually received.

const std = @import("std");
const Io = std.Io;
const http = std.http;
const Writer = Io.Writer;
const Capped = @import("Capped.zig");
const text = @import("text.zig");

const log = std.log.scoped(.cores);

pub const max_redirects = 3;
/// Longer URLs (ours or a redirect's) are refused.
const max_url_len = 2048;
/// How often the caller checks timeouts and redraws progress (≤ 10 a second).
const tick: Io.Duration = .fromMilliseconds(100);

pub const Options = struct {
    /// The environment to read `https_proxy`, `HTTPS_PROXY` and `all_proxy`
    /// (and the `http_` forms) from. Null means no proxy, which tests rely on
    /// so a runner's proxy can't capture loopback traffic.
    proxy_env: ?*const std.process.Environ.Map = null,
    connect_timeout: Io.Duration = .fromSeconds(15),
    stall_timeout: Io.Duration = .fromSeconds(30),
    /// Set from another thread to give up: checked every tick, after which
    /// the request is cancelled and `get` returns `Canceled`. A connect
    /// stuck in the kernel ends at the latest with `connect_timeout`.
    cancel: ?*const std.atomic.Value(bool) = null,
};

/// The one-line reason a request failed: names the URL (credentials removed)
/// and what went wrong, with any server text sanitized.
pub const Diagnostic = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,

    pub fn message(d: *const Diagnostic) []const u8 {
        return d.buf[0..d.len];
    }

    pub fn set(d: *Diagnostic, comptime fmt: []const u8, args: anytype) void {
        var w: Writer = .fixed(&d.buf);
        w.print(fmt, args) catch {};
        d.len = w.end;
    }
};

/// How a download shows its progress.
pub const Progress = union(enum) {
    /// A line on a terminal (the caller only passes one when stderr is a
    /// TTY): `downloading <label>  N KiB / M KiB`, cleared when done.
    line: Line,
    /// Counters another thread reads (the TUI's install box).
    counters: *Counters,

    pub const Line = struct {
        out: *Writer,
        label: []const u8,
    };
};

/// Bytes of the current download, updated every tick once connected.
/// `total` is 0 while unknown. Each `get` starts them from 0.
pub const Counters = struct {
    received: std.atomic.Value(u64) = .init(0),
    total: std.atomic.Value(u64) = .init(0),
};

pub const Result = struct {
    /// A 2xx status, or `.not_found` (whose body is discarded).
    status: http.Status,
    /// `Last-Modified` in seconds since the epoch, if present and parseable.
    last_modified: ?u64 = null,
};

pub const GetError = error{
    InvalidUrl,
    UrlRefused,
    RedirectRefused,
    TooManyRedirects,
    HttpStatus,
    TooLarge,
    ConnectTimeout,
    StallTimeout,
    /// The system certificate store failed to load. Never retried without it.
    CertificateBundleLoadFailure,
    /// Any other network, TLS or protocol failure; the diagnostic names it.
    RequestFailed,
    /// The sink failed (e.g. a disk write).
    SinkFailed,
    ConcurrencyUnavailable,
    OutOfMemory,
    Canceled,
};

pub const url_rule = "only https:// URLs are allowed, or http:// to 127.0.0.1 or [::1]";

/// HTTPS, or `http://` to the literal loopback addresses (for tests).
/// `localhost` is refused: a hosts-file entry could point it elsewhere.
pub fn checkUrl(url: []const u8) error{ InvalidUrl, UrlRefused }!void {
    if (url.len > max_url_len) return error.InvalidUrl;
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    const host_c = uri.host orelse return error.InvalidUrl;
    var host_buf: [256]u8 = undefined;
    const host = host_c.toRaw(&host_buf) catch return error.InvalidUrl;
    if (host.len == 0) return error.InvalidUrl;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http") and
        (std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "[::1]"))) return;
    return error.UrlRefused;
}

/// A redirect target is allowed if it passes `checkUrl` and keeps the
/// original scheme, so HTTPS stays HTTPS and a loopback start stays on
/// loopback.
fn checkHop(original: []const u8, next: []const u8) bool {
    checkUrl(next) catch return false;
    const a = std.Uri.parse(original) catch return false;
    const b = std.Uri.parse(next) catch return false;
    return std.ascii.eqlIgnoreCase(a.scheme, b.scheme);
}

/// What the request task shares with the polling caller.
const Live = struct {
    /// False while connecting (including TLS), true once a request is open.
    connected: std.atomic.Value(bool) = .init(false),
    /// Bumped on every sign of life: a connection, a head, body bytes.
    activity: std.atomic.Value(u64) = .init(0),
    received: std.atomic.Value(u64) = .init(0),
    /// `Content-Length` of the final response, 0 if unknown.
    total: std.atomic.Value(u64) = .init(0),

    fn bump(l: *Live) void {
        _ = l.activity.fetchAdd(1, .release);
    }
};

gpa: std.mem.Allocator,
io: Io,
client: http.Client,
arena: std.heap.ArenaAllocator,
opts: Options,

const Fetcher = @This();

/// `f` must not move after `init`.
pub fn init(f: *Fetcher, gpa: std.mem.Allocator, io: Io, opts: Options) !void {
    f.* = .{
        .gpa = gpa,
        .io = io,
        .client = .{ .allocator = gpa, .io = io },
        .arena = .init(gpa),
        .opts = opts,
    };
    errdefer f.arena.deinit();
    if (opts.proxy_env) |env| try f.client.initDefaultProxies(f.arena.allocator(), env);
}

pub fn deinit(f: *Fetcher) void {
    f.client.deinit();
    f.arena.deinit();
}

/// GETs `url` into `sink`, failing past `max_bytes`. A 404 is a result, not
/// an error; any other non-2xx status is `HttpStatus`. On error `diag` holds
/// the reason. `sink` is written from another task, so the caller must not
/// touch it until this returns.
pub fn get(
    f: *Fetcher,
    url: []const u8,
    sink: *Writer,
    max_bytes: u64,
    progress: ?Progress,
    diag: *Diagnostic,
) GetError!Result {
    checkUrl(url) catch |err| {
        diag.set("{f}: {s}", .{ text.redacted(url), url_rule });
        return err;
    };

    const U = union(enum) {
        done: GetError!Result,
        tick: Io.Cancelable!void,
    };
    var live: Live = .{};
    var buf: [2]U = undefined;
    var sel: Io.Select(U) = .init(f.io, &buf);
    defer sel.cancelDiscard();
    sel.concurrent(.done, run, .{ f, url, sink, max_bytes, &live, diag }) catch {
        diag.set("{f}: cannot start the download task", .{text.redacted(url)});
        return error.ConcurrencyUnavailable;
    };
    sel.async(.tick, sleepTick, .{f.io});

    var shown = false;
    defer if (shown) clearProgress(progress.?.line.out);
    if (progress) |p| switch (p) {
        .counters => |c| {
            c.received.store(0, .release);
            c.total.store(0, .release);
        },
        .line => {},
    };
    var seen = live.activity.load(.acquire);
    var since = Io.Timestamp.now(f.io, .awake);
    while (true) {
        switch (try sel.await()) {
            .done => |r| return r,
            .tick => {
                if (f.opts.cancel) |c| if (c.load(.acquire)) {
                    // Wait for the task to finish before returning.
                    sel.cancelDiscard();
                    log.info("{f}: canceled", .{text.redacted(url)});
                    return error.Canceled;
                };
                const now = Io.Timestamp.now(f.io, .awake);
                const activity = live.activity.load(.acquire);
                if (activity != seen) {
                    seen = activity;
                    since = now;
                }
                const connected = live.connected.load(.acquire);
                const limit = if (connected) f.opts.stall_timeout else f.opts.connect_timeout;
                if (since.durationTo(now).nanoseconds > limit.nanoseconds) {
                    // Wait for the task to finish before writing `diag`.
                    sel.cancelDiscard();
                    const ms = limit.toMilliseconds();
                    if (connected) {
                        diag.set("{f}: no data for {d} ms (stall timeout)", .{ text.redacted(url), ms });
                        log.warn("{s}", .{diag.message()});
                        return error.StallTimeout;
                    }
                    diag.set("{f}: no connection after {d} ms (connect timeout)", .{ text.redacted(url), ms });
                    log.warn("{s}", .{diag.message()});
                    return error.ConnectTimeout;
                }
                if (progress) |p| if (connected) switch (p) {
                    .line => |l| {
                        drawProgress(l, live.received.load(.acquire), live.total.load(.acquire));
                        shown = true;
                    },
                    .counters => |c| {
                        c.received.store(live.received.load(.acquire), .release);
                        c.total.store(live.total.load(.acquire), .release);
                    },
                };
                sel.async(.tick, sleepTick, .{f.io});
            },
        }
    }
}

fn sleepTick(io: Io) Io.Cancelable!void {
    return io.sleep(tick, .awake);
}

fn drawProgress(p: Progress.Line, received: u64, total: u64) void {
    // Progress is cosmetic: a failed write to stderr is ignored.
    if (total != 0) {
        p.out.print("\r\x1b[2Kdownloading {f}  {d} KiB / {d} KiB", .{ text.sanitized(p.label), received / 1024, total / 1024 }) catch {};
    } else {
        p.out.print("\r\x1b[2Kdownloading {f}  {d} KiB", .{ text.sanitized(p.label), received / 1024 }) catch {};
    }
    p.out.flush() catch {};
}

fn clearProgress(out: *Writer) void {
    out.writeAll("\r\x1b[2K") catch {};
    out.flush() catch {};
}

/// The request task: every hop, then the body of the final response.
fn run(f: *Fetcher, url: []const u8, sink: *Writer, max_bytes: u64, live: *Live, diag: *Diagnostic) GetError!Result {
    var hop_bufs: [2][max_url_len]u8 = undefined;
    var current: []const u8 = url;
    var redirects: usize = 0;
    while (true) {
        live.connected.store(false, .release);
        live.bump();
        log.info("GET {f}", .{text.redacted(current)});
        const uri = std.Uri.parse(current) catch {
            diag.set("{f}: not a valid URL", .{text.redacted(current)});
            return error.InvalidUrl;
        };
        var req = f.client.request(.GET, uri, .{ .redirect_behavior = .unhandled }) catch |err| switch (err) {
            error.CertificateBundleLoadFailure => {
                diag.set("{f}: cannot load the system certificate store", .{text.redacted(current)});
                log.warn("{s}", .{diag.message()});
                return error.CertificateBundleLoadFailure;
            },
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return failed(diag, current, err),
        };
        defer req.deinit();
        // A core zip is already compressed; ask for it as is.
        req.accept_encoding = @splat(false);
        req.accept_encoding[@backingInt(http.ContentEncoding.identity)] = true;
        live.connected.store(true, .release);
        live.bump();

        req.sendBodiless() catch return failed(diag, current, connectionError(&req, error.WriteFailed));
        var response = req.receiveHead(&.{}) catch |err| return failed(diag, current, switch (err) {
            error.ReadFailed => connectionError(&req, err),
            else => err,
        });
        live.bump();
        const head = response.head;

        if (head.status.class() == .redirect) {
            const location = head.location orelse {
                diag.set("{f}: HTTP {d} without a Location", .{ text.redacted(current), @backingInt(head.status) });
                return error.RequestFailed;
            };
            if (redirects == max_redirects) {
                diag.set("{f}: more than {d} redirects", .{ text.redacted(url), max_redirects });
                return error.TooManyRedirects;
            }
            const next = resolve(current, location, &hop_bufs[redirects % 2]) orelse {
                diag.set("{f}: cannot follow redirect to {f}", .{ text.redacted(current), text.redacted(location) });
                return error.RedirectRefused;
            };
            if (!checkHop(url, next)) {
                diag.set("refused redirect from {f} to {f}", .{ text.redacted(current), text.redacted(next) });
                log.warn("{s}", .{diag.message()});
                return error.RedirectRefused;
            }
            log.info("redirect {d} to {f}", .{ @backingInt(head.status), text.redacted(next) });
            redirects += 1;
            current = next;
            continue;
        }

        if (head.status == .not_found) {
            log.info("{f}: 404", .{text.redacted(current)});
            return .{ .status = .not_found };
        }
        if (head.status.class() != .success) {
            diag.set("{f}: HTTP {d} {f}", .{ text.redacted(current), @backingInt(head.status), text.sanitized(head.reason) });
            log.warn("{s}", .{diag.message()});
            return error.HttpStatus;
        }

        var last_modified: ?u64 = null;
        var it = head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "last-modified")) last_modified = parseHttpDate(h.value);
        }
        if (head.content_length) |n| live.total.store(n, .release);
        const status = head.status;

        var transfer_buf: [64]u8 = undefined;
        const body = response.reader(&transfer_buf);
        var cap_buf: [16 * 1024]u8 = undefined;
        var capped: Capped = .init(sink, max_bytes, &cap_buf);
        while (true) {
            const n = body.stream(&capped.writer, .limited(64 * 1024)) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => return failed(diag, current, response.bodyErr() orelse connectionError(&req, err)),
                error.WriteFailed => return sinkFailed(diag, current, &capped, max_bytes),
            };
            _ = live.received.fetchAdd(n, .release);
            live.bump();
        }
        capped.writer.flush() catch return sinkFailed(diag, current, &capped, max_bytes);
        log.info("{f}: {d} bytes", .{ text.redacted(current), capped.count });
        return .{ .status = status, .last_modified = last_modified };
    }
}

/// The error behind a `ReadFailed`/`WriteFailed` on the request's connection.
fn connectionError(req: *http.Client.Request, fallback: anyerror) anyerror {
    const conn = req.connection orelse return fallback;
    return conn.getReadError() orelse fallback;
}

fn failed(diag: *Diagnostic, url: []const u8, err: anyerror) GetError {
    if (err == error.Canceled) return error.Canceled;
    if (err == error.OutOfMemory) return error.OutOfMemory;
    diag.set("{f}: {t}", .{ text.redacted(url), err });
    log.warn("{s}", .{diag.message()});
    return error.RequestFailed;
}

fn sinkFailed(diag: *Diagnostic, url: []const u8, capped: *const Capped, max_bytes: u64) GetError {
    if (capped.exceeded) {
        diag.set("{f}: larger than {d} bytes", .{ text.redacted(url), max_bytes });
        log.warn("{s}", .{diag.message()});
        return error.TooLarge;
    }
    diag.set("{f}: cannot write the download", .{text.redacted(url)});
    log.warn("{s}", .{diag.message()});
    return error.SinkFailed;
}

/// Resolves `location` against `base` into `out`, or null if it can't be.
fn resolve(base: []const u8, location: []const u8, out: *[max_url_len]u8) ?[]const u8 {
    const base_uri = std.Uri.parse(base) catch return null;
    var scratch: [max_url_len * 2]u8 = undefined;
    if (location.len > max_url_len) return null;
    @memcpy(scratch[0..location.len], location);
    var aux: []u8 = &scratch;
    const uri = base_uri.resolveInPlace(location.len, &aux) catch return null;
    var w: Writer = .fixed(out);
    w.print("{f}", .{uri.fmt(.all)}) catch return null;
    return w.buffered();
}

/// An IMF-fixdate (`Sun, 06 Nov 1994 08:49:37 GMT`) in seconds since the
/// epoch, or null for anything else.
pub fn parseHttpDate(s: []const u8) ?u64 {
    var it = std.mem.tokenizeScalar(u8, s, ' ');
    _ = it.next() orelse return null; // day name
    const day = std.fmt.parseInt(u8, it.next() orelse return null, 10) catch return null;
    const mon_s = it.next() orelse return null;
    const year = std.fmt.parseInt(u16, it.next() orelse return null, 10) catch return null;
    const time = it.next() orelse return null;
    const zone = it.next() orelse return null;
    if (it.next() != null or !std.mem.eql(u8, zone, "GMT")) return null;
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const month: u8 = for (months, 1..) |m, i| {
        if (std.mem.eql(u8, m, mon_s)) break @intCast(i);
    } else return null;
    if (time.len != 8 or time[2] != ':' or time[5] != ':') return null;
    const hh = std.fmt.parseInt(u8, time[0..2], 10) catch return null;
    const mm = std.fmt.parseInt(u8, time[3..5], 10) catch return null;
    const ss = std.fmt.parseInt(u8, time[6..8], 10) catch return null;
    if (year < 1970 or day < 1 or day > 31 or hh > 23 or mm > 59 or ss > 60) return null;
    // Days from civil (Howard Hinnant), for dates from 1970.
    const y: i64 = @as(i64, year) - @intFromBool(month <= 2);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = @mod(@as(i64, month) + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    return @intCast(days * 86400 + @as(i64, hh) * 3600 + @as(i64, mm) * 60 + ss);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;
const TestServer = @import("../testing/HttpServer.zig");

fn testFetcher(f: *Fetcher, stall_ms: i64) !void {
    try f.init(testing.allocator, testing.io, .{
        .connect_timeout = .fromSeconds(5),
        .stall_timeout = .fromMilliseconds(stall_ms),
    });
}

const Harness = struct {
    server: TestServer = undefined,
    fetcher: Fetcher = undefined,
    out: Writer.Allocating = undefined,
    diag: Diagnostic = .{},
    url_buf: [256]u8 = undefined,

    fn start(h: *Harness, routes: []TestServer.Route) !void {
        try h.server.start(testing.io, routes);
        errdefer h.server.deinit();
        try testFetcher(&h.fetcher, 5000);
        h.out = .init(testing.allocator);
    }

    fn deinit(h: *Harness) void {
        h.out.deinit();
        h.fetcher.deinit();
        h.server.deinit();
    }

    fn get(h: *Harness, path: []const u8, max: u64) GetError!Result {
        h.out.clearRetainingCapacity();
        return h.fetcher.get(h.server.url(&h.url_buf, path), &h.out.writer, max, null, &h.diag);
    }
};

fn quiet() std.log.Level {
    const prev = testing.log_level;
    testing.log_level = .err;
    return prev;
}

test "checkUrl" {
    try checkUrl("https://buildbot.libretro.com/nightly");
    try checkUrl("HTTPS://example.com/x");
    try checkUrl("http://127.0.0.1:8080/x");
    try checkUrl("http://[::1]:8080/x");
    try testing.expectError(error.UrlRefused, checkUrl("http://localhost:8080/x"));
    try testing.expectError(error.UrlRefused, checkUrl("http://example.com/x"));
    try testing.expectError(error.UrlRefused, checkUrl("http://127.0.0.2/x"));
    try testing.expectError(error.UrlRefused, checkUrl("ftp://example.com/x"));
    try testing.expectError(error.InvalidUrl, checkUrl("buildbot.libretro.com/nightly"));
    try testing.expectError(error.InvalidUrl, checkUrl("https:///x"));
}

test "checkHop keeps the scheme and loopback" {
    try testing.expect(checkHop("https://a.example/x", "https://b.example/y"));
    try testing.expect(!checkHop("https://a.example/x", "http://a.example/x"));
    try testing.expect(checkHop("http://127.0.0.1:1/x", "http://127.0.0.1:2/y"));
    try testing.expect(!checkHop("http://127.0.0.1:1/x", "http://example.com/y"));
    try testing.expect(!checkHop("http://127.0.0.1:1/x", "https://example.com/y"));
}

test "parseHttpDate" {
    try testing.expectEqual(@as(?u64, 784111777), parseHttpDate("Sun, 06 Nov 1994 08:49:37 GMT"));
    try testing.expectEqual(@as(?u64, 951782400), parseHttpDate("Tue, 29 Feb 2000 00:00:00 GMT"));
    try testing.expectEqual(@as(?u64, 0), parseHttpDate("Thu, 01 Jan 1970 00:00:00 GMT"));
    try testing.expectEqual(@as(?u64, null), parseHttpDate("Sunday, 06-Nov-94 08:49:37 GMT"));
    try testing.expectEqual(@as(?u64, null), parseHttpDate("Sun, 06 Nov 1994 08:49:37 PST"));
    try testing.expectEqual(@as(?u64, null), parseHttpDate(""));
}

test "200 with Last-Modified, and 404" {
    var routes = [_]TestServer.Route{
        .{ .path = "/a.zip", .response = .{ .ok = .{ .body = "hello", .last_modified = "Sun, 06 Nov 1994 08:49:37 GMT" } } },
        .{ .path = "/gone", .response = .not_found },
    };
    var h: Harness = .{};
    try h.start(&routes);
    defer h.deinit();

    const r = try h.get("/a.zip", 1024);
    try testing.expectEqual(http.Status.ok, r.status);
    try testing.expectEqual(@as(?u64, 784111777), r.last_modified);
    try testing.expectEqualStrings("hello", h.out.written());
    try testing.expectEqual(1, h.server.hits("/a.zip"));

    const nf = try h.get("/gone", 1024);
    try testing.expectEqual(http.Status.not_found, nf.status);
    try testing.expectEqualStrings("", h.out.written());
    // The connection is reused and still works after a 404.
    _ = try h.get("/a.zip", 1024);
    try testing.expectEqual(2, h.server.hits("/a.zip"));
}

test "a body over the cap" {
    const prev = quiet();
    defer testing.log_level = prev;
    const big: [100 * 1024]u8 = @splat('x');
    var routes = [_]TestServer.Route{.{ .path = "/big", .response = .{ .ok = .{ .body = &big } } }};
    var h: Harness = .{};
    try h.start(&routes);
    defer h.deinit();
    try testing.expectError(error.TooLarge, h.get("/big", 64 * 1024));
    try testing.expect(std.mem.indexOf(u8, h.diag.message(), "larger than 65536 bytes") != null);
    _ = try h.get("/big", big.len);
    try testing.expectEqual(big.len, h.out.written().len);
}

test "redirects: followed on loopback, refused off it, at most 3" {
    const prev = quiet();
    defer testing.log_level = prev;
    var routes = [_]TestServer.Route{
        .{ .path = "/r1", .response = .{ .redirect = "/r2" } },
        .{ .path = "/r2", .response = .{ .redirect = "/r3" } },
        .{ .path = "/r3", .response = .{ .redirect = "/end" } },
        .{ .path = "/end", .response = .{ .ok = .{ .body = "done" } } },
        .{ .path = "/r0", .response = .{ .redirect = "/r1" } },
        .{ .path = "/off", .response = .{ .redirect = "http://example.com/x" } },
        .{ .path = "/tls", .response = .{ .redirect = "https://example.com/x" } },
    };
    var h: Harness = .{};
    try h.start(&routes);
    defer h.deinit();

    _ = try h.get("/r1", 1024);
    try testing.expectEqualStrings("done", h.out.written());
    try testing.expectEqual(1, h.server.hits("/end"));

    try testing.expectError(error.TooManyRedirects, h.get("/r0", 1024));
    try testing.expectEqual(1, h.server.hits("/end"));

    try testing.expectError(error.RedirectRefused, h.get("/off", 1024));
    try testing.expect(std.mem.indexOf(u8, h.diag.message(), "/off to http://example.com/x") != null);
    try testing.expectError(error.RedirectRefused, h.get("/tls", 1024));
}

test "an https→http redirect is refused before it is followed" {
    // No TLS server here, so this checks the rule the hop loop applies.
    try testing.expect(!checkHop("https://buildbot.libretro.com/nightly/x.zip", "http://buildbot.libretro.com/nightly/x.zip"));
    try testing.expect(!checkHop("https://buildbot.libretro.com/x", "http://127.0.0.1/x"));
}

test "a stalled body hits the stall timeout" {
    const prev = quiet();
    defer testing.log_level = prev;
    const body: [4096]u8 = @splat('s');
    var routes = [_]TestServer.Route{.{ .path = "/stall", .response = .{ .stall = .{ .body = &body, .after = 1000 } } }};
    var server: TestServer = undefined;
    try server.start(testing.io, &routes);
    defer server.deinit();
    var f: Fetcher = undefined;
    try testFetcher(&f, 200);
    defer f.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag: Diagnostic = .{};
    var buf: [256]u8 = undefined;
    const start = Io.Timestamp.now(testing.io, .awake);
    try testing.expectError(error.StallTimeout, f.get(server.url(&buf, "/stall"), &out.writer, 1 << 20, null, &diag));
    const elapsed = start.durationTo(Io.Timestamp.now(testing.io, .awake)).toMilliseconds();
    try testing.expect(elapsed >= 200 and elapsed < 3000);
    try testing.expect(std.mem.indexOf(u8, diag.message(), "stall timeout") != null);
}

test "a status reason with ESC is sanitized; credentials are redacted" {
    const prev = quiet();
    defer testing.log_level = prev;
    var routes = [_]TestServer.Route{
        .{ .path = "/500", .response = .{ .status = .{ .code = 500, .reason = "Bad\x1b]52;c;AAAA\x07 Thing" } } },
    };
    var h: Harness = .{};
    try h.start(&routes);
    defer h.deinit();
    try testing.expectError(error.HttpStatus, h.get("/500", 1024));
    const msg = h.diag.message();
    try testing.expect(std.mem.indexOfScalar(u8, msg, 0x1b) == null);
    try testing.expect(std.mem.indexOfScalar(u8, msg, 0x07) == null);
    try testing.expect(std.mem.endsWith(u8, msg, "HTTP 500 Bad?]52;c;AAAA? Thing"));

    var url_buf: [256]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://user:secret@127.0.0.1:{d}/500", .{h.server.port});
    try testing.expectError(error.HttpStatus, h.fetcher.get(url, &h.out.writer, 1024, null, &h.diag));
    try testing.expect(std.mem.indexOf(u8, h.diag.message(), "secret") == null);
    try testing.expect(std.mem.startsWith(u8, h.diag.message(), "http://127.0.0.1:"));
}

test "a refused URL is reported without contacting anything" {
    var f: Fetcher = undefined;
    try testFetcher(&f, 1000);
    defer f.deinit();
    var diag: Diagnostic = .{};
    var sink: Writer.Discarding = .init(&.{});
    try testing.expectError(error.UrlRefused, f.get("http://localhost:1/x", &sink.writer, 1, null, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), url_rule) != null);
}

test "progress draws on the given writer and is cleared" {
    const body: [8192]u8 = @splat('p');
    var routes = [_]TestServer.Route{.{ .path = "/p", .response = .{ .stall = .{ .body = &body, .after = 2048 } } }};
    var server: TestServer = undefined;
    try server.start(testing.io, &routes);
    defer server.deinit();
    var f: Fetcher = undefined;
    try testFetcher(&f, 350);
    defer f.deinit();
    const prev = quiet();
    defer testing.log_level = prev;
    var term: Writer.Allocating = .init(testing.allocator);
    defer term.deinit();
    var sink: Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    var diag: Diagnostic = .{};
    var buf: [256]u8 = undefined;
    try testing.expectError(error.StallTimeout, f.get(server.url(&buf, "/p"), &sink.writer, 1 << 20, .{ .line = .{ .out = &term.writer, .label = "x.zip" } }, &diag));
    const shown = term.written();
    try testing.expect(std.mem.indexOf(u8, shown, "downloading x.zip  2 KiB / 8 KiB") != null);
    try testing.expect(std.mem.endsWith(u8, shown, "\r\x1b[2K"));
}

test "counters advance, and cancel stops a stalled download" {
    const body: [8192]u8 = @splat('c');
    var routes = [_]TestServer.Route{.{ .path = "/c", .response = .{ .stall = .{ .body = &body, .after = 3072 } } }};
    var server: TestServer = undefined;
    try server.start(testing.io, &routes);
    defer server.deinit();
    var cancel: std.atomic.Value(bool) = .init(false);
    var f: Fetcher = undefined;
    try f.init(testing.allocator, testing.io, .{ .stall_timeout = .fromSeconds(30), .cancel = &cancel });
    defer f.deinit();
    var counters: Counters = .{};
    var sink: Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    var diag: Diagnostic = .{};
    var buf: [256]u8 = undefined;

    const Canceler = struct {
        fn run(c: *Counters, flag: *std.atomic.Value(bool)) void {
            // Cancel once the counters show the first 3 KiB.
            while (c.received.load(.acquire) < 3072) std.Thread.yield() catch {};
            flag.store(true, .release);
        }
    };
    const t = try std.Thread.spawn(.{}, Canceler.run, .{ &counters, &cancel });
    const start = Io.Timestamp.now(testing.io, .awake);
    const got = f.get(server.url(&buf, "/c"), &sink.writer, 1 << 20, .{ .counters = &counters }, &diag);
    t.join();
    try testing.expectError(error.Canceled, got);
    try testing.expect(start.durationTo(Io.Timestamp.now(testing.io, .awake)).toMilliseconds() < 5000);
    try testing.expectEqual(@as(u64, 3072), counters.received.load(.acquire));
    try testing.expectEqual(@as(u64, body.len), counters.total.load(.acquire));
}
