const std = @import("std");
const builtin = @import("builtin");
const term_text = @import("../term/text.zig");

pub const Platform = enum {
    linux_x86_64,
    linux_aarch64,
    macos_x86_64,
    macos_aarch64,
    windows_x86_64,
    windows_aarch64,

    pub fn native() Platform {
        const arch = builtin.cpu.arch;
        return switch (builtin.os.tag) {
            .linux => if (arch == .aarch64) .linux_aarch64 else if (arch == .x86_64) .linux_x86_64 else @compileError("unsupported arch"),
            .macos => if (arch == .aarch64) .macos_aarch64 else if (arch == .x86_64) .macos_x86_64 else @compileError("unsupported arch"),
            .windows => if (arch == .aarch64) .windows_aarch64 else if (arch == .x86_64) .windows_x86_64 else @compileError("unsupported arch"),
            else => @compileError("unsupported OS"),
        };
    }

    pub fn buildbotDir(p: Platform) ?[]const u8 {
        return switch (p) {
            .linux_x86_64 => "linux/x86_64",
            .linux_aarch64 => "linux/aarch64",
            .macos_x86_64 => "apple/osx/x86_64",
            .macos_aarch64 => "apple/osx/arm64",
            .windows_x86_64 => "windows/x86_64",
            .windows_aarch64 => null,
        };
    }

    pub fn libExt(p: Platform) []const u8 {
        return switch (p) {
            .linux_x86_64, .linux_aarch64 => "so",
            .macos_x86_64, .macos_aarch64 => "dylib",
            .windows_x86_64, .windows_aarch64 => "dll",
        };
    }

    pub fn signed(p: Platform) bool {
        return switch (p) {
            .linux_x86_64, .linux_aarch64, .windows_x86_64 => true,
            .macos_x86_64, .macos_aarch64, .windows_aarch64 => false,
        };
    }

    pub fn name(p: Platform) []const u8 {
        return switch (p) {
            .linux_x86_64 => "linux-x86_64",
            .linux_aarch64 => "linux-aarch64",
            .macos_x86_64 => "macos-x86_64",
            .macos_aarch64 => "macos-aarch64",
            .windows_x86_64 => "windows-x86_64",
            .windows_aarch64 => "windows-aarch64",
        };
    }
};

pub const System = enum {
    snes,
    nes,
    gb,
    gbc,

    pub fn cores(s: System) []const []const u8 {
        return switch (s) {
            .snes => &.{"snes9x"},
            .nes => &.{ "fceumm", "nestopia" },
            .gb, .gbc => &.{ "gambatte", "sameboy" },
        };
    }

    pub fn defaultCore(s: System) []const u8 {
        return s.cores()[0];
    }

    pub fn alternative(s: System) ?[]const u8 {
        const c = s.cores();
        return if (c.len > 1) c[1] else null;
    }

    pub fn fromName(n: []const u8) ?System {
        return std.meta.stringToEnum(System, n);
    }
};

const rom_extensions = [_]struct { []const u8, System }{
    .{ ".sfc", .snes }, .{ ".smc", .snes }, .{ ".nes", .nes },
    .{ ".gb", .gb },    .{ ".gbc", .gbc },
};

pub fn systemForRom(path: []const u8) ?System {
    const ext = std.Io.Dir.path.extension(path);
    for (rom_extensions) |m| if (std.ascii.eqlIgnoreCase(ext, m[0])) return m[1];
    return null;
}

pub const max_core_name = 64;

pub const systems_text = term_text.joinList(@typeInfo(System).@"enum".field_names, ", ");

pub const rom_extensions_text = term_text.joinList(&extension_names, ", ");

pub const rom_extensions_or = term_text.joinList(&extension_names, " or ");

const extension_names = blk: {
    var out: [rom_extensions.len][]const u8 = undefined;
    for (rom_extensions, &out) |m, *o| o.* = m[0];
    break :blk out;
};

pub const core_name_rule = std.fmt.comptimePrint("[a-z0-9_], 1-{d} characters", .{max_core_name});

pub fn validCoreName(n: []const u8) bool {
    if (n.len == 0 or n.len > max_core_name) return false;
    for (n) |c| switch (c) {
        'a'...'z', '0'...'9', '_' => {},
        else => return false,
    };
    return true;
}

pub const Resolved = struct {
    core: []const u8,
    system: ?System = null,
};

pub fn resolveArg(arg: []const u8) error{InvalidName}!Resolved {
    if (System.fromName(arg)) |s| return .{ .core = s.defaultCore(), .system = s };
    if (!validCoreName(arg)) return error.InvalidName;
    return .{ .core = arg };
}

pub fn systemsFor(core: []const u8) std.EnumSet(System) {
    var set: std.EnumSet(System) = .empty;
    for (std.enums.values(System)) |s| {
        for (s.cores()) |c| if (std.mem.eql(u8, c, core)) set.insert(s);
    }
    return set;
}

pub fn placeRom(rom: []const u8, core_arg: []const u8) ?System {
    if (System.fromName(core_arg)) |s| return s;
    const by_ext = systemForRom(rom);
    const runs = systemsFor(core_arg);
    if (by_ext) |e| if (runs.contains(e)) return e;
    var it = runs.iterator();
    return it.next() orelse by_ext;
}

pub const LibNameBuf = [max_core_name + "_libretro.dylib".len]u8;

pub fn libFileName(buf: *LibNameBuf, core: []const u8, platform: Platform) []const u8 {
    std.debug.assert(validCoreName(core));
    return std.mem.print(buf, "{s}_libretro.{s}", .{ core, platform.libExt() }) catch unreachable;
}

