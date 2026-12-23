//! The client's side of the control protocol (D5, D6), for `temui ls`,
//! `temui ctl` and whatever else in temui drives other instances: a
//! connection to one (`Conn`), what all of them are doing (`list`), and
//! starting one (`spawn`). There is no daemon: the registry says who is
//! there, and each instance answers for itself.
//!
//! Everything here blocks, for at most the timeouts given.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sock = @import("sock.zig");
const proto = @import("proto.zig");
const registry = @import("registry.zig");
const detach = @import("detach.zig");
const LineBuf = @import("LineBuf.zig");

const log = std.log.scoped(.control);

const read_chunk = 64 * 1024;

/// A connection to an instance, past the handshake. After an error from any
/// call only `close` is left: a late reply would answer the next request.
pub const Conn = struct {
    gpa: Allocator,
    socket: sock.Handle,
    lines: LineBuf = .init(proto.max_output),
    last_id: i64 = 0,

    pub const Error = Allocator.Error || error{
        /// Nothing came, or could be sent, for the timeout.
        Timeout,
        /// The instance closed the connection, or ended.
        Disconnected,
        /// It sent something that isn't the protocol.
        BadMessage,
    };

    pub const OpenError = Error || sock.Error || error{
        /// It speaks another version, as `meta.protocol` may say.
        WrongProtocol,
        /// It has as many clients as it takes.
        Busy,
    };

    /// Connects to the instance `meta` lists. `timeout` is for each time the
    /// connection waits, now and later (`setTimeout`).
    pub fn open(gpa: Allocator, meta: *const registry.Metadata, timeout: Io.Duration) OpenError!Conn {
        if (meta.protocol != proto.version) return error.WrongProtocol;
        var c: Conn = .{ .gpa = gpa, .socket = try sock.connect(meta.socket, timeout) };
        errdefer c.close();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const reply = try c.request(arena.allocator(), .{ .hello = .{ .protocol = proto.version, .client = "temui" } });
        switch (reply.outcome) {
            .ok => return c,
            .failed => |f| {
                switch (f.known() orelse .invalid_request) {
                    .too_many_clients => return error.Busy,
                    .unsupported_protocol => return error.WrongProtocol,
                    else => {},
                }
                log.warn("instance {s} refused the handshake: {s}", .{ meta.id, f.code });
                return error.BadMessage;
            },
        }
    }

    pub fn close(c: *Conn) void {
        sock.close(c.socket);
        c.lines.deinit(c.gpa);
        c.* = undefined;
    }

    /// Null: wait for as long as the instance lives, as for a long `step`.
    pub fn setTimeout(c: *Conn, timeout: ?Io.Duration) sock.Error!void {
        return sock.setTimeout(c.socket, timeout);
    }

    pub const Reply = struct {
        /// As it came, without its newline.
        line: []const u8,
        outcome: proto.Message.Outcome,
    };

    /// Asks, and waits for the answer; events are dropped meanwhile. The
    /// reply lives in `arena`, and until the next call here.
    pub fn request(c: *Conn, arena: Allocator, args: proto.Args) Error!Reply {
        c.last_id += 1;
        const id: proto.Id = .{ .integer = c.last_id };
        var out: Io.Writer.Allocating = .init(c.gpa);
        defer out.deinit();
        proto.writeRequest(&out.writer, .{ .id = id, .args = args }) catch return error.OutOfMemory;
        c.send(out.written()) catch |err| switch (err) {
            // One client too many is told so and disconnected, perhaps
            // before it has said anything: the reason is still there.
            error.Disconnected => {},
            else => |e| return e,
        };
        while (try c.line()) |l| switch (try proto.parseMessage(arena, l)) {
            // Without an id it is about the connection.
            .reply => |r| if (r.id == null or r.id.?.eql(id)) return .{ .line = l, .outcome = r.outcome },
            .event, .unknown_event => {},
        };
        return error.Disconnected;
    }

    /// `request` for one command, with its result typed.
    pub fn call(c: *Conn, comptime cmd: proto.Command, arena: Allocator, args: @FieldType(proto.Args, @tagName(cmd))) Error!Called(cmd) {
        const r = try c.request(arena, @unionInit(proto.Args, @tagName(cmd), args));
        return switch (r.outcome) {
            .ok => |v| .{ .ok = try proto.parseResult(cmd, arena, v) },
            .failed => |f| .{ .failed = f },
        };
    }

    /// Sends whole lines as they are.
    pub fn send(c: *Conn, bytes: []const u8) error{ Timeout, Disconnected }!void {
        var left = bytes;
        while (left.len > 0) switch (sock.write(c.socket, left)) {
            .n => |n| left = left[n..],
            .would_block => return error.Timeout,
            .closed => return error.Disconnected,
        };
    }

    /// The next line, a reply or an event, valid until the next call here;
    /// null once the instance has closed the connection.
    pub fn line(c: *Conn) Error!?[]const u8 {
        while (true) {
            if (c.lines.next() catch return error.BadMessage) |l| return l;
            switch (sock.read(c.socket, try c.lines.space(c.gpa, read_chunk))) {
                .n => |n| c.lines.filled(n),
                .would_block => return error.Timeout,
                .closed => return null,
            }
        }
    }
};

