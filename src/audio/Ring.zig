//! A lock-free single-producer/single-consumer ring of interleaved stereo
//! `f32` frames, between the play loop (producer) and the device callback
//! (consumer).
//!
//! Indices are free-running 64-bit frame counters (they never wrap in
//! practice); a slot is `index & mask`. The producer publishes frames by
//! storing `write` (release) after copying them, the consumer frees slots by
//! storing `read` (release) after copying them out.
//!
//! Flushing is the producer's to ask for: `cut` marks the current write index
//! as `cut_at` and bumps `cut_gen`. While a cut is pending the consumer reads
//! no further than `cut_at` (it may still play the stale frames' fade-out
//! tail); when it's done fading it calls `applyCut`, which skips its read
//! index to `cut_at` (never past it: frames written after the cut are kept)
//! and acknowledges the generation. The consumer never flushes on its own.

const std = @import("std");
const Value = std.atomic.Value;

const Ring = @This();

/// `capacity` frames, interleaved: `2 · capacity` samples.
buf: []f32,
mask: u64,

producer: Producer align(std.atomic.cache_line) = .{},
consumer: Consumer align(std.atomic.cache_line) = .{},

/// A ring of at least `min_frames` frames (rounded up to a power of two).
pub fn init(gpa: std.mem.Allocator, min_frames: usize) error{OutOfMemory}!Ring {
    const cap = std.math.ceilPowerOfTwo(usize, @max(min_frames, 2)) catch return error.OutOfMemory;
    const buf = try gpa.alloc(f32, cap * 2);
    @memset(buf, 0);
    return .{ .buf = buf, .mask = cap - 1 };
}

pub fn deinit(r: *Ring, gpa: std.mem.Allocator) void {
    gpa.free(r.buf);
    r.* = undefined;
}

/// In frames.
pub fn capacity(r: *const Ring) usize {
    return @intCast(r.mask + 1);
}

/// Frames written and not yet read, stale ones included. Either side.
pub fn fill(r: *const Ring) usize {
    const w = r.producer.write_idx.load(.acquire);
    const rd = r.consumer.read_idx.load(.acquire);
    return @intCast(w - @min(rd, w));
}

pub fn cutPending(r: *const Ring) bool {
    return r.producer.cut_gen.load(.acquire) != r.consumer.cut_ack.load(.monotonic);
}

pub const Producer = struct {
    write_idx: Value(u64) = .init(0),
    cut_at: Value(u64) = .init(0),
    cut_gen: Value(u32) = .init(0),

    /// Copies as many of `frames` (interleaved stereo) as fit. Returns the
    /// frames written; fewer than `frames.len / 2` is an overrun.
    pub fn write(p: *Producer, frames: []const f32) usize {
        std.debug.assert(frames.len % 2 == 0);
        const r: *Ring = @alignCast(@fieldParentPtr("producer", p));
        const w = p.write_idx.load(.monotonic);
        const rd = r.consumer.read_idx.load(.acquire);
        const free = r.capacity() - @as(usize, @intCast(w - rd));
        const n = @min(free, frames.len / 2);
        r.copyIn(w, frames[0 .. 2 * n]);
        p.write_idx.store(w + n, .release);
        return n;
    }

    /// Asks the consumer to drop everything written so far, once it has faded
    /// out. Frames written after this call are kept.
    pub fn cut(p: *Producer) void {
        p.cut_at.store(p.write_idx.load(.monotonic), .monotonic);
        _ = p.cut_gen.fetchAdd(1, .release);
    }

    /// Frames written since the last cut and not yet read: what will actually
    /// play. Stale frames waiting to be skipped don't count.
    pub fn fillSinceCut(p: *const Producer) usize {
        const r: *const Ring = @alignCast(@fieldParentPtr("producer", p));
        const w = p.write_idx.load(.monotonic);
        // `read` only passes `cut_at` once the cut is applied.
        const from = @max(r.consumer.read_idx.load(.acquire), p.cut_at.load(.monotonic));
        return @intCast(w - from);
    }
};

