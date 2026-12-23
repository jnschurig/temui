//! temui's internals as a library, for tools built beside the main binary
//! (`temui-bench`). The `temui` executable itself is rooted at `main.zig`;
//! this file only re-exports.

pub const render = struct {
    pub const Renderer = @import("render/Renderer.zig");
    pub const layout = @import("render/layout.zig");
    pub const kitty = @import("render/kitty.zig");
};

pub const term = struct {
    pub const caps = @import("term/caps.zig");
    pub const detect = @import("term/detect.zig");
    pub const session = @import("term/session.zig");
    pub const kitty_objects = @import("term/kitty_objects.zig");
    pub const replies = @import("term/replies.zig");
};

pub const play = struct {
    pub const events = @import("play/Events.zig");
};

/// The control protocol's client side.
pub const control = struct {
    pub const client = @import("control/client.zig");
    pub const proto = @import("control/proto.zig");
    pub const registry = @import("control/registry.zig");
    pub const rundir = @import("control/rundir.zig");
};

pub const host = @import("libretro/host.zig");
pub const log = @import("log.zig");
/// Test helpers, for the bench's own tests.
pub const testing = struct {
    pub const wait = @import("testing/wait.zig");
};
pub const fs = struct {
    pub const dirs = @import("fs/dirs.zig");
};
