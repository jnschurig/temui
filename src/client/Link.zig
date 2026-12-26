const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sock = @import("../control/sock.zig");
const proto = @import("../control/proto.zig");
const registry = @import("../control/registry.zig");
const LineBuf = @import("../control/LineBuf.zig");
const term_text = @import("../term/text.zig");

const is_windows = builtin.os.tag == .windows;
const c = std.c;
const win = std.os.windows;
const log = std.log.scoped(.client);

const Link = @This();

const read_chunk = 64 * 1024;
const pass_bytes = 1024 * 1024;
const keep_capacity = 256 * 1024;
const redial_ns = 10 * std.time.ns_per_ms;

pub const End = union(enum) {
    exit: proto.Exit,
    lost,
    garbled,
    busy,
    other_protocol,
    unresponsive,
    refused,
    cant_connect: sock.Error,
};

pub const Ticket = i64;

pub const Reply = struct {
    ticket: Ticket,
    cmd: proto.Command,
    result: Result,

    pub const Result = union(enum) {
        ok: proto.Result,
        failed: proto.Refusal,
    };
};

pub const Delivery = union(enum) {
    reply: Reply,
    event: proto.Event,
    ended: End,
};

const Asked = struct { ticket: Ticket, cmd: proto.Command };

gpa: Allocator,
arena: std.heap.ArenaAllocator,
ready: sock.Ready,
path: []const u8,
socket: ?sock.Handle = null,
connected: bool = false,
greeted: bool = false,
redial_at: i96,
give_up_at: i96,
lines: LineBuf = .init(proto.max_output),
more: bool = false,
received: u64 = 0,
out: std.ArrayList(u8) = .empty,
out_start: usize = 0,
unwritable: bool = false,
asked: std.Deque(Asked) = .empty,
last_ticket: Ticket = 0,
exit: ?proto.Exit = null,
end: ?End = null,
told: bool = false,

pub fn open(gpa: Allocator, meta: *const registry.Metadata, timeout: Io.Duration, now: i96) error{ OutOfMemory, SystemResources }!Link {
    const path = try gpa.dupe(u8, meta.socket);
    errdefer gpa.free(path);
    var l: Link = .{
        .gpa = gpa,
        .arena = .init(gpa),
        .ready = try .init(),
        .path = path,
        .redial_at = now,
        .give_up_at = now + timeout.nanoseconds,
    };
    errdefer l.ready.deinit();
    if (meta.protocol != proto.version) {
        l.end = .other_protocol;
        return l;
    }
    errdefer l.out.deinit(gpa);
    errdefer l.asked.deinit(gpa);
    _ = try l.request(.{ .hello = .{ .protocol = proto.version, .client = "temui" } });
    if (sock.dial(path, l.ready)) |s| l.socket = s else |err| l.end = .{ .cant_connect = err };
    return l;
}

pub fn deinit(l: *Link) void {
    if (l.socket) |s| sock.close(s);
    l.ready.deinit();
    l.lines.deinit(l.gpa);
    l.out.deinit(l.gpa);
    l.asked.deinit(l.gpa);
    l.arena.deinit();
    l.gpa.free(l.path);
    l.* = undefined;
}

pub fn request(l: *Link, args: proto.Args) Allocator.Error!Ticket {
    l.last_ticket += 1;
    if (l.end != null) return l.last_ticket;
    const before = l.out.items.len;
    errdefer l.out.items.len = before;
    var w: Io.Writer.Allocating = .fromArrayList(l.gpa, &l.out);
    const written = proto.writeRequest(&w.writer, .{ .id = .{ .integer = l.last_ticket }, .args = args });
    l.out = w.toArrayList();
    written catch return error.OutOfMemory;
    try l.asked.pushBack(l.gpa, .{ .ticket = l.last_ticket, .cmd = args });
    l.flush();
    return l.last_ticket;
}

pub fn hangUp(l: *Link, why: End) void {
    if (l.end != null) return;
    l.end = why;
    if (l.socket) |s| sock.close(s);
    l.socket = null;
}

pub fn unsent(l: *const Link) usize {
    return if (l.end != null or l.unwritable) 0 else l.out.items.len - l.out_start;
}

