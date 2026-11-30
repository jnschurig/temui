//! Test-only: writes a zip archive (std.zip only reads them). Each entry is
//! stored or raw-deflated, with its CRC-32, and a central directory. No
//! zip64, so every size must fit in 32 bits.

const std = @import("std");
const Writer = std.Io.Writer;
const flate = std.compress.flate;

pub const Method = enum(u16) { store = 0, deflate = 8 };

pub const Entry = struct {
    name: []const u8,
    data: []const u8,
    method: Method = .store,
};

const version_needed = 20;
const dos_time = 0;
const dos_date = (1 << 5) | 1; // 1980-01-01

/// Caller owns the result.
pub fn build(gpa: std.mem.Allocator, entries: []const Entry) ![]u8 {
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;

    const Central = struct { crc: u32, comp: u32, uncomp: u32, offset: u32 };
    const central = try gpa.alloc(Central, entries.len);
    defer gpa.free(central);

    for (entries, central) |e, *c| {
        const body = switch (e.method) {
            .store => try gpa.dupe(u8, e.data),
            .deflate => try deflate(gpa, e.data),
        };
        defer gpa.free(body);
        c.* = .{
            .crc = std.hash.Crc32.hash(e.data),
            .comp = @intCast(body.len),
            .uncomp = @intCast(e.data.len),
            .offset = @intCast(out.written().len),
        };
        try w.writeAll(&std.zip.local_file_header_sig);
        try w.writeInt(u16, version_needed, .little);
        try w.writeInt(u16, 0, .little); // flags
        try w.writeInt(u16, @backingInt(e.method), .little);
        try w.writeInt(u16, dos_time, .little);
        try w.writeInt(u16, dos_date, .little);
        try w.writeInt(u32, c.crc, .little);
        try w.writeInt(u32, c.comp, .little);
        try w.writeInt(u32, c.uncomp, .little);
        try w.writeInt(u16, @intCast(e.name.len), .little);
        try w.writeInt(u16, 0, .little); // extra
        try w.writeAll(e.name);
        try w.writeAll(body);
    }

    const cd_offset: u32 = @intCast(out.written().len);
    for (entries, central) |e, c| {
        try w.writeAll(&std.zip.central_file_header_sig);
        try w.writeInt(u16, version_needed, .little); // made by
        try w.writeInt(u16, version_needed, .little);
        try w.writeInt(u16, 0, .little); // flags
        try w.writeInt(u16, @backingInt(e.method), .little);
        try w.writeInt(u16, dos_time, .little);
        try w.writeInt(u16, dos_date, .little);
        try w.writeInt(u32, c.crc, .little);
        try w.writeInt(u32, c.comp, .little);
        try w.writeInt(u32, c.uncomp, .little);
        try w.writeInt(u16, @intCast(e.name.len), .little);
        try w.writeInt(u16, 0, .little); // extra
        try w.writeInt(u16, 0, .little); // comment
        try w.writeInt(u16, 0, .little); // disk
        try w.writeInt(u16, 0, .little); // internal attributes
        try w.writeInt(u32, 0, .little); // external attributes
        try w.writeInt(u32, c.offset, .little);
        try w.writeAll(e.name);
    }
    const cd_size: u32 = @intCast(out.written().len - cd_offset);

    try w.writeAll(&std.zip.end_record_sig);
    try w.writeInt(u16, 0, .little); // disk
    try w.writeInt(u16, 0, .little); // central directory disk
    try w.writeInt(u16, @intCast(entries.len), .little);
    try w.writeInt(u16, @intCast(entries.len), .little);
    try w.writeInt(u32, cd_size, .little);
    try w.writeInt(u32, cd_offset, .little);
    try w.writeInt(u16, 0, .little); // comment
    return out.toOwnedSlice();
}

fn deflate(gpa: std.mem.Allocator, data: []const u8) ![]u8 {
    var out: Writer.Allocating = try .initCapacity(gpa, 4096);
    errdefer out.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var c: flate.Compress = try .init(&out.writer, window, .raw, .default);
    try c.writer.writeAll(data);
    try c.finish();
    return out.toOwnedSlice();
}