pub const Consumer = struct {
    read_idx: Value(u64) = .init(0),
    cut_ack: Value(u32) = .init(0),

    /// Copies up to `out.len / 2` frames into `out`, never past a pending cut.
    /// Returns the frames read.
    pub fn read(c: *Consumer, out: []f32) usize {
        std.debug.assert(out.len % 2 == 0);
        const r: *const Ring = @alignCast(@fieldParentPtr("consumer", c));
        const rd = c.read_idx.load(.monotonic);
        // The generation's acquire makes `cut_at` (and the write index it was
        // taken from) visible.
        const pending = r.cutPending();
        var end = r.producer.write_idx.load(.acquire);
        if (pending) end = @min(end, r.producer.cut_at.load(.monotonic));
        const n: usize = @intCast(@min(end - @min(rd, end), out.len / 2));
        r.copyOut(rd, out[0 .. 2 * n]);
        c.read_idx.store(rd + n, .release);
        return n;
    }

    /// Skips the stale frames up to the latest cut and acknowledges it.
    pub fn applyCut(c: *Consumer) void {
        const r: *const Ring = @alignCast(@fieldParentPtr("consumer", c));
        const gen = r.producer.cut_gen.load(.acquire);
        const at = r.producer.cut_at.load(.monotonic);
        const rd = c.read_idx.load(.monotonic);
        c.read_idx.store(@max(rd, at), .release);
        c.cut_ack.store(gen, .monotonic);
    }
};

fn copyIn(r: *Ring, at: u64, frames: []const f32) void {
    const start: usize = @intCast(at & r.mask);
    const first = @min(frames.len / 2, r.capacity() - start);
    @memcpy(r.buf[2 * start ..][0 .. 2 * first], frames[0 .. 2 * first]);
    @memcpy(r.buf[0 .. frames.len - 2 * first], frames[2 * first ..]);
}

fn copyOut(r: *const Ring, at: u64, out: []f32) void {
    const start: usize = @intCast(at & r.mask);
    const first = @min(out.len / 2, r.capacity() - start);
    @memcpy(out[0 .. 2 * first], r.buf[2 * start ..][0 .. 2 * first]);
    @memcpy(out[2 * first ..], r.buf[0 .. out.len - 2 * first]);
}

// ---- Tests -----------------------------------------------------------------

const testing = std.testing;

/// `n` frames numbered from `first`: (k, -k).
fn numbered(buf: []f32, first: usize) []f32 {
    for (0..buf.len / 2) |i| {
        const k: f32 = @floatFromInt(first + i);
        buf[2 * i] = k;
        buf[2 * i + 1] = -k;
    }
    return buf;
}

fn expectFrames(got: []const f32, first: usize) !void {
    for (0..got.len / 2) |i| {
        const k: f32 = @floatFromInt(first + i);
        try testing.expectEqual(k, got[2 * i]);
        try testing.expectEqual(-k, got[2 * i + 1]);
    }
}

test "capacity rounds up to a power of two" {
    var r = try Ring.init(testing.allocator, 12000);
    defer r.deinit(testing.allocator);
    try testing.expectEqual(16384, r.capacity());
}

test "full, empty and wrap-around" {
    var r = try Ring.init(testing.allocator, 8);
    defer r.deinit(testing.allocator);
    var in: [2 * 12]f32 = undefined;
    var out: [2 * 12]f32 = undefined;

    try testing.expectEqual(0, r.consumer.read(&out));
    try testing.expectEqual(8, r.producer.write(numbered(&in, 0))); // 12 offered: overrun
    try testing.expectEqual(8, r.fill());
    try testing.expectEqual(0, r.producer.write(numbered(in[0..2], 8)));

    try testing.expectEqual(5, r.consumer.read(out[0 .. 2 * 5]));
    try expectFrames(out[0 .. 2 * 5], 0);
    // Writes 5 frames across the end of the buffer.
    try testing.expectEqual(5, r.producer.write(numbered(in[0 .. 2 * 5], 8)));
    try testing.expectEqual(8, r.consumer.read(&out));
    try expectFrames(out[0 .. 2 * 8], 5);
    try testing.expectEqual(0, r.fill());
    try testing.expectEqual(0, r.consumer.read(&out));
}

