const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Os = std.Target.Os.Tag;
const dirs = @import("../fs/dirs.zig");
const path = @import("../fs/path.zig");
const fs_reason = @import("../fs/reason.zig");
const lua = @import("lua.zig");

const file_name = "config.lua";

pub const controls_module = "controls";
const controls_file = @import("../controls/file.zig").name;

const builtin_config = "return { controls = require \"controls\" }";

const max_bytes = lua.max_module_bytes;

pub const Options = struct {
    explicit: ?[]const u8 = null,
    skip: bool = false,
    os: Os = builtin.os.tag,
    env: dirs.Env,
    budget: Io.Duration = .fromSeconds(1),
    controls: bool = false,
};

pub const Loaded = union(enum) {
    defaults: Why,
    loaded: Ran,
    failed: struct { path: []const u8, output: []const u8, message: []const u8 },

    pub const Why = union(enum) {
        skipped,
        missing: []const u8,
        no_home,
    };
};

const Ran = struct {
    path: []const u8,
    builtin: bool = false,
    output: []const u8,
    value: lua.Value,
    required: []const []const u8 = &.{},
    controls_path: ?[]const u8 = null,
    controls: ?lua.Value = null,

    pub fn requires(r: Ran, module: []const u8) bool {
        for (r.required) |m| if (std.mem.eql(u8, m, module)) return true;
        return false;
    }
};

pub fn resolvePath(arena: Allocator, opts: Options) Allocator.Error!?[]const u8 {
    if (opts.skip) return null;
    if (opts.explicit) |p| return try path.expandHome(arena, p, dirs.homeDir(opts.os, opts.env), opts.os);
    const dir = dirs.configDir(arena, opts.os, opts.env) catch |err| switch (err) {
        error.NoHomeDirectory => return null,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return try path.join(arena, dir, file_name, opts.os);
}

pub fn load(io: Io, arena: Allocator, opts: Options) Allocator.Error!Loaded {
    if (opts.skip) return .{ .defaults = .skipped };
    const p = try resolvePath(arena, opts) orelse return .{ .defaults = .no_home };
    const dir = Io.Dir.path.dirname(p) orelse ".";
    var builtin_ran = false;
    const source = switch (try readFile(io, arena, p)) {
        .bytes => |b| b,
        .missing => if (opts.explicit != null)
            return failedRead(arena, p, "no such file")
        else if (opts.controls) blk: {
            builtin_ran = true;
            break :blk builtin_config;
        } else return .{ .defaults = .{ .missing = p } },
        .failed => |why| return failedRead(arena, p, why),
    };
    var ran: Ran = .{ .path = p, .builtin = builtin_ran, .output = "", .value = .nil };
    if (opts.controls) {
        const cp = try Io.Dir.path.join(arena, &.{ dir, controls_file });
        ran.controls_path = cp;
        switch (try readFile(io, arena, cp)) {
            .missing => {},
            .failed => |why| return failedRead(arena, cp, why),
            .bytes => |b| {
                const res = try lua.run(io, arena, .{ .source = b, .name = controls_file, .module_dir = dir, .budget = opts.budget });
                switch (res.outcome) {
                    .value => |v| ran.controls = v,
                    .failed => |m| return .{ .failed = .{ .path = cp, .output = res.output, .message = m } },
                }
            },
        }
    }
    const res = try lua.run(io, arena, .{
        .source = source,
        .name = if (builtin_ran) "(built-in config)" else Io.Dir.path.basename(p),
        .module_dir = dir,
        .empty_modules = &.{controls_module},
        .budget = opts.budget,
    });
    ran.output = res.output;
    ran.required = res.required;
    switch (res.outcome) {
        .value => |v| ran.value = v,
        .failed => |m| return .{ .failed = .{ .path = p, .output = res.output, .message = m } },
    }
    return .{ .loaded = ran };
}

const Read = union(enum) { bytes: []const u8, missing, failed: []const u8 };

fn readFile(io: Io, arena: Allocator, p: []const u8) Allocator.Error!Read {
    const bytes = Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(max_bytes)) catch |err| return switch (err) {
        error.FileNotFound => .missing,
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => .{ .failed = try arena.print("larger than {d} KiB", .{max_bytes / 1024}) },
        else => .{ .failed = fs_reason.of(err) },
    };
    return .{ .bytes = bytes };
}

fn failedRead(arena: Allocator, p: []const u8, why: []const u8) Allocator.Error!Loaded {
    return .{ .failed = .{ .path = p, .output = "", .message = try arena.print("{s}: {s}", .{ p, why }) } };
}

const testing = std.testing;

