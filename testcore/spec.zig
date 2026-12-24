const std = @import("std");

pub const width = 256;
pub const height = 224;
pub const fps = 60;
pub const sample_rate = 48000;
pub const audio_frames = sample_rate / fps;
pub const sram_size = 8192;
pub const ram_size = 2048;
pub const ram_row = 220;
pub const content_crc_row = 160;

pub const pixel_format_key = "temui_test_pixel_format";
pub const marker_key = "temui_test_stdout_marker";
pub const hang_key = "temui_test_hang_after";
pub const stall_key = "temui_test_stall_after";
pub const tone_key = "temui_test_tone";
pub const sram_key = "temui_test_sram";
pub const serialize_key = "temui_test_serialize";

pub const stdout_marker = "temui test core: stdout marker";

pub const tone_hz = 440;
pub const tone_amplitude = 8192;
pub const tone_table_len = 256;

pub fn sramFrames(sram: []const u8) u32 {
    return std.mem.readInt(u32, sram[0..4], .little);
}

pub fn setSramFrames(sram: []u8, frames: u32) void {
    std.mem.writeInt(u32, sram[0..4], frames, .little);
}

pub fn sramButtons(sram: []const u8, port: u1) u16 {
    return std.mem.readInt(u16, sram[buttonsAt(port)..][0..2], .little);
}

pub fn setSramButtons(sram: []u8, port: u1, mask: u16) void {
    std.mem.writeInt(u16, sram[buttonsAt(port)..][0..2], mask, .little);
}

fn buttonsAt(port: u1) usize {
    return 4 + @as(usize, port) * 2;
}
