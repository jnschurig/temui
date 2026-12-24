//! An instance's end of the control socket (D6): the listener and its
//! clients. It moves lines and keeps the order of replies; what a command
//! does is its host's `Handler`.
//!
//! Everything runs on the loop's thread, between frames, and never blocks:
//! `play/Events.zig` waits on the sockets with everything else the loop
//! waits for, and reports `Wake.control` when there is something to
//! `service`. A loop that never waits asks `dueForPoll` instead.
//!
//! A client that doesn't read costs memory, not time: its output is kept up
//! to `proto.max_output`, and past that it is disconnected.
//!
//! A client may shut down its sending side and still read: it is
//! disconnected once its requests are answered.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sock = @import("sock.zig");
const proto = @import("proto.zig");
const LineBuf = @import("LineBuf.zig");
const term_text = @import("../term/text.zig");

const is_windows = builtin.os.tag == .windows;
const c = std.c;
const log = std.log.scoped(.control);

const Server = @This();

/// One more is refused with `too_many_clients`.
pub const max_clients = 16;
/// Refused connections kept at a time until they can be closed (`Refused`).
const max_refused = 16;
/// The most `pollFds` fills in.
pub const max_poll_fds = max_clients + max_refused + 1;

/// What one client gets of one `service`, so none holds up the game for
/// long. What is left over is served right after the next frame.
const pass_requests = 64;
const pass_bytes = 1024 * 1024;
const read_chunk = 64 * 1024;
/// Output memory kept once everything is sent, and arena memory kept
/// between requests.
const keep_capacity = 256 * 1024;
/// How long a listener that failed is left alone. Its connection stays
/// queued, so asking again at once would spin.
const accept_retry_ns = std.time.ns_per_s;
/// How long a refused connection has to say something.
const refused_ns = std.time.ns_per_s;
/// How often `dueForPoll` says yes.
const poll_interval_ns = std.time.ns_per_ms;

/// A connection. It stays unique after the client is gone, when everything
/// done to it does nothing.
pub const Ref = struct { slot: u8, number: u32 };

pub const Answer = union(enum) {
    ok: proto.Result,
    failed: proto.Failure,
    /// `finish` will answer. The client's next requests wait until then.
    later,
};

/// Runs the commands. It may call the server back, except `service` (and
/// `finish` for the request it is handling).
pub const Handler = struct {
    ctx: *anyopaque,
    /// `args` lives in `arena`, as may what the answer points at. Failing
    /// disconnects the client.
    handleFn: *const fn (ctx: *anyopaque, arena: Allocator, from: Ref, args: proto.Args) Allocator.Error!Answer,
};

/// A client's `attach`.
const View = struct {
    fps: f64,
    /// Not before this is its next frame event.
    next_ns: i96,
    /// The `picture` last sent.
    seen: ?u64 = null,

    fn period(v: View) i96 {
        return @trunc(std.time.ns_per_s / v.fps);
    }
};

/// One client too many, which has been told so. It is closed once its
/// `hello` is here: Windows throws away what a client hasn't read when it
/// sends to a closed connection, and it would never learn why.
const Refused = struct {
    socket: sock.Handle,
    /// Closed by then at the latest.
    until_ns: i96,
};

const Client = struct {
    socket: sock.Handle,
    number: u32,
    handshake: proto.Handshake = .waiting,
    lines: LineBuf = .init(proto.max_request),
    /// `lines` may hold a whole line.
    more: bool = false,
    /// The id of the request `finish` will answer (its text is ours).
    deferred: ?proto.Id = null,
    /// `out.items[out_start..]` isn't sent yet.
    out: std.ArrayList(u8) = .empty,
    out_start: usize = 0,
    /// Bytes sent in all.
    sent: u64 = 0,
    /// Where in the output the last frame event ends, counted as `sent` is.
    event_end: u64 = 0,
    view: ?View = null,
    /// It sends no more.
    eof: bool = false,
    /// To be disconnected once its output is sent; nothing more is read.
    closing: bool = false,
    /// To be disconnected by the next `service`.
    dead: bool = false,

    fn unsent(cl: *const Client) []const u8 {
        return cl.out.items[cl.out_start..];
    }

    /// Sends what fits now.
    fn flush(cl: *Client, gpa: Allocator) void {
        while (!cl.dead and cl.unsent().len > 0) switch (sock.write(cl.socket, cl.unsent())) {
            .n => |n| {
                cl.out_start += n;
                cl.sent += n;
            },
            .would_block => return,
            .closed => cl.dead = true,
        };
        cl.out_start = 0;
        if (cl.out.capacity > keep_capacity) cl.out.clearAndFree(gpa) else cl.out.clearRetainingCapacity();
    }

    fn wantsRead(cl: *const Client) bool {
        // With a request pending its lines pile up unread: one of the
        // longest at most. (Read on until then, to notice it leaving.)
        return !cl.eof and !cl.closing and !cl.dead and cl.lines.pending() <= proto.max_request;
    }

    /// It has requests that can be handled now.
    fn waiting(cl: *const Client) bool {
        return cl.more and cl.deferred == null and !cl.closing;
    }

    /// When it can take a frame event for `picture`; null: not until
    /// something else happens. While its last event is unsent it gets no
    /// other, so what it then gets is the newest.
    fn eventDue(cl: *const Client, picture: u64) ?i96 {
        const v = cl.view orelse return null;
        if (picture == 0 or cl.dead or cl.closing or v.seen == picture or cl.event_end > cl.sent) return null;
        return v.next_ns;
    }
};