pub fn Called(comptime cmd: proto.Command) type {
    return union(enum) {
        ok: @FieldType(proto.Result, @tagName(cmd)),
        failed: proto.Refusal,
    };
}

// ---- Every instance --------------------------------------------------------

/// A live instance.
pub const Listed = struct {
    meta: *const registry.Metadata,
    state: State,

    pub const State = union(enum) {
        info: proto.Info,
        /// It didn't answer (in time).
        unresponsive,
        /// It has as many clients as it takes, so it can't be asked.
        busy,
        /// It speaks another version (`meta.protocol`).
        other_protocol,
    };
};

pub const Listing = struct {
    entries: registry.List,
    /// One per entry, as each is asked on a thread of its own.
    arenas: []std.heap.ArenaAllocator,
    /// Oldest first.
    items: []const Listed,

    pub fn deinit(l: *Listing) void {
        for (l.arenas) |a| a.deinit();
        l.entries.deinit();
        l.* = undefined;
    }
};

/// Instances asked at the same time.
const max_threads = 16;

/// Sweeps dead entries from the runtime directory `dir`, then asks every
/// live instance how it is, all at once, so a slow one doesn't hold up the
/// rest. `timeout` is for each step of asking one: connecting, the
/// handshake, the answer. `except` is left out: the caller's own instance,
/// which can't answer while the caller waits. `gpa` must be thread-safe.
pub fn list(gpa: Allocator, io: Io, dir: Io.Dir, timeout: Io.Duration, except: ?registry.Id) !Listing {
    var entries = try registry.list(gpa, io, dir);
    errdefer entries.deinit();
    if (except) |own| {
        var others: std.ArrayList(registry.Entry) = .empty;
        for (entries.entries) |e| if (!std.mem.eql(u8, &e.id, &own)) try others.append(entries.arena.allocator(), e);
        entries.entries = others.items;
    }
    const n = entries.entries.len;
    const arenas = try entries.arena.allocator().alloc(std.heap.ArenaAllocator, n);
    const answers = try entries.arena.allocator().alloc(Answer, n);
    const items = try entries.arena.allocator().alloc(Listed, n);
    for (arenas) |*a| a.* = .init(gpa);
    errdefer for (arenas) |a| a.deinit();

    var asking: Asking = .{ .gpa = gpa, .entries = entries.entries, .arenas = arenas, .answers = answers, .timeout = timeout };
    {
        var threads: [max_threads - 1]std.Thread = undefined;
        var started: usize = 0;
        defer for (threads[0..started]) |t| t.join();
        while (started < threads.len and started + 1 < n) : (started += 1) {
            // With fewer it only takes longer.
            threads[started] = std.Thread.spawn(.{}, Asking.run, .{&asking}) catch break;
        }
        asking.run();
    }

    // Those that hung up may have ended since they were listed.
    var now: ?registry.List = null;
    defer if (now) |*l| l.deinit();
    var kept: usize = 0;
    for (entries.entries, answers) |*e, answer| {
        const state: Listed.State = switch (try answer) {
            .state => |s| s,
            .hung_up => state: {
                if (now == null) now = try registry.list(gpa, io, dir);
                for (now.?.entries) |still| {
                    if (std.mem.eql(u8, &still.id, &e.id)) break :state .unresponsive;
                } else continue;
            },
        };
        items[kept] = .{ .meta = &e.meta, .state = state };
        kept += 1;
    }
    return .{ .entries = entries, .arenas = arenas, .items = items[0..kept] };
}

