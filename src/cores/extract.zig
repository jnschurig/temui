//! Pulls one named entry out of a buildbot zip. Only the entry whose name is
//! exactly `want_name` is read, and its bytes go to a writer the caller
//! chose: archive paths are never used for output, so a hostile zip can't
//! write anywhere (no zip-slip). The size cap counts bytes as they stream.

const std = @import("std");
const Io = std.Io;
const Writer = Io.Writer;
const zip = std.zip;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Crc32 = std.hash.Crc32;
const Capped = @import("Capped.zig");

pub const Result = struct {
    sha256: [32]u8,
    size: u64,
};

/// Longest entry name compared; longer names can't match anything temui asks for.
const max_name = 512;

/// Streams the entry named exactly `want_name` to `out`, returning its
/// SHA-256 and size. `EntryMissing` if there is none, `DuplicateEntry` if
/// there are two, `TooLarge` past `max_bytes`, `ChecksumMismatch` if the
/// data doesn't match the entry's CRC-32. `out` is flushed.
pub fn extractEntry(zip_reader: *Io.File.Reader, want_name: []const u8, out: *Writer, max_bytes: u64) !Result {
    const entry = try findEntry(zip_reader, want_name);

    var tee_buf: [16 * 1024]u8 = undefined;
    var tee: Tee = .init(out, &tee_buf);
    var cap_buf: [16 * 1024]u8 = undefined;
    var capped: Capped = .init(&tee.writer, max_bytes, &cap_buf);
    entry.extractTo(zip_reader, &capped.writer) catch |err| switch (err) {
        error.WriteFailed => return capped.mapError(error.WriteFailed),
        else => return err,
    };
    capped.writer.flush() catch |err| return capped.mapError(err);
    try tee.writer.flush();
    try out.flush();

    if (tee.crc.final() != entry.crc32) return error.ChecksumMismatch;
    return .{ .sha256 = tee.sha.finalResult(), .size = capped.count };
}

fn findEntry(zip_reader: *Io.File.Reader, want_name: []const u8) !zip.Iterator.Entry {
    var it = try zip.Iterator.init(zip_reader);
    var found: ?zip.Iterator.Entry = null;
    var name_buf: [max_name]u8 = undefined;
    while (try it.next()) |e| {
        if (e.filename_len != want_name.len or e.filename_len > max_name) continue;
        // Read the name directly: `Entry.getFilename` rejects names like
        // `../x`, and a decoy entry must not stop us finding the real one.
        const name = name_buf[0..e.filename_len];
        try zip_reader.seekTo(e.header_zip_offset + @sizeOf(zip.CentralDirectoryFileHeader));
        try zip_reader.interface.readSliceAll(name);
        if (!std.mem.eql(u8, name, want_name)) continue;
        if (found != null) return error.DuplicateEntry;
        found = e;
    }
    return found orelse error.EntryMissing;
}

/// Updates SHA-256 and CRC-32 with everything written, and forwards it.
const Tee = struct {
    inner: *Writer,
    sha: Sha256 = .init(.{}),
    crc: Crc32 = .init(),
    writer: Writer,

    fn init(inner: *Writer, buffer: []u8) Tee {
        return .{ .inner = inner, .writer = .{ .buffer = buffer, .vtable = &.{ .drain = drain } } };
    }

    fn feed(t: *Tee, s: []const u8) Writer.Error!void {
        t.sha.update(s);
        t.crc.update(s);
        try t.inner.writeAll(s);
    }

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const t: *Tee = @alignCast(@fieldParentPtr("writer", w));
        try t.feed(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |s| {
            try t.feed(s);
            n += s.len;
        }
        for (0..splat) |_| try t.feed(data[data.len - 1]);
        return n + data[data.len - 1].len * splat;
    }
};

// ---- Tests -------------------------------------------------------------

const testing = std.testing;
const zip_writer = @import("../testing/zip_writer.zig");