gpa: Allocator,
ready: sock.Ready,
listener: sock.Handle,
/// Until `farewell`.
listening: bool = true,
clients: [max_clients]?Client = @splat(null),
refused: [max_refused]?Refused = @splat(null),
/// Connections so far, refused ones included.
connections: u32 = 0,
/// Set after the listener failed: when to try it again.
accept_after: ?i96 = null,
/// Counts the pictures the game has shown (`newPicture`); 0: none yet, so
/// no event is due.
picture: u64 = 0,
poll_after: i96 = 0,
/// Holds one request at a time.
arena: std.heap.ArenaAllocator,

/// Listens on `path`, which must not exist. The caller removes the file
/// after `deinit`. The server must not move once a loop waits on it.
pub fn init(gpa: Allocator, path: []const u8) (sock.Error || error{SystemResources})!Server {
    const ready: sock.Ready = try .init();
    errdefer ready.deinit();
    return .{
        .gpa = gpa,
        .ready = ready,
        .listener = try sock.listen(path, ready),
        .arena = .init(gpa),
    };
}

/// Disconnects everyone; what they haven't been sent is lost.
pub fn deinit(s: *Server) void {
    for (0..max_clients) |i| if (s.clients[i] != null) s.drop(i);
    for (s.refused) |slot| if (slot) |x| sock.close(x.socket);
    if (s.listening) sock.close(s.listener);
    s.ready.deinit();
    s.arena.deinit();
    s.* = undefined;
}

// ---- The loop's side -----------------------------------------------------

/// POSIX: the sockets to wait on. Those with nothing to wait for are left
/// out, since a hang-up is always reported.
pub fn pollFds(s: *const Server, fds: *[max_poll_fds]c.pollfd) usize {
    var n: usize = 0;
    if (s.listening and s.accept_after == null) {
        fds[n] = .{ .fd = s.listener, .events = c.POLL.IN, .revents = 0 };
        n += 1;
    }
    for (&s.clients) |*slot| {
        const cl = &(slot.* orelse continue);
        var events: i16 = 0;
        if (cl.wantsRead()) events |= c.POLL.IN;
        if (cl.unsent().len > 0) events |= c.POLL.OUT;
        if (events == 0) continue;
        fds[n] = .{ .fd = cl.socket, .events = events, .revents = 0 };
        n += 1;
    }
    for (s.refused) |slot| if (slot) |x| {
        fds[n] = .{ .fd = x.socket, .events = c.POLL.IN, .revents = 0 };
        n += 1;
    };
    return n;
}

/// When there is something to do though no socket is ready (on
/// `Io.Clock.awake`; the past: now).
pub fn nextDeadline(s: *const Server) ?i96 {
    var at = s.accept_after;
    for (s.refused) |slot| if (slot) |x| {
        at = @min(at orelse x.until_ns, x.until_ns);
    };
    for (&s.clients) |*slot| {
        const cl = &(slot.* orelse continue);
        // Not the least i96: callers subtract from it.
        if (cl.dead or cl.waiting() or (cl.closing and cl.unsent().len == 0)) return 0;
        if (cl.eventDue(s.picture)) |t| at = @min(at orelse t, t);
    }
    return at;
}

/// For a loop that never waits: whether to `service` the sockets now, which
/// never blocks. At most once per ms, so an unthrottled run doesn't make a
/// system call every frame.
pub fn dueForPoll(s: *Server, now_ns: i96) bool {
    if (now_ns < s.poll_after) return false;
    s.poll_after = now_ns + poll_interval_ns;
    return true;
}

/// Takes in new clients, runs the requests that have arrived, sends what
/// fits.
pub fn service(s: *Server, now_ns: i96, handler: Handler) void {
    // First: what happens from here on sets it again.
    s.ready.reset();
    if (s.accept_after) |t| if (now_ns >= t) {
        s.accept_after = null;
    };
    if (s.accept_after == null) s.acceptAll(now_ns);
    s.closeRefused(now_ns);
    for (0..max_clients) |i| if (s.clients[i] != null) s.serve(i, handler);
    // Last: a request may have ended another client's.
    for (0..max_clients) |i| if (s.clients[i]) |cl| if (cl.dead) s.drop(i);
}

fn acceptAll(s: *Server, now_ns: i96) void {
    // Bounded, or a client that keeps connecting could hold the loop.
    for (0..2 * max_clients) |_| {
        const socket = sock.accept(s.listener, s.ready) catch |err| {
            log.warn("can't accept a connection: {t}", .{err});
            s.accept_after = now_ns + accept_retry_ns;
            return;
        } orelse return;
        s.connections +%= 1;
        const slot = for (&s.clients) |*slot| {
            if (slot.* == null) break slot;
        } else {
            log.info("connection {d} refused: {d} clients already", .{ s.connections, max_clients });
            s.refuse(socket, now_ns);
            continue;
        };
        slot.* = .{ .socket = socket, .number = s.connections };
        log.info("client {d} connected", .{s.connections});
    }
}

