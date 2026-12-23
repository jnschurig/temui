const std = @import("std");
const keys = @import("../term/keys.zig");

pub const Mode = enum { game, tui };

pub const Flag = enum { none, legacy, game_disabled };

pub const StateDir = enum { save, load };

pub const confirm_hint = "Enter to confirm, any other key cancels";

pub const quit_prompt_text = [_][]const u8{"Quit? Enter or q to confirm, any other key cancels"};

pub fn confirmsQuit(e: keys.Event) bool {
    if (e.mods.chord()) return false;
    return switch (e.key) {
        .named => |n| n == .enter,
        .char => if (e.produced()) |c| keys.lower(c) == 'q' else false,
    };
}

pub const ctrl_c_text = [_][]const u8{"Press Ctrl-C again to quit"};

pub const ctrl_c_window_ns: i96 = 3 * std.time.ns_per_s;
