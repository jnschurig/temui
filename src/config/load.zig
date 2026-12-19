//! Finds `config.lua`, reads it (Zig's file API, so any path works) and runs
//! it through the shim. Returns the value tree for validation; nothing here
//! knows the config's keys.
//!
//! The default file may be missing (built-in defaults apply); a file named by
//! `--config` may not.
//!
//! `controls.lua` (item 11) is the module temui writes the controls screen's
//! remaps to, beside the config in use. `require "controls"` is `return {}`
//! until it exists. With `Options.controls`, the loader also runs it alone
//! (its own value, for validation and for saving), and a missing default
//! `config.lua` runs the built-in config, `return { controls = require
//! "controls" }`, so remaps apply without a config.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Os = std.Target.Os.Tag;
const dirs = @import("../fs/dirs.zig");
const path = @import("../fs/path.zig");
const fs_reason = @import("../fs/reason.zig");
const lua = @import("lua.zig");

pub const file_name = "config.lua";

/// The module temui writes remaps to, and its file.
pub const controls_module = "controls";
pub const controls_file = @import("../controls/file.zig").name;

/// What runs when there is no `config.lua` at the default path.
pub const builtin_config = "return { controls = require \"controls\" }";

/// The biggest config file read.
pub const max_bytes = lua.max_module_bytes;

pub const Options = struct {
    /// `--config <path>`, as typed (a leading `~` is expanded).
    explicit: ?[]const u8 = null,
    /// `--no-config`.
    skip: bool = false,
    os: Os = builtin.os.tag,
    env: dirs.Env,
    /// The wall-clock time the config may run for.
    budget: Io.Duration = .fromSeconds(1),
    /// Also run `controls.lua` alone, and the built-in config when the
    /// default file is missing: for the commands that play games, and
    /// `config check`.
    controls: bool = false,
};

pub const Loaded = union(enum) {
    /// No file was run; built-in defaults apply.
    defaults: Why,
    /// The file (or the built-in config) ran and returned `value`.
    loaded: Ran,
    /// The file couldn't be read or run, or `controls.lua` couldn't.
    /// `message` is `file:line: message` for Lua errors (`file` relative to
    /// the config's directory), or what went wrong reading it.
    failed: struct { path: []const u8, output: []const u8, message: []const u8 },

    pub const Why = union(enum) {
        /// `--no-config`.
        skipped,
        /// No file at the default path (and `Options.controls` off).
        missing: []const u8,
        /// No home directory to find the default path from.
        no_home,
    };
};

pub const Ran = struct {
    /// The config file; for the built-in config, the default path where
    /// there is no file.
    path: []const u8,
    /// The built-in config ran: there is no `config.lua`.
    builtin: bool = false,
    output: []const u8,
    value: lua.Value,
    /// The modules the config asked for.
    required: []const []const u8 = &.{},
    /// `controls.lua` beside the config, whether or not it exists; null
    /// without `Options.controls`.
    controls_path: ?[]const u8 = null,
    /// Its own value, run alone; null when there is no such file.
    controls: ?lua.Value = null,

    pub fn requires(r: Ran, module: []const u8) bool {
        for (r.required) |m| if (std.mem.eql(u8, m, module)) return true;
        return false;
    }
};