fn writeZip(dir: Io.Dir, name: []const u8, entries: []const zip_writer.Entry) !void {
    const gpa = testing.allocator;
    const bytes = try zip_writer.build(gpa, entries);
    defer gpa.free(bytes);
    try dir.writeFile(testing.io, .{ .sub_path = name, .data = bytes });
}

fn extractFrom(dir: Io.Dir, zip_name: []const u8, want: []const u8, out: *Writer, max: u64) !Result {
    const f = try dir.openFile(testing.io, zip_name, .{});
    defer f.close(testing.io);
    var buf: [4096]u8 = undefined;
    var r = f.reader(testing.io, &buf);
    return extractEntry(&r, want, out, max);
}

fn sha(s: []const u8) [32]u8 {
    var h: [32]u8 = undefined;
    Sha256.hash(s, &h, .{});
    return h;
}

test "stored and deflated round trips" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = try gpa.alloc(u8, 100_000);
    defer gpa.free(data);
    for (data, 0..) |*b, i| b.* = @truncate((i * 7) ^ (i >> 5));

    for ([_]zip_writer.Method{ .store, .deflate }) |m| {
        try writeZip(tmp.dir, "a.zip", &.{.{ .name = "snes9x_libretro.so", .data = data, .method = m }});
        var out: Writer.Allocating = .init(gpa);
        defer out.deinit();
        const res = try extractFrom(tmp.dir, "a.zip", "snes9x_libretro.so", &out.writer, 1 << 20);
        try testing.expectEqualSlices(u8, data, out.written());
        try testing.expectEqual(sha(data), res.sha256);
        try testing.expectEqual(@as(u64, data.len), res.size);
    }
}

test "exact name match among decoys" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeZip(tmp.dir, "a.zip", &.{
        .{ .name = "../snes9x_libretro.so", .data = "evil1" },
        .{ .name = "../s9x_libretro.so", .data = "evil4" },
        .{ .name = "x/snes9x_libretro.so", .data = "evil2", .method = .deflate },
        .{ .name = "snes9x_libretro.so", .data = "real", .method = .deflate },
        .{ .name = "snes9x_libretro.sox", .data = "evil3" },
    });
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    _ = try extractFrom(tmp.dir, "a.zip", "snes9x_libretro.so", &out.writer, 1024);
    try testing.expectEqualStrings("real", out.written());
}

test "missing and duplicate entries" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    try writeZip(tmp.dir, "a.zip", &.{.{ .name = "other_libretro.so", .data = "x" }});
    try testing.expectError(error.EntryMissing, extractFrom(tmp.dir, "a.zip", "snes9x_libretro.so", &out.writer, 1024));
    try writeZip(tmp.dir, "b.zip", &.{
        .{ .name = "snes9x_libretro.so", .data = "one" },
        .{ .name = "snes9x_libretro.so", .data = "two" },
    });
    try testing.expectError(error.DuplicateEntry, extractFrom(tmp.dir, "b.zip", "snes9x_libretro.so", &out.writer, 1024));
}

test "a zip bomb stops at the cap" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(data);
    @memset(data, 0);
    try writeZip(tmp.dir, "a.zip", &.{.{ .name = "snes9x_libretro.so", .data = data, .method = .deflate }});
    const st = try tmp.dir.statFile(testing.io, "a.zip", .{});
    try testing.expect(st.size < 16 * 1024); // highly compressible
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    try testing.expectError(error.TooLarge, extractFrom(tmp.dir, "a.zip", "snes9x_libretro.so", &out.writer, 64 * 1024));
    try testing.expect(out.written().len <= 64 * 1024);
}

test "a corrupted entry fails its checksum" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try zip_writer.build(gpa, &.{.{ .name = "a_libretro.so", .data = "hello world" }});
    defer gpa.free(bytes);
    // Stored data follows the 30-byte local header and the name.
    bytes[30 + "a_libretro.so".len] ^= 0x20;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zip", .data = bytes });
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    try testing.expectError(error.ChecksumMismatch, extractFrom(tmp.dir, "a.zip", "a_libretro.so", &out.writer, 1024));
}