const Answer = Allocator.Error!union(enum) {
    state: Listed.State,
    /// The connection was refused or lost.
    hung_up,
};

const Asking = struct {
    gpa: Allocator,
    entries: []const registry.Entry,
    arenas: []std.heap.ArenaAllocator,
    answers: []Answer,
    timeout: Io.Duration,
    next: std.atomic.Value(usize) = .init(0),

    fn run(a: *Asking) void {
        while (true) {
            const i = a.next.fetchAdd(1, .monotonic);
            if (i >= a.entries.len) return;
            a.answers[i] = a.ask(&a.entries[i].meta, a.arenas[i].allocator());
        }
    }

    fn ask(a: *const Asking, meta: *const registry.Metadata, arena: Allocator) Answer {
        const got = info(a.gpa, meta, arena, a.timeout) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Busy => return .{ .state = .busy },
            error.WrongProtocol => return .{ .state = .other_protocol },
            error.Disconnected, error.ConnectionRefused, error.FileNotFound => return .hung_up,
            else => {
                log.warn("instance {s} doesn't answer: {t}", .{ meta.id, err });
                return .{ .state = .unresponsive };
            },
        };
        return .{ .state = .{ .info = got } };
    }

    fn info(gpa: Allocator, meta: *const registry.Metadata, arena: Allocator, timeout: Io.Duration) Conn.OpenError!proto.Info {
        var c: Conn = try .open(gpa, meta, timeout);
        defer c.close();
        return switch (try c.call(.info, arena, .{})) {
            .ok => |i| i,
            .failed => error.BadMessage,
        };
    }
};

// ---- A new one -------------------------------------------------------------

/// Starts a headless run in the background with `args`, `run`'s options, and
/// waits until it listens. Its warnings, and why it failed, go to `stderr`.
pub fn spawn(gpa: Allocator, io: Io, args: []const []const u8, o: detach.Options, stderr: *Io.Writer) !detach.Started {
    const all = try std.mem.concat(gpa, []const u8, &.{ &.{ "run", "--headless", "--detach" }, args });
    defer gpa.free(all);
    return detach.start(gpa, io, all, o, stderr);
}

// ---- Tests -----------------------------------------------------------------

const testing = std.testing;
const Instances = @import("../testing/Instances.zig");
const Remote = @import("../testing/ControlClient.zig");
const Server = @import("Server.zig");
const logs = @import("../testing/logs.zig");
const wait = @import("../testing/wait.zig");
const rom = @import("test_options").testcore_rom;
const temui_log = @import("../log.zig");

/// A detached run of the test core, by `spawn`.
fn start(in: *const Instances, args: []const []const u8) !registry.Id {
    var err: Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const r = try in.detached(args, &err.writer);
    if (r == .failed) std.debug.print("{s}\n", .{err.written()});
    return r.id;
}

fn listAll(in: *const Instances, timeout: Io.Duration) !Listing {
    var dir = try Io.Dir.cwd().openDir(testing.io, in.path, .{ .iterate = true });
    defer dir.close(testing.io);
    return list(testing.allocator, testing.io, dir, timeout, null);
}

