//! Default log, cores, state, data and config directories per OS. Pure: the environment is passed
//! in, so every OS branch is testable on any host.

const std = @import("std");

/// The environment variables the functions here consult. Empty strings
/// count as unset.
pub const Env = struct {
    xdg_state_home: ?[]const u8 = null,
    xdg_data_home: ?[]const u8 = null,
    xdg_config_home: ?[]const u8 = null,
    home: ?[]const u8 = null,
    local_app_data: ?[]const u8 = null,
    /// `APPDATA`, the roaming profile on Windows (config).
    app_data: ?[]const u8 = null,
    /// `USERPROFILE`, the home directory on Windows (the path prompt's `~`).
    user_profile: ?[]const u8 = null,
};

pub const Error = error{NoHomeDirectory} || std.mem.Allocator.Error;

/// Returns the default log directory for `os`, allocated with `gpa`.
/// - Linux (and other Unix): `$XDG_STATE_HOME/temui/logs`, or
///   `$HOME/.local/state/temui/logs` when `XDG_STATE_HOME` is unset, empty or
///   relative (the XDG spec says relative values are invalid).
/// - macOS: `$HOME/Library/Logs/temui`
/// - Windows: `%LOCALAPPDATA%\temui\logs`
pub fn logDir(gpa: std.mem.Allocator, os: std.Target.Os.Tag, env: Env) Error![]u8 {
    switch (os) {
        .windows => {
            const base = nonEmpty(env.local_app_data) orelse return error.NoHomeDirectory;
            return join(gpa, '\\', base, &.{ "temui", "logs" });
        },
        .macos => {
            const home = nonEmpty(env.home) orelse return error.NoHomeDirectory;
            return join(gpa, '/', home, &.{ "Library", "Logs", "temui" });
        },
        else => {
            if (nonEmpty(env.xdg_state_home)) |xdg| {
                if (xdg[0] == '/') return join(gpa, '/', xdg, &.{ "temui", "logs" });
            }
            const home = nonEmpty(env.home) orelse return error.NoHomeDirectory;
            return join(gpa, '/', home, &.{ ".local", "state", "temui", "logs" });
        },
    }
}

/// Returns the directory installed cores live in, allocated with `gpa`.
/// Installed cores are pinned, so they are user data rather than cache (D4).
/// - Linux (and other Unix): `$XDG_DATA_HOME/temui/cores`, or
///   `$HOME/.local/share/temui/cores` when `XDG_DATA_HOME` is unset, empty or
///   relative.
/// - macOS: `$HOME/Library/Application Support/temui/cores`
/// - Windows: `%LOCALAPPDATA%\temui\cores`
pub fn coresDir(gpa: std.mem.Allocator, os: std.Target.Os.Tag, env: Env) Error![]u8 {
    switch (os) {
        .windows => {
            const base = nonEmpty(env.local_app_data) orelse return error.NoHomeDirectory;
            return join(gpa, '\\', base, &.{ "temui", "cores" });
        },
        .macos => {
            const home = nonEmpty(env.home) orelse return error.NoHomeDirectory;
            return join(gpa, '/', home, &.{ "Library", "Application Support", "temui", "cores" });
        },
        else => {
            if (nonEmpty(env.xdg_data_home)) |xdg| {
                if (xdg[0] == '/') return join(gpa, '/', xdg, &.{ "temui", "cores" });
            }
            const home = nonEmpty(env.home) orelse return error.NoHomeDirectory;
            return join(gpa, '/', home, &.{ ".local", "share", "temui", "cores" });
        },
    }
}

