const std = @import("std");
const keys = @import("../term/keys.zig");
const leader = @import("leader.zig");

pub const KeySpec = union(enum) {
    char: u21,
    named: keys.Named,
    shift_named: keys.Named,
    ctrl: u21,
    printable,
    leader,

    pub fn matches(k: KeySpec, e: keys.Event) bool {
        return switch (k) {
            .leader => false,
            .char => |c| !e.mods.chord() and e.produced() == c,
            .named => |n| !e.mods.chord() and e.key == .named and e.key.named == n,
            .shift_named => |n| !e.mods.chord() and e.mods.shift and e.key == .named and e.key.named == n,
            .ctrl => |c| e.isChord(c),
            .printable => !e.mods.chord() and if (e.produced()) |c| printable(c) else false,
        };
    }

    pub fn write(k: KeySpec, lead: leader.Key, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (k) {
            .leader => try leader.format(lead, w),
            .char => |c| if (c == ' ') try w.writeAll("Space") else try w.print("{u}", .{c}),
            .named => |n| try w.writeAll(label(n)),
            .shift_named => |n| try w.print("Shift-{s}", .{label(n)}),
            .ctrl => |c| try w.print("Ctrl-{c}", .{std.ascii.toUpper(@intCast(c))}),
            .printable => try w.writeAll("text"),
        }
    }
};

pub fn printable(c: u21) bool {
    return c >= 0x20 and c != 0x7f and !(c >= 0x80 and c < 0xa0);
}

pub fn label(n: keys.Named) []const u8 {
    return switch (n) {
        .enter => "Enter",
        .tab => "Tab",
        .backspace => "Backspace",
        .escape => "Esc",
        .up => "↑",
        .down => "↓",
        .left => "←",
        .right => "→",
        .home => "Home",
        .end => "End",
        .page_up => "PgUp",
        .page_down => "PgDn",
        .insert => "Insert",
        .delete => "Delete",
        .f1 => "F1",
        .f2 => "F2",
        .f3 => "F3",
        .f4 => "F4",
        .f5 => "F5",
        .f6 => "F6",
        .f7 => "F7",
        .f8 => "F8",
        .f9 => "F9",
        .f10 => "F10",
        .f11 => "F11",
        .f12 => "F12",
        .left_shift => "Left Shift",
        .right_shift => "Right Shift",
        .left_ctrl => "Left Ctrl",
        .right_ctrl => "Right Ctrl",
        .left_alt => "Left Alt",
        .right_alt => "Right Alt",
        .left_super => "Left Super",
        .right_super => "Right Super",
        .caps_lock => "Caps Lock",
    };
}

pub fn KeyTable(Action: type) type {
    return struct {
        pub const Binding = struct {
            keys: []const KeySpec,
            label: []const u8,
            action: Action,

            pub fn writeKeys(b: Binding, lead: leader.Key, w: *std.Io.Writer) std.Io.Writer.Error!void {
                for (b.keys, 0..) |k, i| {
                    if (i > 0) try w.writeByte(' ');
                    try k.write(lead, w);
                }
            }
        };

        pub const HelpSection = struct {
            title: []const u8,
            bindings: []const Binding,
        };

        pub fn actionFor(comptime table: []const Binding, e: keys.Event) ?Action {
            return if (bindingFor(table, e)) |b| b.action else null;
        }

        pub fn bindingFor(comptime table: []const Binding, e: keys.Event) ?Binding {
            comptime requireShiftedFirst(table);
            for (table) |b| for (b.keys) |k| if (k.matches(e)) return b;
            return null;
        }

        fn requireShiftedFirst(comptime table: []const Binding) void {
            var listed: std.EnumSet(keys.Named) = .empty;
            for (table) |b| for (b.keys) |k| switch (k) {
                .named => |n| listed.insert(n),
                .shift_named => |n| if (listed.contains(n))
                    @compileError("list Shift-" ++ label(n) ++ " before " ++ label(n) ++ ", which matches it too"),
                else => {},
            };
        }
    };
}
