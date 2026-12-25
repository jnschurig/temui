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

pub const max_clients = 16;
const max_refused = 16;
pub const max_poll_fds = max_clients + max_refused + 1;
pub const max_ram_waiting = 1024 * 1024;

const pass_requests = 64;
const pass_bytes = 1024 * 1024;
const read_chunk = 64 * 1024;
const keep_capacity = 256 * 1024;
const accept_retry_ns = std.time.ns_per_s;
const refused_ns = std.time.ns_per_s;
const poll_interval_ns = std.time.ns_per_ms;
const same_rate = 0.99;

pub const Ref = struct { slot: u8, number: u32 };

pub const Answer = union(enum) {
    ok: proto.Result,
    failed: proto.Failure,
    later,
};

pub const Queued = enum { queued, dropped, not_watching };

pub const Handler = struct {
    ctx: *anyopaque,
    handleFn: *const fn (ctx: *anyopaque, arena: Allocator, from: Ref, args: proto.Args) Allocator.Error!Answer,
    goneFn: *const fn (ctx: *anyopaque, who: Ref) void,
};

const View = struct {
    fps: f64,
    next_ns: i96,
    seen: ?u64 = null,

    fn period(v: View) i96 {
        return @trunc(std.time.ns_per_s / v.fps);
    }

    fn takesEvery(v: View, game_fps: ?f64) bool {
        return v.fps >= (game_fps orelse return false) * same_rate;
    }
};

const Refused = struct {
    socket: sock.Handle,
    until_ns: i96,
};

const EventOutput = struct {
    const Span = struct { start: u64, end: u64 };

    spans: std.Deque(Span) = .empty,
    waiting: usize = 0,

    fn deinit(r: *EventOutput, gpa: Allocator) void {
        r.spans.deinit(gpa);
    }

    fn add(r: *EventOutput, gpa: Allocator, start: u64, end: u64) Allocator.Error!void {
        const last = r.spans.backPtr();
        if (last != null and last.?.end == start) {
            last.?.end = end;
        } else try r.spans.pushBack(gpa, .{ .start = start, .end = end });
        r.waiting += @intCast(end - start);
    }

    fn sentUpTo(r: *EventOutput, sent: u64) void {
        while (r.spans.frontPtr()) |first| {
            const start = std.math.clamp(sent, first.start, first.end);
            r.waiting -= @intCast(start - first.start);
            first.start = start;
            if (start < first.end) return;
            _ = r.spans.popFront();
        }
    }
};

const Client = struct {
    socket: sock.Handle,
    number: u32,
    handshake: proto.Handshake = .waiting,
    lines: LineBuf = .init(proto.max_request),
    more: bool = false,
    deferred: ?proto.Id = null,
    out: std.ArrayList(u8) = .empty,
    out_start: usize = 0,
    sent: u64 = 0,
    event_end: u64 = 0,
    ram: EventOutput = .{},
    sound: EventOutput = .{},
    ram_unflushed: bool = false,
    view: ?View = null,
    watching: bool = false,
    joined: bool = false,
    eof: bool = false,
    closing: bool = false,
    dead: bool = false,
    gone: bool = false,

    fn unsent(cl: *const Client) []const u8 {
        return cl.out.items[cl.out_start..];
    }

    fn queuedEnd(cl: *const Client) u64 {
        return cl.sent + cl.unsent().len;
    }

    fn flush(cl: *Client, gpa: Allocator) void {
        cl.ram_unflushed = false;
        while (!cl.dead and cl.unsent().len > 0) switch (sock.write(cl.socket, cl.unsent())) {
            .n => |n| {
                cl.out_start += n;
                cl.sent += n;
                cl.ram.sentUpTo(cl.sent);
                cl.sound.sentUpTo(cl.sent);
            },
            .would_block => return,
            .closed => cl.dead = true,
        };
        cl.out_start = 0;
        if (cl.out.capacity > keep_capacity) cl.out.clearAndFree(gpa) else cl.out.clearRetainingCapacity();
    }

    fn wantsRead(cl: *const Client) bool {
        return !cl.eof and !cl.closing and !cl.dead and cl.lines.pending() <= proto.max_request;
    }

    fn waiting(cl: *const Client) bool {
        return cl.more and cl.deferred == null and !cl.closing;
    }

    fn eventDue(cl: *const Client, picture: u64, game_fps: ?f64) ?i96 {
        const v = cl.view orelse return null;
        if (picture == 0 or cl.dead or cl.closing or v.seen == picture or cl.event_end > cl.sent) return null;
        return if (v.takesEvery(game_fps)) @min(v.next_ns, 0) else v.next_ns;
    }
};