const testing = std.testing;

test "native is one of the six" {
    _ = Platform.native().name();
}

test "platform tables" {
    try testing.expectEqualStrings("apple/osx/arm64", Platform.macos_aarch64.buildbotDir().?);
    try testing.expectEqualStrings("linux/aarch64", Platform.linux_aarch64.buildbotDir().?);
    try testing.expectEqual(null, Platform.windows_aarch64.buildbotDir());
    try testing.expectEqualStrings("dll", Platform.windows_x86_64.libExt());
    try testing.expect(Platform.linux_aarch64.signed());
    try testing.expect(Platform.windows_x86_64.signed());
    try testing.expect(!Platform.macos_x86_64.signed());
    try testing.expect(!Platform.macos_aarch64.signed());
    try testing.expectEqualStrings("linux-aarch64", Platform.linux_aarch64.name());
}

test "system map" {
    try testing.expectEqualStrings("snes9x", System.snes.defaultCore());
    try testing.expectEqual(null, System.snes.alternative());
    try testing.expectEqualStrings("nestopia", System.nes.alternative().?);
    try testing.expectEqualStrings("gambatte", System.gbc.defaultCore());
    try testing.expectEqualStrings("sameboy", System.gb.alternative().?);
}

test "systemForRom" {
    try testing.expectEqual(System.snes, systemForRom("a/b/game.sfc").?);
    try testing.expectEqual(System.snes, systemForRom("GAME.SMC").?);
    try testing.expectEqual(System.nes, systemForRom("x.Nes").?);
    try testing.expectEqual(System.gb, systemForRom("x.gb").?);
    try testing.expectEqual(System.gbc, systemForRom("x.GBC").?);
    try testing.expectEqual(null, systemForRom("x.zip"));
    try testing.expectEqual(null, systemForRom("sfc"));
    try testing.expectEqual(null, systemForRom("x.gb.bak"));
}

test "placeRom: --core first, then the extension" {
    try testing.expectEqual(System.snes, placeRom("/r/Game.sfc", "").?);
    try testing.expectEqual(System.gbc, placeRom("/r/Game.GBC", "").?);
    try testing.expectEqual(System.nes, placeRom("/r/Game.bin", "nes").?);
    try testing.expectEqual(System.nes, placeRom("/r/Game.bin", "fceumm").?);
    try testing.expectEqual(System.snes, placeRom("/r/Game.gb", "snes").?);
    try testing.expectEqual(System.gbc, placeRom("/r/Game.gbc", "gambatte").?);
    try testing.expectEqual(System.gb, placeRom("/r/Game.gb", "gambatte").?);
    try testing.expectEqual(System.gb, placeRom("/r/Game.bin", "gambatte").?);
    try testing.expectEqual(System.snes, placeRom("/r/Game.sfc", "./x_libretro.so").?);
    try testing.expectEqual(null, placeRom("/r/testcore.rom", "/x/temui_test_libretro.so"));
    try testing.expectEqual(null, placeRom("/r/testcore.rom", ""));
}

const a64: [64]u8 = @splat('a');
const a65: [65]u8 = @splat('a');

test "message lists follow the tables" {
    try testing.expectEqualStrings("snes, nes, gb, gbc", systems_text);
    try testing.expectEqualStrings(".sfc, .smc, .nes, .gb, .gbc", rom_extensions_text);
    try testing.expectEqualStrings(".sfc, .smc, .nes, .gb or .gbc", rom_extensions_or);
    try testing.expectEqualStrings("[a-z0-9_], 1-64 characters", core_name_rule);
}

test "validCoreName" {
    try testing.expect(validCoreName("snes9x"));
    try testing.expect(validCoreName("mame2003_plus"));
    try testing.expect(validCoreName(&a64));
    try testing.expect(!validCoreName(&a65));
    try testing.expect(!validCoreName(""));
    try testing.expect(!validCoreName("Snes9x"));
    try testing.expect(!validCoreName("../x"));
    try testing.expect(!validCoreName("a-b"));
    try testing.expect(!validCoreName("a/b"));
    try testing.expect(!validCoreName("a.so"));
}

test "resolveArg" {
    const s = try resolveArg("snes");
    try testing.expectEqualStrings("snes9x", s.core);
    try testing.expectEqual(System.snes, s.system.?);
    const g = try resolveArg("gbc");
    try testing.expectEqualStrings("gambatte", g.core);
    const c = try resolveArg("nestopia");
    try testing.expectEqualStrings("nestopia", c.core);
    try testing.expectEqual(null, c.system);
    try testing.expectError(error.InvalidName, resolveArg("../../etc"));
}

test "systemsFor" {
    const g = systemsFor("gambatte");
    try testing.expect(g.contains(.gb) and g.contains(.gbc) and !g.contains(.nes));
    try testing.expectEqual(1, systemsFor("nestopia").count());
    try testing.expectEqual(0, systemsFor("mgba").count());
}

test "libFileName" {
    var buf: LibNameBuf = undefined;
    try testing.expectEqualStrings("snes9x_libretro.so", libFileName(&buf, "snes9x", .linux_x86_64));
    try testing.expectEqualStrings("gambatte_libretro.dylib", libFileName(&buf, "gambatte", .macos_aarch64));
    try testing.expectEqualStrings(a64 ++ "_libretro.dylib", libFileName(&buf, &a64, .macos_x86_64));
}
