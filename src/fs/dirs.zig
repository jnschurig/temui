//! Default log, cores, state, data and config directories per OS. Pure:
//! the environment is passed in, so every OS branch is testable on any
//! host.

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
    // The runtime directory's (`control/rundir.zig`).
    xdg_runtime_dir: ?[]const u8 = null,
    tmpdir: ?[]const u8 = null,
    temui_runtime_dir: ?[]const u8 = null,
};

pub const Error = error{NoHomeDirectory} || std.mem.Allocator.Error;

/// Returns the default log directory for `os`, allocated with `gpa`.
/// - Linux (and other Unix): `$XDG_STATE_HOME/temui/logs`, or
///   `$HOME/.local/state/temui/logs` when `XDG_STATE_HOME` is unset, empty or
///   relative (the XDG spec says relative values are invalid).
/// - macOS: `$HOME/Library/Logs/temui`
/// - Windows: `%LOCALAPPDATA%\temui\logs`
pub fn logDir(gpa: std.mem.Allocator, os: std.Target.Os.Tag, env: Env) Error![]u8 {
    return userDir(gpa, os, env, .{ .windows = .local, .xdg = .state, .parts = &.{ "temui", "logs" }, .macos = &.{ "Library", "Logs", "temui" } });
}

/// Returns the directory installed cores live in, allocated with `gpa`.
/// Installed cores are pinned, so they are user data rather than cache (D4).
/// - Linux (and other Unix): `$XDG_DATA_HOME/temui/cores`, or
///   `$HOME/.local/share/temui/cores` when `XDG_DATA_HOME` is unset, empty or
///   relative.
/// - macOS: `$HOME/Library/Application Support/temui/cores`
/// - Windows: `%LOCALAPPDATA%\temui\cores`
pub fn coresDir(gpa: std.mem.Allocator, os: std.Target.Os.Tag, env: Env) Error![]u8 {
    return userDir(gpa, os, env, .{ .windows = .local, .xdg = .data, .parts = &.{ "temui", "cores" }, .macos = &.{ "Library", "Application Support", "temui", "cores" } });
}

/// Returns the per-user state directory (the browser's state file), allocated
/// with `gpa`. It is disposable state, not user data.
/// - Linux (and other Unix): `$XDG_STATE_HOME/temui`, or
///   `$HOME/.local/state/temui` when `XDG_STATE_HOME` is unset, empty or
///   relative.
/// - macOS: `$HOME/Library/Application Support/temui`
/// - Windows: `%LOCALAPPDATA%\temui`
pub fn stateDir(gpa: std.mem.Allocator, os: std.Target.Os.Tag, env: Env) Error![]u8 {
    return userDir(gpa, os, env, .{ .windows = .local, .xdg = .state, .parts = &.{"temui"}, .macos = &.{ "Library", "Application Support", "temui" } });
}

/// Returns the per-user data directory, the default root of saves and save
/// states (user data, unlike `stateDir`'s), allocated with `gpa`.
/// - Linux (and other Unix): `$XDG_DATA_HOME/temui`, or
///   `$HOME/.local/share/temui` when `XDG_DATA_HOME` is unset, empty or
///   relative.
/// - macOS: `$HOME/Library/Application Support/temui`
/// - Windows: `%APPDATA%\temui` (roaming, like the config)
pub fn dataDir(gpa: std.mem.Allocator, os: std.Target.Os.Tag, env: Env) Error![]u8 {
    return userDir(gpa, os, env, .{ .windows = .roaming, .xdg = .data, .parts = &.{"temui"}, .macos = &.{ "Library", "Application Support", "temui" } });
}

/// Returns the directory `config.lua` lives in, allocated with `gpa`.
/// - Linux, macOS (and other Unix): `$XDG_CONFIG_HOME/temui`, or
///   `$HOME/.config/temui` when `XDG_CONFIG_HOME` is unset, empty or relative.
///   macOS uses `~/.config` as terminal tools there do, not
///   `~/Library/Application Support` (where its state, logs and cores go).
/// - Windows: `%APPDATA%\temui` (roaming: config follows the user).
pub fn configDir(gpa: std.mem.Allocator, os: std.Target.Os.Tag, env: Env) Error![]u8 {
    return userDir(gpa, os, env, .{ .windows = .roaming, .xdg = .config, .parts = &.{"temui"}, .macos = null });
}

