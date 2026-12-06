//! Finds `config.lua`, reads it (Zig's file API, so any path works) and runs
//! it through the shim. Returns the value tree for validation; nothing here
//! knows the config's keys.
//!
//! The default file may be missing (built-in defaults apply); a file named by
//! `--config` may not.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Os = std.Target.Os.Tag;
const paths = @import("../paths.zig");
const path = @import("../browse/path.zig");
const lua = @import("lua.zig");

pub const file_name = "config.lua";

/// The biggest config file read.
pub const max_bytes = lua.max_module_bytes;

pub const Options = struct {
    /// `--config <path>`, as typed (a leading `~` is expanded).
    explicit: ?[]const u8 = null,
    /// `--no-config`.
    skip: bool = false,
    os: Os = builtin.os.tag,
    env: paths.Env,
    /// The wall-clock time the config may run for.
    budget: Io.Duration = .fromSeconds(1),
};

pub const Loaded = union(enum) {
    /// No file was run; built-in defaults apply.
    defaults: Why,
    /// The file ran and returned `value`.
    loaded: struct { path: []const u8, output: []const u8, value: lua.Value },
    /// The file couldn't be read or run. `message` is `file:line: message`
    /// for Lua errors (`file` relative to the config's directory), or what
    /// went wrong reading it.
    failed: struct { path: []const u8, output: []const u8, message: []const u8 },

    pub const Why = union(enum) {
        /// `--no-config`.
        skipped,
        /// No file at the default path.
        missing: []const u8,
        /// No home directory to find the default path from.
        no_home,
    };
};

/// The config file in use: `--config` (with `~` expanded) or the default
/// path; null with `--no-config` or when there is no home directory.
/// Allocated in `arena`.
pub fn resolvePath(arena: Allocator, opts: Options) Allocator.Error!?[]const u8 {
    if (opts.skip) return null;
    if (opts.explicit) |p| return try path.expandHome(arena, p, paths.homeDir(opts.os, opts.env), opts.os);
    const dir = paths.configDir(arena, opts.os, opts.env) catch |err| switch (err) {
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
    const source = Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(max_bytes)) catch |err| {
        const why: []const u8 = switch (err) {
            error.FileNotFound => if (opts.explicit == null) return .{ .defaults = .{ .missing = p } } else "no such file",
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => try std.fmt.allocPrint(arena, "larger than {d} KiB", .{max_bytes / 1024}),
            error.IsDir => "is a directory",
            error.NotDir => "a parent is not a directory",
            error.AccessDenied, error.PermissionDenied => "permission denied",
            else => try std.fmt.allocPrint(arena, "cannot read it: {t}", .{err}),
        };
        return .{ .failed = .{ .path = p, .output = "", .message = try std.fmt.allocPrint(arena, "{s}: {s}", .{ p, why }) } };
    };
    const res = try lua.run(io, arena, .{
        .source = source,
        .name = std.fs.path.basename(p),
        .module_dir = std.fs.path.dirname(p) orelse ".",
        .budget = opts.budget,
    });
    return switch (res.outcome) {
        .value => |v| .{ .loaded = .{ .path = p, .output = res.output, .value = v } },
        .failed => |m| .{ .failed = .{ .path = p, .output = res.output, .message = m } },
    };
}

// ---- Tests --------------------------------------------------------------------

const testing = std.testing;

const Tmp = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    /// The temp dir's absolute path.
    dir: []const u8,

    fn init() !Tmp {
        var t: Tmp = .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator), .dir = undefined };
        t.dir = try t.tmp.dir.realPathFileAlloc(testing.io, ".", t.arena.allocator());
        return t;
    }

    fn deinit(t: *Tmp) void {
        t.arena.deinit();
        t.tmp.cleanup();
    }

    fn a(t: *Tmp) Allocator {
        return t.arena.allocator();
    }

    fn sub(t: *Tmp, rel: []const u8) ![]const u8 {
        return std.fs.path.join(t.a(), &.{ t.dir, rel });
    }

    /// An environment whose default config dir is `<tmp>/<rel>/temui`.
    fn env(t: *Tmp, rel: []const u8) !paths.Env {
        const base = try t.sub(rel);
        return if (builtin.os.tag == .windows) .{ .app_data = base } else .{ .xdg_config_home = base, .home = "/nonexistent-home" };
    }

    fn write(t: *Tmp, rel: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(rel)) |d| try t.tmp.dir.createDirPath(testing.io, d);
        try t.tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = data });
    }
};