pub fn pollFd(l: *const Link) ?c.pollfd {
    if (!l.connected) return null;
    const events: i16 = if (l.unsent() > 0) c.POLL.IN | c.POLL.OUT else c.POLL.IN;
    return .{ .fd = l.socket orelse return null, .events = events, .revents = 0 };
}

pub fn waitEvent(l: *const Link) ?win.HANDLE {
    return if (l.socket != null) l.ready.event else null;
}

pub fn nextDeadline(l: *const Link) ?i96 {
    if (l.told) return null;
    if (l.end != null or l.more or l.lines.hasLine()) return 0;
    if (l.greeted) return null;
    return if (l.connected or is_windows) l.give_up_at else @min(l.redial_at, l.give_up_at);
}

pub fn service(l: *Link, now: i96) void {
    l.ready.reset();
    const s = l.socket orelse return;
    if (!l.connected) {
        l.connected = sock.dialed(s, l.path) catch |err| return l.hangUp(.{ .cant_connect = err });
        l.redial_at = now + redial_ns;
    }
    if (l.connected) {
        l.flush();
        l.fill(s) catch return l.hangUp(.lost);
    }
    if (!l.greeted and now >= l.give_up_at and !l.lines.hasLine()) l.hangUp(.unresponsive);
}

fn flush(l: *Link) void {
    if (!l.connected or l.unwritable) return;
    const s = l.socket orelse return;
    while (l.unsent() > 0) switch (sock.write(s, l.out.items[l.out_start..])) {
        .n => |n| l.out_start += n,
        .would_block => return l.compact(),
        .closed => {
            l.unwritable = true;
            break;
        },
    };
    l.out_start = 0;
    if (l.out.capacity > keep_capacity) l.out.clearAndFree(l.gpa) else l.out.clearRetainingCapacity();
}

fn compact(l: *Link) void {
    const left = l.out.items.len - l.out_start;
    if (l.out_start < left) return;
    @memmove(l.out.items[0..left], l.out.items[l.out_start..]);
    l.out.items.len = left;
    l.out_start = 0;
}

fn fill(l: *Link, s: sock.Handle) (Allocator.Error || error{Closed})!void {
    var bytes: usize = 0;
    l.more = false;
    while (bytes < pass_bytes) switch (sock.read(s, try l.lines.space(l.gpa, read_chunk))) {
        .n => |n| {
            l.lines.filled(n);
            bytes += n;
            l.received += n;
        },
        .would_block => return,
        .closed => return error.Closed,
    };
    l.more = true;
}

pub fn next(l: *Link) Allocator.Error!?Delivery {
    if (l.told) return null;
    _ = l.arena.reset(.{ .retain_with_limit = keep_capacity });
    const arena = l.arena.allocator();
    while (l.lines.next() catch return l.giveUp(.garbled)) |line| {
        const message = proto.parseMessage(arena, line) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.BadMessage => return l.giveUpOn(line),
        };
        switch (message) {
            .event => |e| {
                if (e == .exit) l.exit = e.exit;
                return .{ .event = e };
            },
            .unknown_event => |name| log.debug("unknown event '{f}'", .{term_text.escaped(term_text.utf8Cut(name, 64))}),
            .reply => |r| {
                const asked = l.take(r.id) orelse {
                    if (r.outcome == .failed and r.outcome.failed.known() == .too_many_clients) return l.giveUp(.busy);
                    return l.giveUpOn(line);
                };
                const result: Reply.Result = switch (r.outcome) {
                    .failed => |f| .{ .failed = f },
                    .ok => |v| .{ .ok = typed(arena, asked.cmd, v) catch |err| switch (err) {
                        error.OutOfMemory => |e| return e,
                        error.BadMessage => return l.giveUpOn(line),
                    } },
                };
                if (asked.cmd == .hello) {
                    if (result == .failed) return if (result.failed.known() == .unsupported_protocol) l.giveUp(.other_protocol) else l.giveUpOn(line);
                    l.greeted = true;
                }
                return .{ .reply = .{ .ticket = asked.ticket, .cmd = asked.cmd, .result = result } };
            },
        }
    }
    const end = l.end orelse return null;
    l.told = true;
    return .{ .ended = if (l.exit) |e| .{ .exit = e } else end };
}

