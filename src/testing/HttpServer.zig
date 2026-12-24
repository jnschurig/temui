const std = @import("std");
const Io = std.Io;
const http = std.http;

pub const Response = union(enum) {
    ok: Ok,
    not_found,
    redirect: []const u8,
    stall: struct { body: []const u8, after: usize },
    status: struct { code: u10, reason: []const u8 },

    pub const Ok = struct {
        body: []const u8,
        last_modified: ?[]const u8 = null,
    };
};

pub const Route = struct {
    path: []const u8,
    response: Response,
    hits: std.atomic.Value(u32) = .init(0),
};

const Server = @This();

io: Io,
listener: Io.net.Server,
group: Io.Group = .init,
routes: []Route,
port: u16,

pub fn start(s: *Server, io: Io, routes: []Route) !void {
    const addr: Io.net.IpAddress = try .parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    errdefer listener.deinit(io);
    s.* = .{
        .io = io,
        .listener = listener,
        .routes = routes,
        .port = listener.socket.address.getPort(),
    };
    try s.group.concurrent(io, acceptLoop, .{s});
}

pub fn deinit(s: *Server) void {
    s.group.cancel(s.io);
    s.listener.deinit(s.io);
}

pub fn url(s: *const Server, buf: []u8, path: []const u8) []const u8 {
    return std.mem.print(buf, "http://127.0.0.1:{d}{s}", .{ s.port, path }) catch unreachable;
}

pub fn hits(s: *const Server, path: []const u8) u32 {
    const r = s.find(path) orelse return 0;
    return r.hits.load(.acquire);
}

fn find(s: *const Server, path: []const u8) ?*Route {
    for (s.routes) |*r| if (std.mem.eql(u8, r.path, path)) return r;
    return null;
}

fn acceptLoop(s: *Server) Io.Cancelable!void {
    while (true) {
        const stream = s.listener.accept(s.io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                std.log.err("test server: accept: {t}", .{err});
                return;
            },
        };
        s.group.concurrent(s.io, serveConnection, .{ s, stream }) catch {
            stream.close(s.io);
            std.log.err("test server: no concurrency for a connection", .{});
        };
    }
}

fn serveConnection(s: *Server, stream: Io.net.Stream) Io.Cancelable!void {
    defer stream.close(s.io);
    var in_buf: [8192]u8 = undefined;
    var out_buf: [8192]u8 = undefined;
    var reader = stream.reader(s.io, &in_buf);
    var writer = stream.writer(s.io, &out_buf);
    var server: http.Server = .init(&reader.interface, &writer.interface);
    while (true) {
        var req = server.receiveHead() catch return;
        s.respond(&req) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return,
        };
        if (!req.head.keep_alive) return;
    }
}

fn respond(s: *Server, req: *http.Server.Request) !void {
    const route = s.find(req.head.target) orelse {
        return req.respond("", .{ .status = .not_found });
    };
    _ = route.hits.fetchAdd(1, .acq_rel);
    switch (route.response) {
        .ok => |ok| {
            var headers: [1]http.Header = undefined;
            var n: usize = 0;
            if (ok.last_modified) |lm| {
                headers[0] = .{ .name = "last-modified", .value = lm };
                n = 1;
            }
            try req.respond(ok.body, .{ .extra_headers = headers[0..n] });
        },
        .not_found => try req.respond("not here", .{ .status = .not_found }),
        .redirect => |loc| try req.respond("", .{
            .status = .found,
            .extra_headers = &.{.{ .name = "location", .value = loc }},
        }),
        .status => |st| try req.respond("", .{ .status = @fromBackingInt(@intCast(st.code)), .reason = st.reason }),
        .stall => |st| {
            var body = try req.respondStreaming(&.{}, .{ .content_length = st.body.len });
            try body.writer.writeAll(st.body[0..st.after]);
            try body.flush();
            try s.io.sleep(.fromSeconds(3600), .awake);
        },
    }
}
