//! The unit tests' runner: Zig's own (`lib/compiler/test_runner.zig`, imported
//! as `stock_runner`), cut down to one shard of the tests by `--shard=i/n`
//! (1-based), so `zig build test` can run one binary several times at once.
//! Without it, every test runs.
//!
//! A shard is every n-th test. Neighbours are mostly from one file, so that
//! spreads the slow files out, and each test is in exactly one shard.

const std = @import("std");
const builtin = @import("builtin");
const stock = @import("stock_runner");

pub const std_options = stock.std_options;

const flag = "--shard=";

/// Outlive `main`'s call into the stock runner; nothing to allocate with yet.
var kept_tests: [16 * 1024]std.lang.TestFn = undefined;
var kept_args: if (builtin.os.tag == .windows) [32 * 1024]u16 else [64][*:0]const u8 = undefined;

pub fn main(init: std.process.Init.Minimal) void {
    var in = init;
    if (takeShard(&in.args)) |shard| keepShard(shard);
    stock.main(in);
}

const Shard = struct {
    /// 0-based.
    index: usize,
    count: usize,

    fn parse(s: []const u8) Shard {
        const slash = std.mem.findScalar(u8, s, '/') orelse bad(s);
        const i = std.fmt.parseUnsigned(usize, s[0..slash], 10) catch bad(s);
        const n = std.fmt.parseUnsigned(usize, s[slash + 1 ..], 10) catch bad(s);
        if (i < 1 or i > n) bad(s);
        return .{ .index = i - 1, .count = n };
    }

    fn bad(s: []const u8) noreturn {
        std.process.fatal("{s}{s}: expected i/n with 1 <= i <= n", .{ flag, s });
    }
};

fn keepShard(shard: Shard) void {
    const all = builtin.test_functions;
    var n: usize = 0;
    var i = shard.index;
    while (i < all.len) : (i += shard.count) {
        kept_tests[n] = all[i];
        n += 1;
    }
    builtin.test_functions = kept_tests[0..n];
}

/// The shard asked for, its argument taken out: the stock runner refuses
/// arguments it doesn't know.
fn takeShard(args: *std.process.Args) ?Shard {
    if (builtin.os.tag == .windows) {
        // One WTF-16 command line; spaces between arguments are skipped.
        const wide = comptime std.unicode.utf8ToUtf16LeStringLiteral(flag);
        const line = args.vector;
        const start = std.mem.find(u16, line, wide) orelse return null;
        const end = std.mem.findScalarPos(u16, line, start, ' ') orelse line.len;
        var value: [32]u8 = undefined;
        const digits = line[start + wide.len .. end];
        if (digits.len > value.len) std.process.fatal("{s} is too long", .{flag});
        for (digits, value[0..digits.len]) |c, *b| b.* = std.math.cast(u8, c) orelse '?';
        @memcpy(kept_args[0..line.len], line);
        @memset(kept_args[start..end], ' ');
        args.vector = kept_args[0..line.len];
        return .parse(value[0..digits.len]);
    }
    var shard: ?Shard = null;
    var n: usize = 0;
    for (args.vector) |arg| {
        if (std.mem.cutPrefix(u8, std.mem.span(arg), flag)) |s| {
            shard = .parse(s);
            continue;
        }
        kept_args[n] = arg;
        n += 1;
    }
    args.vector = kept_args[0..n];
    return shard;
}