fn typed(arena: Allocator, cmd: proto.Command, v: std.json.Value) proto.MessageError!proto.Result {
    switch (cmd) {
        inline else => |t| return @unionInit(proto.Result, @tagName(t), try proto.parseResult(t, arena, v)),
    }
}

fn take(l: *Link, id: ?proto.Id) ?Asked {
    if (id == null or id.? != .integer) return null;
    for (0..l.asked.len) |i| {
        if (l.asked.at(i).ticket != id.?.integer) continue;
        const found = l.asked.at(i);
        var j = i;
        while (j > 0) : (j -= 1) l.asked.atPtr(j).* = l.asked.at(j - 1);
        _ = l.asked.popFront();
        return found;
    }
    return null;
}

fn giveUp(l: *Link, why: End) Delivery {
    l.hangUp(why);
    l.told = true;
    return .{ .ended = why };
}

fn giveUpOn(l: *Link, line: []const u8) Delivery {
    log.warn("the session sent something unexpected: {f}", .{term_text.escaped(term_text.utf8Cut(line, 200))});
    return l.giveUp(.garbled);
}

const testing = std.testing;
const wait = @import("../testing/wait.zig");
const logs = @import("../testing/logs.zig");
const Peer = @import("../testing/Peer.zig");
const Server = @import("../control/Server.zig");
const Events = @import("../play/Events.zig");

const hello_reply = "{\"id\":1,\"ok\":true,\"result\":{\"protocol\":1,\"temui\":\"9\",\"instance\":{\"id\":\"abcdef\",\"pid\":7,\"kind\":\"run\",\"protocol\":1,\"temui\":\"9\",\"rom\":\"/a\",\"core\":\"c\",\"started\":1,\"socket\":\"s\"},\"commands\":[\"hello\"],\"later\":{}}}\n";

const Pair = struct {
    p: Peer,
    l: Link,

    fn init(f: *Pair) !void {
        try f.p.init();
        errdefer f.p.deinit();
        f.l = try .open(testing.allocator, &f.p.meta(), wait.default_timeout, 0);
        errdefer f.l.deinit();
        try f.p.accept(&f.l);
    }

    fn deinit(f: *Pair) void {
        f.l.deinit();
        f.p.deinit();
    }

    fn greet(f: *Pair) !void {
        try f.p.expect(&f.l, "{\"id\":1,\"cmd\":\"hello\",\"protocol\":1,\"client\":\"temui\"}");
        try f.p.say(&f.l, hello_reply);
        try testing.expectEqualStrings("9", (try f.l.next()).?.reply.result.ok.hello.temui);
        try testing.expect(f.l.greeted);
    }

    fn untilEnd(f: *Pair) !End {
        const d: wait.Deadline = .start(testing.io, "the link's end");
        while (true) {
            f.l.service(0);
            while (try f.l.next()) |x| if (x == .ended) return x.ended;
            try d.tick();
        }
    }
};

test "a line in pieces, several in one, and events between replies, all in order" {
    var f: Pair = undefined;
    try f.init();
    defer f.deinit();
    try f.greet();
    const a = try f.l.request(.{ .pause = .{} });
    const b = try f.l.request(.{ .set_speed = .{ .step = .faster } });
    try f.p.expect(&f.l, "{\"id\":2,\"cmd\":\"pause\"}");
    try f.p.expect(&f.l, "{\"id\":3,\"cmd\":\"set_speed\"");
    try f.p.say(&f.l, "{\"event\":\"exit\",\"reason\":\"kill\",\"fra");
    try testing.expectEqual(null, try f.l.next());
    try testing.expectEqual(null, f.l.nextDeadline());
    try f.p.say(&f.l, "me\":1}\n{\"id\":3,\"ok\":true,\"result\":{\"speed\":2}}\n{\"event\":\"frame\",\"frame\":4,\"width\":1,\"height\":1,\"slot\":0,\"seq\":2}\n{\"id\":2,\"ok\":false,\"error\":{\"code\":\"new_code\",\"message\":\"m\"}}\n{");
    try testing.expectEqual(1, (try f.l.next()).?.event.exit.frame);
    const second = (try f.l.next()).?.reply;
    try testing.expectEqual(b, second.ticket);
    try testing.expectEqual(2, second.result.ok.set_speed.speed.value.x);
    try testing.expectEqual(0, f.l.nextDeadline().?);
    try testing.expectEqual(4, (try f.l.next()).?.event.frame.frame);
    const first = (try f.l.next()).?.reply;
    try testing.expectEqual(a, first.ticket);
    try testing.expectEqual(proto.Command.pause, first.cmd);
    try testing.expectEqual(null, first.result.failed.known());
    try testing.expectEqual(null, try f.l.next());
}