fn refuse(s: *Server, socket: sock.Handle, now_ns: i96) void {
    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    proto.writeError(&w, null, .{
        .code = .too_many_clients,
        .message = std.fmt.comptimePrint("the instance already has {d} clients", .{max_clients}),
    }) catch unreachable; // it fits
    _ = sock.write(socket, w.buffered());
    for (&s.refused) |*slot| if (slot.* == null) {
        slot.* = .{ .socket = socket, .until_ns = now_ns + refused_ns };
        return;
    };
    // Too many of those too: this one may not hear why.
    sock.close(socket);
}

/// Closes the refused connections that have said something, are gone or have
/// had their time.
fn closeRefused(s: *Server, now_ns: i96) void {
    for (&s.refused) |*slot| {
        const x = slot.* orelse continue;
        var buf: [1024]u8 = undefined;
        // Also arms the wait for it again.
        if (sock.read(x.socket, &buf) == .would_block and now_ns < x.until_ns) continue;
        sock.close(x.socket);
        slot.* = null;
    }
}

fn drop(s: *Server, i: usize) void {
    const cl = &s.clients[i].?;
    log.info("client {d} disconnected", .{cl.number});
    sock.close(cl.socket);
    cl.lines.deinit(s.gpa);
    cl.out.deinit(s.gpa);
    s.clearDeferred(cl);
    s.clients[i] = null;
}

fn serve(s: *Server, i: usize, handler: Handler) void {
    const cl = &s.clients[i].?;
    cl.flush(s.gpa);
    var requests: usize = 0;
    var bytes: usize = 0;
    while (!cl.dead) {
        s.takeLines(cl, .{ .slot = @intCast(i), .number = cl.number }, handler, &requests);
        if (cl.waiting() or !cl.wantsRead() or bytes >= pass_bytes) break;
        const room = cl.lines.space(s.gpa, read_chunk) catch return outOfMemory(cl);
        switch (sock.read(cl.socket, room[0..@min(room.len, pass_bytes)])) {
            .n => |n| {
                cl.lines.filled(n);
                bytes += n;
            },
            .would_block => break,
            .closed => {
                cl.eof = true;
                // Gone, or as good as: it can't ask for anything any more.
                cl.view = null;
                break;
            },
        }
    }
    const finished = cl.closing or (cl.eof and !cl.more and cl.deferred == null);
    if (finished and cl.unsent().len == 0) cl.dead = true;
}

/// Handles the whole lines read so far, in order, up to one that is
/// answered later.
fn takeLines(s: *Server, cl: *Client, from: Ref, handler: Handler, requests: *usize) void {
    if (cl.deferred != null or cl.closing) return;
    while (true) {
        // One at a time once it falls behind on reading replies: that gives
        // it the time of a frame for each.
        cl.more = requests.* >= pass_requests or (requests.* > 0 and cl.unsent().len > 0);
        if (cl.more) return;
        const line = cl.lines.next() catch {
            s.queueReply(cl, null, .{ .failed = .{
                .code = .line_too_long,
                .message = std.fmt.comptimePrint("a request line is at most {d} bytes", .{proto.max_request}),
            } });
            return;
        } orelse return;
        requests.* += 1;
        s.handle(cl, from, line, handler);
        if (cl.dead or cl.closing) return;
        if (cl.deferred != null) {
            cl.more = true;
            return;
        }
    }
}

fn handle(s: *Server, cl: *Client, from: Ref, line: []const u8, handler: Handler) void {
    defer _ = s.arena.reset(.{ .retain_with_limit = keep_capacity });
    const arena = s.arena.allocator();
    const request = switch (proto.parseRequest(arena, line, &cl.handshake) catch return outOfMemory(cl)) {
        .refused => |r| return s.queueReply(cl, r.id, .{ .failed = r.failure }),
        .request => |r| r,
    };
    log.debug("client {d}: {t}", .{ cl.number, request.args });
    if (request.args == .hello) if (request.args.hello.client) |name|
        log.info("client {d} is '{f}'", .{ cl.number, term_text.escaped(term_text.utf8Cut(name, 64)) });
    switch (handler.handleFn(handler.ctx, arena, from, request.args) catch return outOfMemory(cl)) {
        .later => cl.deferred = switch (request.id) {
            .integer => request.id,
            .string => |id| .{ .string = s.gpa.dupe(u8, id) catch return outOfMemory(cl) },
        },
        else => |answer| s.queueReply(cl, request.id, answer),
    }
}

// ---- The host's side -----------------------------------------------------

/// Answers a request that was to be answered `later`. The client's next
/// requests run in the next `service`.
pub fn finish(s: *Server, ref: Ref, answer: Answer) void {
    const cl = s.find(ref) orelse return;
    const id = cl.deferred orelse return;
    s.queueReply(cl, id, answer);
    s.clearDeferred(cl);
    // For `nextDeadline`: also when all that is left is to disconnect it.
    cl.more = true;
}

/// Subscribes to frame events, at most `fps` a second (`proto.Fps`), or
/// changes the rate. The first is due at once, if there is a picture.
pub fn attach(s: *Server, ref: Ref, fps: f64, now_ns: i96) void {
    if (s.setFps(ref, fps, now_ns)) return;
    const cl = s.find(ref) orelse return;
    if (!cl.eof) cl.view = .{ .fps = fps, .next_ns = now_ns };
}

