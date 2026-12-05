//! Bindings to `ma_shim.c`, the narrow C ABI over miniaudio (vendor/miniaudio).
//! The shim is declared here with `extern fn` rather than translating the
//! ~97k-line header.

const std = @import("std");

extern fn temui_ma_version() callconv(.c) [*:0]const u8;

/// miniaudio's version, e.g. "0.11.26".
pub fn version() []const u8 {
    return std.mem.span(temui_ma_version());
}

test version {
    try std.testing.expectEqualStrings("0.11.26", version());
}