/// The config file in use: `--config` (with `~` expanded) or the default
/// path; null with `--no-config` or when there is no home directory.
/// Allocated in `arena`.
pub fn resolvePath(arena: Allocator, opts: Options) Allocator.Error!?[]const u8 {
    if (opts.skip) return null;
    if (opts.explicit) |p| return try path.expandHome(arena, p, dirs.homeDir(opts.os, opts.env), opts.os);
    const dir = dirs.configDir(arena, opts.os, opts.env) catch |err| switch (err) {
        error.NoHomeDirectory => return null,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return try path.join(arena, dir, file_name, opts.os);
}

/// Resolves, reads and runs the config. Everything returned is allocated in
/// `arena`.
pub fn load(io: Io, arena: Allocator, opts: Options) Allocator.Error!Loaded {
    if (opts.skip) return .{ .defaults = .skipped };
    const p = try resolvePath(arena, opts) orelse return .{ .defaults = .no_home };
    const dir = std.fs.path.dirname(p) orelse ".";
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
    // controls.lua first: its own errors name it, not the config that
    // requires it.
    if (opts.controls) {
        const cp = try std.fs.path.join(arena, &.{ dir, controls_file });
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
        .name = if (builtin_ran) "(built-in config)" else std.fs.path.basename(p),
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
        error.StreamTooLong => .{ .failed = try std.fmt.allocPrint(arena, "larger than {d} KiB", .{max_bytes / 1024}) },
        else => .{ .failed = fs_reason.of(err) },
    };
    return .{ .bytes = bytes };
}

fn failedRead(arena: Allocator, p: []const u8, why: []const u8) Allocator.Error!Loaded {
    return .{ .failed = .{ .path = p, .output = "", .message = try std.fmt.allocPrint(arena, "{s}: {s}", .{ p, why }) } };
}

// ---- Tests --------------------------------------------------------------------

const testing = std.testing;

/// Test-only: a temporary directory that stands in for the config home, for
/// the tests of `load`, `startup` and `command`.
pub const TestDir = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    /// The temp dir's absolute path.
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

    /// `<tmp>/<rel>`, absolute.
    pub fn sub(t: *TestDir, rel: []const u8) ![:0]const u8 {
        return std.fs.path.joinZ(t.a(), &.{ t.path, rel });
    }

    /// An environment whose config dir is `<tmp>/temui` and whose home is
    /// `<tmp>`.
    pub fn env(t: *const TestDir) dirs.Env {
        return if (builtin.os.tag == .windows) .{ .app_data = t.path, .home = t.path } else .{ .xdg_config_home = t.path, .home = t.path };
    }

    /// An environment whose config dir is `<tmp>/<rel>/temui`, with a home
    /// that doesn't exist.
    pub fn envAt(t: *TestDir, rel: []const u8) !dirs.Env {
        const base = try t.sub(rel);
        return if (builtin.os.tag == .windows) .{ .app_data = base } else .{ .xdg_config_home = base, .home = "/nonexistent-home" };
    }

    /// The default `config.lua` of `env()`.
    pub fn configPath(t: *TestDir) ![]const u8 {
        return std.fs.path.join(t.a(), &.{ t.path, "temui", file_name });
    }

    /// Writes `<tmp>/<rel>`, creating its directories.
    pub fn write(t: *TestDir, rel: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(rel)) |d| try t.tmp.dir.createDirPath(testing.io, d);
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
    // --config: as typed, with ~ expanded.
    try testing.expectEqualStrings("/h/c.lua", (try resolvePath(a, .{ .os = .linux, .explicit = "~/c.lua", .env = .{ .home = "/h" } })).?);
    try testing.expectEqualStrings("C:\\U\\c.lua", (try resolvePath(a, .{ .os = .windows, .explicit = "~\\c.lua", .env = .{ .user_profile = "C:\\U", .home = "/h" } })).?);
    try testing.expectEqualStrings("rel/c.lua", (try resolvePath(a, .{ .os = .linux, .explicit = "rel/c.lua", .env = .{} })).?);
    try testing.expectEqualStrings("~x/c.lua", (try resolvePath(a, .{ .os = .linux, .explicit = "~x/c.lua", .env = .{ .home = "/h" } })).?);
    // --config wins without a home; --no-config wins over everything.
    try testing.expectEqualStrings("/c.lua", (try resolvePath(a, .{ .os = .linux, .explicit = "/c.lua", .env = .{} })).?);
    try testing.expectEqual(null, try resolvePath(a, .{ .os = .linux, .env = .{} }));
    try testing.expectEqual(null, try resolvePath(a, .{ .os = .linux, .skip = true, .explicit = "/c.lua", .env = .{ .home = "/h" } }));
}

test "a missing default file means defaults" {
    var t: TestDir = try .init();
    defer t.deinit();
    const got = try load(testing.io, t.a(), .{ .env = try t.envAt("cfg") });
    const want = try std.fs.path.join(t.a(), &.{ t.path, "cfg", "temui", file_name });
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
    try testing.expectEqualStrings(try std.fmt.allocPrint(t.a(), "{s}: no such file", .{p}), got.message);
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
    // No controls.lua either: `require` finds an empty module.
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
    // Without `controls` (core): defaults, as before.
    try testing.expect((try load(testing.io, t.a(), .{ .env = env })).defaults == .missing);
    // --no-config runs nothing.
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
    try testing.expectEqualStrings(try t.sub("elsewhere" ++ std.fs.path.sep_str ++ "controls.lua"), got.controls_path.?);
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
    // Without `controls`, a config that doesn't require it never sees it.
    try t.write("cfg/temui/config.lua", "return {}");
    try testing.expect((try load(testing.io, t.a(), .{ .env = env })) == .loaded);
}