/// Returns the per-user state directory (the browser's state file), allocated
/// with `gpa`. It is disposable state, not user data.
/// - Linux (and other Unix): `$XDG_STATE_HOME/temui`, or
///   `$HOME/.local/state/temui` when `XDG_STATE_HOME` is unset, empty or
///   relative.
/// - macOS: `$HOME/Library/Application Support/temui`
/// - Windows: `%LOCALAPPDATA%\temui`
pub fn stateDir(gpa: std.mem.Allocator, os: std.Target.Os.Tag, env: Env) Error![]u8 {
    switch (os) {
        .windows => {
            const base = nonEmpty(env.local_app_data) orelse return error.NoHomeDirectory;
            return join(gpa, '\\', base, &.{"temui"});
        },
        .macos => {
            const home = nonEmpty(env.home) orelse return error.NoHomeDirectory;
            return join(gpa, '/', home, &.{ "Library", "Application Support", "temui" });
        },
        else => {
            if (nonEmpty(env.xdg_state_home)) |xdg| {
                if (xdg[0] == '/') return join(gpa, '/', xdg, &.{"temui"});
            }
            const home = nonEmpty(env.home) orelse return error.NoHomeDirectory;
            return join(gpa, '/', home, &.{ ".local", "state", "temui" });
        },
    }
}

/// Returns the per-user data directory, the default root of saves and save
/// states (user data, unlike `stateDir`'s), allocated with `gpa`.
/// - Linux (and other Unix): `$XDG_DATA_HOME/temui`, or
///   `$HOME/.local/share/temui` when `XDG_DATA_HOME` is unset, empty or
///   relative.
/// - macOS: `$HOME/Library/Application Support/temui`
/// - Windows: `%APPDATA%\temui` (roaming, like the config)
pub fn dataDir(gpa: std.mem.Allocator, os: std.Target.Os.Tag, env: Env) Error![]u8 {
    switch (os) {
        .windows => {
            const base = nonEmpty(env.app_data) orelse return error.NoHomeDirectory;
            return join(gpa, '\\', base, &.{"temui"});
        },
        .macos => {
            const home = nonEmpty(env.home) orelse return error.NoHomeDirectory;
            return join(gpa, '/', home, &.{ "Library", "Application Support", "temui" });
        },
        else => {
            if (nonEmpty(env.xdg_data_home)) |xdg| {
                if (xdg[0] == '/') return join(gpa, '/', xdg, &.{"temui"});
            }
            const home = nonEmpty(env.home) orelse return error.NoHomeDirectory;
            return join(gpa, '/', home, &.{ ".local", "share", "temui" });
        },
    }
}

/// Returns the directory `config.lua` lives in, allocated with `gpa`.
/// - Linux, macOS (and other Unix): `$XDG_CONFIG_HOME/temui`, or
///   `$HOME/.config/temui` when `XDG_CONFIG_HOME` is unset, empty or relative.
///   macOS uses `~/.config` as terminal tools there do, not
///   `~/Library/Application Support` (where its state, logs and cores go).
/// - Windows: `%APPDATA%\temui` (roaming: config follows the user).
pub fn configDir(gpa: std.mem.Allocator, os: std.Target.Os.Tag, env: Env) Error![]u8 {
    switch (os) {
        .windows => {
            const base = nonEmpty(env.app_data) orelse return error.NoHomeDirectory;
            return join(gpa, '\\', base, &.{"temui"});
        },
        else => {
            if (nonEmpty(env.xdg_config_home)) |xdg| {
                if (xdg[0] == '/') return join(gpa, '/', xdg, &.{"temui"});
            }
            const home = nonEmpty(env.home) orelse return error.NoHomeDirectory;
            return join(gpa, '/', home, &.{ ".config", "temui" });
        },
    }
}

/// The user's home directory, what a leading `~` stands for: `USERPROFILE`
/// on Windows, `HOME` elsewhere. Null when unset or empty.
pub fn homeDir(os: std.Target.Os.Tag, env: Env) ?[]const u8 {
    return nonEmpty(if (os == .windows) env.user_profile else env.home);
}