test "a cut skips the stale frames and keeps the ones written after it" {
    var r = try Ring.init(testing.allocator, 16);
    defer r.deinit(testing.allocator);
    var in: [2 * 6]f32 = undefined;
    var out: [2 * 16]f32 = undefined;

    _ = r.producer.write(numbered(&in, 0)); // 0..5 stale
    try testing.expectEqual(2, r.consumer.read(out[0..4]));
    r.producer.cut();
    _ = r.producer.write(numbered(in[0..8], 100)); // 100..103 fresh
    try testing.expect(r.cutPending());
    try testing.expectEqual(4, r.producer.fillSinceCut());
    try testing.expectEqual(8, r.fill());

    // The fade-out tail reads stale frames only, up to the cut.
    try testing.expectEqual(1, r.consumer.read(out[0..2]));
    try expectFrames(out[0..2], 2);
    try testing.expectEqual(3, r.consumer.read(&out));
    try expectFrames(out[0..6], 3);
    try testing.expectEqual(0, r.consumer.read(&out));

    r.consumer.applyCut();
    try testing.expect(!r.cutPending());
    try testing.expectEqual(4, r.producer.fillSinceCut());
    try testing.expectEqual(4, r.consumer.read(&out));
    try expectFrames(out[0..8], 100);
}

test "applying a cut before the stale frames are read skips them" {
    var r = try Ring.init(testing.allocator, 16);
    defer r.deinit(testing.allocator);
    var in: [2 * 6]f32 = undefined;
    var out: [2 * 16]f32 = undefined;

    _ = r.producer.write(numbered(&in, 0));
    r.producer.cut();
    try testing.expectEqual(0, r.producer.fillSinceCut());
    _ = r.producer.write(numbered(in[0..4], 50));
    r.producer.cut(); // a second cut before the first is applied
    _ = r.producer.write(numbered(in[0..6], 60));
    try testing.expectEqual(3, r.producer.fillSinceCut());
    r.consumer.applyCut();
    try testing.expect(!r.cutPending());
    try testing.expectEqual(3, r.consumer.read(&out));
    try expectFrames(out[0..6], 60);
}

test "a cut with nothing written is still seen" {
    var r = try Ring.init(testing.allocator, 4);
    defer r.deinit(testing.allocator);
    r.producer.cut();
    try testing.expect(r.cutPending());
    r.consumer.applyCut();
    try testing.expect(!r.cutPending());
    try testing.expectEqual(0, r.fill());
}

test "concurrent producer and consumer move 10 M frames in order" {
    const total = 10_000_000;
    var r = try Ring.init(testing.allocator, 4096);
    defer r.deinit(testing.allocator);

    const Writer = struct {
        fn run(producer: *Producer) void {
            var buf: [2 * 700]f32 = undefined;
            var next: usize = 0;
            var chunk: usize = 1;
            while (next < total) {
                const n = @min(chunk, total - next);
                const in = numbered(buf[0 .. 2 * n], next);
                var done: usize = 0;
                while (done < n) {
                    const w = producer.write(in[2 * done ..]);
                    if (w == 0) std.Thread.yield() catch {};
                    done += w;
                }
                next += n;
                chunk = chunk * 7 % 691 + 1; // varied sizes, 1..691
            }
        }
    };

    const thread = try std.Thread.spawn(.{}, Writer.run, .{&r.producer});
    var out: [2 * 523]f32 = undefined;
    var next: usize = 0;
    var bad: ?usize = null;
    while (next < total) {
        const n = r.consumer.read(&out);
        if (n == 0) std.Thread.yield() catch {};
        for (0..n) |i| {
            const k: f32 = @floatFromInt(next + i);
            if (bad == null and (out[2 * i] != k or out[2 * i + 1] != -k)) bad = next + i;
        }
        next += n;
    }
    thread.join();
    try testing.expectEqual(null, bad);
    try testing.expectEqual(0, r.fill());
}
