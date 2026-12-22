//! A client of an in-process control server, on the test's own thread: it
//! turns the server's loop until what it waits for has been sent, and only
//! then reads.

const std = @import("std");
const testing = std.testing;
const sock = @import("../control/sock.zig");
const proto = @import("../control/proto.zig");
const LineBuf = @import("../control/LineBuf.zig");
const Server = @import("../control/Server.zig");
const wait = @import("wait.zig");

const ControlClient = @This();

/// The server's side: one turn of the loop that serves it.
pub const Loop = struct {
    /// Null once it is gone: what it sent is read, then the end.
    server: ?*Server,
    ctx: *anyopaque,
    turnFn: *const fn (ctx: *anyopaque) anyerror!void,

    pub fn turn(l: *const Loop) !void {
        return l.turnFn(l.ctx);
    }
};

pub const hello = "{\"id\":0,\"cmd\":\"hello\",\"protocol\":1,\"client\":\"test\"}\n";

const read_chunk = 64 * 1024;

loop: *const Loop,
socket: sock.Handle,
/// The connection's number (`Server.connections`).
number: u32,
lines: LineBuf = .init(proto.max_output),
/// Bytes read so far.
got: u64 = 0,

/// Connects, and has the server accept it.
pub fn connect(loop: *const Loop, path: []const u8) !ControlClient {
    const server = loop.server.?;
    const before = server.connections;
    const socket = try sock.connect(path, wait.default_timeout);
    errdefer sock.close(socket);
    const d: wait.Deadline = .start(testing.io, "the connection to be accepted");
    while (server.connections == before) {
        try loop.turn();
        if (server.connections == before) try d.tick();
    }
    return .{ .loop = loop, .socket = socket, .number = server.connections };
}

/// Connected and past the handshake.
pub fn open(loop: *const Loop, path: []const u8) !ControlClient {
    var t = try connect(loop, path);
    errdefer t.close();
    try t.send(hello);
    try t.expect("\"ok\":true");
    return t;
}

pub fn close(t: *ControlClient) void {
    sock.close(t.socket);
    t.lines.deinit(testing.allocator);
}

pub fn send(t: *ControlClient, bytes: []const u8) !void {
    var left = bytes;
    while (left.len > 0) switch (sock.write(t.socket, left)) {
        .n => |n| left = left[n..],
        else => return error.CantSend,
    };
}

/// The next line, serving until it is here; null once disconnected.
pub fn line(t: *ControlClient) !?[]const u8 {
    const d: wait.Deadline = .start(testing.io, "a line from the server");
    while (true) {
        if (try t.lines.next()) |l| return l;
        if (t.loop.server) |server| {
            try t.loop.turn();
            const all_read = for (&server.clients) |*slot| {
                if (slot.*) |*cl| if (cl.number == t.number) break cl.sent <= t.got;
            } else false;
            if (all_read) {
                try d.tick();
                continue;
            }
        }
        switch (sock.read(t.socket, try t.lines.space(testing.allocator, read_chunk))) {
            .n => |n| {
                t.lines.filled(n);
                t.got += n;
            },
            .would_block => return error.TestTimeout,
            .closed => return null,
        }
    }
}

pub fn expect(t: *ControlClient, part: []const u8) !void {
    const l = try t.line() orelse return error.Disconnected;
    if (std.mem.find(u8, l, part) == null) {
        std.debug.print("no {s} in: {s}\n", .{ part, l[0..@min(l.len, 500)] });
        return error.TestUnexpectedResult;
    }
}

pub fn expectClosed(t: *ControlClient) !void {
    if (try t.line()) |l| {
        std.debug.print("expected the end, got: {s}\n", .{l[0..@min(l.len, 500)]});
        return error.TestUnexpectedResult;
    }
}

/// Sends `request` (a JSON object, without its newline) and checks that the
/// reply is exactly `reply`.
pub fn ask(t: *ControlClient, request: []const u8, reply: []const u8) !void {
    try t.send(request);
    try t.send("\n");
    try testing.expectEqualStrings(reply, try t.line() orelse return error.Disconnected);
}