pub const TestDir = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    path: []const u8,

    pub fn init() !TestDir {
        var t: TestDir = .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator), .path = undefined };
        t.path = try t.tmp.dir.realPathFileAlloc(testing.io, ".", t.arena.allocator());
        return t;
    }

    pub fn deinit(t: *TestDir) void {
        t.arena.deinit();
        t.tmp.cleanup();
    }

    pub fn a(t: *TestDir) Allocator {
        return t.arena.allocator();
    }

    pub fn sub(t: *TestDir, rel: []const u8) ![:0]const u8 {
        return Io.Dir.path.joinZ(t.a(), &.{ t.path, rel });
    }

    pub fn env(t: *const TestDir) dirs.Env {
        return if (builtin.os.tag == .windows) .{ .app_data = t.path, .home = t.path } else .{ .xdg_config_home = t.path, .home = t.path };
    }

    pub fn envAt(t: *TestDir, rel: []const u8) !dirs.Env {
        const base = try t.sub(rel);
        return if (builtin.os.tag == .windows) .{ .app_data = base } else .{ .xdg_config_home = base, .home = "/nonexistent-home" };
    }

    pub fn configPath(t: *TestDir) ![]const u8 {
        return Io.Dir.path.join(t.a(), &.{ t.path, "temui", file_name });
    }

    pub fn write(t: *TestDir, rel: []const u8, data: []const u8) !void {
        if (Io.Dir.path.dirname(rel)) |d| try t.tmp.dir.createDirPath(testing.io, d);
        try t.tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = data });
    }

    pub fn read(t: *TestDir, rel: []const u8) ![]const u8 {
        return t.tmp.dir.readFileAlloc(testing.io, rel, t.a(), .limited(1 << 20));
    }
};

test "resolvePath" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("/x/temui/config.lua", (try resolvePath(a, .{ .os = .linux, .env = .{ .xdg_config_home = "/x" } })).?);
    try testing.expectEqualStrings("/h/.config/temui/config.lua", (try resolvePath(a, .{ .os = .linux, .env = .{ .home = "/h" } })).?);
    try testing.expectEqualStrings("/Users/a/.config/temui/config.lua", (try resolvePath(a, .{ .os = .macos, .env = .{ .home = "/Users/a" } })).?);
    try testing.expectEqualStrings("C:\\R\\temui\\config.lua", (try resolvePath(a, .{ .os = .windows, .env = .{ .app_data = "C:\\R" } })).?);
    try testing.expectEqualStrings("/h/c.lua", (try resolvePath(a, .{ .os = .linux, .explicit = "~/c.lua", .env = .{ .home = "/h" } })).?);
    try testing.expectEqualStrings("C:\\U\\c.lua", (try resolvePath(a, .{ .os = .windows, .explicit = "~\\c.lua", .env = .{ .user_profile = "C:\\U", .home = "/h" } })).?);
    try testing.expectEqualStrings("rel/c.lua", (try resolvePath(a, .{ .os = .linux, .explicit = "rel/c.lua", .env = .{} })).?);
    try testing.expectEqualStrings("~x/c.lua", (try resolvePath(a, .{ .os = .linux, .explicit = "~x/c.lua", .env = .{ .home = "/h" } })).?);
    try testing.expectEqualStrings("/c.lua", (try resolvePath(a, .{ .os = .linux, .explicit = "/c.lua", .env = .{} })).?);
    try testing.expectEqual(null, try resolvePath(a, .{ .os = .linux, .env = .{} }));
    try testing.expectEqual(null, try resolvePath(a, .{ .os = .linux, .skip = true, .explicit = "/c.lua", .env = .{ .home = "/h" } }));
}

test "a missing default file means defaults" {
    var t: TestDir = try .init();
    defer t.deinit();
    const got = try load(testing.io, t.a(), .{ .env = try t.envAt("cfg") });
    const want = try Io.Dir.path.join(t.a(), &.{ t.path, "cfg", "temui", file_name });
    try testing.expectEqualStrings(want, got.defaults.missing);
}

test "--no-config and no home mean defaults" {
    var t: TestDir = try .init();
    defer t.deinit();
    try t.write("cfg/temui/config.lua", "error('should not run')");
    try testing.expect((try load(testing.io, t.a(), .{ .skip = true, .env = try t.envAt("cfg") })).defaults == .skipped);
    try testing.expect((try load(testing.io, t.a(), .{ .env = .{} })).defaults == .no_home);
}

test "the default file is run, and require finds its siblings" {
    var t: TestDir = try .init();
    defer t.deinit();
    try t.write("cfg/temui/config.lua", "print('hi')\nreturn { audio = { step = require('step') } }");
    try t.write("cfg/temui/step.lua", "return 30");
    const got = (try load(testing.io, t.a(), .{ .env = try t.envAt("cfg") })).loaded;
    try testing.expectEqual(@as(i64, 30), got.value.get("audio").?.get("step").?.integer);
    try testing.expectEqualStrings("hi\n", got.output);
    try testing.expect(std.mem.endsWith(u8, got.path, file_name));
}

test "--config names any file, and its directory is the module directory" {
    var t: TestDir = try .init();
    defer t.deinit();
    try t.write("cfg/temui/config.lua", "error('the default should not run')");
    try t.write("elsewhere/mine.lua", "return { x = require('m') }");
    try t.write("elsewhere/m.lua", "return 'here'");
    const p = try t.sub("elsewhere/mine.lua");
    const got = (try load(testing.io, t.a(), .{ .explicit = p, .env = try t.envAt("cfg") })).loaded;
    try testing.expectEqualStrings("here", got.value.get("x").?.string);
    try testing.expectEqualStrings(p, got.path);
}