test "unknown events and fields are ignored" {
    var f: Pair = undefined;
    try f.init();
    defer f.deinit();
    try f.greet();
    _ = try f.l.request(.{ .pause = .{} });
    try f.p.say(&f.l, "{\"event\":\"later\",\"x\":[1,{}]}\n{\"id\":2,\"ok\":true,\"later\":1,\"result\":{\"frame\":3,\"later\":2}}\n");
    try testing.expectEqual(3, (try f.l.next()).?.reply.result.ok.pause.frame);
}

test "a connection that is lost, after its exit event or without one" {
    for ([_]bool{ false, true }) |exits| {
        var f: Pair = undefined;
        try f.init();
        defer f.deinit();
        try f.greet();
        if (exits) try f.p.say(&f.l, "{\"event\":\"exit\",\"reason\":\"frame_limit\",\"frame\":8}\n");
        _ = try f.l.request(.{ .pause = .{} });
        f.p.hangUp();
        const end = try f.untilEnd();
        if (exits) try testing.expectEqual(End{ .exit = .{ .reason = .frame_limit, .frame = 8 } }, end) else try testing.expectEqual(End.lost, end);
        try testing.expectEqual(null, try f.l.next());
        try testing.expectEqual(null, f.l.nextDeadline());
        if (is_windows) try testing.expectEqual(null, f.l.waitEvent()) else try testing.expectEqual(null, f.l.pollFd());
        _ = try f.l.request(.{ .pause = .{} });
        try testing.expectEqual(0, f.l.unsent());
    }
}

test "what the session said before it was gone is still read when it can't be written to" {
    var f: Pair = undefined;
    try f.init();
    defer f.deinit();
    try f.greet();
    const line = "{\"event\":\"exit\",\"reason\":\"quit\",\"frame\":8}\n";
    try testing.expectEqual(sock.Transfer{ .n = line.len }, sock.write(f.p.socket.?, line));
    f.p.hangUp();
    if (!is_windows) {
        _ = try f.l.request(.{ .pause = .{} });
        try testing.expect(f.l.unwritable);
    }
    try testing.expectEqual(proto.ExitReason.quit, (try f.untilEnd()).exit.reason);
}

test "nonsense, a reply to nothing and a refused handshake end the link" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    for ([_]struct { []const u8, End }{
        .{ "nonsense\n", .garbled },
        .{ "{\"id\":9,\"ok\":true,\"result\":{}}\n", .garbled },
        .{ "{\"id\":1,\"ok\":true,\"result\":{}}\n", .garbled },
        .{ "{\"id\":null,\"ok\":false,\"error\":{\"code\":\"too_many_clients\",\"message\":\"m\"}}\n", .busy },
        .{ "{\"id\":1,\"ok\":false,\"error\":{\"code\":\"unsupported_protocol\",\"message\":\"m\",\"supported\":[2]}}\n", .other_protocol },
    }) |case| {
        var f: Pair = undefined;
        try f.init();
        defer f.deinit();
        try f.p.say(&f.l, case[0]);
        try testing.expectEqual(case[1], (try f.l.next()).?.ended);
        try testing.expectEqual(null, try f.l.next());
        try testing.expectEqual(null, f.l.socket);
    }
}