test "resolvePath" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("/x/temui/config.lua", (try resolvePath(a, .{ .os = .linux, .env = .{ .xdg_config_home = "/x" } })).?);
    try testing.expectEqualStrings("/h/.config/temui/config.lua", (try resolvePath(a, .{ .os = .linux, .env = .{ .home = "/h" } })).?);
    try testing.expectEqualStrings("/Users/a/Library/Application Support/temui/config.lua", (try resolvePath(a, .{ .os = .macos, .env = .{ .home = "/Users/a" } })).?);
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
    var t: Tmp = try .init();
    defer t.deinit();
    const got = try load(testing.io, t.a(), .{ .env = try t.env("cfg") });
    const want = try std.fs.path.join(t.a(), &.{ t.dir, "cfg", "temui", file_name });
    try testing.expectEqualStrings(want, got.defaults.missing);
}

test "--no-config and no home mean defaults" {
    var t: Tmp = try .init();
    defer t.deinit();
    try t.write("cfg/temui/config.lua", "error('should not run')");
    try testing.expect((try load(testing.io, t.a(), .{ .skip = true, .env = try t.env("cfg") })).defaults == .skipped);
    try testing.expect((try load(testing.io, t.a(), .{ .env = .{} })).defaults == .no_home);
}

test "the default file is run, and require finds its siblings" {
    var t: Tmp = try .init();
    defer t.deinit();
    try t.write("cfg/temui/config.lua", "print('hi')\nreturn { audio = { step = require('step') } }");
    try t.write("cfg/temui/step.lua", "return 30");
    const got = (try load(testing.io, t.a(), .{ .env = try t.env("cfg") })).loaded;
    try testing.expectEqual(@as(i64, 30), got.value.get("audio").?.get("step").?.integer);
    try testing.expectEqualStrings("hi\n", got.output);
    try testing.expect(std.mem.endsWith(u8, got.path, file_name));
}

test "--config names any file, and its directory is the module directory" {
    var t: Tmp = try .init();
    defer t.deinit();
    try t.write("cfg/temui/config.lua", "error('the default should not run')");
    try t.write("elsewhere/mine.lua", "return { x = require('m') }");
    try t.write("elsewhere/m.lua", "return 'here'");
    const p = try t.sub("elsewhere/mine.lua");
    const got = (try load(testing.io, t.a(), .{ .explicit = p, .env = try t.env("cfg") })).loaded;
    try testing.expectEqualStrings("here", got.value.get("x").?.string);
    try testing.expectEqualStrings(p, got.path);
}

test "a missing --config file is an error" {
    var t: Tmp = try .init();
    defer t.deinit();
    const p = try t.sub("nope.lua");
    const got = (try load(testing.io, t.a(), .{ .explicit = p, .env = .{} })).failed;
    try testing.expectEqualStrings(p, got.path);
    try testing.expectEqualStrings(try std.fmt.allocPrint(t.a(), "{s}: no such file", .{p}), got.message);
}

test "a directory where the file should be is an error" {
    var t: Tmp = try .init();
    defer t.deinit();
    try t.tmp.dir.createDirPath(testing.io, "cfg/temui/config.lua");
    const got = (try load(testing.io, t.a(), .{ .env = try t.env("cfg") })).failed;
    try testing.expect(std.mem.endsWith(u8, got.message, ": is a directory"));
}

test "a file over the size limit is an error" {
    var t: Tmp = try .init();
    defer t.deinit();
    const big = try t.a().alloc(u8, max_bytes + 1);
    @memset(big, ' ');
    try t.write("cfg/temui/config.lua", big);
    const got = (try load(testing.io, t.a(), .{ .env = try t.env("cfg") })).failed;
    try testing.expect(std.mem.endsWith(u8, got.message, ": larger than 1024 KiB"));
}

test "Lua errors name the file by its base name, and keep the output" {
    var t: Tmp = try .init();
    defer t.deinit();
    try t.write("elsewhere/mine.lua", "print('before')\n\nerror('boom')");
    const got = (try load(testing.io, t.a(), .{ .explicit = try t.sub("elsewhere/mine.lua"), .env = .{} })).failed;
    try testing.expectEqualStrings("mine.lua:3: boom", got.message);
    try testing.expectEqualStrings("before\n", got.output);
}

test "the budget applies" {
    var t: Tmp = try .init();
    defer t.deinit();
    try t.write("cfg/temui/config.lua", "while true do end");
    const got = (try load(testing.io, t.a(), .{ .env = try t.env("cfg"), .budget = .fromMilliseconds(50) })).failed;
    try testing.expect(std.mem.startsWith(u8, got.message, "config.lua:1: "));
}