/// Reads the variables the functions here need from the process environment.
/// This is the only place that touches the real environment.
pub fn envFromProcess(map: *const std.process.Environ.Map) Env {
    return .{
        .xdg_state_home = map.get("XDG_STATE_HOME"),
        .xdg_data_home = map.get("XDG_DATA_HOME"),
        .xdg_config_home = map.get("XDG_CONFIG_HOME"),
        .home = map.get("HOME"),
        .local_app_data = map.get("LOCALAPPDATA"),
        .app_data = map.get("APPDATA"),
        .user_profile = map.get("USERPROFILE"),
    };
}

fn nonEmpty(s: ?[]const u8) ?[]const u8 {
    const v = s orelse return null;
    return if (v.len == 0) null else v;
}

/// Joins `base` and `parts` with `sep`, dropping trailing separators from
/// `base`. Uses the target's separator rather than the host's.
fn join(gpa: std.mem.Allocator, sep: u8, base: []const u8, parts: []const []const u8) Error![]u8 {
    const trimmed = std.mem.trimEnd(u8, base, if (sep == '\\') "\\/" else "/");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, trimmed);
    for (parts) |p| {
        try out.append(gpa, sep);
        try out.appendSlice(gpa, p);
    }
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

fn expectDir(want: []const u8, os: std.Target.Os.Tag, env: Env) !void {
    const got = try logDir(testing.allocator, os, env);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "linux uses XDG_STATE_HOME when absolute" {
    try expectDir("/xdg/temui/logs", .linux, .{ .xdg_state_home = "/xdg", .home = "/home/a" });
    try expectDir("/xdg/temui/logs", .linux, .{ .xdg_state_home = "/xdg/", .home = "/home/a" });
    try expectDir("/xdg/temui/logs", .linux, .{ .xdg_state_home = "/xdg" });
}

test "linux falls back to HOME when XDG_STATE_HOME is unset, empty or relative" {
    try expectDir("/home/a/.local/state/temui/logs", .linux, .{ .home = "/home/a" });
    try expectDir("/home/a/.local/state/temui/logs", .linux, .{ .xdg_state_home = "", .home = "/home/a" });
    try expectDir("/home/a/.local/state/temui/logs", .linux, .{ .xdg_state_home = "rel/state", .home = "/home/a" });
    try expectDir("/home/a/.local/state/temui/logs", .linux, .{ .home = "/home/a/" });
}

test "linux without HOME" {
    try testing.expectError(error.NoHomeDirectory, logDir(testing.allocator, .linux, .{}));
    try testing.expectError(error.NoHomeDirectory, logDir(testing.allocator, .linux, .{ .home = "" }));
    try testing.expectError(error.NoHomeDirectory, logDir(testing.allocator, .linux, .{ .xdg_state_home = "rel" }));
}

test "macos" {
    try expectDir("/Users/a/Library/Logs/temui", .macos, .{ .home = "/Users/a", .xdg_state_home = "/xdg" });
    try testing.expectError(error.NoHomeDirectory, logDir(testing.allocator, .macos, .{}));
    try testing.expectError(error.NoHomeDirectory, logDir(testing.allocator, .macos, .{ .home = "" }));
}

test "windows" {
    try expectDir("C:\\Users\\a\\AppData\\Local\\temui\\logs", .windows, .{ .local_app_data = "C:\\Users\\a\\AppData\\Local" });
    try expectDir("C:\\L\\temui\\logs", .windows, .{ .local_app_data = "C:\\L\\" });
    try testing.expectError(error.NoHomeDirectory, logDir(testing.allocator, .windows, .{ .home = "C:\\Users\\a" }));
    try testing.expectError(error.NoHomeDirectory, logDir(testing.allocator, .windows, .{ .local_app_data = "" }));
}

fn expectCores(want: []const u8, os: std.Target.Os.Tag, env: Env) !void {
    const got = try coresDir(testing.allocator, os, env);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "cores: linux uses XDG_DATA_HOME when absolute" {
    try expectCores("/xdg/temui/cores", .linux, .{ .xdg_data_home = "/xdg", .home = "/home/a" });
    try expectCores("/xdg/temui/cores", .linux, .{ .xdg_data_home = "/xdg/", .home = "/home/a" });
    try expectCores("/xdg/temui/cores", .linux, .{ .xdg_data_home = "/xdg" });
}

test "cores: linux falls back to HOME when XDG_DATA_HOME is unset, empty or relative" {
    try expectCores("/home/a/.local/share/temui/cores", .linux, .{ .home = "/home/a" });
    try expectCores("/home/a/.local/share/temui/cores", .linux, .{ .xdg_data_home = "", .home = "/home/a" });
    try expectCores("/home/a/.local/share/temui/cores", .linux, .{ .xdg_data_home = "rel/data", .home = "/home/a" });
    try expectCores("/home/a/.local/share/temui/cores", .linux, .{ .home = "/home/a/" });
    // XDG_STATE_HOME is for logs only.
    try expectCores("/home/a/.local/share/temui/cores", .linux, .{ .xdg_state_home = "/xdg", .home = "/home/a" });
}

test "cores: linux without HOME" {
    try testing.expectError(error.NoHomeDirectory, coresDir(testing.allocator, .linux, .{}));
    try testing.expectError(error.NoHomeDirectory, coresDir(testing.allocator, .linux, .{ .home = "" }));
    try testing.expectError(error.NoHomeDirectory, coresDir(testing.allocator, .linux, .{ .xdg_data_home = "rel" }));
}

test "cores: macos" {
    try expectCores("/Users/a/Library/Application Support/temui/cores", .macos, .{ .home = "/Users/a", .xdg_data_home = "/xdg" });
    try expectCores("/Users/a/Library/Application Support/temui/cores", .macos, .{ .home = "/Users/a/" });
    try testing.expectError(error.NoHomeDirectory, coresDir(testing.allocator, .macos, .{}));
    try testing.expectError(error.NoHomeDirectory, coresDir(testing.allocator, .macos, .{ .home = "" }));
}

test "cores: windows" {
    try expectCores("C:\\Users\\a\\AppData\\Local\\temui\\cores", .windows, .{ .local_app_data = "C:\\Users\\a\\AppData\\Local" });
    try expectCores("C:\\L\\temui\\cores", .windows, .{ .local_app_data = "C:\\L\\" });
    try testing.expectError(error.NoHomeDirectory, coresDir(testing.allocator, .windows, .{ .home = "C:\\Users\\a" }));
    try testing.expectError(error.NoHomeDirectory, coresDir(testing.allocator, .windows, .{ .local_app_data = "" }));
}

fn expectState(want: []const u8, os: std.Target.Os.Tag, env: Env) !void {
    const got = try stateDir(testing.allocator, os, env);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "state: linux uses XDG_STATE_HOME when absolute" {
    try expectState("/xdg/temui", .linux, .{ .xdg_state_home = "/xdg", .home = "/home/a" });
    try expectState("/xdg/temui", .linux, .{ .xdg_state_home = "/xdg/", .home = "/home/a" });
    try expectState("/xdg/temui", .linux, .{ .xdg_state_home = "/xdg" });
}

test "state: linux falls back to HOME when XDG_STATE_HOME is unset, empty or relative" {
    try expectState("/home/a/.local/state/temui", .linux, .{ .home = "/home/a" });
    try expectState("/home/a/.local/state/temui", .linux, .{ .xdg_state_home = "", .home = "/home/a" });
    try expectState("/home/a/.local/state/temui", .linux, .{ .xdg_state_home = "rel", .home = "/home/a/" });
    // XDG_DATA_HOME is for cores only.
    try expectState("/home/a/.local/state/temui", .linux, .{ .xdg_data_home = "/d", .home = "/home/a" });
    try testing.expectError(error.NoHomeDirectory, stateDir(testing.allocator, .linux, .{ .xdg_state_home = "rel" }));
}

test "state: macos" {
    try expectState("/Users/a/Library/Application Support/temui", .macos, .{ .home = "/Users/a", .xdg_state_home = "/xdg" });
    try testing.expectError(error.NoHomeDirectory, stateDir(testing.allocator, .macos, .{ .home = "" }));
}

test "state: windows" {
    try expectState("C:\\L\\temui", .windows, .{ .local_app_data = "C:\\L\\", .user_profile = "C:\\Users\\a" });
    try testing.expectError(error.NoHomeDirectory, stateDir(testing.allocator, .windows, .{ .user_profile = "C:\\Users\\a" }));
}

fn expectData(want: []const u8, os: std.Target.Os.Tag, env: Env) !void {
    const got = try dataDir(testing.allocator, os, env);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "data: linux uses XDG_DATA_HOME when absolute" {
    try expectData("/xdg/temui", .linux, .{ .xdg_data_home = "/xdg", .home = "/home/a" });
    try expectData("/xdg/temui", .linux, .{ .xdg_data_home = "/xdg/", .home = "/home/a" });
    try expectData("/xdg/temui", .linux, .{ .xdg_data_home = "/xdg" });
}

test "data: linux falls back to HOME when XDG_DATA_HOME is unset, empty or relative" {
    try expectData("/home/a/.local/share/temui", .linux, .{ .home = "/home/a" });
    try expectData("/home/a/.local/share/temui", .linux, .{ .xdg_data_home = "", .home = "/home/a" });
    try expectData("/home/a/.local/share/temui", .linux, .{ .xdg_data_home = "rel", .home = "/home/a/" });
    // The other XDG variables don't move data.
    try expectData("/home/a/.local/share/temui", .linux, .{ .xdg_state_home = "/s", .xdg_config_home = "/c", .home = "/home/a" });
    try testing.expectError(error.NoHomeDirectory, dataDir(testing.allocator, .linux, .{}));
    try testing.expectError(error.NoHomeDirectory, dataDir(testing.allocator, .linux, .{ .xdg_data_home = "rel" }));
}

test "data: macos" {
    try expectData("/Users/a/Library/Application Support/temui", .macos, .{ .home = "/Users/a", .xdg_data_home = "/xdg" });
    try expectData("/Users/a/Library/Application Support/temui", .macos, .{ .home = "/Users/a/" });
    try testing.expectError(error.NoHomeDirectory, dataDir(testing.allocator, .macos, .{ .home = "" }));
}

test "data: windows uses APPDATA" {
    try expectData("C:\\Users\\a\\AppData\\Roaming\\temui", .windows, .{ .app_data = "C:\\Users\\a\\AppData\\Roaming" });
    try expectData("C:\\R\\temui", .windows, .{ .app_data = "C:\\R\\", .local_app_data = "C:\\L" });
    try testing.expectError(error.NoHomeDirectory, dataDir(testing.allocator, .windows, .{ .local_app_data = "C:\\L" }));
    try testing.expectError(error.NoHomeDirectory, dataDir(testing.allocator, .windows, .{ .app_data = "" }));
}

fn expectConfig(want: []const u8, os: std.Target.Os.Tag, env: Env) !void {
    const got = try configDir(testing.allocator, os, env);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "config: linux uses XDG_CONFIG_HOME when absolute" {
    try expectConfig("/xdg/temui", .linux, .{ .xdg_config_home = "/xdg", .home = "/home/a" });
    try expectConfig("/xdg/temui", .linux, .{ .xdg_config_home = "/xdg/", .home = "/home/a" });
    try expectConfig("/xdg/temui", .linux, .{ .xdg_config_home = "/xdg" });
}

test "config: linux falls back to HOME when XDG_CONFIG_HOME is unset, empty or relative" {
    try expectConfig("/home/a/.config/temui", .linux, .{ .home = "/home/a" });
    try expectConfig("/home/a/.config/temui", .linux, .{ .xdg_config_home = "", .home = "/home/a" });
    try expectConfig("/home/a/.config/temui", .linux, .{ .xdg_config_home = "rel", .home = "/home/a/" });
    // The other XDG variables don't move config.
    try expectConfig("/home/a/.config/temui", .linux, .{ .xdg_state_home = "/s", .xdg_data_home = "/d", .home = "/home/a" });
    try testing.expectError(error.NoHomeDirectory, configDir(testing.allocator, .linux, .{}));
    try testing.expectError(error.NoHomeDirectory, configDir(testing.allocator, .linux, .{ .xdg_config_home = "rel" }));
}

test "config: macos uses XDG_CONFIG_HOME when absolute, else ~/.config" {
    try expectConfig("/xdg/temui", .macos, .{ .xdg_config_home = "/xdg", .home = "/Users/a" });
    try expectConfig("/xdg/temui", .macos, .{ .xdg_config_home = "/xdg/" });
    try expectConfig("/Users/a/.config/temui", .macos, .{ .home = "/Users/a" });
    try expectConfig("/Users/a/.config/temui", .macos, .{ .xdg_config_home = "", .home = "/Users/a" });
    try expectConfig("/Users/a/.config/temui", .macos, .{ .xdg_config_home = "rel", .home = "/Users/a/" });
    try testing.expectError(error.NoHomeDirectory, configDir(testing.allocator, .macos, .{}));
    try testing.expectError(error.NoHomeDirectory, configDir(testing.allocator, .macos, .{ .xdg_config_home = "rel" }));
}

test "config: windows uses APPDATA" {
    try expectConfig("C:\\Users\\a\\AppData\\Roaming\\temui", .windows, .{ .app_data = "C:\\Users\\a\\AppData\\Roaming" });
    try expectConfig("C:\\R\\temui", .windows, .{ .app_data = "C:\\R\\", .local_app_data = "C:\\L" });
    try testing.expectError(error.NoHomeDirectory, configDir(testing.allocator, .windows, .{ .local_app_data = "C:\\L", .xdg_config_home = "/xdg" }));
    try testing.expectError(error.NoHomeDirectory, configDir(testing.allocator, .windows, .{ .app_data = "" }));
}

test "homeDir" {
    try testing.expectEqualStrings("/h", homeDir(.linux, .{ .home = "/h", .user_profile = "C:\\U" }).?);
    try testing.expectEqualStrings("/h", homeDir(.macos, .{ .home = "/h" }).?);
    try testing.expectEqualStrings("C:\\U", homeDir(.windows, .{ .home = "/h", .user_profile = "C:\\U" }).?);
    try testing.expectEqual(null, homeDir(.linux, .{ .home = "" }));
    try testing.expectEqual(null, homeDir(.windows, .{ .home = "/h" }));
}

test "envFromProcess" {
    var map: std.process.Environ.Map = .init(testing.allocator);
    defer map.deinit();
    try map.put("HOME", "/h");
    try map.put("LOCALAPPDATA", "C:\\L");
    try map.put("XDG_DATA_HOME", "/d");
    try map.put("USERPROFILE", "C:\\Users\\a");
    try map.put("XDG_CONFIG_HOME", "/c");
    try map.put("APPDATA", "C:\\R");
    const env = envFromProcess(&map);
    try testing.expectEqualStrings("C:\\Users\\a", env.user_profile.?);
    try testing.expectEqualStrings("/d", env.xdg_data_home.?);
    try testing.expectEqualStrings("/h", env.home.?);
    try testing.expectEqualStrings("C:\\L", env.local_app_data.?);
    try testing.expectEqualStrings("/c", env.xdg_config_home.?);
    try testing.expectEqualStrings("C:\\R", env.app_data.?);
    try testing.expectEqual(null, env.xdg_state_home);
}
