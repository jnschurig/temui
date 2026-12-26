const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const proto = @import("../control/proto.zig");
const Link = @import("../client/Link.zig");
const Remote = @import("../client/Remote.zig");
const Events = @import("../play/Events.zig");
const wait = @import("wait.zig");

const Driven = @This();

r: *Remote,
ev: Events,

pub fn init(r: *Remote) !Driven {
    return .{ .r = r, .ev = try .init(testing.io, .{ .in = null, .out = undefined, .link = &r.link }) };
}

pub fn deinit(d: *Driven) void {
    d.ev.deinit();
}

pub fn next(d: *Driven) !Remote.Event {
    const patience: wait.Deadline = .start(testing.io, "an event from the session");
    while (true) {
        if (try d.r.next()) |e| return e;
        if (patience.expired()) return error.TestTimeout;
        const w = try d.ev.wait(patience.at.nanoseconds);
        if (w.link) d.r.link.service(Io.Clock.awake.now(testing.io).nanoseconds);
    }
}

pub fn until(d: *Driven, comptime tag: std.meta.Tag(Remote.Event)) !@FieldType(Remote.Event, @tagName(tag)) {
    while (true) switch (try d.next()) {
        tag => |v| return v,
        .ended => |end| {
            std.debug.print("ended while waiting for {t}: {any}\n", .{ tag, end });
            return error.TestUnexpectedResult;
        },
        else => {},
    };
}

pub fn reply(d: *Driven, args: proto.Args) !Link.Reply.Result {
    const ticket = try d.r.ask(args);
    while (true) {
        const got = try d.until(.reply);
        if (got.ticket == ticket) return got.result;
    }
}

pub fn untilStatus(d: *Driven, comptime field: []const u8, want: @FieldType(proto.Status, field)) !void {
    while (!std.meta.eql(@field(d.r.status.?, field), want)) _ = try d.until(.status);
}