gpa: Allocator,
ready: sock.Ready,
listener: sock.Handle,
listening: bool = true,
clients: [max_clients]?Client = @splat(null),
refused: [max_refused]?Refused = @splat(null),
connections: u32 = 0,
accept_after: ?i96 = null,
picture: u64 = 0,
game_fps: ?f64 = null,
poll_after: i96 = 0,
arena: std.heap.ArenaAllocator,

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

pub fn deinit(s: *Server) void {
    for (0..max_clients) |i| if (s.clients[i] != null) s.drop(i);
    for (s.refused) |slot| if (slot) |x| sock.close(x.socket);
    if (s.listening) sock.close(s.listener);
    s.ready.deinit();
    s.arena.deinit();
    s.* = undefined;
}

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

pub fn nextDeadline(s: *const Server) ?i96 {
    var at = s.accept_after;
    for (s.refused) |slot| if (slot) |x| {
        at = @min(at orelse x.until_ns, x.until_ns);
    };
    for (&s.clients) |*slot| {
        const cl = &(slot.* orelse continue);
        if (cl.dead or cl.waiting() or (cl.closing and cl.unsent().len == 0)) return 0;
        if (cl.eventDue(s.picture, s.game_fps)) |t| at = @min(at orelse t, t);
    }
    return at;
}

pub fn dueForPoll(s: *Server, now_ns: i96) bool {
    if (now_ns < s.poll_after) return false;
    s.poll_after = now_ns + poll_interval_ns;
    return true;
}

pub fn service(s: *Server, now_ns: i96, handler: Handler) void {
    s.ready.reset();
    if (s.accept_after) |t| if (now_ns >= t) {
        s.accept_after = null;
    };
    if (s.accept_after == null) s.acceptAll(now_ns);
    s.closeRefused(now_ns);
    for (0..max_clients) |i| if (s.clients[i] != null) s.serve(i, handler);
    for (0..max_clients) |i| {
        s.noteGone(i, handler);
        if (s.clients[i]) |cl| if (cl.dead) s.drop(i);
    }
}

fn noteGone(s: *Server, i: usize, handler: Handler) void {
    const cl = if (s.clients[i]) |*cl| cl else return;
    if (cl.gone or !(cl.dead or cl.closing or (cl.eof and !cl.lines.hasLine()))) return;
    cl.gone = true;
    handler.goneFn(handler.ctx, .{ .slot = @intCast(i), .number = cl.number });
}

fn acceptAll(s: *Server, now_ns: i96) void {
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
    }) catch unreachable;
    _ = sock.write(socket, w.buffered());
    for (&s.refused) |*slot| if (slot.* == null) {
        slot.* = .{ .socket = socket, .until_ns = now_ns + refused_ns };
        return;
    };
    sock.close(socket);
}

fn closeRefused(s: *Server, now_ns: i96) void {
    for (&s.refused) |*slot| {
        const x = slot.* orelse continue;
        var buf: [1024]u8 = undefined;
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
    cl.ram.deinit(s.gpa);
    cl.sound.deinit(s.gpa);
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
                cl.view = null;
                cl.watching = false;
                cl.joined = false;
                break;
            },
        }
    }
    const finished = cl.closing or (cl.eof and !cl.more and cl.deferred == null);
    if (finished and cl.unsent().len == 0) cl.dead = true;
}

