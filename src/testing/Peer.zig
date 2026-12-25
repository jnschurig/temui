const std = @import("std");
const testing = std.testing;
const sock = @import("../control/sock.zig");
const proto = @import("../control/proto.zig");
const registry = @import("../control/registry.zig");
const LineBuf = @import("../control/LineBuf.zig");
const Link = @import("../client/Link.zig");
const wait = @import("wait.zig");
const tmp_paths = @import("tmp.zig");

const Peer = @This();

tmp: testing.TmpDir,
path_buf: tmp_paths.PathBuf,
path: []const u8,
ready: sock.Ready,
listener: ?sock.Handle,
socket: ?sock.Handle,
lines: LineBuf,

pub fn init(p: *Peer) !void {
    p.* = .{
        .tmp = testing.tmpDir(.{}),
        .path_buf = undefined,
        .path = undefined,
        .ready = undefined,
        .listener = null,
        .socket = null,
        .lines = .init(proto.max_request),
    };
    errdefer p.tmp.cleanup();
    p.path = tmp_paths.tmpPath(&p.path_buf, &p.tmp, "s.sock");
    p.ready = try .init();
    errdefer p.ready.deinit();
    p.listener = try sock.listen(p.path, p.ready);
}

pub fn deinit(p: *Peer) void {
    p.hangUp();
    if (p.listener) |l| sock.close(l);
    p.ready.deinit();
    p.lines.deinit(testing.allocator);
    p.tmp.cleanup();
}

pub fn meta(p: *const Peer) registry.Metadata {
    return .{ .id = "abcdef", .pid = 7, .kind = .run, .protocol = proto.version, .temui = "9", .rom = "/a", .core = "c", .started = 1, .socket = p.path };
}

pub fn accept(p: *Peer, l: *Link) !void {
    const d: wait.Deadline = .start(testing.io, "the link to connect");
    while (p.socket == null or !l.connected) {
        l.service(0);
        if (p.socket == null) p.socket = try sock.accept(p.listener.?, p.ready);
        if (p.socket == null or !l.connected) try d.tick();
    }
}

pub fn hangUp(p: *Peer) void {
    if (p.socket) |s| sock.close(s);
    p.socket = null;
}

pub fn say(p: *Peer, l: *Link, bytes: []const u8) !void {
    const d: wait.Deadline = .start(testing.io, "the link to read");
    const before = l.received;
    var left = bytes;
    while (l.received - before < bytes.len) {
        if (left.len > 0) switch (sock.write(p.socket.?, left)) {
            .n => |n| left = left[n..],
            .would_block => {},
            .closed => return error.Disconnected,
        };
        l.service(0);
        if (l.received - before < bytes.len) try d.tick();
    }
}

pub fn expect(p: *Peer, l: *Link, part: []const u8) !void {
    const d: wait.Deadline = .start(testing.io, "a request from the link");
    while (true) {
        l.service(0);
        if (try p.lines.next()) |line| {
            if (std.mem.find(u8, line, part) != null) return;
            std.debug.print("no {s} in: {s}\n", .{ part, line });
            return error.TestUnexpectedResult;
        }
        switch (sock.read(p.socket.?, try p.lines.space(testing.allocator, 4096))) {
            .n => |n| p.lines.filled(n),
            .would_block => try d.tick(),
            .closed => return error.Disconnected,
        }
    }
}