/// False: it isn't attached.
pub fn setFps(s: *Server, ref: Ref, fps: f64, now_ns: i96) bool {
    const cl = s.find(ref) orelse return false;
    const v = &(cl.view orelse return false);
    v.fps = fps;
    // Don't sit out what is left of a slow rate's wait.
    v.next_ns = @min(v.next_ns, now_ns + v.period());
    return true;
}

pub fn detach(s: *Server, ref: Ref) void {
    const cl = s.find(ref) orelse return;
    cl.view = null;
}

pub fn attached(s: *const Server, ref: Ref) bool {
    const cl = if (s.clients[ref.slot]) |*cl| cl else return false;
    return cl.number == ref.number and cl.view != null;
}

/// Attached connections.
pub fn viewers(s: *const Server) u32 {
    var n: u32 = 0;
    for (&s.clients) |*slot| if (slot.*) |*cl| {
        if (cl.view != null and !cl.dead) n += 1;
    };
    return n;
}

/// The game shows another picture: attached clients are owed an event. One
/// that has had this picture gets nothing until the next.
pub fn newPicture(s: *Server) void {
    s.picture +%= 1;
}

/// Whether an attached client is to get the current picture now.
pub fn frameDue(s: *const Server, now_ns: i96) bool {
    for (&s.clients) |*slot| if (slot.*) |*cl| {
        if (cl.eventDue(s.picture)) |t| if (now_ns >= t) return true;
    };
    return false;
}

/// Sends the current picture's event to the clients that are due it. Null:
/// it can't be had, so they wait for the next picture.
pub fn sendFrame(s: *Server, now_ns: i96, frame: ?proto.ShmFrame) void {
    for (&s.clients) |*slot| if (slot.*) |*cl| {
        const due = cl.eventDue(s.picture) orelse continue;
        if (now_ns < due) continue;
        const v = &cl.view.?;
        v.seen = s.picture;
        // Keeps the rate's beat, unless it is a beat or more behind.
        v.next_ns = if (now_ns - due < v.period()) due + v.period() else now_ns + v.period();
        s.queueEvent(cl, .{ .frame = frame orelse continue });
        cl.event_end = cl.sent + cl.unsent().len;
    };
}

/// The game ends: tells attached clients why, gives everyone up to
/// `patience` to take what they are still owed, and stops listening. Only
/// `deinit` disconnects them, so the caller can clean up before they notice.
/// `service` must not be called again.
pub fn farewell(s: *Server, io: Io, exit: proto.Exit, patience: Io.Duration) void {
    for (&s.clients) |*slot| if (slot.*) |*cl| {
        if (cl.view != null and !cl.dead and !cl.closing) s.queueEvent(cl, .{ .exit = exit });
    };
    const give_up = Io.Clock.awake.now(io).addDuration(patience).nanoseconds;
    while (true) {
        var owed = false;
        for (&s.clients) |*slot| if (slot.*) |*cl| {
            cl.flush(s.gpa);
            if (!cl.dead and cl.unsent().len > 0) owed = true;
        };
        if (!owed) break;
        if (Io.Clock.awake.now(io).nanoseconds >= give_up) {
            log.info("exiting with a client that isn't reading", .{});
            break;
        }
        io.sleep(.fromMilliseconds(1), .awake) catch break;
    }
    sock.close(s.listener);
    s.listening = false;
}

fn find(s: *Server, ref: Ref) ?*Client {
    const cl = if (s.clients[ref.slot]) |*cl| cl else return null;
    return if (cl.number == ref.number and !cl.dead) cl else null;
}

// ---- Output --------------------------------------------------------------

/// `id` is null only for a failure.
fn queueReply(s: *Server, cl: *Client, id: ?proto.Id, answer: Answer) void {
    var w = s.output(cl);
    const written = switch (answer) {
        .ok => |r| proto.writeReply(&w.writer, id.?, r),
        .failed => |f| proto.writeError(&w.writer, id, f),
        .later => unreachable,
    };
    if (answer == .failed) {
        const f = answer.failed;
        log.debug("client {d}: refused: {t}: {f}", .{ cl.number, f.code, term_text.escaped(f.message) });
        if (f.code.closes()) cl.closing = true;
    }
    s.queued(cl, &w, written);
}

fn queueEvent(s: *Server, cl: *Client, event: proto.Event) void {
    var w = s.output(cl);
    s.queued(cl, &w, proto.writeEvent(&w.writer, event));
}

/// A writer that appends to the client's output; hand it to `queued`.
fn output(s: *Server, cl: *Client) Io.Writer.Allocating {
    if (cl.out_start > 0) {
        const left = cl.unsent().len;
        @memmove(cl.out.items[0..left], cl.out.items[cl.out_start..]);
        cl.out.items.len = left;
        cl.out_start = 0;
    }
    return .fromArrayList(s.gpa, &cl.out);
}

fn queued(s: *Server, cl: *Client, w: *Io.Writer.Allocating, written: Io.Writer.Error!void) void {
    cl.out = w.toArrayList();
    // An allocating writer fails for no other reason.
    written catch return outOfMemory(cl);
    cl.flush(s.gpa);
    if (cl.unsent().len > proto.max_output) {
        log.warn("client {d} doesn't read its replies: disconnecting it", .{cl.number});
        cl.dead = true;
    }
}

