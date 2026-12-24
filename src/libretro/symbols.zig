const std = @import("std");
const builtin = @import("builtin");
const c = @import("libretro");

pub const Symbols = struct {
    retro_set_environment: *const fn (c.retro_environment_t) callconv(.c) void,
    retro_set_video_refresh: *const fn (c.retro_video_refresh_t) callconv(.c) void,
    retro_set_audio_sample: *const fn (c.retro_audio_sample_t) callconv(.c) void,
    retro_set_audio_sample_batch: *const fn (c.retro_audio_sample_batch_t) callconv(.c) void,
    retro_set_input_poll: *const fn (c.retro_input_poll_t) callconv(.c) void,
    retro_set_input_state: *const fn (c.retro_input_state_t) callconv(.c) void,
    retro_init: *const fn () callconv(.c) void,
    retro_deinit: *const fn () callconv(.c) void,
    retro_api_version: *const fn () callconv(.c) c_uint,
    retro_get_system_info: *const fn (*c.struct_retro_system_info) callconv(.c) void,
    retro_get_system_av_info: *const fn (*c.struct_retro_system_av_info) callconv(.c) void,
    retro_set_controller_port_device: *const fn (c_uint, c_uint) callconv(.c) void,
    retro_reset: *const fn () callconv(.c) void,
    retro_run: *const fn () callconv(.c) void,
    retro_serialize_size: *const fn () callconv(.c) usize,
    retro_serialize: *const fn (?*anyopaque, usize) callconv(.c) bool,
    retro_unserialize: *const fn (?*const anyopaque, usize) callconv(.c) bool,
    retro_cheat_reset: *const fn () callconv(.c) void,
    retro_cheat_set: *const fn (c_uint, bool, [*c]const u8) callconv(.c) void,
    retro_load_game: *const fn (*const c.struct_retro_game_info) callconv(.c) bool,
    retro_load_game_special: *const fn (c_uint, [*c]const c.struct_retro_game_info, usize) callconv(.c) bool,
    retro_unload_game: *const fn () callconv(.c) void,
    retro_get_region: *const fn () callconv(.c) c_uint,
    retro_get_memory_data: *const fn (c_uint) callconv(.c) ?*anyopaque,
    retro_get_memory_size: *const fn (c_uint) callconv(.c) usize,
};

const symbol_names = @typeInfo(Symbols).@"struct".field_names;

pub fn resolve(
    ctx: anytype,
    comptime lookup: fn (@TypeOf(ctx), [:0]const u8) ?*anyopaque,
    missing: *[]const u8,
) error{MissingSymbol}!Symbols {
    var s: Symbols = undefined;
    inline for (symbol_names) |name| {
        const p = lookup(ctx, name) orelse {
            missing.* = name;
            return error.MissingSymbol;
        };
        @field(s, name) = @ptrCast(@alignCast(p));
    }
    return s;
}

const backend_links_externs_only_named_in_typeof = builtin.zig_backend == .stage2_x86_64;

comptime {
    if (!backend_links_externs_only_named_in_typeof) checkAgainstHeader();
}

fn checkAgainstHeader() void {
    @setEvalBranchQuota(100_000);
    for (symbol_names, @typeInfo(Symbols).@"struct".field_types) |name, Pointer| {
        if (!@hasDecl(c, name)) @compileError(name ++ " is not in libretro.h");
        if (!sameAbi(@typeInfo(Pointer).pointer.child, @TypeOf(@field(c, name))))
            @compileError(name ++ " differs from its declaration in libretro.h");
    }
    for (std.meta.declarations(c)) |name| {
        if (!std.mem.startsWith(u8, name, "retro_")) continue;
        if (@typeInfo(@TypeOf(@field(c, name))) == .@"fn" and !@hasField(Symbols, name))
            @compileError(name ++ " is in libretro.h but not in Symbols");
    }
}

fn sameAbi(A: type, B: type) bool {
    const a = @typeInfo(A).@"fn";
    const b = @typeInfo(B).@"fn";
    if (!std.meta.eql(a.attrs, b.attrs) or a.param_types.len != b.param_types.len) return false;
    for (a.param_types, b.param_types) |x, y| {
        if (!samePassing(x.?, y.?)) return false;
    }
    return samePassing(a.return_type.?, b.return_type.?);
}

fn samePassing(A: type, B: type) bool {
    return A == B or (isPointer(A) and isPointer(B));
}

fn isPointer(T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => true,
        .optional => |o| isPointer(o.child),
        else => false,
    };
}

const testing = std.testing;

test "a library that lacks one symbol is refused by that symbol's name" {
    const LacksSerialize = struct {
        fn dummy() callconv(.c) void {}
        fn lookup(_: void, name: [:0]const u8) ?*anyopaque {
            if (std.mem.eql(u8, name, "retro_serialize")) return null;
            return @ptrCast(@constCast(&dummy));
        }
    };
    var missing: []const u8 = "";
    try testing.expectError(error.MissingSymbol, resolve({}, LacksSerialize.lookup, &missing));
    try testing.expectEqualStrings("retro_serialize", missing);
}

test "a changed signature is noticed" {
    try testing.expect(comptime sameAbi(fn (?*anyopaque, usize) callconv(.c) bool, fn ([*c]u8, usize) callconv(.c) bool));
    try testing.expect(comptime !sameAbi(fn (c_uint) callconv(.c) void, fn (usize) callconv(.c) void));
    try testing.expect(comptime !sameAbi(fn (c_uint) callconv(.c) void, fn () callconv(.c) void));
    try testing.expect(comptime !sameAbi(fn () callconv(.c) void, fn () callconv(.c) bool));
    try testing.expect(comptime !sameAbi(fn () callconv(.c) void, fn () void));
}