/// Where one of the directories above lives, per OS.
const Spec = struct {
    /// Windows: under `%LOCALAPPDATA%` or `%APPDATA%` (roaming), then `parts`.
    windows: enum { local, roaming },
    /// Linux (and other Unix): under this XDG variable, then `parts`.
    xdg: Xdg,
    /// The directory's own parts, below the Windows or XDG base.
    parts: []const []const u8,
    /// macOS: the parts below `$HOME`; null: as on Linux.
    macos: ?[]const []const u8,
};

const Xdg = enum {
    state,
    data,
    config,

    fn value(x: Xdg, env: Env) ?[]const u8 {
        return switch (x) {
            .state => env.xdg_state_home,
            .data => env.xdg_data_home,
            .config => env.xdg_config_home,
        };
    }

    /// The variable's default below `$HOME`, used when it is unset, empty
    /// or relative (the XDG spec says relative values are invalid).
    fn fallback(comptime x: Xdg) []const []const u8 {
        return switch (x) {
            .state => &.{ ".local", "state" },
            .data => &.{ ".local", "share" },
            .config => &.{".config"},
        };
    }
};

fn userDir(gpa: std.mem.Allocator, os: std.Target.Os.Tag, env: Env, comptime spec: Spec) Error![]u8 {
    if (os == .windows) {
        const base = nonEmpty(switch (spec.windows) {
            .local => env.local_app_data,
            .roaming => env.app_data,
        }) orelse return error.NoHomeDirectory;
        return join(gpa, '\\', base, spec.parts);
    }
    if (os == .macos and spec.macos != null) {
        const home = nonEmpty(env.home) orelse return error.NoHomeDirectory;
        return join(gpa, '/', home, spec.macos.?);
    }
    if (nonEmpty(spec.xdg.value(env))) |xdg| {
        if (xdg[0] == '/') return join(gpa, '/', xdg, spec.parts);
    }
    const home = nonEmpty(env.home) orelse return error.NoHomeDirectory;
    return join(gpa, '/', home, comptime spec.xdg.fallback() ++ spec.parts);
}

/// The user's home directory, what a leading `~` stands for: `USERPROFILE`
/// on Windows, `HOME` elsewhere. Null when unset or empty.
pub fn homeDir(os: std.Target.Os.Tag, env: Env) ?[]const u8 {
    return nonEmpty(if (os == .windows) env.user_profile else env.home);
}

/// Reads the variables the functions here need from the process
/// environment.
pub fn envFromProcess(map: *const std.process.Environ.Map) Env {
    return .{
        .xdg_state_home = map.get("XDG_STATE_HOME"),
        .xdg_data_home = map.get("XDG_DATA_HOME"),
        .xdg_config_home = map.get("XDG_CONFIG_HOME"),
        .home = map.get("HOME"),
        .local_app_data = map.get("LOCALAPPDATA"),
        .app_data = map.get("APPDATA"),
        .user_profile = map.get("USERPROFILE"),
        .xdg_runtime_dir = map.get("XDG_RUNTIME_DIR"),
        .tmpdir = map.get("TMPDIR"),
        .temui_runtime_dir = map.get("TEMUI_RUNTIME_DIR"),
    };
}

