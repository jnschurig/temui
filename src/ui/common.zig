//! What every screen shares: the mode and the status line's flag, which
//! way a save-state screen goes, and the prompts' texts (the confirmation
//! hint, the browser's quit prompt and the Ctrl-C prompt), so the game,
//! the browser, the controls screen and the state explorer word them
//! alike.

const std = @import("std");
const keys = @import("../term/keys.zig");

/// Game mode (keys go to the game) or TUI mode (direct keys).
pub const Mode = enum { game, tui };

/// The status line's flag after the mode.
pub const Flag = enum { none, legacy, game_disabled };

/// Which way a state menu or the explorer goes.
pub const StateDir = enum { save, load };

pub const confirm_hint = "Enter to confirm, any other key cancels";

/// The ROM browser's quit prompt.
pub const quit_prompt_text = [_][]const u8{"Quit? Enter or q to confirm, any other key cancels"};

/// The browser's quit prompt's yes: Enter, or `q` again (the key that
/// opened it from the leader menu, so `q` `q` quits), without Ctrl or Alt.
pub fn confirmsQuit(e: keys.Event) bool {
    if (e.mods.chord()) return false;
    return switch (e.key) {
        .named => |n| n == .enter,
        .char => if (e.produced()) |c| keys.lower(c) == 'q' else false,
    };
}

pub const ctrl_c_text = [_][]const u8{"Press Ctrl-C again to quit"};

/// How long the Ctrl-C prompt waits for the second Ctrl-C.
pub const ctrl_c_window_ns: i96 = 3 * std.time.ns_per_s;