fn find(l: *const Listing, id: registry.Id) !*const Listed {
    for (l.items) |*i| if (std.mem.eql(u8, i.meta.id, &id)) return i;
    return error.NotListed;
}

/// An entry of this process's that never answers.
const Fake = struct {
    dir: Io.Dir,
    claim: registry.Claim,
    path: []u8,
    ready: sock.Ready,
    listener: ?sock.Handle,

    fn init(f: *Fake, in: *const Instances, o: struct { protocol: u32 = proto.version, listens: bool = true }) !void {
        f.dir = try Io.Dir.cwd().openDir(testing.io, in.path, .{ .iterate = true });
        errdefer f.dir.close(testing.io);
        f.claim = try registry.claim(testing.allocator, testing.io, f.dir, null);
        errdefer f.claim.release();
        f.path = try Io.Dir.path.join(testing.allocator, &.{ in.path, &f.claim.fileName(.sock) });
        errdefer testing.allocator.free(f.path);
        f.ready = try .init();
        errdefer f.ready.deinit();
        f.listener = if (o.listens) try sock.listen(f.path, f.ready) else null;
        errdefer if (f.listener) |l| sock.close(l);
        try f.claim.publish(testing.allocator, .{
            .id = &f.claim.id,
            .pid = temui_log.pid(),
            .kind = .run,
            .protocol = o.protocol,
            .temui = "0.0.0",
            .rom = "/a.rom",
            .core = "c",
            .started = 1,
            .socket = f.path,
        });
    }

    fn deinit(f: *Fake) void {
        if (f.listener) |l| sock.close(l);
        f.claim.release();
        f.ready.deinit();
        testing.allocator.free(f.path);
        f.dir.close(testing.io);
    }
};

test "spawn, then drive the run over a connection" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try start(&in, &.{ "--rom", rom, "--paused", "--name", "bot" });
    var entries = try in.list();
    defer entries.deinit();
    try testing.expectEqual(1, entries.entries.len);
    const meta = &entries.entries[0].meta;
    try testing.expectEqualStrings(&id, meta.id);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var c: Conn = try .open(testing.allocator, meta, wait.default_timeout);
    defer c.close();
    try c.setTimeout(null);
    try testing.expectEqual(5, (try c.call(.step, arena, .{ .n = 5 })).ok.frame);
    try testing.expectEqual(proto.ErrorCode.unsupported, (try c.call(.read_ram, arena, .{ .space = "nope", .addr = 0, .len = 1 })).failed.known().?);

    // Frame events on the same connection are passed over.
    try testing.expectEqual(240, (try c.call(.attach, arena, .{ .fps = 240 })).ok.fps);
    for (6..30) |frame| try testing.expectEqual(frame, (try c.call(.step, arena, .{ .n = 1 })).ok.frame);
    const i = (try c.call(.info, arena, .{})).ok;
    try testing.expectEqual(29, i.frame);
    try testing.expect(i.you_attached and i.paused);
    try testing.expectEqualStrings("bot", i.name.?);

    // The raw reply.
    const r = try c.request(arena, .{ .pause = .{} });
    try testing.expect(r.outcome == .ok);
    try testing.expectStringEndsWith(r.line, "\"ok\":true,\"result\":{\"frame\":29}}");

    try testing.expectEqual(29, (try c.call(.kill, arena, .{})).ok.frame);
    while (try c.line()) |_| {}
    try testing.expectError(error.Disconnected, c.request(arena, .{ .info = .{} }));
    try in.expectNone();
}

test "spawn passes on why the run failed" {
    var in: Instances = try .init();
    defer in.deinit();
    var err: Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    try testing.expectEqual(detach.Started{ .failed = 1 }, try in.detached(&.{ "--rom", "gone.rom" }, &err.writer));
    try testing.expectStringStartsWith(err.written(), "temui: ");
    try testing.expect(std.mem.find(u8, err.written(), "gone.rom") != null);
}