test "a missing --config file is an error" {
    var t: TestDir = try .init();
    defer t.deinit();
    const p = try t.sub("nope.lua");
    const got = (try load(testing.io, t.a(), .{ .explicit = p, .env = .{} })).failed;
    try testing.expectEqualStrings(p, got.path);
    try testing.expectEqualStrings(try t.a().print("{s}: no such file", .{p}), got.message);
}

test "a directory where the file should be is an error" {
    var t: TestDir = try .init();
    defer t.deinit();
    try t.tmp.dir.createDirPath(testing.io, "cfg/temui/config.lua");
    const got = (try load(testing.io, t.a(), .{ .env = try t.envAt("cfg") })).failed;
    try testing.expect(std.mem.endsWith(u8, got.message, ": is a directory"));
}

test "a file over the size limit is an error" {
    var t: TestDir = try .init();
    defer t.deinit();
    const big = try t.a().alloc(u8, max_bytes + 1);
    @memset(big, ' ');
    try t.write("cfg/temui/config.lua", big);
    const got = (try load(testing.io, t.a(), .{ .env = try t.envAt("cfg") })).failed;
    try testing.expect(std.mem.endsWith(u8, got.message, ": larger than 1024 KiB"));
}

test "Lua errors name the file by its base name, and keep the output" {
    var t: TestDir = try .init();
    defer t.deinit();
    try t.write("elsewhere/mine.lua", "print('before')\n\nerror('boom')");
    const got = (try load(testing.io, t.a(), .{ .explicit = try t.sub("elsewhere/mine.lua"), .env = .{} })).failed;
    try testing.expectEqualStrings("mine.lua:3: boom", got.message);
    try testing.expectEqualStrings("before\n", got.output);
}

test "the budget applies" {
    var t: TestDir = try .init();
    defer t.deinit();
    try t.write("cfg/temui/config.lua", "while true do end");
    const got = (try load(testing.io, t.a(), .{ .env = try t.envAt("cfg"), .budget = .fromMilliseconds(50) })).failed;
    try testing.expect(std.mem.startsWith(u8, got.message, "config.lua:1: "));
}

test "controls: the built-in config runs without config.lua and picks up controls.lua" {
    var t: TestDir = try .init();
    defer t.deinit();
    const env = try t.envAt("cfg");
    const empty = (try load(testing.io, t.a(), .{ .env = env, .controls = true })).loaded;
    try testing.expect(empty.builtin);
    try testing.expect(empty.requires(controls_module));
    try testing.expectEqual(0, empty.value.get("controls").?.table.len);
    try testing.expectEqual(null, empty.controls);
    try testing.expect(std.mem.endsWith(u8, empty.controls_path.?, controls_file));

    try t.write("cfg/temui/controls.lua", "return { gb = { { keys = { a = 'm' } } } }");
    const got = (try load(testing.io, t.a(), .{ .env = env, .controls = true })).loaded;
    try testing.expect(got.builtin);
    try testing.expectEqualStrings("m", got.value.get("controls").?.get("gb").?.table[0].value.get("keys").?.get("a").?.string);
    try testing.expect(got.controls.?.eql(got.value.get("controls").?));
    try testing.expect((try load(testing.io, t.a(), .{ .env = env })).defaults == .missing);
    try testing.expect((try load(testing.io, t.a(), .{ .env = env, .controls = true, .skip = true })).defaults == .skipped);
}

test "controls: controls.lua beside --config's file; a config that doesn't require it" {
    var t: TestDir = try .init();
    defer t.deinit();
    try t.write("elsewhere/mine.lua", "return { audio = { step = 30 } }");
    try t.write("elsewhere/controls.lua", "return { nes = {} }");
    const got = (try load(testing.io, t.a(), .{ .explicit = try t.sub("elsewhere/mine.lua"), .env = .{}, .controls = true })).loaded;
    try testing.expect(!got.builtin);
    try testing.expect(!got.requires(controls_module));
    try testing.expectEqualStrings(try t.sub("elsewhere" ++ Io.Dir.path.sep_str ++ "controls.lua"), got.controls_path.?);
    try testing.expect(got.controls.?.get("nes") != null);
}

test "controls: a broken controls.lua fails, required or not, naming it" {
    var t: TestDir = try .init();
    defer t.deinit();
    const env = try t.envAt("cfg");
    try t.write("cfg/temui/controls.lua", "return {\n  snes = ,\n}");
    for ([_]?[]const u8{ null, "return {}", "return { controls = require 'controls' }" }) |config| {
        if (config) |c| try t.write("cfg/temui/config.lua", c);
        const got = (try load(testing.io, t.a(), .{ .env = env, .controls = true })).failed;
        try testing.expect(std.mem.endsWith(u8, got.path, controls_file));
        try testing.expect(std.mem.startsWith(u8, got.message, "controls.lua:2: "));
    }
    try t.write("cfg/temui/config.lua", "return {}");
    try testing.expect((try load(testing.io, t.a(), .{ .env = env })) == .loaded);
}