fn outOfMemory(cl: *Client) void {
    log.warn("client {d}: out of memory: disconnecting it", .{cl.number});
    cl.dead = true;
}

fn clearDeferred(s: *Server, cl: *Client) void {
    const id = cl.deferred orelse return;
    if (id == .string) s.gpa.free(id.string);
    cl.deferred = null;
}

// ---- Tests ---------------------------------------------------------------

const testing = std.testing;
const wait = @import("../testing/wait.zig");
const logs = @import("../testing/logs.zig");
const tmp_paths = @import("../testing/tmp.zig");
const Events = @import("../play/Events.zig");

/// A server whose clock the test sets, and a host with simple answers. The
/// clients block, so a test reads only what the server has already sent.
const Fixture = struct {
    tmp: testing.TmpDir,
    path_buf: tmp_paths.PathBuf = undefined,
    path: []const u8 = undefined,
    server: Server = undefined,
    loop: TestClient.Loop = undefined,
    now: i96 = 0,
    /// Requests handled.
    handled: usize = 0,
    /// The last `step`, to be finished.
    stepping: ?Ref = null,

    fn init(f: *Fixture) !void {
        f.* = .{ .tmp = testing.tmpDir(.{}) };
        errdefer f.tmp.cleanup();
        f.path = tmp_paths.tmpPath(&f.path_buf, &f.tmp, "s.sock");
        f.server = try .init(testing.allocator, f.path);
        f.server.newPicture();
        f.loop = .{ .server = &f.server, .ctx = f, .turnFn = turn };
    }

    fn deinit(f: *Fixture) void {
        f.server.deinit();
        f.tmp.cleanup();
    }

    fn answer(ctx: *anyopaque, arena: Allocator, from: Ref, args: proto.Args) Allocator.Error!Answer {
        const f: *Fixture = @ptrCast(@alignCast(ctx));
        f.handled += 1;
        switch (args) {
            .pause => return .{ .ok = .{ .pause = .{ .frame = f.handled } } },
            .step => {
                f.stepping = from;
                return .later;
            },
            .@"resume" => {
                // Cuts another client's step short, as an instance does.
                if (f.stepping) |ref| f.server.finish(ref, .{ .failed = .{ .code = .invalid_state, .message = "resumed", .frame = 3 } });
                return .{ .ok = .{ .@"resume" = .{ .frame = 3 } } };
            },
            .read_ram => |a| {
                const bytes = try arena.alloc(u8, @intCast(a.len));
                @memset(bytes, 0);
                return .{ .ok = .{ .read_ram = .{ .frame = 0, .data = .{ .bytes = bytes } } } };
            },
            .attach => |a| {
                f.server.attach(from, a.fps, f.now);
                return .{ .ok = .{ .attach = .{ .fps = a.fps, .viewers = f.server.viewers() } } };
            },
            .detach => {
                f.server.detach(from);
                return .{ .ok = .{ .detach = .{ .viewers = f.server.viewers() } } };
            },
            else => return .{ .ok = .{ .kill = .{ .frame = 0 } } },
        }
    }

    fn service(f: *Fixture) void {
        f.server.service(f.now, .{ .ctx = f, .handleFn = answer });
    }

    /// Serves until `want` requests have been handled.
    fn serveUntilHandled(f: *Fixture, want: usize) !void {
        const d: wait.Deadline = .start(testing.io, "requests to be handled");
        while (f.handled < want) {
            f.service();
            if (f.handled < want) try d.tick();
        }
    }

    fn turn(ctx: *anyopaque) anyerror!void {
        const f: *Fixture = @ptrCast(@alignCast(ctx));
        f.service();
    }

    fn connect(f: *Fixture) !TestClient {
        return .connect(&f.loop, f.path);
    }

    fn client(f: *Fixture) !TestClient {
        return .open(&f.loop, f.path);
    }

    fn find(f: *Fixture, number: u32) ?*Client {
        for (&f.server.clients) |*slot| if (slot.*) |*cl| if (cl.number == number) return cl;
        return null;
    }
};

const TestClient = @import("../testing/ControlClient.zig");
const hello = TestClient.hello;

/// Sends one `attach`, and takes its reply.
fn sendAttach(t: *TestClient, comptime fps: []const u8) !void {
    try t.send("{\"id\":1,\"cmd\":\"attach\",\"fps\":" ++ fps ++ "}\n");
    try t.expect("\"viewers\"");
}

fn testFrame(n: u64) proto.ShmFrame {
    return .{ .frame = n, .width = 1, .height = 1, .slot = 0, .seq = 2 };
}

