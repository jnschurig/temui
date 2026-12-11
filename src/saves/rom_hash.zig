//! The ROM hash a save state records (D11), so a state is never loaded into
//! another game: 64-bit XxHash3 of the ROM's bytes. Not cryptographic; it
//! only has to tell ROMs apart.

const std = @import("std");
const Io = std.Io;

/// The same limit the host reads ROMs with.
pub const max_rom_bytes = 1 << 30;

pub fn ofBytes(bytes: []const u8) u64 {
    return std.hash.XxHash3.hash(0, bytes);
}

/// Hashes the file at `path`, streamed (for cores that load the ROM
/// themselves, `need_fullpath`).
pub fn ofFile(io: Io, path: []const u8) !u64 {
    const f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var r = f.readerStreaming(io, &buf);
    var h: std.hash.XxHash3 = .init(0);
    var total: u64 = 0;
    while (true) {
        const chunk = r.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return r.err.?,
        };
        total += chunk.len;
        if (total > max_rom_bytes) return error.FileTooBig;
        h.update(chunk);
        r.interface.toss(chunk.len);
    }
    return h.final();
}

const testing = std.testing;

test "a file hashes as its bytes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes: [200_000]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i *% 31);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "rom.sfc", .data = &bytes });
    var pbuf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPathFile(testing.io, "rom.sfc", &pbuf);
    try testing.expectEqual(ofBytes(&bytes), try ofFile(testing.io, pbuf[0..n]));
    try testing.expect(ofBytes(&bytes) != ofBytes(bytes[1..]));
}
