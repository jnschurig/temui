const std = @import("std");
const Guard = @import("Guard.zig");

const AutoSave = @This();

pub const Reason = enum {
    detached,
    other_session,
    files_changed,

    pub fn text(r: Reason) []const u8 {
        return switch (r) {
            .detached => "nobody is attached",
            .other_session => "another session of this game is running",
            .files_changed => "the save files aren't the ones this session knows",
        };
    }
};

const Blocked = enum { other_session, files_changed };

attached: bool = false,
blocked: ?Blocked = null,
asked_back: bool = false,

pub fn off(a: *const AutoSave) ?Reason {
    if (a.blocked) |b| return switch (b) {
        .other_session => .other_session,
        .files_changed => .files_changed,
    };
    return if (a.attached) null else .detached;
}

pub fn on(a: *const AutoSave) bool {
    return a.off() == null;
}

pub fn found(a: *AutoSave, f: Guard.Found) bool {
    if (a.blocked != null) return false;
    a.blocked = switch (f) {
        .clear, .busy => return false,
        .other_session => .other_session,
        .files_changed => .files_changed,
    };
    a.asked_back = false;
    return true;
}

pub fn savedByHand(a: *AutoSave) void {
    a.asked_back = a.blocked != null;
}

pub fn adopted(a: *AutoSave, f: Guard.Found) void {
    switch (f) {
        .busy => return,
        .clear => a.blocked = null,
        .other_session => a.blocked = .other_session,
        .files_changed => a.blocked = .files_changed,
    }
    a.asked_back = false;
}

const testing = std.testing;

test "on only while attached" {
    var a: AutoSave = .{};
    try testing.expectEqual(.detached, a.off().?);
    a.attached = true;
    try testing.expect(a.on());
    a.attached = false;
    try testing.expect(!a.on());
}

test "another session or unknown files turn it off for good, attached or not" {
    for ([_]struct { Guard.Found, Reason }{ .{ .other_session, .other_session }, .{ .files_changed, .files_changed } }) |c| {
        for ([_]bool{ true, false }) |attached| {
            var a: AutoSave = .{ .attached = attached };
            try testing.expect(a.found(c[0]));
            try testing.expect(!a.found(c[0]));
            try testing.expect(!a.found(.clear));
            a.attached = true;
            try testing.expectEqual(c[1], a.off().?);
        }
    }
}

test "a busy registry says nothing" {
    var a: AutoSave = .{ .attached = true };
    try testing.expect(!a.found(.busy));
    try testing.expect(a.on());
}

test "a save by hand turns it back on, once the files are taken over" {
    var a: AutoSave = .{ .attached = true };
    a.savedByHand();
    try testing.expect(!a.asked_back);
    _ = a.found(.files_changed);
    a.savedByHand();
    try testing.expect(a.asked_back and !a.on());
    a.adopted(.busy);
    try testing.expect(a.asked_back and !a.on());
    a.adopted(.clear);
    try testing.expect(!a.asked_back and a.on());
}

test "a save by hand beside another session doesn't count for later" {
    var a: AutoSave = .{ .attached = true };
    _ = a.found(.other_session);
    a.savedByHand();
    a.adopted(.other_session);
    try testing.expect(!a.asked_back and !a.on());
    a.savedByHand();
    a.adopted(.clear);
    try testing.expect(a.on());
}

test "a save by hand while detached counts, but it stays off until someone attaches" {
    var a: AutoSave = .{};
    _ = a.found(.other_session);
    a.savedByHand();
    a.adopted(.clear);
    try testing.expectEqual(.detached, a.off().?);
    a.attached = true;
    try testing.expect(a.on());
}
