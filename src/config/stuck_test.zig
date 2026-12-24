const std = @import("std");
const builtin = @import("builtin");
const TestDir = @import("load.zig").TestDir;

const testing = std.testing;

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

const Case = struct {
    file: []const u8,
    source: []const u8,
    args: []const []const u8,
    exit: u8,
    thread: std.Thread = undefined,
    result: std.process.RunError!std.process.RunResult = undefined,

    fn run(c: *Case, exe: []const u8, dir: []const u8, environ: *const std.process.Environ.Map) void {
        var argv: [8][]const u8 = undefined;
        argv[0] = exe;
        @memcpy(argv[1..][0..c.args.len], c.args);
        argv[c.args.len + 1] = "--config";
        argv[c.args.len + 2] = c.file;
        c.result = std.process.run(testing.allocator, testing.io, .{
            .argv = argv[0 .. c.args.len + 3],
            .cwd = .{ .path = dir },
            .environ_map = environ,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
        });
    }
};

test "temui gives up on a config that nothing inside Lua can stop, and exits" {
    var t: TestDir = try .init();
    defer t.deinit();
    var environ = try testing.environ.createMap(testing.allocator);
    defer environ.deinit();
    try environ.put("HOME", t.path);

    var cases = [_]Case{
        .{
            .file = "finalizer.lua",
            .source = "setmetatable({}, { __gc = function() while true do end end })\nreturn {}",
            .args = &.{ "config", "check" },
            .exit = 1,
        },
        .{
            .file = "pattern.lua",
            .source = "return { x = string.find(('a'):rep(60), ('.-'):rep(30) .. 'b') }",
            .args = &.{ "play", "game.sfc" },
            .exit = 2,
        },
        .{
            .file = "read.lua",
            .source = "io.open('fifo', 'r+'):read()\nreturn {}",
            .args = &.{ "config", "check" },
            .exit = 1,
        },
    };
    const ran = if (builtin.os.tag == .windows) cases[0..2] else cases[0..];
    if (builtin.os.tag != .windows) try testing.expectEqual(0, mkfifo(try t.sub("fifo"), 0o600));
    for (ran) |*c| try t.write(c.file, c.source);

    const exe = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, @import("test_options").temui_exe, t.a());
    for (ran) |*c| c.thread = try std.Thread.spawn(.{}, Case.run, .{ c, exe, t.path, &environ });
    for (ran) |*c| c.thread.join();
    defer for (ran) |*c| if (c.result) |r| {
        testing.allocator.free(r.stdout);
        testing.allocator.free(r.stderr);
    } else |_| {};
    for (ran) |*c| {
        errdefer std.debug.print("in {s}\n", .{c.file});
        const r = try c.result;
        try testing.expectEqual(std.process.Child.Term{ .exited = c.exit }, r.term);
        const said = if (c.exit == 1) r.stdout else r.stderr;
        try testing.expect(std.mem.find(u8, said, "stuck: still running after 10 s") != null);
    }
}