test "a session that never answers, one that isn't there, and one of another version" {
    var f: Pair = undefined;
    try f.init();
    defer f.deinit();
    const at = f.l.nextDeadline().?;
    try testing.expectEqual(@as(i96, wait.default_timeout.nanoseconds), at);
    f.l.service(at - 1);
    try testing.expectEqual(null, try f.l.next());
    f.l.service(at);
    try testing.expectEqual(End.unresponsive, (try f.l.next()).?.ended);

    var meta = f.p.meta();
    meta.protocol += 1;
    var other: Link = try .open(testing.allocator, &meta, wait.default_timeout, 0);
    defer other.deinit();
    try testing.expectEqual(0, other.nextDeadline().?);
    try testing.expectEqual(End.other_protocol, (try other.next()).?.ended);

    f.p.hangUp();
    sock.close(f.p.listener.?);
    f.p.listener = null;
    var gone: Link = try .open(testing.allocator, &f.p.meta(), wait.default_timeout, 0);
    defer gone.deinit();
    const d: wait.Deadline = .start(testing.io, "the connection to fail");
    const end = while (true) {
        gone.service(0);
        if (try gone.next()) |x| break x.ended;
        try d.tick();
    };
    try testing.expectEqual(error.ConnectionRefused, end.cant_connect);
}

test "requests queue while the session doesn't read, and all arrive in the end" {
    var f: Pair = undefined;
    try f.init();
    defer f.deinit();
    try f.greet();
    var n: usize = 0;
    while (f.l.unsent() < 64 * 1024) : (n += 1) _ = try f.l.request(.{ .pause = .{} });
    if (!is_windows) try testing.expect(f.l.pollFd().?.events & c.POLL.OUT != 0);
    for (0..n) |i| {
        var buf: [32]u8 = undefined;
        try f.p.expect(&f.l, try std.mem.print(&buf, "{{\"id\":{d},", .{i + 2}));
    }
    try testing.expectEqual(0, f.l.unsent());
}

const Paused = struct {
    server: Server,
    pauses: u64 = 0,

    fn answer(ctx: *anyopaque, _: Allocator, _: Server.Ref, args: proto.Args) Allocator.Error!Server.Answer {
        const s: *Paused = @ptrCast(@alignCast(ctx));
        if (args != .pause) return .{ .failed = .{ .code = .unsupported, .message = "no" } };
        s.pauses += 1;
        return .{ .ok = .{ .pause = .{ .frame = s.pauses } } };
    }

    fn gone(_: *anyopaque, _: Server.Ref) void {}

    fn service(s: *Paused) void {
        s.server.service(0, .{ .ctx = s, .handleFn = answer, .goneFn = gone });
    }
};

test "the loop's wait wakes for the link, and a real server refuses and hangs up" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: @import("../testing/tmp.zig").PathBuf = undefined;
    const path = @import("../testing/tmp.zig").tmpPath(&buf, &tmp, "s.sock");
    var s: Paused = .{ .server = try .init(testing.allocator, path) };
    var up = true;
    defer if (up) s.server.deinit();
    const now = Io.Clock.awake.now(testing.io).nanoseconds;
    var l: Link = try .open(testing.allocator, &.{ .id = "", .pid = 0, .kind = .run, .protocol = proto.version, .temui = "", .rom = "", .core = "", .started = 0, .socket = path }, wait.default_timeout, now);
    defer l.deinit();
    var ev: Events = try .init(testing.io, .{ .in = null, .out = undefined, .control = &s.server, .link = &l });
    defer ev.deinit();
    const refused = while (true) {
        if (try l.next()) |x| break x.ended;
        const w = try ev.wait(null);
        if (w.control) s.service();
        if (w.link) l.service(Io.Clock.awake.now(testing.io).nanoseconds);
    };
    try testing.expectEqual(End.garbled, refused);

    l.deinit();
    l = try .open(testing.allocator, &.{ .id = "", .pid = 0, .kind = .run, .protocol = proto.version, .temui = "", .rom = "", .core = "", .started = 0, .socket = path }, wait.default_timeout, now);
    while (!l.connected) l.service(now);
    ev.opts.control = null;
    s.server.deinit();
    up = false;
    const end = while (true) {
        if (try l.next()) |x| break x.ended;
        const w = try ev.wait(null);
        if (w.link) l.service(now);
    };
    try testing.expectEqual(End.lost, end);
}