test "hello comes first, and errors that close do" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var a = try f.connect();
    defer a.close();
    try a.send("{\"id\":1,\"cmd\":\"pause\"}\n" ++ hello ++ "{\"id\":\"x\",\"cmd\":\"pause\"}\nnonsense\n");
    try a.expect("handshake_required");
    try a.expect("{\"id\":0,\"ok\":true");
    try a.expect("{\"id\":\"x\",\"ok\":true");
    try a.expect("invalid_json");
    // Still there after errors that don't close it.
    try a.send("{\"id\":2,\"cmd\":\"pause\"}\n");
    try a.expect("{\"id\":2,\"ok\":true");

    var b = try f.connect();
    defer b.close();
    try b.send("{\"id\":1,\"cmd\":\"hello\",\"protocol\":2}\n");
    try b.expect("unsupported_protocol");
    try b.expectClosed();

    var l = try f.client();
    defer l.close();
    const long = try testing.allocator.alloc(u8, proto.max_request + 1);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    // In parts, or sending would wait for a server that isn't serving.
    var left: []const u8 = long;
    while (left.len > 0) {
        const part = left[0..@min(left.len, 4096)];
        try l.send(part);
        left = left[part.len..];
        f.service();
    }
    try l.expect("line_too_long");
    try l.expectClosed();
    try testing.expect(f.find(a.number) != null);
}

test "replies keep the order of the requests past one that is answered later" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var a = try f.client();
    defer a.close();
    var b = try f.client();
    defer b.close();
    f.handled = 0;

    try a.send("{\"id\":\"s\",\"cmd\":\"step\",\"n\":5}\n{\"id\":2,\"cmd\":\"pause\"}\n");
    try f.serveUntilHandled(1);
    // The next one waits, and nobody else does.
    try b.send("{\"id\":1,\"cmd\":\"pause\"}\n");
    try b.expect("{\"id\":1,\"ok\":true");
    try testing.expectEqual(2, f.handled);
    // Waiting for the step isn't something to do.
    try testing.expectEqual(null, f.server.nextDeadline());

    f.server.finish(f.stepping.?, .{ .ok = .{ .step = .{ .frame = 5 } } });
    try testing.expectEqual(0, f.server.nextDeadline());
    try a.expect("{\"id\":\"s\",\"ok\":true,\"result\":{\"frame\":5}}");
    try a.expect("{\"id\":2,\"ok\":true");
    try testing.expectEqual(null, f.server.nextDeadline());
    // Answered already: nothing happens.
    f.server.finish(f.stepping.?, .{ .ok = .{ .step = .{ .frame = 6 } } });

    // One client's request can end another's.
    try a.send("{\"id\":3,\"cmd\":\"step\",\"n\":5}\n");
    try f.serveUntilHandled(4);
    try b.send("{\"id\":2,\"cmd\":\"resume\"}\n");
    try b.expect("{\"id\":2,\"ok\":true");
    try a.expect("{\"id\":3,\"ok\":false,\"error\":{\"code\":\"invalid_state\"");
}

test "a client that leaves during its request, and one that only stops sending" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var a = try f.client();
    try sendAttach(&a, "60");
    try testing.expectEqual(1, f.server.viewers());
    f.handled = 0;
    try a.send("{\"id\":1,\"cmd\":\"step\",\"n\":5}\n");
    try f.serveUntilHandled(1);
    a.close();
    const d: wait.Deadline = .start(testing.io, "the close to be noticed");
    while (f.server.viewers() > 0) {
        f.service();
        if (f.server.viewers() > 0) try d.tick();
    }
    f.server.finish(f.stepping.?, .{ .ok = .{ .step = .{ .frame = 5 } } });
    while (f.find(a.number) != null) {
        f.service();
        if (f.find(a.number) != null) try d.tick();
    }
    // Its slot has a new client, which the old reference doesn't reach.
    var b = try f.client();
    defer b.close();
    try testing.expectEqual(f.stepping.?.slot, 0);
    f.server.attach(f.stepping.?, 60, f.now);
    try testing.expectEqual(0, f.server.viewers());

    if (is_windows) return;
    var h = try f.client();
    defer h.close();
    try h.send("{\"id\":1,\"cmd\":\"step\",\"n\":5}\n{\"id\":2,\"cmd\":\"pause\"}\n");
    try testing.expectEqual(0, c.shutdown(h.socket, c.SHUT.WR));
    try f.serveUntilHandled(3); // `b`'s and `h`'s hello, and the step
    f.service();
    f.server.finish(f.stepping.?, .{ .ok = .{ .step = .{ .frame = 5 } } });
    try h.expect("{\"id\":1,\"ok\":true");
    try h.expect("{\"id\":2,\"ok\":true");
    try h.expectClosed();
}

test "one client too many is refused, until another leaves" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var all: [max_clients]TestClient = undefined;
    var n: usize = 0;
    defer for (all[0..n]) |*t| t.close();
    while (n < max_clients) : (n += 1) all[n] = try f.client();

    {
        // It hears so even when its first request comes late.
        var extra = try f.connect();
        defer extra.close();
        f.service();
        try testing.expect(f.server.refused[0] != null);
        try extra.send(TestClient.hello);
        const d: wait.Deadline = .start(testing.io, "the refused connection to be closed");
        while (f.server.refused[0] != null) {
            f.service();
            if (f.server.refused[0] != null) try d.tick();
        }
        try extra.expect("{\"id\":null,\"ok\":false,\"error\":{\"code\":\"too_many_clients\"");
        try extra.expectClosed();
    }
    {
        // One that says nothing is closed in the end.
        var silent = try f.connect();
        defer silent.close();
        try testing.expectEqual(f.now + refused_ns, f.server.nextDeadline().?);
        f.now += refused_ns;
        f.service();
        try testing.expectEqual(null, f.server.nextDeadline());
        try silent.expect("\"too_many_clients\"");
        try silent.expectClosed();
    }
    {
        // Many at once: no more are kept than there is room for.
        var many: [max_refused + 2]TestClient = undefined;
        var m: usize = 0;
        defer for (many[0..m]) |*t| t.close();
        while (m < many.len) : (m += 1) many[m] = try f.connect();
        for (f.server.refused) |x| try testing.expect(x != null);
        f.now += refused_ns;
        f.service();
        for (f.server.refused) |x| try testing.expect(x == null);
    }

    n -= 1;
    all[n].close();
    const d: wait.Deadline = .start(testing.io, "the close to be noticed");
    while (f.find(all[n].number) != null) {
        f.service();
        if (f.find(all[n].number) != null) try d.tick();
    }
    all[n] = try f.client();
    n += 1;
}