pub fn nonEmpty(s: ?[]const u8) ?[]const u8 {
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

fn expectDir(dir: fn (std.mem.Allocator, std.Target.Os.Tag, Env) Error![]u8, want: []const u8, os: std.Target.Os.Tag, env: Env) !void {
    const got = try dir(testing.allocator, os, env);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "linux uses XDG_STATE_HOME when absolute" {
    try expectDir(logDir, "/xdg/temui/logs", .linux, .{ .xdg_state_home = "/xdg", .home = "/home/a" });
    try expectDir(logDir, "/xdg/temui/logs", .linux, .{ .xdg_state_home = "/xdg/", .home = "/home/a" });
    try expectDir(logDir, "/xdg/temui/logs", .linux, .{ .xdg_state_home = "/xdg" });
}

test "linux falls back to HOME when XDG_STATE_HOME is unset, empty or relative" {
    try expectDir(logDir, "/home/a/.local/state/temui/logs", .linux, .{ .home = "/home/a" });
    try expectDir(logDir, "/home/a/.local/state/temui/logs", .linux, .{ .xdg_state_home = "", .home = "/home/a" });
    try expectDir(logDir, "/home/a/.local/state/temui/logs", .linux, .{ .xdg_state_home = "rel/state", .home = "/home/a" });
    try expectDir(logDir, "/home/a/.local/state/temui/logs", .linux, .{ .home = "/home/a/" });
}

test "linux without HOME" {
    try testing.expectError(error.NoHomeDirectory, logDir(testing.allocator, .linux, .{}));
    try testing.expectError(error.NoHomeDirectory, logDir(testing.allocator, .linux, .{ .home = "" }));
    try testing.expectError(error.NoHomeDirectory, logDir(testing.allocator, .linux, .{ .xdg_state_home = "rel" }));
}

test "macos" {
    try expectDir(logDir, "/Users/a/Library/Logs/temui", .macos, .{ .home = "/Users/a", .xdg_state_home = "/xdg" });
    try testing.expectError(error.NoHomeDirectory, logDir(testing.allocator, .macos, .{}));
    try testing.expectError(error.NoHomeDirectory, logDir(testing.allocator, .macos, .{ .home = "" }));
}

test "windows" {
    try expectDir(logDir, "C:\\Users\\a\\AppData\\Local\\temui\\logs", .windows, .{ .local_app_data = "C:\\Users\\a\\AppData\\Local" });
    try expectDir(logDir, "C:\\L\\temui\\logs", .windows, .{ .local_app_data = "C:\\L\\" });
    try testing.expectError(error.NoHomeDirectory, logDir(testing.allocator, .windows, .{ .home = "C:\\Users\\a" }));
    try testing.expectError(error.NoHomeDirectory, logDir(testing.allocator, .windows, .{ .local_app_data = "" }));
}

test "cores: linux uses XDG_DATA_HOME when absolute" {
    try expectDir(coresDir, "/xdg/temui/cores", .linux, .{ .xdg_data_home = "/xdg", .home = "/home/a" });
    try expectDir(coresDir, "/xdg/temui/cores", .linux, .{ .xdg_data_home = "/xdg/", .home = "/home/a" });
    try expectDir(coresDir, "/xdg/temui/cores", .linux, .{ .xdg_data_home = "/xdg" });
}

test "cores: linux falls back to HOME when XDG_DATA_HOME is unset, empty or relative" {
    try expectDir(coresDir, "/home/a/.local/share/temui/cores", .linux, .{ .home = "/home/a" });
    try expectDir(coresDir, "/home/a/.local/share/temui/cores", .linux, .{ .xdg_data_home = "", .home = "/home/a" });
    try expectDir(coresDir, "/home/a/.local/share/temui/cores", .linux, .{ .xdg_data_home = "rel/data", .home = "/home/a" });
    try expectDir(coresDir, "/home/a/.local/share/temui/cores", .linux, .{ .home = "/home/a/" });
    // XDG_STATE_HOME is for logs only.
    try expectDir(coresDir, "/home/a/.local/share/temui/cores", .linux, .{ .xdg_state_home = "/xdg", .home = "/home/a" });
}

test "cores: linux without HOME" {
    try testing.expectError(error.NoHomeDirectory, coresDir(testing.allocator, .linux, .{}));
    try testing.expectError(error.NoHomeDirectory, coresDir(testing.allocator, .linux, .{ .home = "" }));
    try testing.expectError(error.NoHomeDirectory, coresDir(testing.allocator, .linux, .{ .xdg_data_home = "rel" }));
}

test "cores: macos" {
    try expectDir(coresDir, "/Users/a/Library/Application Support/temui/cores", .macos, .{ .home = "/Users/a", .xdg_data_home = "/xdg" });
    try expectDir(coresDir, "/Users/a/Library/Application Support/temui/cores", .macos, .{ .home = "/Users/a/" });
    try testing.expectError(error.NoHomeDirectory, coresDir(testing.allocator, .macos, .{}));
    try testing.expectError(error.NoHomeDirectory, coresDir(testing.allocator, .macos, .{ .home = "" }));
}

test "cores: windows" {
    try expectDir(coresDir, "C:\\Users\\a\\AppData\\Local\\temui\\cores", .windows, .{ .local_app_data = "C:\\Users\\a\\AppData\\Local" });
    try expectDir(coresDir, "C:\\L\\temui\\cores", .windows, .{ .local_app_data = "C:\\L\\" });
    try testing.expectError(error.NoHomeDirectory, coresDir(testing.allocator, .windows, .{ .home = "C:\\Users\\a" }));
    try testing.expectError(error.NoHomeDirectory, coresDir(testing.allocator, .windows, .{ .local_app_data = "" }));
}

test "state: linux uses XDG_STATE_HOME when absolute" {
    try expectDir(stateDir, "/xdg/temui", .linux, .{ .xdg_state_home = "/xdg", .home = "/home/a" });
    try expectDir(stateDir, "/xdg/temui", .linux, .{ .xdg_state_home = "/xdg/", .home = "/home/a" });
    try expectDir(stateDir, "/xdg/temui", .linux, .{ .xdg_state_home = "/xdg" });
}

test "state: linux falls back to HOME when XDG_STATE_HOME is unset, empty or relative" {
    try expectDir(stateDir, "/home/a/.local/state/temui", .linux, .{ .home = "/home/a" });
    try expectDir(stateDir, "/home/a/.local/state/temui", .linux, .{ .xdg_state_home = "", .home = "/home/a" });
    try expectDir(stateDir, "/home/a/.local/state/temui", .linux, .{ .xdg_state_home = "rel", .home = "/home/a/" });
    // XDG_DATA_HOME is for cores only.
    try expectDir(stateDir, "/home/a/.local/state/temui", .linux, .{ .xdg_data_home = "/d", .home = "/home/a" });
    try testing.expectError(error.NoHomeDirectory, stateDir(testing.allocator, .linux, .{ .xdg_state_home = "rel" }));
}

test "state: macos" {
    try expectDir(stateDir, "/Users/a/Library/Application Support/temui", .macos, .{ .home = "/Users/a", .xdg_state_home = "/xdg" });
    try testing.expectError(error.NoHomeDirectory, stateDir(testing.allocator, .macos, .{ .home = "" }));
}

test "state: windows" {
    try expectDir(stateDir, "C:\\L\\temui", .windows, .{ .local_app_data = "C:\\L\\", .user_profile = "C:\\Users\\a" });
    try testing.expectError(error.NoHomeDirectory, stateDir(testing.allocator, .windows, .{ .user_profile = "C:\\Users\\a" }));
}

test "data: linux uses XDG_DATA_HOME when absolute" {
    try expectDir(dataDir, "/xdg/temui", .linux, .{ .xdg_data_home = "/xdg", .home = "/home/a" });
    try expectDir(dataDir, "/xdg/temui", .linux, .{ .xdg_data_home = "/xdg/", .home = "/home/a" });
    try expectDir(dataDir, "/xdg/temui", .linux, .{ .xdg_data_home = "/xdg" });
}

test "data: linux falls back to HOME when XDG_DATA_HOME is unset, empty or relative" {
    try expectDir(dataDir, "/home/a/.local/share/temui", .linux, .{ .home = "/home/a" });
    try expectDir(dataDir, "/home/a/.local/share/temui", .linux, .{ .xdg_data_home = "", .home = "/home/a" });
    try expectDir(dataDir, "/home/a/.local/share/temui", .linux, .{ .xdg_data_home = "rel", .home = "/home/a/" });
    // The other XDG variables don't move data.
    try expectDir(dataDir, "/home/a/.local/share/temui", .linux, .{ .xdg_state_home = "/s", .xdg_config_home = "/c", .home = "/home/a" });
    try testing.expectError(error.NoHomeDirectory, dataDir(testing.allocator, .linux, .{}));
    try testing.expectError(error.NoHomeDirectory, dataDir(testing.allocator, .linux, .{ .xdg_data_home = "rel" }));
}

test "data: macos" {
    try expectDir(dataDir, "/Users/a/Library/Application Support/temui", .macos, .{ .home = "/Users/a", .xdg_data_home = "/xdg" });
    try expectDir(dataDir, "/Users/a/Library/Application Support/temui", .macos, .{ .home = "/Users/a/" });
    try testing.expectError(error.NoHomeDirectory, dataDir(testing.allocator, .macos, .{ .home = "" }));
}

test "data: windows uses APPDATA" {
    try expectDir(dataDir, "C:\\Users\\a\\AppData\\Roaming\\temui", .windows, .{ .app_data = "C:\\Users\\a\\AppData\\Roaming" });
    try expectDir(dataDir, "C:\\R\\temui", .windows, .{ .app_data = "C:\\R\\", .local_app_data = "C:\\L" });
    try testing.expectError(error.NoHomeDirectory, dataDir(testing.allocator, .windows, .{ .local_app_data = "C:\\L" }));
    try testing.expectError(error.NoHomeDirectory, dataDir(testing.allocator, .windows, .{ .app_data = "" }));
}

test "config: linux uses XDG_CONFIG_HOME when absolute" {
    try expectDir(configDir, "/xdg/temui", .linux, .{ .xdg_config_home = "/xdg", .home = "/home/a" });
    try expectDir(configDir, "/xdg/temui", .linux, .{ .xdg_config_home = "/xdg/", .home = "/home/a" });
    try expectDir(configDir, "/xdg/temui", .linux, .{ .xdg_config_home = "/xdg" });
}

test "config: linux falls back to HOME when XDG_CONFIG_HOME is unset, empty or relative" {
    try expectDir(configDir, "/home/a/.config/temui", .linux, .{ .home = "/home/a" });
    try expectDir(configDir, "/home/a/.config/temui", .linux, .{ .xdg_config_home = "", .home = "/home/a" });
    try expectDir(configDir, "/home/a/.config/temui", .linux, .{ .xdg_config_home = "rel", .home = "/home/a/" });
    // The other XDG variables don't move config.
    try expectDir(configDir, "/home/a/.config/temui", .linux, .{ .xdg_state_home = "/s", .xdg_data_home = "/d", .home = "/home/a" });
    try testing.expectError(error.NoHomeDirectory, configDir(testing.allocator, .linux, .{}));
    try testing.expectError(error.NoHomeDirectory, configDir(testing.allocator, .linux, .{ .xdg_config_home = "rel" }));
}

test "config: macos uses XDG_CONFIG_HOME when absolute, else ~/.config" {
    try expectDir(configDir, "/xdg/temui", .macos, .{ .xdg_config_home = "/xdg", .home = "/Users/a" });
    try expectDir(configDir, "/xdg/temui", .macos, .{ .xdg_config_home = "/xdg/" });
    try expectDir(configDir, "/Users/a/.config/temui", .macos, .{ .home = "/Users/a" });
    try expectDir(configDir, "/Users/a/.config/temui", .macos, .{ .xdg_config_home = "", .home = "/Users/a" });
    try expectDir(configDir, "/Users/a/.config/temui", .macos, .{ .xdg_config_home = "rel", .home = "/Users/a/" });
    try testing.expectError(error.NoHomeDirectory, configDir(testing.allocator, .macos, .{}));
    try testing.expectError(error.NoHomeDirectory, configDir(testing.allocator, .macos, .{ .xdg_config_home = "rel" }));
}

test "config: windows uses APPDATA" {
    try expectDir(configDir, "C:\\Users\\a\\AppData\\Roaming\\temui", .windows, .{ .app_data = "C:\\Users\\a\\AppData\\Roaming" });
    try expectDir(configDir, "C:\\R\\temui", .windows, .{ .app_data = "C:\\R\\", .local_app_data = "C:\\L" });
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
    try map.put("XDG_RUNTIME_DIR", "/run/user/1");
    try map.put("TMPDIR", "/t");
    try map.put("TEMUI_RUNTIME_DIR", "/r");
    const env = envFromProcess(&map);
    try testing.expectEqualStrings("C:\\Users\\a", env.user_profile.?);
    try testing.expectEqualStrings("/d", env.xdg_data_home.?);
    try testing.expectEqualStrings("/h", env.home.?);
    try testing.expectEqualStrings("C:\\L", env.local_app_data.?);
    try testing.expectEqualStrings("/c", env.xdg_config_home.?);
    try testing.expectEqualStrings("C:\\R", env.app_data.?);
    try testing.expectEqualStrings("/run/user/1", env.xdg_runtime_dir.?);
    try testing.expectEqualStrings("/t", env.tmpdir.?);
    try testing.expectEqualStrings("/r", env.temui_runtime_dir.?);
    try testing.expectEqual(null, env.xdg_state_home);
}
