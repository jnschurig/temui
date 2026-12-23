const std = @import("std");
const Allocator = std.mem.Allocator;
const Problem = @import("comments.zig").Problem;

pub const CheckedFile = struct {
    path: []const u8,
    problems: []const Problem,

    fn hasComments(file: CheckedFile) bool {
        for (file.problems) |problem| if (problem.kind == .comment) return true;
        return false;
    }
};

pub const Complaint = struct {
    listed_path: []const u8,
    list_line: usize,
    reason: Reason,

    pub const Reason = enum { not_tracked, already_clean, not_on_base_list };
};

pub const List = struct {
    line_by_path: std.array_hash_map.String(usize) = .empty,

    pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!List {
        var list: List = .{};
        var lines = std.mem.splitScalar(u8, text, '\n');
        var line: usize = 0;
        while (lines.next()) |raw| {
            line += 1;
            const path = std.mem.trimEnd(u8, raw, "\r");
            if (path.len > 0) try list.line_by_path.put(arena, path, line);
        }
        return list;
    }

    pub fn contains(list: *const List, path: []const u8) bool {
        return list.line_by_path.contains(path);
    }

    pub fn complaints(list: *const List, arena: Allocator, files: []const CheckedFile, base: ?List) Allocator.Error![]const Complaint {
        var found: std.ArrayList(Complaint) = .empty;
        for (list.line_by_path.keys(), list.line_by_path.values()) |path, line| {
            const reason = reasonToComplain(path, files, base) orelse continue;
            try found.append(arena, .{ .listed_path = path, .list_line = line, .reason = reason });
        }
        return found.items;
    }

    fn reasonToComplain(path: []const u8, files: []const CheckedFile, base: ?List) ?Complaint.Reason {
        const file = for (files) |file| {
            if (std.mem.eql(u8, file.path, path)) break file;
        } else return .not_tracked;
        if (!file.hasComments()) return .already_clean;
        const base_list = base orelse return null;
        return if (base_list.contains(path)) null else .not_on_base_list;
    }
};

const commented: []const Problem = &.{.{ .line = 1, .kind = .comment }};

fn expectComplaints(files: []const CheckedFile, list_text: []const u8, base_text: ?[]const u8, expected: []const Complaint) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const list: List = try .parse(arena, list_text);
    const base: ?List = if (base_text) |text| try .parse(arena, text) else null;
    try std.testing.expectEqualDeep(expected, try list.complaints(arena, files, base));
}

test "a listed file must be tracked and still have comments" {
    try expectComplaints(&.{
        .{ .path = "a.zig", .problems = commented },
        .{ .path = "b.zig", .problems = &.{} },
    }, "a.zig\nb.zig\n\nc.zig\r\n", null, &.{
        .{ .listed_path = "b.zig", .list_line = 2, .reason = .already_clean },
        .{ .listed_path = "c.zig", .list_line = 4, .reason = .not_tracked },
    });
}

test "the list only shrinks" {
    const files: []const CheckedFile = &.{
        .{ .path = "a.zig", .problems = commented },
        .{ .path = "b.zig", .problems = commented },
    };
    try expectComplaints(files, "a.zig\n", "a.zig\nb.zig\n", &.{});
    try expectComplaints(files, "a.zig\nb.zig\n", "a.zig\n", &.{
        .{ .listed_path = "b.zig", .list_line = 2, .reason = .not_on_base_list },
    });
}