test "a client that never reads is disconnected, and holds nobody up" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var a = try f.client();
    defer a.close();
    var b = try f.client();
    defer b.close();
    f.handled = 0;

    // Far more than any OS buffers. A `service` that blocked would hang.
    const d: wait.Deadline = .start(testing.io, "the client to be disconnected");
    while (f.find(a.number)) |cl| {
        try testing.expect(cl.unsent().len <= proto.max_output);
        const read_ram = "{\"id\":1,\"cmd\":\"read_ram\",\"space\":\"system_ram\",\"addr\":0,\"len\":1048576}\n";
        if (!cl.more) a.send(read_ram ++ read_ram) catch {};
        const before = f.handled;
        f.service();
        // Behind on reading: one request at a time.
        try testing.expect(f.handled <= before + 1);
        if (d.expired()) return error.TestTimeout;
    }
    try testing.expect(f.handled * proto.max_ram > proto.max_output / 2);
    try b.send("{\"id\":7,\"cmd\":\"pause\"}\n");
    try b.expect("{\"id\":7,\"ok\":true");
}

test "many requests at once are spread over several passes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var a = try f.client();
    defer a.close();
    f.handled = 0;
    const total = pass_requests + 10;
    for (0..total) |_| try a.send("{\"id\":1,\"cmd\":\"detach\"}\n");
    const d: wait.Deadline = .start(testing.io, "the requests to be handled");
    while (f.handled < total) {
        const before = f.handled;
        f.service();
        try testing.expect(f.handled - before <= pass_requests);
        // What is left needs no socket to become ready.
        if (f.handled == pass_requests) try testing.expect(f.server.nextDeadline().? <= f.now);
        if (f.handled == before) try d.tick();
    }
    for (0..total) |_| try a.expect("\"ok\":true");
}

test "frame events: at most the rate asked for, and one per picture" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var a = try f.client();
    defer a.close();
    try testing.expect(!f.server.frameDue(f.now));
    try sendAttach(&a, "10");
    // The current picture at once, and only once while nothing changes.
    try testing.expect(f.server.frameDue(f.now));
    f.server.sendFrame(f.now, testFrame(0));
    try a.expect("{\"event\":\"frame\"");
    f.now += 10 * std.time.ns_per_s;
    try testing.expect(!f.server.frameDue(f.now));
    try testing.expectEqual(null, f.server.nextDeadline());

    // 2 s of a 60 fps game.
    var sent: usize = 0;
    const start = f.now;
    for (1..121) |n| {
        f.now = start + @as(i96, @intCast(n * std.time.ns_per_s / 60));
        f.server.newPicture();
        const due = f.server.frameDue(f.now);
        try testing.expectEqual(due, f.server.nextDeadline().? <= f.now);
        if (!due) continue;
        f.server.sendFrame(f.now, testFrame(n));
        sent += 1;
        try a.expect("\"event\":\"frame\"");
    }
    try testing.expectEqual(20, sent);

    // A faster rate starts now, not after the slow one's wait.
    const ref: Ref = .{ .slot = 0, .number = a.number };
    f.server.newPicture();
    f.server.sendFrame(f.now + std.time.ns_per_s, testFrame(200));
    try a.expect("\"frame\":200");
    f.now += std.time.ns_per_s;
    try testing.expect(f.server.setFps(ref, 0.25, f.now));
    f.server.newPicture();
    f.now += 200 * std.time.ns_per_ms;
    f.server.sendFrame(f.now, testFrame(201));
    try a.expect("\"frame\":201");
    f.server.newPicture();
    // The event was 100 ms late, which its successor makes up for.
    try testing.expectEqual(f.now + 3900 * std.time.ns_per_ms, f.server.nextDeadline().?);
    try testing.expect(f.server.setFps(ref, 100, f.now));
    try testing.expectEqual(f.now + 10 * std.time.ns_per_ms, f.server.nextDeadline().?);

    f.server.detach(ref);
    try testing.expect(!f.server.attached(ref));
    try testing.expect(!f.server.setFps(ref, 10, f.now));
    try testing.expect(!f.server.frameDue(f.now + std.time.ns_per_s));
}

test "no frame event before the first picture, or for one that can't be had" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var a = try f.client();
    defer a.close();
    f.server.picture = 0;
    try sendAttach(&a, "60");
    try testing.expect(!f.server.frameDue(f.now));
    try testing.expectEqual(null, f.server.nextDeadline());
    f.server.newPicture();
    try testing.expect(f.server.frameDue(f.now));
    f.server.sendFrame(f.now, null);
    f.now += std.time.ns_per_s;
    try testing.expectEqual(null, f.server.nextDeadline());
    f.server.newPicture();
    f.server.sendFrame(f.now, testFrame(2));
    try a.expect("\"frame\":2,");
}