test "list: instances that don't answer" {
    const lv = logs.quiet(); // they are logged
    defer logs.restore(lv);
    var in: Instances = try .init();
    defer in.deinit();
    try in.expectNone(); // makes the directory
    var silent: Fake = undefined;
    try silent.init(&in, .{});
    defer silent.deinit();
    // Its lock is held, but nobody listens.
    var deaf: Fake = undefined;
    try deaf.init(&in, .{ .listens = false });
    defer deaf.deinit();
    var l = try listAll(&in, .fromMilliseconds(20));
    defer l.deinit();
    try testing.expectEqual(2, l.items.len);
    for (l.items) |i| try testing.expectEqual(Listed.State.unresponsive, i.state);
}

test "list: running, paused, busy and foreign instances" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const running = try start(&in, &.{ "--rom", rom, "--speed", "1" });
    const paused = try start(&in, &.{ "--rom", rom, "--paused", "--frames", "600" });
    const busy = try start(&in, &.{ "--rom", rom, "--paused" });
    var foreign: Fake = undefined;
    try foreign.init(&in, .{ .protocol = proto.version + 1 });
    defer foreign.deinit();

    // Takes every place `busy` has.
    var clients: [Server.max_clients]Remote = undefined;
    var n: usize = 0;
    defer for (clients[0..n]) |*c| c.close();
    {
        var entries = try in.list();
        defer entries.deinit();
        for (entries.entries) |*e| if (std.mem.eql(u8, &e.id, &busy)) {
            while (n < clients.len) : (n += 1) clients[n] = try .remote(e.meta.socket);
            try testing.expectError(error.Busy, Conn.open(testing.allocator, &e.meta, wait.default_timeout));
        };
    }
    try testing.expectEqual(clients.len, n);
    try testing.expectError(error.WrongProtocol, Conn.open(testing.allocator, &.{
        .id = "",
        .pid = 0,
        .kind = .run,
        .protocol = proto.version + 1,
        .temui = "",
        .rom = "",
        .core = "",
        .started = 0,
        .socket = "",
    }, wait.default_timeout));

    {
        var l = try listAll(&in, wait.default_timeout);
        defer l.deinit();
        try testing.expectEqual(4, l.items.len);
        try testing.expect(!(try find(&l, running)).state.info.paused);
        const p = (try find(&l, paused)).state.info;
        try testing.expect(p.paused);
        try testing.expectEqual(0, p.frame);
        try testing.expectEqual(600, p.frame_limit.?);
        try testing.expectEqual(Listed.State.busy, (try find(&l, busy)).state);
        try testing.expectEqual(Listed.State.other_protocol, (try find(&l, foreign.claim.id)).state);
    }

    // A place given up makes it answer again, for `killAll` too.
    n -= 1;
    clients[n].close();
    const d: wait.Deadline = .start(testing.io, "a place to be free");
    while (true) {
        var l = try listAll(&in, wait.default_timeout);
        defer l.deinit();
        if ((try find(&l, busy)).state == .info) break;
        try d.tick();
    }
}

test "list: more instances than threads, and none" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try start(&in, &.{ "--rom", rom, "--paused" });
    var fakes: [max_threads + 4]Fake = undefined;
    var n: usize = 0;
    defer for (fakes[0..n]) |*f| f.deinit();
    while (n < fakes.len) : (n += 1) try fakes[n].init(&in, .{ .protocol = proto.version + 1 });
    {
        var l = try listAll(&in, wait.default_timeout);
        defer l.deinit();
        try testing.expectEqual(fakes.len + 1, l.items.len);
        try testing.expect((try find(&l, id)).state == .info);
        for (fakes) |f| try testing.expectEqual(Listed.State.other_protocol, (try find(&l, f.claim.id)).state);
    }
    // First the fakes, which `killAll` would wait for in vain.
    while (n > 0) : (n -= 1) fakes[n - 1].deinit();
    in.killAll();
    var l = try listAll(&in, wait.default_timeout);
    defer l.deinit();
    try testing.expectEqual(0, l.items.len);
}