fn takeLines(s: *Server, cl: *Client, from: Ref, handler: Handler, requests: *usize) void {
    if (cl.deferred != null or cl.closing) return;
    while (true) {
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

pub fn finish(s: *Server, ref: Ref, answer: Answer) void {
    const cl = s.find(ref) orelse return;
    const id = cl.deferred orelse return;
    s.queueReply(cl, id, answer);
    s.clearDeferred(cl);
    cl.more = true;
}

pub fn attach(s: *Server, ref: Ref, fps: f64, now_ns: i96) void {
    if (s.setFps(ref, fps, now_ns)) return;
    const cl = s.find(ref) orelse return;
    if (!cl.eof) cl.view = .{ .fps = fps, .next_ns = now_ns };
}

pub fn setFps(s: *Server, ref: Ref, fps: f64, now_ns: i96) bool {
    const cl = s.find(ref) orelse return false;
    const v = &(cl.view orelse return false);
    v.fps = fps;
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

pub fn viewing(s: *const Server, slot: usize) bool {
    const cl = if (s.clients[slot]) |*cl| cl else return false;
    return cl.view != null and !cl.dead;
}

pub fn viewers(s: *const Server) u32 {
    var n: u32 = 0;
    for (0..max_clients) |slot| n += @intFromBool(s.viewing(slot));
    return n;
}

pub fn setJoined(s: *Server, ref: Ref, joined: bool) void {
    const cl = s.find(ref) orelse return;
    cl.joined = joined and !cl.eof;
}

pub fn takesStatus(s: *const Server, ref: Ref) bool {
    const cl = if (s.clients[ref.slot]) |*cl| cl else return false;
    return cl.number == ref.number and cl.joined and !cl.dead and !cl.closing and cl.unsent().len == 0;
}

pub fn sendStatus(s: *Server, ref: Ref, status: proto.Status) void {
    if (s.takesStatus(ref)) s.queueEvent(s.find(ref).?, .{ .status = status });
}

pub fn flushAll(s: *Server) void {
    for (&s.clients) |*slot| if (slot.*) |*cl| cl.flush(s.gpa);
}

pub fn watch(s: *Server, ref: Ref) void {
    const cl = s.find(ref) orelse return;
    if (!cl.eof) cl.watching = true;
}

pub fn unwatch(s: *Server, ref: Ref) void {
    const cl = s.find(ref) orelse return;
    cl.watching = false;
}

pub fn watching(s: *Server, ref: Ref) bool {
    const cl = s.find(ref) orelse return false;
    return cl.watching and !cl.closing;
}

pub fn queueRam(s: *Server, ref: Ref, event: proto.Event) Queued {
    if (!s.watching(ref)) return .not_watching;
    const cl = s.find(ref).?;
    if (cl.ram.waiting > max_ram_waiting) {
        cl.flush(s.gpa);
        if (cl.dead) return .not_watching;
        if (cl.ram.waiting > max_ram_waiting) return .dropped;
    }
    return s.appendRam(cl, event);
}

pub fn sendSound(s: *Server, ref: Ref, sound: proto.Audio, max_waiting: usize) void {
    const cl = s.find(ref) orelse return;
    if (cl.closing or cl.eof) return;
    if (cl.sound.waiting > 0) cl.flush(s.gpa);
    if (cl.dead or cl.sound.waiting > max_waiting) return;
    if (s.appendEvent(cl, &cl.sound, .{ .audio = sound })) cl.flush(s.gpa);
}

pub fn queueLastRam(s: *Server, ref: Ref, event: proto.Event) void {
    if (s.watching(ref)) _ = s.appendRam(s.find(ref).?, event);
}

fn appendRam(s: *Server, cl: *Client, event: proto.Event) Queued {
    if (!s.appendEvent(cl, &cl.ram, event)) return .not_watching;
    cl.ram_unflushed = true;
    return .queued;
}

fn appendEvent(s: *Server, cl: *Client, counted: *EventOutput, event: proto.Event) bool {
    const start = cl.queuedEnd();
    var w = s.output(cl);
    const written = proto.writeEvent(&w.writer, event);
    cl.out = w.toArrayList();
    written catch {
        outOfMemory(cl);
        return false;
    };
    counted.add(s.gpa, start, cl.queuedEnd()) catch {
        outOfMemory(cl);
        return false;
    };
    return true;
}

pub fn flushRam(s: *Server) void {
    for (&s.clients) |*slot| if (slot.*) |*cl| {
        if (cl.ram_unflushed) cl.flush(s.gpa);
    };
}

pub fn newPicture(s: *Server) void {
    s.picture +%= 1;
}

pub fn frameDue(s: *const Server, now_ns: i96) bool {
    for (&s.clients) |*slot| if (slot.*) |*cl| {
        if (cl.eventDue(s.picture, s.game_fps)) |t| if (now_ns >= t) return true;
    };
    return false;
}

pub fn sendFrame(s: *Server, now_ns: i96, frame: ?proto.ShmFrame) void {
    for (&s.clients) |*slot| if (slot.*) |*cl| {
        const due = cl.eventDue(s.picture, s.game_fps) orelse continue;
        if (now_ns < due) continue;
        const v = &cl.view.?;
        v.seen = s.picture;
        const on_time = !v.takesEvery(s.game_fps) and now_ns - due < v.period();
        v.next_ns = v.period() + if (on_time) due else now_ns;
        s.queueEvent(cl, .{ .frame = frame orelse continue });
        cl.event_end = cl.queuedEnd();
    };
}

pub fn farewell(s: *Server, io: Io, exit: proto.Exit, patience: Io.Duration) void {
    for (&s.clients) |*slot| if (slot.*) |*cl| {
        if ((cl.view != null or cl.watching or cl.joined) and !cl.dead and !cl.closing) s.queueEvent(cl, .{ .exit = exit });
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

fn output(s: *Server, cl: *Client) Io.Writer.Allocating {
    const left = cl.unsent().len;
    if (cl.out_start > 0 and cl.out_start >= left) {
        @memmove(cl.out.items[0..left], cl.out.items[cl.out_start..]);
        cl.out.items.len = left;
        cl.out_start = 0;
    }
    return .fromArrayList(s.gpa, &cl.out);
}

fn queued(s: *Server, cl: *Client, w: *Io.Writer.Allocating, written: Io.Writer.Error!void) void {
    cl.out = w.toArrayList();
    written catch return outOfMemory(cl);
    cl.flush(s.gpa);
    if (cl.dead) return;
    if (cl.unsent().len - cl.ram.waiting - cl.sound.waiting > proto.max_output) {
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

const testing = std.testing;
const wait = @import("../testing/wait.zig");
const logs = @import("../testing/logs.zig");
const tmp_paths = @import("../testing/tmp.zig");
const Events = @import("../play/Events.zig");

const Fixture = struct {
    tmp: testing.TmpDir,
    path_buf: tmp_paths.PathBuf = undefined,
    path: []const u8 = undefined,
    server: Server = undefined,
    loop: TestClient.Loop = undefined,
    now: i96 = 0,
    handled: usize = 0,
    stepping: ?Ref = null,
    gone: std.ArrayList(u32) = .empty,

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
        f.gone.deinit(testing.allocator);
        f.tmp.cleanup();
    }

    fn noteGoneClient(ctx: *anyopaque, who: Ref) void {
        const f: *Fixture = @ptrCast(@alignCast(ctx));
        f.gone.append(testing.allocator, who.number) catch @panic("out of memory");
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
        f.server.service(f.now, .{ .ctx = f, .handleFn = answer, .goneFn = noteGoneClient });
    }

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

    fn watch(f: *Fixture, t: *const TestClient) Ref {
        const ref = f.refOf(t.number);
        f.server.watch(ref);
        return ref;
    }

    fn refOf(f: *Fixture, number: u32) Ref {
        for (&f.server.clients, 0..) |*slot, i| if (slot.*) |*cl| if (cl.number == number) return .{ .slot = @intCast(i), .number = number };
        unreachable;
    }

    fn find(f: *Fixture, number: u32) ?*Client {
        for (&f.server.clients) |*slot| if (slot.*) |*cl| if (cl.number == number) return cl;
        return null;
    }
};

const TestClient = @import("../testing/ControlClient.zig");
const hello = TestClient.hello;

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
    try b.send("{\"id\":1,\"cmd\":\"pause\"}\n");
    try b.expect("{\"id\":1,\"ok\":true");
    try testing.expectEqual(2, f.handled);
    try testing.expectEqual(null, f.server.nextDeadline());

    f.server.finish(f.stepping.?, .{ .ok = .{ .step = .{ .frame = 5 } } });
    try testing.expectEqual(0, f.server.nextDeadline());
    try a.expect("{\"id\":\"s\",\"ok\":true,\"result\":{\"frame\":5}}");
    try a.expect("{\"id\":2,\"ok\":true");
    try testing.expectEqual(null, f.server.nextDeadline());
    f.server.finish(f.stepping.?, .{ .ok = .{ .step = .{ .frame = 6 } } });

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
    try testing.expectEqualSlices(u32, &.{a.number}, f.gone.items);
    f.server.finish(f.stepping.?, .{ .ok = .{ .step = .{ .frame = 5 } } });
    while (f.find(a.number) != null) {
        f.service();
        if (f.find(a.number) != null) try d.tick();
    }
    var b = try f.client();
    defer b.close();
    try testing.expectEqual(f.stepping.?.slot, 0);
    f.server.attach(f.stepping.?, 60, f.now);
    try testing.expectEqual(0, f.server.viewers());
    try testing.expectEqual(1, f.gone.items.len);

    if (is_windows) return;
    var h = try f.client();
    defer h.close();
    try h.send("{\"id\":1,\"cmd\":\"step\",\"n\":5}\n{\"id\":2,\"cmd\":\"pause\"}\n");
    try testing.expectEqual(0, c.shutdown(h.socket, c.SHUT.WR));
    const half: wait.Deadline = .start(testing.io, "the half-close to be noticed");
    while (f.stepping.?.number != h.number or !f.find(h.number).?.eof) {
        f.service();
        try half.tick();
    }
    try testing.expectEqual(1, f.gone.items.len);
    f.server.finish(f.stepping.?, .{ .ok = .{ .step = .{ .frame = 5 } } });
    try h.expect("{\"id\":1,\"ok\":true");
    try h.expect("{\"id\":2,\"ok\":true");
    try h.expectClosed();
    try testing.expectEqualSlices(u32, &.{ a.number, h.number }, f.gone.items);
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

    const d: wait.Deadline = .start(testing.io, "the client to be disconnected");
    while (f.find(a.number)) |cl| {
        try testing.expect(cl.unsent().len <= proto.max_output);
        const read_ram = "{\"id\":1,\"cmd\":\"read_ram\",\"space\":\"system_ram\",\"addr\":0,\"len\":1048576}\n";
        if (!cl.more) a.send(read_ram ++ read_ram) catch {};
        const behind_on_reading = cl.unsent().len > 0;
        const before = f.handled;
        f.service();
        if (behind_on_reading) try testing.expect(f.handled <= before + 1);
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
    try testing.expect(f.server.frameDue(f.now));
    f.server.sendFrame(f.now, testFrame(0));
    try a.expect("{\"event\":\"frame\"");
    f.now += 10 * std.time.ns_per_s;
    try testing.expect(!f.server.frameDue(f.now));
    try testing.expectEqual(null, f.server.nextDeadline());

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
    try testing.expectEqual(f.now + 3900 * std.time.ns_per_ms, f.server.nextDeadline().?);
    try testing.expect(f.server.setFps(ref, 100, f.now));
    try testing.expectEqual(f.now + 10 * std.time.ns_per_ms, f.server.nextDeadline().?);

    f.server.detach(ref);
    try testing.expect(!f.server.attached(ref));
    try testing.expect(!f.server.setFps(ref, 10, f.now));
    try testing.expect(!f.server.frameDue(f.now + std.time.ns_per_s));
}

test "a client at the game's rate or above gets every frame, whenever it attached" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var a = try f.client();
    defer a.close();
    try sendAttach(&a, "60");
    const ref = f.refOf(a.number);
    const ntsc = 60.09881389744051;
    const frames = 300;
    for ([_]struct { fps: f64, game_fps: ?f64, ran_fps: f64, every: bool }{
        .{ .fps = ntsc, .game_fps = ntsc, .ran_fps = ntsc, .every = true },
        .{ .fps = 60, .game_fps = ntsc, .ran_fps = ntsc, .every = true },
        .{ .fps = 240, .game_fps = ntsc, .ran_fps = ntsc, .every = true },
        .{ .fps = 60, .game_fps = ntsc / 2.0, .ran_fps = ntsc / 2.0, .every = true },
        .{ .fps = 59, .game_fps = ntsc, .ran_fps = ntsc, .every = false },
        .{ .fps = 30, .game_fps = ntsc, .ran_fps = ntsc, .every = false },
        .{ .fps = 60, .game_fps = ntsc * 2.0, .ran_fps = ntsc * 2.0, .every = false },
        .{ .fps = 60, .game_fps = null, .ran_fps = 2000, .every = false },
    }) |case| for (0..8) |phase| {
        errdefer std.debug.print("{any}, phase {d}\n", .{ case, phase });
        const frame_ns = std.time.ns_per_s / case.ran_fps;
        const start = f.now + std.time.ns_per_s;
        f.server.game_fps = case.game_fps;
        f.server.detach(ref);
        f.server.attach(ref, case.fps, start - @as(i96, @trunc(frame_ns * @as(f64, @floatFromInt(phase)) / 8)));
        var sent: usize = 0;
        for (0..frames) |n| {
            f.now = start + @as(i96, @trunc(frame_ns * @as(f64, @floatFromInt(n))));
            f.server.newPicture();
            const due = f.server.frameDue(f.now);
            try testing.expectEqual(due, f.server.nextDeadline().? <= f.now);
            if (!due) continue;
            f.server.sendFrame(f.now, testFrame(n));
            try a.expect("\"event\":\"frame\"");
            sent += 1;
        }
        const limited: usize = @trunc(frames * case.fps / case.ran_fps);
        if (case.every) try testing.expectEqual(frames, sent) else try testing.expect(sent < frames and sent + 1 >= limited and sent <= limited + 2);
    };

    f.server.game_fps = ntsc;
    for (0..frames) |n| {
        f.now += std.time.ns_per_s / 61;
        f.server.newPicture();
        f.server.sendFrame(f.now, testFrame(n));
        try a.expect("\"event\":\"frame\"");
    }
    f.server.game_fps = ntsc * 2.0;
    f.server.newPicture();
    try testing.expectEqual(f.now + std.time.ns_per_s / 60, f.server.nextDeadline().?);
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

fn receive(t: *TestClient, max: usize) !void {
    const room = try t.lines.space(testing.allocator, max);
    switch (sock.read(t.socket, room[0..max])) {
        .n => |n| {
            t.lines.filled(n);
            t.got += n;
        },
        else => return error.CantReceive,
    }
}

fn expectFrames(t: *TestClient, first: u64, last: u64) !void {
    for (first..last + 1) |n| {
        var buf: [32]u8 = undefined;
        try t.expect(try std.mem.print(&buf, "\"frame\":{d},", .{n}));
    }
}

test "ram events: sent together, and dropped only while more than 1 MiB of them waits" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var a = try f.client();
    defer a.close();
    const cl = f.find(a.number).?;
    try testing.expectEqual(.not_watching, f.server.queueRam(f.refOf(a.number), .{ .frame = testFrame(1) }));
    const ref = f.watch(&a);
    try testing.expectEqual(0, f.server.viewers());

    const sent = cl.sent;
    for (1..4) |n| try testing.expectEqual(.queued, f.server.queueRam(ref, .{ .frame = testFrame(n) }));
    try testing.expectEqual(sent, cl.sent);
    try testing.expectEqual(cl.unsent().len, cl.ram.waiting);
    f.server.flushRam();
    try testing.expectEqual(0, cl.unsent().len);
    try testing.expectEqual(0, cl.ram.waiting);

    var n: u64 = 4;
    while (true) : (n += 1) {
        const before = cl.ram.waiting;
        switch (f.server.queueRam(ref, .{ .frame = testFrame(n) })) {
            .queued => if (before <= max_ram_waiting) try testing.expect(cl.ram.waiting > before),
            .dropped => {
                try testing.expect(cl.ram.waiting > max_ram_waiting);
                break;
            },
            .not_watching => return error.TestUnexpectedResult,
        }
    }
    try testing.expectEqual(.dropped, f.server.queueRam(ref, .{ .frame = testFrame(n) }));
    while (cl.ram.waiting > max_ram_waiting) {
        try receive(&a, read_chunk);
        if (f.server.queueRam(ref, .{ .frame = testFrame(n) }) == .queued) break;
    }
    try expectFrames(&a, 1, n);
    try testing.expectEqual(0, cl.ram.waiting);
    try testing.expectEqual(.queued, f.server.queueRam(ref, .{ .frame = testFrame(n + 1) }));
    try expectFrames(&a, n + 1, n + 1);

    f.server.unwatch(ref);
    try testing.expectEqual(.not_watching, f.server.queueRam(ref, .{ .frame = testFrame(n) }));
}

test "ram events: large replies in between cause no drops, and still count for themselves" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var a = try f.client();
    defer a.close();
    const ref = f.watch(&a);
    const cl = f.find(a.number).?;
    f.handled = 0;
    const read_ram = "{\"id\":1,\"cmd\":\"read_ram\",\"space\":\"system_ram\",\"addr\":0,\"len\":1048576}\n";
    for (1..4) |n| {
        try testing.expectEqual(.queued, f.server.queueRam(ref, .{ .frame = testFrame(n) }));
        try a.send(read_ram);
        try f.serveUntilHandled(n);
    }
    try testing.expectEqual(.queued, f.server.queueRam(ref, .{ .frame = testFrame(4) }));
    try testing.expect(cl.unsent().len > 2 * max_ram_waiting);
    try testing.expect(cl.ram.waiting < 1000);
    for (1..4) |n| {
        try expectFrames(&a, n, n);
        try a.expect("\"ok\":true");
    }
    try expectFrames(&a, 4, 4);

    while (f.server.queueRam(ref, .{ .frame = testFrame(5) }) == .queued) {}
    f.handled = 0;
    var replies: usize = 0;
    const d: wait.Deadline = .start(testing.io, "the client to be disconnected");
    while (f.find(a.number)) |x| {
        try testing.expect(x.ram.waiting > max_ram_waiting - read_chunk);
        replies = x.unsent().len - x.ram.waiting;
        try testing.expect(replies <= proto.max_output);
        if (!x.more) a.send(read_ram ++ read_ram) catch {};
        f.service();
        if (d.expired()) return error.TestTimeout;
    }
    try testing.expect(replies > proto.max_output - 2 * proto.max_ram);
    try testing.expectEqual(.not_watching, f.server.queueRam(ref, .{ .frame = testFrame(6) }));
}

test "ram events: any mix of output and partial sends keeps the bytes in order, and the count right" {
    const gpa = testing.allocator;
    const Piece = struct { start: u64, end: u64, ram: bool };
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var a = try f.client();
    defer a.close();
    const ref = f.watch(&a);
    const cl = f.find(a.number).?;
    const base = cl.sent;
    try testing.expectEqual(base, a.got);

    var want: Io.Writer.Allocating = .init(gpa);
    defer want.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    var pieces: std.ArrayList(Piece) = .empty;
    defer pieces.deinit(gpa);
    const data = try gpa.alloc(u8, 200_000);
    defer gpa.free(data);
    var prng: std.Random.DefaultPrng = .init(29);
    const random = prng.random();
    random.bytes(data);

    for (0..5000) |n| {
        const start = base + want.written().len;
        switch (random.uintLessThan(u8, 100)) {
            0...69 => {
                const event: proto.Event = .{ .frame = testFrame(n) };
                if (f.server.queueRam(ref, event) == .queued) try proto.writeEvent(&want.writer, event);
            },
            70...72 => if (cl.unsent().len < proto.max_output / 2) {
                const answer: Answer = .{ .ok = .{ .read_ram = .{ .frame = n, .data = .{ .bytes = data[0..random.uintAtMost(usize, data.len)] } } } };
                f.server.queueReply(cl, .{ .integer = 1 }, answer);
                try proto.writeReply(&want.writer, .{ .integer = 1 }, answer.ok);
            },
            73...79 => f.server.flushRam(),
            else => {
                var buf: [40_000]u8 = undefined;
                if (cl.sent > base + got.items.len) switch (sock.read(a.socket, buf[0..random.intRangeAtMost(usize, 1, buf.len)])) {
                    .n => |len| try got.appendSlice(gpa, buf[0..len]),
                    else => return error.CantReceive,
                };
            },
        }
        const end = base + want.written().len;
        if (end > start) try pieces.append(gpa, .{ .start = start, .end = end, .ram = std.mem.startsWith(u8, want.written()[@intCast(start - base)..], "{\"event\"") });
        try testing.expectEqual(end, cl.queuedEnd());
        var waiting: u64 = 0;
        for (pieces.items) |p| {
            if (p.ram) waiting += p.end - std.math.clamp(cl.sent, p.start, p.end);
        }
        try testing.expectEqual(waiting, cl.ram.waiting);
    }
    while (got.items.len < want.written().len) {
        cl.flush(gpa);
        try testing.expect(!cl.dead);
        var buf: [40_000]u8 = undefined;
        switch (sock.read(a.socket, &buf)) {
            .n => |len| try got.appendSlice(gpa, buf[0..len]),
            else => return error.CantReceive,
        }
    }
    try testing.expect(std.mem.eql(u8, want.written(), got.items));
    try testing.expectEqual(0, cl.ram.waiting);
    try testing.expectEqual(0, cl.ram.spans.len);
}

fn testSound(n: u64, bytes: []const u8) proto.Audio {
    return .{ .frame = n, .position = n * 800, .sample_rate = 48000, .data = .{ .bytes = bytes } };
}

test "sound: dropped beyond its own limit, and never a reason to disconnect" {
    const max_waiting = 64_000;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var a = try f.client();
    defer a.close();
    const ref = f.refOf(a.number);
    const cl = f.find(a.number).?;
    const samples: [3200]u8 = @splat(1);
    const one_event = 4500;

    var n: u64 = 1;
    while (cl.sound.waiting <= max_waiting) : (n += 1) f.server.sendSound(ref, testSound(n, &samples), max_waiting);
    const full = cl.queuedEnd();
    for (0..5000) |k| f.server.sendSound(ref, testSound(n + k, &samples), max_waiting);
    try testing.expectEqual(full, cl.queuedEnd());
    try testing.expect(cl.sound.waiting <= max_waiting + one_event);
    try testing.expectEqual(cl.unsent().len, cl.sound.waiting);
    f.service();
    try testing.expect(f.find(a.number) != null);

    try expectFrames(&a, 1, n - 1);
    try testing.expectEqual(0, cl.sound.waiting);
    f.server.sendSound(ref, testSound(9000, &samples), max_waiting);
    try a.expect("\"frame\":9000,\"position\":7200000,");
}

test "a watch ends when the client stops sending, or is being disconnected" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var a = try f.client();
    defer a.close();
    const ref = f.watch(&a);
    try testing.expect(f.server.watching(ref));
    f.find(a.number).?.closing = true;
    try testing.expect(!f.server.watching(ref));
    try testing.expectEqual(.not_watching, f.server.queueRam(ref, .{ .frame = testFrame(1) }));
    try a.expectClosed();

    if (is_windows) return;
    var h = try f.client();
    defer h.close();
    const half = f.watch(&h);
    try testing.expectEqual(.queued, f.server.queueRam(half, .{ .frame = testFrame(2) }));
    try testing.expectEqual(0, c.shutdown(h.socket, c.SHUT.WR));
    const d: wait.Deadline = .start(testing.io, "the end of the watch");
    while (f.server.watching(half)) {
        f.service();
        if (f.server.watching(half)) try d.tick();
    }
    try testing.expectEqual(.not_watching, f.server.queueRam(half, .{ .frame = testFrame(3) }));
    f.server.watch(half);
    try testing.expect(!f.server.watching(half));
    try h.expect("\"frame\":2,");
    try h.expectClosed();
}

test "farewell: a watcher that is gone with events waiting is no trouble" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var a = try f.client();
    const ref = f.watch(&a);
    while (f.server.queueRam(ref, .{ .frame = testFrame(1) }) == .queued) {}
    a.close();
    f.server.farewell(testing.io, .{ .reason = .kill, .frame = 1 }, wait.default_timeout);
    try testing.expect(f.find(a.number).?.dead);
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
    var watcher = try f.client();
    defer watcher.close();
    const ref = f.watch(&watcher);
    try testing.expectEqual(.queued, f.server.queueRam(ref, .{ .frame = testFrame(5) }));
    var stuck = try f.client();
    defer stuck.close();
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
    try watcher.expect("\"frame\":5,");
    try watcher.expect("{\"event\":\"exit\",\"reason\":\"frame_limit\",\"frame\":5}");
    try watcher.expectClosed();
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
        fn turn(fx: *Fixture, e: *Events) !void {
            const w = try e.wait(null);
            fx.now = Io.Clock.awake.now(testing.io).nanoseconds;
            if (w.control) fx.service();
        }
    };

    const socket = try sock.connect(f.path, wait.default_timeout);
    var open = true;
    defer if (open) sock.close(socket);
    while (f.server.connections == 0) try Loop.turn(&f, &ev);
    try testing.expect(sock.write(socket, hello ++ "{\"id\":1,\"cmd\":\"attach\",\"fps\":20}\n") == .n);
    while (f.server.viewers() == 0) try Loop.turn(&f, &ev);

    f.server.sendFrame(f.now, testFrame(1));
    f.server.newPicture();
    const due = f.server.nextDeadline().?;
    while (!f.server.frameDue(f.now)) try Loop.turn(&f, &ev);
    try testing.expect(f.now >= due);
    f.server.sendFrame(f.now, testFrame(2));

    sock.close(socket);
    open = false;
    while (f.server.viewers() > 0) try Loop.turn(&f, &ev);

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
    for (0..1000) |i| {
        if (f.server.dueForPoll(@as(i96, @intCast(i)) * 10 * std.time.ns_per_us)) polls += 1;
    }
    try testing.expectEqual(10, polls);
}