test "a client that falls behind gets the newest frame only" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var a = try f.client();
    defer a.close();
    try sendAttach(&a, "240");
    // Fill what the OS buffers, so that an event stays unsent.
    f.handled = 0;
    const cl = f.find(a.number).?;
    var asked: usize = 0;
    while (cl.unsent().len == 0) {
        asked += 1;
        try a.send("{\"id\":1,\"cmd\":\"read_ram\",\"space\":\"system_ram\",\"addr\":0,\"len\":1048576}\n");
        try f.serveUntilHandled(asked);
    }
    const before = cl.unsent().len;
    var sent: usize = 0;
    for (1..100) |n| {
        f.now += std.time.ns_per_s;
        f.server.newPicture();
        if (!f.server.frameDue(f.now)) continue;
        f.server.sendFrame(f.now, testFrame(n));
        sent += 1;
    }
    try testing.expectEqual(1, sent);
    try testing.expect(cl.unsent().len < before + 200);

    for (0..asked) |_| try a.expect("\"ok\":true");
    try a.expect("\"frame\":1,");
    f.now += std.time.ns_per_s;
    try testing.expect(f.server.frameDue(f.now));
    f.server.sendFrame(f.now, testFrame(99));
    try a.expect("\"frame\":99,");
}

test "farewell: attached clients hear why, all get what they are owed, then the end" {
    var f: Fixture = undefined;
    try f.init();
    var up = true;
    defer if (up) f.deinit() else f.tmp.cleanup();
    var a = try f.client();
    defer a.close();
    try sendAttach(&a, "60");
    var b = try f.client();
    defer b.close();
    var stuck = try f.client();
    defer stuck.close();
    // More than the OS buffers, for one that doesn't read.
    f.handled = 0;
    const cl = f.find(stuck.number).?;
    var asked: usize = 0;
    while (cl.unsent().len == 0) {
        asked += 1;
        try stuck.send("{\"id\":1,\"cmd\":\"read_ram\",\"space\":\"system_ram\",\"addr\":0,\"len\":1048576}\n");
        try f.serveUntilHandled(asked);
    }
    try b.send("{\"id\":1,\"cmd\":\"step\",\"n\":5}\n");
    try f.serveUntilHandled(asked + 1);
    f.server.finish(f.stepping.?, .{ .ok = .{ .step = .{ .frame = 5 } } });

    f.server.farewell(testing.io, .{ .reason = .frame_limit, .frame = 5 }, .fromMilliseconds(5));
    try testing.expectError(error.ConnectionRefused, sock.connect(f.path, wait.default_timeout));
    f.server.deinit();
    f.loop.server = null;
    up = false;
    try a.expect("{\"event\":\"exit\",\"reason\":\"frame_limit\",\"frame\":5}");
    try a.expectClosed();
    try b.expect("{\"id\":1,\"ok\":true,\"result\":{\"frame\":5}}");
    try b.expectClosed();
}

test "the loop's wait wakes for the server" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var ev: Events = try .init(testing.io, .{ .in = null, .out = undefined, .control = &f.server });
    defer ev.deinit();
    const Loop = struct {
        /// Waits with no deadline of its own, so only the server ends it.
        fn turn(fx: *Fixture, e: *Events) !void {
            const w = try e.wait(null);
            fx.now = Io.Clock.awake.now(testing.io).nanoseconds;
            if (w.control) fx.service();
        }
    };

    // A connection, a request, a close.
    const socket = try sock.connect(f.path, wait.default_timeout);
    var open = true;
    defer if (open) sock.close(socket);
    while (f.server.connections == 0) try Loop.turn(&f, &ev);
    try testing.expect(sock.write(socket, hello ++ "{\"id\":1,\"cmd\":\"attach\",\"fps\":20}\n") == .n);
    while (f.server.viewers() == 0) try Loop.turn(&f, &ev);

    // A frame event that is due later.
    f.server.sendFrame(f.now, testFrame(1));
    f.server.newPicture();
    const due = f.server.nextDeadline().?;
    while (!f.server.frameDue(f.now)) try Loop.turn(&f, &ev);
    try testing.expect(f.now >= due);
    f.server.sendFrame(f.now, testFrame(2));

    sock.close(socket);
    open = false;
    while (f.server.viewers() > 0) try Loop.turn(&f, &ev);

    // Nothing left to do: a wait lasts until its own deadline.
    f.service();
    const until = Io.Clock.awake.now(testing.io).nanoseconds + 5 * std.time.ns_per_ms;
    while (!(try ev.wait(until)).control) {
        if (Io.Clock.awake.now(testing.io).nanoseconds >= until) break;
    } else return error.TestUnexpectedResult;
}

test "an unthrottled loop looks at the sockets once per ms" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var polls: usize = 0;
    // 10 ms of a loop that asks every 10 us.
    for (0..1000) |i| {
        if (f.server.dueForPoll(@as(i96, @intCast(i)) * 10 * std.time.ns_per_us)) polls += 1;
    }
    try testing.expectEqual(10, polls);
}
