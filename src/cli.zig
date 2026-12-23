//! Command-line parsing. Pure: no process state, no I/O except `usage`.

const std = @import("std");
const env = @import("libretro/env.zig");
const Backend = @import("term/caps.zig").Backend;
const schema = @import("config/schema.zig");
const Speed = @import("play/Pacer.zig").Speed;
const VideoRenderer = @import("config/Config.zig").Renderer;
const StatusLine = @import("config/Config.zig").StatusLine;
const Reserved = @import("config/keyname.zig").Reserved;
const map = @import("controls/map.zig");
const ControlsStore = @import("controls/Store.zig");
const SavesConfig = @import("config/Config.zig").Saves;
const SaveSystem = @import("saves/layout.zig").System;
const StateArg = @import("saves/layout.zig").StateArg;
const state_names = @import("saves/names.zig");
const registry = @import("control/registry.zig");
const ctl_cmd = @import("control/ctl.zig");
const builtin = @import("builtin");
const term_text = @import("term/text.zig");
const System = map.System;

/// `browse` is bare `temui` (no command word): the ROM browser. `none` is
/// only the default before parsing decides.
pub const Command = enum { none, help, version, browse, run, detect, play, core, config, saves, ls, ctl };

/// `temui core <sub>`.
pub const CoreSub = enum { install, list, update, remove };

/// `temui config <sub>`.
pub const ConfigSub = enum { path, check, init };

/// `temui saves <sub>`.
pub const SavesSub = enum { import };

/// `play --keyboard`: the input path. Ignored on Windows (console input).
pub const Keyboard = enum { auto, kitty, legacy };

/// At most this many `--option` flags; parsing stays allocation-free.
const max_core_options = 64;

/// At most this many config-key flags (dotted and aliases).
const max_sets = 64;

/// A config key set on the command line: `--emulation.speed 2`, or an alias
/// such as `--speed 2` or `--verbose`. `main` applies it over the config
/// through the key's parser, so a bad value is reported there.
pub const Set = struct {
    /// The index in `schema.keys`.
    key: usize,
    text: []const u8,
    /// The flag as typed, without `=value`, for messages.
    flag: []const u8,
};

pub const Options = struct {
    command: Command = .none,
    log_file: ?[]const u8 = null,
    /// `--config <path>`, as typed.
    config_path: ?[]const u8 = null,
    /// `--no-config`.
    no_config: bool = false,
    /// `--renderer`; null is `auto`. Valid with `detect`, `play` and `browse`;
    /// `play` and `browse` take `video_renderer` instead, which the flag
    /// also sets.
    renderer: ?Backend = null,
    /// The config's `video.renderer`, set by `main` for `play` and `browse`.
    video_renderer: VideoRenderer = .{},
    /// `video.renderer` came from a flag.
    renderer_flag: bool = false,
    /// The config's `status_line`, set by `main` for `play` and `browse`.
    status_line: StatusLine = .{},
    /// Every system's resolved game controls and where the controls screen
    /// saves them, set by `main` for `play` and `browse`.
    controls: ControlsStore = .init(&.{}, null),
    /// Set by `main` for `play` and `browse`: unknown config keys and what
    /// the leader shadows, shown once on the status line; empty if none.
    startup_notice: []const u8 = "",
    /// `detect --json`, `ls --json`.
    json: bool = false,
    /// Set when `command == .run`.
    run: Run = .{},
    /// Set when `command == .play`.
    play: Play = .{},
    /// Set when `command == .core`.
    core: Core = .{},
    /// Set when `command == .browse`.
    browse: Browse = .{},
    /// Set when `command == .config`.
    config: ConfigCmd = .{},
    /// Set when `command == .saves`.
    saves: SavesCmd = .{},
    /// Set when `command == .ctl`.
    ctl: ctl_cmd.Ctl = .{},
    set_buf: [max_sets]Set = undefined,
    set_len: usize = 0,

    /// The config keys set on the command line, in order. Points into
    /// `self`, so take it from an `Options` that stays put.
    pub fn sets(self: *const Options) []const Set {
        return self.set_buf[0..self.set_len];
    }

    /// Whether the command reads `config.lua`.
    pub fn readsConfig(self: *const Options) bool {
        return switch (self.command) {
            .browse, .play, .run, .core, .saves => true,
            .none, .help, .version, .detect, .config, .ls, .ctl => false,
        };
    }
};

/// `temui config path|check [<file>]|init`.
pub const ConfigCmd = struct {
    sub: ConfigSub = .path,
    /// `check <file>`.
    file: ?[]const u8 = null,
    /// `init --force`: replace existing files (after backing them up)
    /// without asking.
    force: bool = false,
};

/// `temui saves import <rom> [<srm>] [--force]`.
pub const SavesCmd = struct {
    sub: SavesSub = .import,
    rom: []const u8 = "",
    /// The SRAM file to copy; null: `<rom dir>/<rom>.srm`.
    srm: ?[]const u8 = null,
    /// Replace an existing save (kept as `.srm.bak`) without asking.
    force: bool = false,
    /// From the config's `saves.dir`, set by `main`; null: the data
    /// directory.
    dir: ?[]const u8 = null,
};

/// What `play` and the browser take from the config (flags included), the
/// same for both: `startup.applyTo` sets it.
pub const Tuning = struct {
    /// `emulation.speed` (`--speed` sets it).
    speed: Speed = .normal,
    /// `video.present_fps` (`--present-fps` sets it); null: the core's fps.
    present_fps: ?f64 = null,
    /// `input.*` (`--mode-key` sets the mode key).
    keys: Reserved = .{},
    /// `audio.step`: percent per volume key press.
    volume_step: u8 = 20,
    /// `audio.volume`: the start level in percent, unmuted; null: `"last"`.
    volume: ?u8 = null,
    /// `saves.*`.
    saves: SavesConfig = .{},
};

/// Bare `temui`: the ROM browser. The options a launched game takes from
/// the command line; the rest of `Play` has its defaults there.
pub const Browse = struct {
    /// `--core` as given (empty if not): used for every launch.
    core: []const u8 = "",
    overlay: bool = false,
    /// False with `--no-audio`.
    audio: bool = true,
    keyboard: Keyboard = .auto,
    /// From the config, set by `main`.
    tuning: Tuning = .{},
    /// From the config's `cores.buildbot_url`, set by `main`; null: the
    /// default. `TEMUI_BUILDBOT_URL` wins.
    buildbot_url: ?[]const u8 = null,
    /// From the config's `roms.dir`, set by `main`, `~` expanded; may be
    /// relative (to the working directory). Null: not set.
    roms_dir: ?[]const u8 = null,
    /// From the config's `roms.open_last`, set by `main`: launch the last
    /// ROM played at startup.
    open_last: bool = false,
};

/// `temui core <sub> [<system|core>...]`. Install and remove have at least
/// one name, list has none.
pub const Core = struct {
    sub: CoreSub = .list,
    /// The arguments after the subcommand, options included. `names` picks
    /// the names out, so they need no fixed-size buffer.
    rest: []const [:0]const u8 = &.{},
    name_count: usize = 0,
    allow_unsigned: bool = false,
    allow_downgrade: bool = false,
    check: bool = false,

    pub fn names(c: *const Core) NameIterator {
        return .{ .rest = c.rest };
    }

    /// The positional arguments in `rest`, skipping options and the
    /// separate values of valued options.
    pub const NameIterator = struct {
        rest: []const [:0]const u8,
        i: usize = 0,

        pub fn next(it: *NameIterator) ?[:0]const u8 {
            while (it.i < it.rest.len) {
                const a = it.rest[it.i];
                it.i += 1;
                if (a.len > 1 and a[0] == '-') {
                    const separate = if (matchOpt(a)) |m| opt_table.get(m.which).valued and m.inline_value == null else if (dottedFlag(a)) |d| d.inline_value == null else false;
                    if (separate) it.i += 1;
                    continue;
                }
                return a;
            }
            return null;
        }
    };
};

/// `temui run --headless ...`. `rom` is always set once parsing succeeds
/// with `command == .run`.
pub const Run = struct {
    /// `--core` as given (empty if not), until `main` replaces it with the
    /// resolved library path.
    core: []const u8 = "",
    rom: []const u8 = "",
    /// Null: until it is killed or gets a signal.
    frames: ?u64 = null,
    /// `--name`, valid (`registry.validName`).
    name: ?[]const u8 = null,
    paused: bool = false,
    speed: Speed = .max,
    /// False with `--no-server`: not registered, and no control socket.
    server: bool = true,
    /// `--detach`.
    detach: bool = false,
    /// `--detached-child`: this is the run that `--detach` started
    /// (`control/detach.zig`). Not in the help.
    detached_child: bool = false,
    /// `--persist` as given.
    persist: ?[]const u8 = null,
    /// The directory it saves to (absolute), set by `main` from `--persist`
    /// or `TEMUI_PERSIST`; null: it saves nothing.
    persist_dir: ?[]const u8 = null,
    /// The system its saves go under, set by `main` from `--core` and the
    /// ROM before `core` is resolved to a path.
    save_system: SaveSystem = .other,
    dump_ppm: ?[]const u8 = null,
    dump_every: u64 = 1,
    system_dir: ?[]const u8 = null,
    save_dir: ?[]const u8 = null,
    /// The user's save directory, set by `main` (the config's `saves.dir`,
    /// else the data directory; null: none). Only read, for states.
    saves_dir: ?[]const u8 = null,
    /// `--state`, as parsed.
    state: ?StateArg = null,
    /// `--state`'s file (absolute), set by `main`.
    state_file: ?[]const u8 = null,
    option_buf: [max_core_options]env.Override = undefined,
    option_len: usize = 0,

    /// The `--option` overrides in command-line order. Points into `self`, so
    /// take it from a `Run` that stays put.
    pub fn options(self: *const Run) []const env.Override {
        return self.option_buf[0..self.option_len];
    }
};

/// `temui play <rom> [--core <name|path>] ...`. `rom` is always set once
/// parsing succeeds with `command == .play`.
pub const Play = struct {
    /// As for `Run.core`.
    core: []const u8 = "",
    rom: []const u8 = "",
    /// From the config, set by `main`.
    tuning: Tuning = .{},
    /// `--overlay`: start with the detailed stats in the status line.
    overlay: bool = false,
    paused: bool = false,
    /// False with `--no-audio`: no device is opened.
    audio: bool = true,
    keyboard: Keyboard = .auto,
    /// The system the game is played as (its mapping), set by `main` from
    /// `--core` and the ROM before `core` is resolved to a path.
    system: System = .retropad,
    /// The system its saves go under, set by `main` as `system` is.
    save_system: SaveSystem = .other,
    /// `--duration`, in seconds of wall time.
    duration_s: ?f64 = null,
    /// `--state`, as parsed: loaded instead of the resume state.
    state: ?StateArg = null,
    /// `--state`'s file (absolute), set by `main`.
    state_file: ?[]const u8 = null,
    system_dir: ?[]const u8 = null,
    save_dir: ?[]const u8 = null,
    option_buf: [max_core_options]env.Override = undefined,
    option_len: usize = 0,

    /// The `--option` overrides in command-line order. Points into `self`, so
    /// take it from a `Play` that stays put.
    pub fn options(self: *const Play) []const env.Override {
        return self.option_buf[0..self.option_len];
    }
};

pub const Error = struct {
    kind: Kind,
    /// The offending argument (or the option's name), as given.
    arg: []const u8,
    /// The offending value, for kinds that have one.
    value: []const u8 = "",
    /// `invalid_value`: what it must be instead.
    wants: []const u8 = "",

    pub const Kind = enum {
        unknown_option,
        missing_value,
        unexpected_argument,
        /// `arg` is a run option given without `run` (or, for the options
        /// `run` shares with `play`, without either).
        run_only,
        /// `arg` is a detect option given without `detect` (or, for
        /// `--renderer`, without `detect`, `play` or bare `temui`).
        detect_only,
        /// `arg` is a play option given without `play`.
        play_only,
        /// `arg` is a `core` option given without the subcommand it needs.
        core_only,
        /// `arg` (`--config`, `--no-config`) with a command that reads no config.
        config_only,
        /// `arg` (`core`, say) without a known subcommand; `value` is
        /// what was given (empty when nothing was).
        invalid_subcommand,
        /// `arg` is `--<a.b>` for no config key; `value` is the nearest key
        /// (empty when none is near).
        unknown_key,
        /// `arg` names a config key whose value is a table.
        table_key,
        /// `arg` names a config key the command (`value`) doesn't use.
        key_not_used,
        too_many_sets,
        /// `arg`'s `value` is not one of the allowed choices.
        invalid_choice,
        /// `run` without `--headless`.
        headless_required,
        /// `arg` is a required option of the command (`value`) that is missing.
        missing_required,
        /// `arg`'s `value` is not a positive integer.
        invalid_number,
        /// `arg`'s `value` is not a positive number.
        invalid_positive,
        /// `--option`'s `value` is not `key=value` with a non-empty key.
        malformed_option,
        too_many_options,
        /// `--keyboard`'s `value` is not auto, kitty or legacy.
        invalid_keyboard,
        /// `run --speed`'s `value` is neither a positive number nor `max`.
        invalid_speed,
        /// `--name`'s `value` can't be an instance's name.
        invalid_name,
        /// `arg` can't be used with the option `value`.
        conflict,
        /// `--state`'s `value` is a relative path.
        relative_state,
        /// `--state`'s `value` is not a usable state name.
        invalid_state,
        /// `arg`'s `value` isn't `wants`.
        invalid_value,
    };

    pub fn write(e: Error, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (e.kind) {
            .unknown_option => try w.print("temui: unknown option '{s}'\n", .{e.arg}),
            .missing_value => try w.print("temui: option '{s}' requires a value\n", .{e.arg}),
            .unexpected_argument => try w.print("temui: unexpected argument '{s}'\n", .{e.arg}),
            .run_only, .detect_only, .play_only, .core_only, .config_only => try w.print("temui: option '{s}' is only valid with {s}\n", .{ e.arg, validWith(e.arg) }),
            .invalid_choice => try w.print("temui: option '{s}' needs one of " ++ comptime term_text.joinList(@typeInfo(Backend).@"enum".field_names ++ .{"auto"}, ", ") ++ "; got '{s}'\n", .{ e.arg, e.value }),
            .invalid_subcommand => {
                const subs = if (eql(e.arg, "config")) subList(ConfigSub) else if (eql(e.arg, "saves")) subList(SavesSub) else if (eql(e.arg, "ctl")) subList(ctl_cmd.Sub) else subList(CoreSub);
                if (e.value.len == 0)
                    try w.print("temui: {s} needs one of {s}\n", .{ e.arg, subs })
                else
                    try w.print("temui: unknown {s} command '{s}'; expected {s}\n", .{ e.arg, e.value, subs });
            },
            .unknown_key => if (e.value.len == 0)
                try w.print("temui: unknown option '{s}': no such config key\n", .{e.arg})
            else
                try w.print("temui: unknown option '{s}' (did you mean --{s}?)\n", .{ e.arg, e.value }),
            .table_key => try w.print("temui: option '{s}': its value is a table; set it in config.lua\n", .{e.arg}),
            .key_not_used => if (eql(e.value, "run") or eql(e.value, "saves") or eql(e.value, "core"))
                try w.print("temui: option '{s}' has no effect with '{s}', which takes only {s}\n", .{ e.arg, e.value, if (eql(e.value, "core")) core_flags else run_flags })
            else
                try w.print("temui: option '{s}' has no effect with '{s}'\n", .{ e.arg, e.value }),
            .too_many_sets => try w.print("temui: too many config-key options (at most {d})\n", .{max_sets}),
            .headless_required => try w.writeAll("temui: run requires --headless (to play interactively, use 'temui play')\n"),
            .missing_required => try w.print("temui: {s} requires '{s}'\n", .{ e.value, e.arg }),
            .invalid_number => try w.print("temui: option '{s}' needs a positive integer, got '{s}'\n", .{ e.arg, e.value }),
            .invalid_positive => try w.print("temui: option '{s}' needs a number from {d} to {d}, got '{s}'\n", .{ e.arg, schema.min_number, schema.max_number, e.value }),
            .malformed_option => try w.print("temui: option '{s}' needs <key>=<value>, got '{s}'\n", .{ e.arg, e.value }),
            .too_many_options => try w.print("temui: too many '{s}' options (at most {d})\n", .{ e.arg, max_core_options }),
            .invalid_keyboard => try w.print("temui: option '{s}' needs one of " ++ comptime term_text.joinList(@typeInfo(Keyboard).@"enum".field_names, ", ") ++ "; got '{s}'\n", .{ e.arg, e.value }),
            .invalid_speed => try w.print("temui: option '{s}' needs a number from {d} to {d}, or max; got '{s}'\n", .{ e.arg, schema.min_number, schema.max_number, e.value }),
            .invalid_name => try w.print("temui: option '{s}' needs at most {d} of a-z, 0-9, _ and -; got '{s}'\n", .{ e.arg, registry.max_name, e.value }),
            .conflict => try w.print("temui: option '{s}' can't be used with '{s}'\n", .{ e.arg, e.value }),
            .relative_state => try w.print("temui: option '{s}': '{s}' is a relative path; use an absolute path or a state name\n", .{ e.arg, e.value }),
            .invalid_state => try w.print("temui: option '{s}': '{s}' is not a state name: {s}\n", .{
                e.arg, e.value, if (state_names.validate(e.value)) |p| p.message() else "use 1-9, quick, a name or an absolute path",
            }),
            .invalid_value => try w.print("temui: {s} must be {s}; got '{s}'\n", .{ e.arg, e.wants, e.value }),
        }
        try w.writeAll("Try 'temui --help' for more information.\n");
    }
};

pub const Result = union(enum) {
    ok: Options,
    err: Error,
};

/// Every long option but `--help`, `--version` and `--verbose` (global,
/// with short forms). Its name is `--` and the tag with `_` as `-`
/// (`opt_names`); `opt_table` says whether it takes a value and where it is
/// valid, and `parse` has one arm per option.
const Opt = enum { headless, json, overlay, paused, no_audio, allow_unsigned, allow_downgrade, check, force, no_config, log_file, config, renderer, core, rom, frames, dump_ppm, dump_every, option, system_dir, save_dir, speed, present_fps, duration, keyboard, mode_key, state, name, persist, detach, detached_child, no_server };

const OptInfo = struct {
    /// Takes a value, as `--name value` or `--name=value`.
    valued: bool = false,
    /// The commands it is valid with; null: every command.
    where: ?Where,
};

const opt_table: std.EnumArray(Opt, OptInfo) = .init(.{
    .headless = .{ .where = .run },
    .json = .{ .where = .detect_ls },
    .overlay = .{ .where = .play_browse },
    .paused = .{ .where = .run_play },
    .no_audio = .{ .where = .play_browse },
    .allow_unsigned = .{ .where = .core_install_update },
    .allow_downgrade = .{ .where = .core_update },
    .check = .{ .where = .core_update },
    .force = .{ .where = .force },
    .no_config = .{ .where = .reads_config },
    .log_file = .{ .valued = true, .where = null },
    .config = .{ .valued = true, .where = .config_path },
    .renderer = .{ .valued = true, .where = .detect_play_browse },
    .core = .{ .valued = true, .where = .run_play_browse },
    .rom = .{ .valued = true, .where = .run },
    .frames = .{ .valued = true, .where = .run },
    .dump_ppm = .{ .valued = true, .where = .run },
    .dump_every = .{ .valued = true, .where = .run },
    .option = .{ .valued = true, .where = .run_play },
    .system_dir = .{ .valued = true, .where = .run_play },
    .save_dir = .{ .valued = true, .where = .run_play },
    .speed = .{ .valued = true, .where = .run_play_browse },
    .present_fps = .{ .valued = true, .where = .play_browse },
    .duration = .{ .valued = true, .where = .play },
    .keyboard = .{ .valued = true, .where = .play_browse },
    .mode_key = .{ .valued = true, .where = .play_browse },
    .state = .{ .valued = true, .where = .run_play },
    .name = .{ .valued = true, .where = .run },
    .persist = .{ .valued = true, .where = .run },
    .detach = .{ .where = .run },
    .detached_child = .{ .where = .run },
    .no_server = .{ .where = .run },
});

/// `--dump-ppm` for `.dump_ppm`.
const opt_names: std.EnumArray(Opt, []const u8) = blk: {
    var names: std.EnumArray(Opt, []const u8) = .initUndefined();
    for (std.enums.values(Opt)) |o| {
        var name = ("--" ++ @tagName(o)).*;
        std.mem.replaceScalar(u8, &name, '_', '-');
        const final = name;
        names.set(o, &final);
    }
    break :blk names;
};

/// Which commands a command-specific option is valid with. `browse` is bare
/// `temui`, which parses as `Command.none` until the end.
const Where = enum {
    run,
    play,
    play_browse,
    run_play,
    run_play_browse,
    detect_ls,
    detect_play_browse,
    /// `core install` and `core update`; the subcommand is checked after parsing.
    core_install_update,
    /// `core update` only.
    core_update,
    /// `config init` and `saves import`; the subcommand is checked after
    /// parsing.
    force,
    /// The commands that read a config, and `config`.
    config_path,
    /// The commands that read a config.
    reads_config,

    fn allows(w: Where, c: Command) bool {
        return switch (w) {
            .run => c == .run,
            .play => c == .play,
            .play_browse => c == .play or c == .none,
            .run_play => c == .run or c == .play,
            .run_play_browse => c == .run or c == .play or c == .none,
            .detect_ls => c == .detect or c == .ls,
            .detect_play_browse => c == .detect or c == .play or c == .none,
            .core_install_update, .core_update => c == .core,
            .force => c == .config or c == .saves,
            .config_path => c == .none or c == .play or c == .run or c == .core or c == .config or c == .saves,
            .reads_config => c == .none or c == .play or c == .run or c == .core or c == .saves,
        };
    }

    fn allowsSub(w: Where, sub: CoreSub) bool {
        return switch (w) {
            .core_install_update => sub == .install or sub == .update,
            .core_update => sub == .update,
            else => unreachable,
        };
    }

    /// The error for using an option of this kind with the wrong command.
    fn misplaced(w: Where) Error.Kind {
        return switch (w) {
            .run, .run_play, .run_play_browse => .run_only,
            .play, .play_browse => .play_only,
            .detect_ls, .detect_play_browse => .detect_only,
            .core_install_update, .core_update => .core_only,
            .config_path, .reads_config, .force => .config_only,
        };
    }
};

/// Null for global options (and unknown names).
fn whereOf(name: []const u8) ?Where {
    for (std.enums.values(Opt)) |o| if (eql(opt_names.get(o), name)) return opt_table.get(o).where;
    return null;
}

/// The commands `name` is valid with, for error messages.
fn validWith(name: []const u8) []const u8 {
    return switch (whereOf(name) orelse return "another command") {
        .run => "'run'",
        .play => "'play'",
        .play_browse => "'play' or bare 'temui'",
        .run_play => "'run' or 'play'",
        .run_play_browse => "'run', 'play' or bare 'temui'",
        .detect_ls => "'detect', 'ls' or 'ctl'",
        .detect_play_browse => "'detect', 'play' or bare 'temui'",
        .core_install_update => "'core install' or 'core update'",
        .core_update => "'core update'",
        .config_path => "'play', 'run', 'core', 'config', 'saves' or bare 'temui'",
        .reads_config => "'play', 'run', 'core', 'saves' or bare 'temui'",
        .force => "'config init' or 'saves import'",
    };
}

/// Parses arguments, excluding the program name (argv[0]).
/// `--help` takes precedence over everything else, `--version` over commands.
pub fn parse(args: []const [:0]const u8) Result {
    var opts: Options = .{};
    // The command word (`run`, `detect`, `play`), wherever it appears.
    var cmd: Command = .none;
    var headless = false;
    var core_sub: ?CoreSub = null;
    var config_sub: ?ConfigSub = null;
    var saves_sub: ?SavesSub = null;
    var force = false;
    // The first option of each kind and its position, so that once the
    // command is known the earliest misplaced one is reported.
    const Seen = struct { name: []const u8, pos: usize };
    var first: std.EnumArray(Where, ?Seen) = .initFill(null);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        const pos = i;
        if (eql(arg, "-h") or eql(arg, "--help")) {
            opts.command = .help;
        } else if (eql(arg, "-V") or eql(arg, "--version")) {
            if (opts.command != .help) opts.command = .version;
        } else if (eql(arg, "-v") or eql(arg, "--verbose")) {
            if (addSet(&opts, key_log_level, "debug", "--verbose")) |e| return .{ .err = e };
        } else if (matchOpt(arg)) |m| {
            const name = opt_names.get(m.which);
            const value = if (!opt_table.get(m.which).valued) "" else m.inline_value orelse blk: {
                i += 1;
                break :blk if (i < args.len) args[i] else "";
            };
            if (opt_table.get(m.which).valued and value.len == 0) return .{ .err = .{ .kind = .missing_value, .arg = name } };
            switch (m.which) {
                .no_config => opts.no_config = true,
                .headless => headless = true,
                .json => opts.json = true,
                .overlay => opts.play.overlay = true,
                .paused => opts.run.paused = true,
                .no_audio => opts.play.audio = false,
                .allow_unsigned => opts.core.allow_unsigned = true,
                .allow_downgrade => opts.core.allow_downgrade = true,
                .check => opts.core.check = true,
                .force => force = true,
                .detach => opts.run.detach = true,
                .detached_child => opts.run.detached_child = true,
                .no_server => opts.run.server = false,
                .persist => opts.run.persist = value,
                .name => {
                    if (!registry.validName(value)) return .{ .err = .{ .kind = .invalid_name, .arg = name, .value = value } };
                    opts.run.name = value;
                },
                .log_file => opts.log_file = value,
                .config => opts.config_path = value,
                .renderer => {
                    opts.renderer = if (eql(value, "auto")) null else std.meta.stringToEnum(Backend, value) orelse
                        return .{ .err = .{ .kind = .invalid_choice, .arg = name, .value = value } };
                    if (addSet(&opts, comptime schema.find("video.renderer").?, value, name)) |e| return .{ .err = e };
                },
                // Shared with `play`, which takes them from `opts.run` below.
                .core => opts.run.core = value,
                .system_dir => opts.run.system_dir = value,
                .save_dir => opts.run.save_dir = value,
                .rom => opts.run.rom = value,
                .dump_ppm => opts.run.dump_ppm = value,
                .state => opts.run.state = StateArg.parse(value, builtin.os.tag) catch |err| return .{ .err = .{
                    .kind = switch (err) {
                        error.RelativePath => .relative_state,
                        error.BadName => .invalid_state,
                    },
                    .arg = name,
                    .value = value,
                } },
                .frames, .dump_every => {
                    // parseInt also accepts '+' and '_' separators; allow digits only.
                    const digits = for (value) |ch| {
                        if (!std.ascii.isDigit(ch)) break false;
                    } else true;
                    const n = if (digits) std.fmt.parseInt(u64, value, 10) catch 0 else 0;
                    if (n == 0) return .{ .err = .{ .kind = .invalid_number, .arg = name, .value = value } };
                    if (m.which == .frames) opts.run.frames = n else opts.run.dump_every = n;
                },
                .option => {
                    const eq = std.mem.findScalar(u8, value, '=') orelse 0;
                    if (eq == 0) return .{ .err = .{ .kind = .malformed_option, .arg = name, .value = value } };
                    if (opts.run.option_len == max_core_options) return .{ .err = .{ .kind = .too_many_options, .arg = name } };
                    opts.run.option_buf[opts.run.option_len] = .{ .key = value[0..eq], .value = value[eq + 1 ..] };
                    opts.run.option_len += 1;
                },
                // Aliases of config keys: checked by the key's parser in `main`.
                .speed => if (addSet(&opts, comptime schema.find("emulation.speed").?, value, name)) |e| return .{ .err = e },
                .present_fps => if (addSet(&opts, comptime schema.find("video.present_fps").?, value, name)) |e| return .{ .err = e },
                .mode_key => if (addSet(&opts, comptime schema.find("input.mode_key").?, value, name)) |e| return .{ .err = e },
                .duration => opts.play.duration_s = schema.positiveText(value) orelse
                    return .{ .err = .{ .kind = .invalid_positive, .arg = name, .value = value } },
                .keyboard => opts.play.keyboard = std.meta.stringToEnum(Keyboard, value) orelse
                    return .{ .err = .{ .kind = .invalid_keyboard, .arg = name, .value = value } },
            }
        } else if (dottedFlag(arg)) |d| {
            const k = schema.find(d.path) orelse
                return .{ .err = .{ .kind = .unknown_key, .arg = d.flag, .value = schema.suggestFlag(d.path) orelse "" } };
            if (!schema.keys[k].flag) return .{ .err = .{ .kind = .table_key, .arg = d.flag } };
            // An empty value goes to the key's parser (`--cores.buildbot_url=`
            // is the default); only a missing one is an error here.
            const value = d.inline_value orelse blk: {
                i += 1;
                if (i == args.len) return .{ .err = .{ .kind = .missing_value, .arg = d.flag } };
                break :blk args[i];
            };
            if (addSet(&opts, k, value, d.flag)) |e| return .{ .err = e };
        } else if (arg.len > 1 and arg[0] == '-') {
            return .{ .err = .{ .kind = .unknown_option, .arg = arg } };
        } else if (cmd == .none and eql(arg, "ctl")) {
            // Two of its commands go by another name too.
            const next: []const u8 = if (i + 1 < args.len) args[i + 1] else "";
            if (eql(next, "list")) {
                cmd = .ls;
                i += 1;
                continue;
            }
            if (eql(next, "spawn")) {
                cmd = .run;
                headless = true;
                opts.run.detach = true;
                i += 1;
                continue;
            }
            cmd = .ctl;
            const p = switch (ctl_cmd.parse(args[i + 1 ..])) {
                .ok => |p| p,
                .err => |e| return .{ .err = e },
            };
            opts.ctl = p.ctl;
            if (p.help) opts.command = .help;
            if (p.verbose) if (addSet(&opts, key_log_level, "debug", "--verbose")) |e| return .{ .err = e };
            if (p.log_file) |f| opts.log_file = f;
            break;
        } else if (cmd == .none and (eql(arg, "ls") or eql(arg, "run") or eql(arg, "detect") or eql(arg, "play") or eql(arg, "core") or eql(arg, "config") or eql(arg, "saves"))) {
            cmd = std.meta.stringToEnum(Command, arg).?;
            continue;
        } else if (cmd == .saves and saves_sub == null) {
            saves_sub = std.meta.stringToEnum(SavesSub, arg) orelse
                return .{ .err = .{ .kind = .invalid_subcommand, .arg = "saves", .value = arg } };
            continue;
        } else if (cmd == .saves and opts.saves.rom.len == 0) {
            opts.saves.rom = arg;
            continue;
        } else if (cmd == .saves and opts.saves.srm == null) {
            opts.saves.srm = arg;
            continue;
        } else if (cmd == .config and config_sub == null) {
            config_sub = std.meta.stringToEnum(ConfigSub, arg) orelse
                return .{ .err = .{ .kind = .invalid_subcommand, .arg = "config", .value = arg } };
            continue;
        } else if (cmd == .config and config_sub.? == .check and opts.config.file == null) {
            opts.config.file = arg;
            continue;
        } else if (cmd == .core and core_sub == null) {
            core_sub = std.meta.stringToEnum(CoreSub, arg) orelse
                return .{ .err = .{ .kind = .invalid_subcommand, .arg = "core", .value = arg } };
            opts.core.rest = args[i + 1 ..];
            continue;
        } else if (cmd == .core) {
            opts.core.name_count += 1;
            continue;
        } else if (cmd == .play and opts.play.rom.len == 0) {
            opts.play.rom = arg;
            continue;
        } else {
            return .{ .err = .{ .kind = .unexpected_argument, .arg = arg } };
        }
        // Options only reach here; positionals `continue` above.
        if (matchOpt(arg)) |m| if (opt_table.get(m.which).where) |w| {
            if (first.get(w) == null) first.set(w, .{ .name = opt_names.get(m.which), .pos = pos });
        };
    }

    if (opts.command != .none) return .{ .ok = opts };

    var misplaced: ?struct { Where, Seen } = null;
    for (std.enums.values(Where)) |w| {
        if (w.allows(cmd)) continue;
        const seen = first.get(w) orelse continue;
        if (misplaced == null or seen.pos < misplaced.?[1].pos) misplaced = .{ w, seen };
    }
    if (misplaced) |m| return .{ .err = .{ .kind = m[0].misplaced(), .arg = m[1].name } };
    // Dotted flags (aliases have a `Where`, checked above).
    for (opts.sets()) |st| {
        if (std.mem.findScalar(u8, st.flag, '.') == null) continue;
        if (!keyUsedBy(cmd, st.key)) return .{ .err = .{ .kind = .key_not_used, .arg = st.flag, .value = @tagName(cmd) } };
    }

    switch (cmd) {
        .none => {
            // Parsed into `play` and `run`, as for those commands.
            opts.browse = .{
                .core = opts.run.core,
                .overlay = opts.play.overlay,
                .audio = opts.play.audio,
                .keyboard = opts.play.keyboard,
            };
            opts.run = .{};
            opts.play = .{};
            opts.command = .browse;
        },
        .detect => opts.command = .detect,
        .ls => opts.command = .ls,
        .ctl => opts.command = .ctl,
        .run => {
            if (!headless) return .{ .err = .{ .kind = .headless_required, .arg = "run" } };
            if (opts.run.rom.len == 0) return missingRequired("--rom", "run");
            if (opts.run.detach and !opts.run.server) return .{ .err = .{ .kind = .conflict, .arg = "--detach", .value = "--no-server" } };
            if (takeRunSpeed(&opts)) |e| return .{ .err = e };
            opts.command = .run;
        },
        .play => {
            if (opts.play.rom.len == 0) return missingRequired("<rom>", "play");
            const p = &opts.play;
            p.core = opts.run.core;
            p.system_dir = opts.run.system_dir;
            p.save_dir = opts.run.save_dir;
            p.state = opts.run.state;
            p.paused = opts.run.paused;
            p.option_len = opts.run.option_len;
            @memcpy(p.option_buf[0..p.option_len], opts.run.options());
            opts.run = .{};
            opts.command = .play;
        },
        .core => {
            const c = &opts.core;
            c.sub = core_sub orelse return .{ .err = .{ .kind = .invalid_subcommand, .arg = "core" } };
            for ([_]Where{ .core_install_update, .core_update }) |w| {
                const seen = first.get(w) orelse continue;
                if (!w.allowsSub(c.sub)) return .{ .err = .{ .kind = .core_only, .arg = seen.name } };
            }
            switch (c.sub) {
                .list => if (c.name_count > 0) {
                    var it = c.names();
                    return .{ .err = .{ .kind = .unexpected_argument, .arg = it.next().? } };
                },
                .install => if (c.name_count == 0) return missingRequired("<system|core>", "core install"),
                .remove => if (c.name_count == 0) return missingRequired("<system|core>", "core remove"),
                .update => {},
            }
            opts.command = .core;
        },
        .config => {
            opts.config.sub = config_sub orelse return .{ .err = .{ .kind = .invalid_subcommand, .arg = "config" } };
            if (opts.config.sub != .init) if (first.get(.force)) |seen|
                return .{ .err = .{ .kind = .config_only, .arg = seen.name } };
            opts.config.force = force;
            opts.command = .config;
        },
        .saves => {
            opts.saves.sub = saves_sub orelse return .{ .err = .{ .kind = .invalid_subcommand, .arg = "saves" } };
            if (opts.saves.rom.len == 0) return missingRequired("<rom>", "saves import");
            opts.saves.force = force;
            opts.command = .saves;
        },
        .help, .version, .browse => unreachable,
    }
    return .{ .ok = opts };
}

fn missingRequired(arg: []const u8, command: []const u8) Result {
    return .{ .err = .{ .kind = .missing_required, .arg = arg, .value = command } };
}

const key_log_level = schema.find("log.level").?;

/// Records `--<flag> text` for `schema.keys[key]`.
fn addSet(opts: *Options, key: usize, text: []const u8, flag: []const u8) ?Error {
    if (opts.set_len == max_sets) return .{ .kind = .too_many_sets, .arg = flag };
    opts.set_buf[opts.set_len] = .{ .key = key, .text = text, .flag = flag };
    opts.set_len += 1;
    return null;
}

/// `run --speed`: no config key there (every run starts at `max`), so it
/// moves from the sets to `run`. The last one counts.
fn takeRunSpeed(opts: *Options) ?Error {
    var kept: usize = 0;
    for (opts.set_buf[0..opts.set_len]) |st| {
        if (!eql(st.flag, opt_names.get(.speed))) {
            opts.set_buf[kept] = st;
            kept += 1;
        } else if (eql(st.text, "max")) {
            opts.run.speed = .max;
        } else opts.run.speed = .{ .x = schema.positiveText(st.text) orelse
            return .{ .kind = .invalid_speed, .arg = st.flag, .value = st.text } };
    }
    opts.set_len = kept;
    return null;
}

/// Whether `cmd` uses config key `key`: `play` and bare `temui` use every
/// key; `run` and `saves` those marked `all_commands` or `run_too`; `core`
/// only those marked `all_commands`.
fn keyUsedBy(cmd: Command, key: usize) bool {
    return switch (cmd) {
        .none, .play => true,
        .run, .saves => schema.keys[key].all_commands or schema.keys[key].run_too,
        .core => schema.keys[key].all_commands,
        .help, .version, .browse, .detect, .config, .ls, .ctl => false,
    };
}

/// `--log.level and --cores.buildbot_url`: the keys `core` takes.
const core_flags = flagList(false);
/// The keys `run` and `saves` take: `core`'s, and `saves.dir`.
const run_flags = flagList(true);

fn flagList(comptime run: bool) []const u8 {
    comptime {
        var names: []const []const u8 = &.{};
        for (schema.keys) |k| if (k.all_commands or (run and k.run_too)) {
            names = names ++ &[_][]const u8{"--" ++ k.path};
        };
        return term_text.joinList(names, " and ");
    }
}

/// A command's subcommands: `path, check or init`.
fn subList(E: type) []const u8 {
    return comptime term_text.joinList(@typeInfo(E).@"enum".field_names, " or ");
}

const Dotted = struct {
    /// The key path: `emulation.speed`.
    path: []const u8,
    /// `--emulation.speed`.
    flag: []const u8,
    inline_value: ?[]const u8,
};

/// `--a.b` or `--a.b=value`: a config key as a flag.
fn dottedFlag(arg: []const u8) ?Dotted {
    if (!std.mem.startsWith(u8, arg, "--")) return null;
    const end = std.mem.findScalar(u8, arg, '=') orelse arg.len;
    const p = arg[2..end];
    if (std.mem.findScalar(u8, p, '.') == null) return null;
    return .{ .path = p, .flag = arg[0..end], .inline_value = if (end < arg.len) arg[end + 1 ..] else null };
}

const Match = struct { which: Opt, inline_value: ?[]const u8 };

/// Recognises `--name` for every option in `Opt`, and `--name=value` for
/// the valued ones.
fn matchOpt(arg: []const u8) ?Match {
    for (std.enums.values(Opt)) |o| {
        const name = opt_names.get(o);
        if (eql(arg, name)) return .{ .which = o, .inline_value = null };
        if (opt_table.get(o).valued and std.mem.startsWith(u8, arg, name) and arg.len > name.len and arg[name.len] == '=')
            return .{ .which = o, .inline_value = arg[name.len + 1 ..] };
    }
    return null;
}

pub fn usage(w: *std.Io.Writer, log_dir: []const u8, cores_dir: []const u8, config_path: []const u8) std.Io.Writer.Error!void {
    try w.print(
        \\temui — a terminal libretro frontend
        \\
        \\Usage: temui [--core <name|path>] [browser options]
        \\       temui play <rom> [--core <name|path>] [play options]
        \\       temui run --headless [--core <name|path>] --rom <path> [--frames <N>] [run options]
        \\       temui ls [--json]
        \\       temui ctl <instance> <command> [args] [--json]
        \\       temui ctl spawn --rom <path> [run options] | ctl list [--json]
        \\       temui detect [--json] [--renderer <name>]
        \\       temui core install <system|core>... [--allow-unsigned]
        \\       temui core update [<system|core>...] [--check] [--allow-downgrade] [--allow-unsigned]
        \\       temui core list
        \\       temui core remove <system|core>...
        \\       temui config path | check [<file>] | init [--force]
        \\       temui saves import <rom> [<srm>] [--force]
        \\
        \\Options:
        \\  -h, --help              Show this help and exit
        \\  -V, --version           Show the version and exit
        \\  -v, --verbose           Log at debug level (--log.level debug)
        \\      --log-file <path>   Log to <path> instead of the log directory
        \\      --renderer <name>   kitty, halfblock, ascii or auto (default); 'play', 'detect'
        \\                          and the browser (--video.renderer)
        \\      --config <file>     Read this config file instead of the default
        \\      --no-config         Read no config file: built-in defaults
        \\      --<key> <value>     Set a config key, overriding the file: --emulation.speed 2
        \\                          or --emulation.speed=2 (keys below)
        \\
        \\Browser (bare 'temui' in a terminal; prints this help elsewhere):
        \\Browse directories and launch a ROM. It starts in the directory a ROM
        \\was last launched from, else roms.dir, else the working directory; ~ goes
        \\to roms.dir. Press ? for its keys.
        \\      --core <name|path>  The core for every launch (default: the system for
        \\                          the ROM's extension; offers to install a missing one)
        \\      --speed, --present-fps, --overlay, --no-audio, --keyboard, --mode-key
        \\                          As for 'play'
        \\
        \\Play options (run a game in this terminal):
        \\      --core <name|path>  The core: a library path, or an installed core or system
        \\                          (default: the system for the ROM's extension)
        \\      --speed <x>         Starting speed: a multiple such as 0.25 or 4, or max (default 1)
        \\                          (--emulation.speed)
        \\      --present-fps <f>   Draw at most <f> frames per second (default: the core's fps)
        \\                          (--video.present_fps)
        \\      --overlay           Start with the detailed stats in the status line
        \\      --no-audio          Don't open an audio device (play silently)
        \\      --keyboard <mode>   auto (default), kitty or legacy; ignored on Windows
        \\      --mode-key <chord>  The Ctrl chord that switches modes (default ctrl-]): ctrl-<key>
        \\                          or ctrl-tab, ctrl-enter, ctrl-backspace, ctrl-esc; not
        \\                          ctrl-c (--input.mode_key)
        \\      --paused            Start paused, showing the first frame
        \\      --duration <s>      Quit after <s> seconds
        \\      --state <state>     Start in this save state instead of the resume state
        \\                          (see 'run'); the resume state is left as it is
        \\      --option, --system-dir, --save-dir   As for 'run'
        \\
        \\Play keys: game mode sends keys to the game; the mode key (Esc where the
        \\terminal reports releases, and Ctrl-] everywhere) toggles TUI mode, which
        \\dims and pauses the game.
        \\  Game:  e s d f  Up Left Down Right   l k i j  A B X Y   a ;  L R
        \\         h  Start   g  Select   + - 0  Faster, slower, normal speed
        \\  TUI:   p  Stay paused in game mode   .  Step one frame (also in game
        \\         mode while paused)   o  Detailed stats
        \\         + or =  Faster          -  Slower            0  Normal speed
        \\         i, Enter  Back to game  Space  Menu (q: quit)   Esc  Back out
        \\  Saves: Space s / Space l, then 1-9 (a slot) or e (named states);
        \\         Ctrl-S / Ctrl-L quick save and load (--input.quick_save, quick_load)
        \\  Quit:  Space q, or Ctrl-C: at once while a resume state is written
        \\         (saves.resume), else Space q q (or Enter), or Ctrl-C twice.
        \\         Stuck: Ctrl-C twice quits (exit 130).
        \\  Space is the leader (--input.leader): it opens the menu in every mode.
        \\Game input needs key releases: the kitty keyboard protocol (Ghostty, kitty,
        \\WezTerm, Rex, foot) or Windows. Elsewhere (tmux, Terminal.app) it is
        \\disabled and play starts in TUI mode; try --keyboard kitty if detection
        \\missed the protocol. --keyboard legacy is for automation: each key press
        \\holds its button for 100 ms; resend to keep holding. A paste is ignored,
        \\except on Windows, where it arrives as key presses.
        \\
        \\Detect options (show what temui would use in this terminal):
        \\      --json              Print the result as JSON
        \\
        \\Run options (a game without a display, driven through its control socket):
        \\      --headless          Run without a display (required)
        \\      --core <name|path>  The core: a library path, or an installed core or system
        \\                          (default: the system for the ROM's extension)
        \\      --rom <path>        The content to load
        \\      --frames <N>        Run N frames, then exit (default: run until killed; Ctrl-C ends it)
        \\      --speed <x>         A multiple such as 1 or 4, or max (default): as fast as
        \\                          possible, which keeps one CPU core busy; try --speed 1
        \\      --paused            Start paused, before the first frame
        \\      --name <name>       A name for the instance besides its id: a-z, 0-9, _ and -
        \\      --persist <name|dir>  Load and save the game's SRAM, states and resume state
        \\                          there: a directory, or a name for runs/<name> under the
        \\                          save directory. Default: $TEMUI_PERSIST, else nothing is
        \\                          saved. It resumes only with --state resume
        \\      --detach            Run in the background: print the instance's id once it is
        \\                          listening, and exit. Ends by --frames or a kill
        \\      --no-server         Don't register the run or open its control socket
        \\      --dump-ppm <dir>    Write frames to <dir>/frame-NNNNNN.ppm
        \\      --dump-every <K>    Dump every K-th frame (default 1); the last is always dumped
        \\      --option <k>=<v>    Set a core option (repeatable)
        \\      --system-dir <dir>  The core's system (BIOS) directory (default: the ROM's)
        \\      --save-dir <dir>    The core's save directory (default: the ROM's)
        \\      --state <state>     Load a save state before the first frame: 1-9 (a slot),
        \\                          quick, resume, a named state (under --persist, else
        \\                          saves.dir, for this ROM), or an absolute path to a state
        \\                          file
        \\
        \\Running instances ('ls' lists them; 'ctl' drives one, named by its id, the
        \\start of its id, its name or its pid):
        \\  info                    What it runs and how it is doing
        \\  pause, resume           Pause it, let it run
        \\  step <n>                Run n frames while paused, then answer
        \\  speed <x>               A multiple, max, faster or slower
        \\  input <button>...       Hold these buttons and no others: up down left right a b x y
        \\                          l r start select ..., or none, until the next input
        \\      --port <p>          For this controller port (default 0)
        \\      --frame <n>         From this frame on (default: the next one)
        \\  save-state <state>      Save to 1-9, quick, a name or an absolute path
        \\  load-state <state>      Load one of these, or resume
        \\  memory                  List its memory spaces and their sizes
        \\  read-ram <space> <address> <length>
        \\  write-ram <space> <address> <hex>
        \\                          Bytes at an offset in a space: system_ram 0x10 00ff
        \\  grab-frame --out <file> Write the last frame as a PPM image
        \\      --inline            Get it over the socket, not through shared memory
        \\  kill                    End it, saving as it does on a normal exit
        \\      --force             Even while other clients watch it
        \\  raw                     Send stdin's lines (docs/protocol.md) and print the answers
        \\      --json              Print the instance's answer as it came; ls: a JSON array
        \\'ctl spawn' is 'run --headless --detach', 'ctl list' is 'ls'. Exit status: 0; 1 when
        \\the instance refuses or can't be reached; 2 for a mistake on the command line.
        \\
        \\Core commands (libretro cores from the nightly buildbot, pinned by SHA-256):
        \\  install <name>...       Download, verify and pin. <name> is a system (snes, nes,
        \\                          gb, gbc) or a core (snes9x, fceumm, nestopia, gambatte, ...)
        \\  update [<name>...]      Replace pinned cores with the buildbot's latest (all if none named)
        \\  list                    Show installed cores and check their hashes
        \\  remove <name>...        Delete a core and its pin record
        \\      --allow-unsigned    install, update: accept a core the buildbot publishes no .sig for
        \\      --check             update: change nothing; exit 10 if an update is available
        \\      --allow-downgrade   update: accept a signed build older than the pinned one
        \\
        \\Config commands (config.lua, a Lua file returning a table; read when temui
        \\starts, so a change applies at the next start):
        \\  path                    Print the config file's path and whether it exists
        \\  check [<file>]          Validate it; exit 1 on errors
        \\  init                    Write commented templates of config.lua and controls.lua
        \\      --force             init: replace existing files without asking (backups kept)
        \\
        \\Saves commands (saves and states live under saves.dir, else the data directory):
        \\  import <rom> [<srm>]    Copy an SRAM file (default: <rom>.srm beside the ROM) in as
        \\                          the ROM's save; temui reads and writes that copy from then on
        \\      --force             Replace an existing save without asking (kept as .srm.bak)
        \\
        \\Config keys as flags ('play' and bare 'temui' take every key; 'run' and
        \\'saves' take {s}; 'core' takes {s}):
        \\
    , .{ run_flags, core_flags });
    for (schema.keys) |k| {
        if (!k.flag) continue;
        try w.print("      --{s}", .{k.path});
        try w.splatByteAll(' ', @max(1, key_column -| k.path.len));
        try w.print("{s}\n", .{k.doc});
    }
    try w.print(
        \\
        \\Logs: {s}
        \\Cores: {s}
        \\Config: {s}
        \\
    , .{ log_dir, cores_dir, config_path });
}

/// Pads `--<key>` so its doc line starts in the options' column.
const key_column = 18;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const testing = std.testing;

const Want = struct { command: Command, verbose: bool = false, log_file: ?[]const u8 = null };

/// The text of the last `--<path>` set (or alias), if any.
fn setText(o: *const Options, path: []const u8) ?[]const u8 {
    const k = schema.find(path).?;
    var out: ?[]const u8 = null;
    for (o.sets()) |st| if (st.key == k) {
        out = st.text;
    };
    return out;
}

fn isVerbose(o: *const Options) bool {
    return if (setText(o, "log.level")) |t| eql(t, "debug") else false;
}

fn expectOk(args: []const [:0]const u8, want: Want) !void {
    const r = parse(args);
    try testing.expect(r == .ok);
    try testing.expectEqual(want.command, r.ok.command);
    try testing.expectEqual(want.verbose, isVerbose(&r.ok));
    if (want.log_file) |p| {
        try testing.expectEqualStrings(p, r.ok.log_file.?);
    } else {
        try testing.expectEqual(null, r.ok.log_file);
    }
}

fn expectErr(args: []const [:0]const u8, kind: Error.Kind, arg: []const u8) !void {
    const r = parse(args);
    try testing.expect(r == .err);
    try testing.expectEqual(kind, r.err.kind);
    try testing.expectEqualStrings(arg, r.err.arg);
}

test "no arguments is the browser" {
    try expectOk(&.{}, .{ .command = .browse });
}

test "help and version flags" {
    try expectOk(&.{"-h"}, .{ .command = .help });
    try expectOk(&.{"--help"}, .{ .command = .help });
    try expectOk(&.{"-V"}, .{ .command = .version });
    try expectOk(&.{"--version"}, .{ .command = .version });
    try expectOk(&.{ "--version", "--help" }, .{ .command = .help });
    try expectOk(&.{ "--help", "--version" }, .{ .command = .help });
}

test "verbose and log file" {
    try expectOk(&.{"-v"}, .{ .command = .browse, .verbose = true });
    try expectOk(&.{ "--verbose", "--version" }, .{ .command = .version, .verbose = true });
    try expectOk(&.{ "--log-file", "/tmp/x.log" }, .{ .command = .browse, .log_file = "/tmp/x.log" });
    try expectOk(&.{"--log-file=/tmp/y.log"}, .{ .command = .browse, .log_file = "/tmp/y.log" });
    try expectOk(&.{ "-v", "--log-file", "a", "-V" }, .{ .command = .version, .verbose = true, .log_file = "a" });
}

test "errors" {
    try expectErr(&.{"--bogus"}, .unknown_option, "--bogus");
    try expectErr(&.{"-x"}, .unknown_option, "-x");
    try expectErr(&.{"--log-file"}, .missing_value, "--log-file");
    try expectErr(&.{ "--log-file", "" }, .missing_value, "--log-file");
    try expectErr(&.{"--log-file="}, .missing_value, "--log-file");
    try expectErr(&.{"game.sfc"}, .unexpected_argument, "game.sfc");
    try expectErr(&.{"-"}, .unexpected_argument, "-");
}

test "error message" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try (Error{ .kind = .unknown_option, .arg = "--bogus" }).write(&w);
    try testing.expectEqualStrings(
        "temui: unknown option '--bogus'\nTry 'temui --help' for more information.\n",
        w.buffered(),
    );
}

/// `args` parse as `cmd`; fails, printing the error, when they don't.
fn expectCommand(args: []const [:0]const u8, cmd: Command) !Options {
    const r = parse(args);
    if (r == .err) {
        std.debug.print("unexpected error: {t} {s} {s}\n", .{ r.err.kind, r.err.arg, r.err.value });
        return error.TestUnexpectedResult;
    }
    try testing.expectEqual(cmd, r.ok.command);
    return r.ok;
}

/// `usage`, with dirs `/logs`, `/cores` and `/cfg`, written into `buf`.
fn usageText(buf: *[32768]u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try usage(&w, "/logs", "/cores", "/cfg");
    return w.buffered();
}

/// `usageText` has each of `wants`.
fn expectUsageHas(wants: []const []const u8) !void {
    var buf: [32768]u8 = undefined;
    const text = try usageText(&buf);
    for (wants) |want| if (std.mem.find(u8, text, want) == null) {
        std.debug.print("usage lacks '{s}'\n", .{want});
        return error.TestUnexpectedResult;
    };
}

/// An error and the first line of its message, `\n` included.
const MessageCase = struct { Error, []const u8 };

fn expectMessages(cases: []const MessageCase) !void {
    for (cases) |c| {
        var buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try c[0].write(&w);
        const out = w.buffered();
        try testing.expectEqualStrings(c[1], out[0 .. std.mem.findScalar(u8, out, '\n').? + 1]);
    }
}

test "usage mentions log and cores dirs" {
    try expectUsageHas(&.{"Logs: /logs\nCores: /cores\nConfig: /cfg\n"});
}

const base_run = [_][:0]const u8{ "run", "--headless", "--core", "c.so", "--rom", "g.sfc", "--frames", "60" };

test "run: required options and defaults" {
    const r = (try expectCommand(&base_run, .run)).run;
    try testing.expectEqualStrings("c.so", r.core);
    try testing.expectEqualStrings("g.sfc", r.rom);
    try testing.expectEqual(60, r.frames.?);
    try testing.expectEqual(null, r.name);
    try testing.expect(!r.paused and !r.detach and r.server);
    try testing.expectEqual(Speed.max, r.speed);
    try testing.expectEqual(null, r.persist);
    try testing.expectEqual(null, r.dump_ppm);
    try testing.expectEqual(1, r.dump_every);
    try testing.expectEqual(null, r.system_dir);
    try testing.expectEqual(null, r.save_dir);
    try testing.expectEqual(0, r.options().len);
}

test "run: the instance's options" {
    const o = try expectCommand(&.{ "run", "--headless", "--rom", "g", "--name", "bot-1", "--paused", "--speed=1", "--persist", "t", "--detach" }, .run);
    try testing.expectEqualStrings("bot-1", o.run.name.?);
    try testing.expect(o.run.paused and o.run.detach and o.run.server and !o.run.detached_child);
    try testing.expect((try expectCommand(&.{ "run", "--headless", "--rom", "g", "--detach", @import("control/detach.zig").child_flag }, .run)).run.detached_child);
    try testing.expectEqual(Speed{ .x = 1 }, o.run.speed);
    try testing.expectEqualStrings("t", o.run.persist.?);
    try testing.expect(!(try expectCommand(&.{ "run", "--headless", "--rom", "g", "--no-server" }, .run)).run.server);

    // Not the config's emulation.speed: the last one counts, the other
    // keys stay set.
    const s = try expectCommand(&.{ "--speed", "4", "-v", "run", "--headless", "--rom", "g", "--speed", "max" }, .run);
    try testing.expectEqual(Speed.max, s.run.speed);
    try testing.expectEqual(1, s.sets().len);
    try testing.expect(isVerbose(&s));
    // `play` keeps its own.
    try testing.expectEqualStrings("4", setText(&try expectCommand(&.{ "play", "g", "--speed", "4" }, .play), "emulation.speed").?);
    try testing.expect((try expectCommand(&.{ "play", "g", "--paused" }, .play)).play.paused);

    try expectErr(&.{ "run", "--headless", "--rom", "g", "--speed", "fast" }, .invalid_speed, "--speed");
    try expectErr(&.{ "run", "--headless", "--rom", "g", "--speed", "0" }, .invalid_speed, "--speed");
    try expectErr(&.{ "run", "--headless", "--rom", "g", "--name", "Bot 1" }, .invalid_name, "--name");
    try expectErr(&.{ "run", "--headless", "--rom", "g", "--no-server", "--detach" }, .conflict, "--detach");
    try expectErr(&.{ "play", "g", "--detach" }, .run_only, "--detach");
    try expectMessages(&.{
        .{ .{ .kind = .invalid_speed, .arg = "--speed", .value = "fast" }, "temui: option '--speed' needs a number from 0.001 to 1000000, or max; got 'fast'\n" },
        .{ .{ .kind = .invalid_name, .arg = "--name", .value = "Bot 1" }, "temui: option '--name' needs at most 32 of a-z, 0-9, _ and -; got 'Bot 1'\n" },
        .{ .{ .kind = .conflict, .arg = "--detach", .value = "--no-server" }, "temui: option '--detach' can't be used with '--no-server'\n" },
    });
    try expectUsageHas(&.{ "--rom <path> [--frames <N>]", "try --speed 1", "--persist <name|dir>", "--detach ", "--no-server" });
}

test "--state: run and play take a slot, quick, a name or an absolute path" {
    var a = base_run ++ [_][:0]const u8{ "--state", "" };
    a[a.len - 1] = "3";
    try testing.expect(((try expectCommand(&a, .run)).run).state.?.which.eql(.{ .slot = 3 }));
    a[a.len - 1] = "boss fight";
    try testing.expect(((try expectCommand(&a, .run)).run).state.?.which.eql(.{ .named = "boss fight" }));
    try testing.expectEqual(null, ((try expectCommand(&base_run, .run)).run).state);

    const p = (try expectCommand(&.{ "play", "g.sfc", "--state=quick" }, .play)).play;
    try testing.expect(p.state.?.which.eql(.quick));
    if (builtin.os.tag != .windows) {
        const q = (try expectCommand(&.{ "play", "g.sfc", "--state", "/s/a.state" }, .play)).play;
        try testing.expectEqualStrings("/s/a.state", q.state.?.path);
        try testing.expectEqualStrings("~/a.state", (try expectCommand(&.{ "play", "g.sfc", "--state", "~/a.state" }, .play)).play.state.?.path);
    }
}

test "--state: errors" {
    try expectErr(&.{ "play", "g.sfc", "--state", "saves/a.state" }, .relative_state, "--state");
    try expectErr(&.{ "play", "g.sfc", "--state", "a.state" }, .relative_state, "--state");
    try expectErr(&.{ "play", "g.sfc", "--state", "a*b" }, .invalid_state, "--state");
    try expectErr(&.{ "play", "g.sfc", "--state" }, .missing_value, "--state");
    try expectErr(&.{ "play", "--state", "3" }, .missing_required, "<rom>");
    try expectErr(&.{ "run", "--headless", "--frames", "1", "--state", "3" }, .missing_required, "--rom");
    try expectErr(&.{ "--state", "3" }, .run_only, "--state");
    try expectErr(&.{ "detect", "--state", "3" }, .run_only, "--state");

    try expectUsageHas(&.{
        "      --state <state>     Start in this save state instead of the resume state",
        "      --state <state>     Load a save state before the first frame: 1-9 (a slot),",
    });

    try expectMessages(&.{
        .{ .{ .kind = .relative_state, .arg = "--state", .value = "a/b.state" }, "temui: option '--state': 'a/b.state' is a relative path; use an absolute path or a state name\n" },
        .{ .{ .kind = .invalid_state, .arg = "--state", .value = ".x" }, "temui: option '--state': '.x' is not a state name: names can't start with '.'\n" },
    });
}

test "run: every option, both value forms, any order" {
    const r = (try expectCommand(
        &.{
            "-v",             "--frames=10",      "run",              "--core=c.dylib",
            "--headless",     "--rom",            "g.gb",             "--dump-ppm",
            "out",            "--dump-every=5",   "--option",         "a=1",
            "--option=b=x=y", "--option",         "c=",               "--system-dir",
            "sys",            "--save-dir=saves", "--log-file=l.log",
        },
        .run,
    )).run;
    try testing.expectEqualStrings("c.dylib", r.core);
    try testing.expectEqualStrings("g.gb", r.rom);
    try testing.expectEqual(10, r.frames);
    try testing.expectEqualStrings("out", r.dump_ppm.?);
    try testing.expectEqual(5, r.dump_every);
    try testing.expectEqualStrings("sys", r.system_dir.?);
    try testing.expectEqualStrings("saves", r.save_dir.?);
    const o = r.options();
    try testing.expectEqual(3, o.len);
    try testing.expectEqualStrings("a", o[0].key);
    try testing.expectEqualStrings("1", o[0].value);
    try testing.expectEqualStrings("b", o[1].key);
    try testing.expectEqualStrings("x=y", o[1].value);
    try testing.expectEqualStrings("c", o[2].key);
    try testing.expectEqualStrings("", o[2].value);
}

test "run: usage errors" {
    try expectErr(&.{ "run", "--core", "c", "--rom", "g", "--frames", "1" }, .headless_required, "run");
    // Without --core, main picks the core from the ROM's extension.
    try testing.expectEqualStrings("", ((try expectCommand(&.{ "run", "--headless", "--rom", "g", "--frames", "1" }, .run)).run).core);
    try expectErr(&.{ "run", "--headless", "--core", "c", "--frames", "1" }, .missing_required, "--rom");
    // Without --frames it runs until it is killed.
    try testing.expectEqual(null, (try expectCommand(&.{ "run", "--headless", "--rom", "g" }, .run)).run.frames);
    try expectErr(&.{ "run", "--headless", "--core" }, .missing_value, "--core");
    try expectErr(&.{ "run", "--headless", "--core=" }, .missing_value, "--core");
    try expectErr(&.{ "detect", "--core", "c" }, .run_only, "--core");
    try expectErr(&.{"--headless"}, .run_only, "--headless");
    try expectErr(&.{ "run", "run" }, .unexpected_argument, "run");
    try expectErr(&.{ "run", "--bogus" }, .unknown_option, "--bogus");
}

test "run: N and K must be positive integers" {
    for ([_][:0]const u8{ "0", "abc", "-5", "+5", "1_000", " 5", "1.5", "99999999999999999999999" }) |bad| {
        var args = base_run;
        args[7] = bad;
        const r = parse(&args);
        try testing.expect(r == .err);
        try testing.expectEqual(Error.Kind.invalid_number, r.err.kind);
        try testing.expectEqualStrings("--frames", r.err.arg);
        try testing.expectEqualStrings(bad, r.err.value);
    }
    var args: [10][:0]const u8 = undefined;
    @memcpy(args[0..8], &base_run);
    args[8] = "--dump-every";
    args[9] = "0";
    try expectErr(&args, .invalid_number, "--dump-every");
}

test "run: malformed and too many --option" {
    var args: [10][:0]const u8 = undefined;
    @memcpy(args[0..8], &base_run);
    args[8] = "--option";
    for ([_][:0]const u8{ "novalue", "=v" }) |bad| {
        args[9] = bad;
        try expectErr(&args, .malformed_option, "--option");
    }

    var many: [8 + 2 * (max_core_options + 1)][:0]const u8 = undefined;
    @memcpy(many[0..8], &base_run);
    for (0..max_core_options + 1) |k| {
        many[8 + 2 * k] = "--option";
        many[9 + 2 * k] = "k=v";
    }
    // Exactly the maximum is fine; one more is an error.
    try testing.expectEqual(max_core_options, ((try expectCommand(many[0 .. many.len - 2], .run)).run).option_len);
    try expectErr(&many, .too_many_options, "--option");
}

test "run: help wins" {
    try expectOk(&.{ "run", "--help" }, .{ .command = .help });
    try expectOk(&.{ "run", "--core", "c", "--help" }, .{ .command = .help });
}

test "run error messages" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try (Error{ .kind = .invalid_number, .arg = "--frames", .value = "0" }).write(&w);
    try testing.expectEqualStrings(
        "temui: option '--frames' needs a positive integer, got '0'\nTry 'temui --help' for more information.\n",
        w.buffered(),
    );
    w.end = 0;
    try (Error{ .kind = .headless_required, .arg = "run" }).write(&w);
    try testing.expectStringStartsWith(w.buffered(), "temui: run requires --headless (to play interactively, use 'temui play')\n");
}

test "detect: command, --json and --renderer" {
    try expectOk(&.{"detect"}, .{ .command = .detect });
    const r = parse(&.{ "--renderer", "halfblock", "detect", "--json" });
    try testing.expect(r == .ok);
    try testing.expectEqual(Command.detect, r.ok.command);
    try testing.expect(r.ok.json);
    try testing.expectEqual(@as(?Backend, .halfblock), r.ok.renderer);
    for ([_]struct { [:0]const u8, ?Backend }{ .{ "kitty", .kitty }, .{ "ascii", .ascii }, .{ "auto", null } }) |c| {
        var buf: [32]u8 = undefined;
        const arg = try std.mem.printSentinel(&buf, "--renderer={s}", .{c[0]}, 0);
        const rr = parse(&.{ "detect", arg });
        try testing.expectEqual(c[1], rr.ok.renderer);
    }
    try expectOk(&.{ "detect", "--help" }, .{ .command = .help });
}

test "detect: usage errors" {
    try expectErr(&.{"--json"}, .detect_only, "--json");
    try expectErr(&.{ "run", "--headless", "--core", "c", "--rom", "g", "--frames", "1", "--renderer", "ascii" }, .detect_only, "--renderer");
    try expectErr(&.{ "detect", "--renderer", "sixel" }, .invalid_choice, "--renderer");
    try expectErr(&.{ "detect", "--renderer" }, .missing_value, "--renderer");
    try expectErr(&.{ "detect", "--core", "c" }, .run_only, "--core");
    try expectErr(&.{ "detect", "run" }, .unexpected_argument, "run");
    try expectErr(&.{ "run", "detect" }, .unexpected_argument, "detect");
    try expectErr(&.{ "detect", "detect" }, .unexpected_argument, "detect");
}

test "play: required arguments and defaults" {
    const o = try expectCommand(&.{ "play", "g.sfc", "--core", "c.so" }, .play);
    const p = o.play;
    try testing.expectEqualStrings("c.so", p.core);
    try testing.expectEqualStrings("g.sfc", p.rom);
    try testing.expect(p.tuning.speed.eql(.normal));
    try testing.expectEqual(null, p.tuning.present_fps);
    try testing.expect(!p.overlay);
    try testing.expect(!p.paused);
    try testing.expectEqual(null, p.duration_s);
    try testing.expectEqual(Keyboard.auto, p.keyboard);
    try testing.expect(p.tuning.keys.mode_key.eql(.ctrl_bracket));
    try testing.expectEqual(null, p.system_dir);
    try testing.expectEqual(null, p.save_dir);
    try testing.expectEqual(0, p.options().len);
    try testing.expectEqual(null, o.renderer);
    // The ROM may come anywhere after `play`.
    const o2 = try expectCommand(&.{ "--core=c.so", "play", "--overlay", "g.sfc" }, .play);
    try testing.expectEqualStrings("g.sfc", o2.play.rom);
}

test "play: every option, both value forms" {
    const o = try expectCommand(
        &.{
            "play",         "--core",           "c.dylib",    "--speed",
            "0.25",         "--present-fps=30", "--overlay",  "--paused",
            "--duration",   "1.5",              "--option",   "a=1",
            "--option=b=2", "--system-dir=sys", "--save-dir", "saves",
            "--renderer",   "halfblock",        "-v",         "g.gb",
        },
        .play,
    );
    const p = o.play;
    try testing.expectEqualStrings("c.dylib", p.core);
    try testing.expectEqualStrings("g.gb", p.rom);
    try testing.expectEqualStrings("0.25", setText(&o, "emulation.speed").?);
    try testing.expectEqualStrings("30", setText(&o, "video.present_fps").?);
    try testing.expectEqualStrings("halfblock", setText(&o, "video.renderer").?);
    try testing.expect(p.overlay);
    try testing.expect(p.paused);
    try testing.expectEqual(1.5, p.duration_s.?);
    try testing.expectEqualStrings("sys", p.system_dir.?);
    try testing.expectEqualStrings("saves", p.save_dir.?);
    try testing.expectEqual(2, p.options().len);
    try testing.expectEqualStrings("a", p.options()[0].key);
    try testing.expectEqualStrings("2", p.options()[1].value);
    try testing.expectEqual(@as(?Backend, .halfblock), o.renderer);
    try testing.expect(isVerbose(&o));

    const o2 = try expectCommand(&.{ "play", "g", "--core", "c", "--speed=max", "--present-fps", "0.2", "--duration=300", "--renderer=auto" }, .play);
    try testing.expectEqualStrings("max", setText(&o2, "emulation.speed").?);
    try testing.expectEqualStrings("0.2", setText(&o2, "video.present_fps").?);
    try testing.expectEqual(300, o2.play.duration_s.?);
    try testing.expectEqual(null, o2.renderer);
    // The flag's name as typed, for messages.
    try testing.expectEqualStrings("--speed", o2.sets()[0].flag);
    try testing.expectEqualStrings("--present-fps", o2.sets()[1].flag);
}

test "play: --duration validation" {
    for ([_][:0]const u8{ "0", "0.0", "-1", "+1", "abc", "1e3", "inf", "nan", ".", "1.2.3", " 1", "1_0", "1000001", "0.0009", "0.000000000000000000000001" }) |bad| {
        const r = parse(&.{ "play", "g", "--core", "c", "--duration", bad });
        try testing.expect(r == .err);
        try testing.expectEqual(Error.Kind.invalid_positive, r.err.kind);
        try testing.expectEqualStrings("--duration", r.err.arg);
        try testing.expectEqualStrings(bad, r.err.value);
    }
    for ([_][:0]const u8{ ".5", "5.", "1000000", "0.001" }) |good| {
        _ = try expectCommand(&.{ "play", "g", "--core", "c", "--duration", good }, .play);
    }
    // The aliases' values are checked by their keys' parsers, in `main`.
    try testing.expectEqualStrings("fast", setText(&try expectCommand(&.{ "play", "g", "--speed", "fast" }, .play), "emulation.speed").?);
    try expectErr(&.{ "play", "g", "--core", "c", "--speed" }, .missing_value, "--speed");
}

test "play: --keyboard and --mode-key" {
    for ([_]struct { [:0]const u8, Keyboard }{ .{ "auto", .auto }, .{ "kitty", .kitty }, .{ "legacy", .legacy } }) |c| {
        try testing.expectEqual(c[1], (try expectCommand(&.{ "play", "g", "--core", "c", "--keyboard", c[0] }, .play)).play.keyboard);
    }
    try testing.expectEqual(Keyboard.legacy, (try expectCommand(&.{ "play", "g", "--core", "c", "--keyboard=legacy" }, .play)).play.keyboard);
    for ([_][:0]const u8{ "Kitty", "none", "" }) |bad| {
        const r = parse(&.{ "play", "g", "--core", "c", "--keyboard", bad });
        try testing.expect(r == .err);
        try testing.expectEqual(if (bad.len == 0) Error.Kind.missing_value else .invalid_keyboard, r.err.kind);
    }
    try testing.expectEqualStrings("ctrl-k", setText(&try expectCommand(&.{ "play", "g", "--mode-key", "ctrl-k" }, .play), "input.mode_key").?);
    try expectErr(&.{ "detect", "--keyboard", "kitty" }, .play_only, "--keyboard");
    try expectErr(&.{ "detect", "--mode-key=ctrl-a" }, .play_only, "--mode-key");
}

test "play: usage errors" {
    try expectErr(&.{ "play", "--core", "c" }, .missing_required, "<rom>");
    try testing.expectEqualStrings("", (try expectCommand(&.{ "play", "g" }, .play)).play.core);
    try expectErr(&.{"play"}, .missing_required, "<rom>");
    try expectErr(&.{ "play", "g", "h", "--core", "c" }, .unexpected_argument, "h");
    try expectErr(&.{ "play", "g", "--core", "c", "--rom", "x" }, .run_only, "--rom");
    try expectErr(&.{ "play", "g", "--core", "c", "--headless" }, .run_only, "--headless");
    try expectErr(&.{ "play", "g", "--core", "c", "--frames", "1" }, .run_only, "--frames");
    try expectErr(&.{ "play", "g", "--core", "c", "--json" }, .detect_only, "--json");
    try expectErr(&.{ "run", "play" }, .unexpected_argument, "play");
    try expectErr(&.{ "detect", "play" }, .unexpected_argument, "play");
    // Play options without `play`.
    try expectErr(&.{ "detect", "--overlay" }, .play_only, "--overlay");
    // `run` takes these too.
    try expectErr(&.{ "detect", "--paused" }, .run_only, "--paused");
    try expectErr(&.{"--paused"}, .run_only, "--paused");
    try expectErr(&.{ "detect", "--speed", "2" }, .run_only, "--speed");
    try expectErr(&.{ "run", "--headless", "--core", "c", "--rom", "g", "--frames", "1", "--duration=5" }, .play_only, "--duration");
    // The earliest misplaced option is the one reported.
    try expectErr(&.{ "detect", "--overlay", "--core", "c" }, .play_only, "--overlay");
    try expectErr(&.{ "detect", "--core", "c", "--overlay" }, .run_only, "--core");
    try expectOk(&.{ "play", "--help" }, .{ .command = .help });
    try expectOk(&.{ "play", "g", "--version" }, .{ .command = .version });
}

test "--no-audio: play and the browser take it, run and detect refuse it" {
    try testing.expect((try expectCommand(&.{ "play", "g" }, .play)).play.audio);
    try testing.expect(!(try expectCommand(&.{ "play", "g", "--no-audio" }, .play)).play.audio);
    try testing.expect(!(try expectCommand(&.{ "--no-audio", "play", "g" }, .play)).play.audio);
    try testing.expect((try expectCommand(&.{}, .browse)).browse.audio);
    try testing.expect(!(try expectCommand(&.{"--no-audio"}, .browse)).browse.audio);
    try expectErr(&.{ "run", "--headless", "--core", "c", "--rom", "g", "--frames", "1", "--no-audio" }, .play_only, "--no-audio");
    try expectErr(&.{ "detect", "--no-audio" }, .play_only, "--no-audio");
}

test "play: error messages" {
    const cases = [_]MessageCase{
        .{ .{ .kind = .missing_required, .arg = "<rom>", .value = "play" }, "temui: play requires '<rom>'\n" },
        .{ .{ .kind = .missing_required, .arg = "--core", .value = "run" }, "temui: run requires '--core'\n" },
        .{ .{ .kind = .play_only, .arg = "--duration" }, "temui: option '--duration' is only valid with 'play'\n" },
        .{ .{ .kind = .run_only, .arg = "--paused" }, "temui: option '--paused' is only valid with 'run' or 'play'\n" },
        .{ .{ .kind = .play_only, .arg = "--overlay" }, "temui: option '--overlay' is only valid with 'play' or bare 'temui'\n" },
        .{ .{ .kind = .run_only, .arg = "--option" }, "temui: option '--option' is only valid with 'run' or 'play'\n" },
        .{ .{ .kind = .run_only, .arg = "--core" }, "temui: option '--core' is only valid with 'run', 'play' or bare 'temui'\n" },
        .{ .{ .kind = .run_only, .arg = "--frames" }, "temui: option '--frames' is only valid with 'run'\n" },
        .{ .{ .kind = .detect_only, .arg = "--renderer" }, "temui: option '--renderer' is only valid with 'detect', 'play' or bare 'temui'\n" },
        .{ .{ .kind = .detect_only, .arg = "--json" }, "temui: option '--json' is only valid with 'detect', 'ls' or 'ctl'\n" },
        .{ .{ .kind = .invalid_positive, .arg = "--duration", .value = "x" }, "temui: option '--duration' needs a number from 0.001 to 1000000, got 'x'\n" },
        .{ .{ .kind = .invalid_keyboard, .arg = "--keyboard", .value = "x" }, "temui: option '--keyboard' needs one of auto, kitty, legacy; got 'x'\n" },
    };
    try expectMessages(&cases);
}

test "usage documents play" {
    try expectUsageHas(&.{ "temui play <rom> [--core <name|path>]", "--speed <x>", "--present-fps <f>", "--overlay", "--no-audio", "--paused", "--duration <s>", "--keyboard <mode>", "--mode-key <chord>", "Play keys:", "Ctrl-C twice" });
}

test "usage's game keys are controls/map.zig's defaults" {
    var buf: [32768]u8 = undefined;
    // The two "Game:" lines: groups set apart by two or more spaces, keys
    // then their names ("e s d f  Up Left Down Right").
    const out = try usageText(&buf);
    const start = std.mem.find(u8, out, "  Game:").? + "  Game:".len;
    const first_end = std.mem.findScalarPos(u8, out, start, '\n').?;
    const end = std.mem.findScalarPos(u8, out, first_end + 1, '\n').?;
    var groups: std.ArrayList([]const u8) = .empty;
    defer groups.deinit(testing.allocator);
    for ([_][]const u8{ out[start..first_end], out[first_end + 1 .. end] }) |line| {
        var it = std.mem.tokenizeSequence(u8, line, "  ");
        while (it.next()) |g| try groups.append(testing.allocator, std.mem.trim(u8, g, " "));
    }
    try testing.expect(groups.items.len % 2 == 0);

    var shown: std.EnumArray(map.Button, ?u8) = .initFill(null);
    var g: usize = 0;
    while (g < groups.items.len) : (g += 2) {
        var keys_it = std.mem.tokenizeScalar(u8, groups.items[g], ' ');
        var names_it = std.mem.tokenizeScalar(u8, groups.items[g + 1], ' ');
        while (keys_it.next()) |key| {
            try testing.expectEqual(1, key.len);
            var lower: [16]u8 = undefined;
            const name = std.ascii.lowerString(&lower, names_it.next().?);
            // Other keys share the lines ("+ - 0  Faster, slower, ...").
            const btn = std.meta.stringToEnum(map.Button, name) orelse continue;
            shown.set(btn, key[0]);
        }
    }

    const defaults = map.System.retropad.defaults();
    for (std.enums.values(map.Button)) |btn| {
        const want: ?u8 = if (defaults.controllers[0].keys.get(btn)) |k| @intCast(k.char) else null;
        if (want != shown.get(btn)) {
            std.debug.print("{t}: the default is {?c}, the help shows {?c}\n", .{ btn, want, shown.get(btn) });
            return error.TestUnexpectedResult;
        }
    }
}

test "browse: defaults and every allowed option" {
    const d = try expectCommand(&.{}, .browse);
    try testing.expectEqualStrings("", d.browse.core);
    try testing.expect(!d.browse.overlay);
    try testing.expectEqual(Keyboard.auto, d.browse.keyboard);
    try testing.expect(d.browse.tuning.keys.mode_key.eql(.ctrl_bracket));
    try testing.expectEqual(null, d.renderer);

    const o = try expectCommand(&.{ "--renderer", "halfblock", "--keyboard=kitty", "--mode-key", "ctrl-g", "--overlay", "--core", "snes9x" }, .browse);
    try testing.expectEqual(@as(?Backend, .halfblock), o.renderer);
    try testing.expectEqual(Keyboard.kitty, o.browse.keyboard);
    try testing.expectEqualStrings("ctrl-g", setText(&o, "input.mode_key").?);
    try testing.expect(o.browse.overlay);
    try testing.expectEqualStrings("snes9x", o.browse.core);
    // Parsed through `run` and `play`, which are left at their defaults.
    try testing.expectEqualStrings("", o.run.core);
    try testing.expect(!o.play.overlay);

    // One at a time, both value forms.
    try testing.expectEqual(@as(?Backend, .kitty), (try expectCommand(&.{"--renderer=kitty"}, .browse)).renderer);
    try testing.expectEqual(Keyboard.legacy, (try expectCommand(&.{ "--keyboard", "legacy" }, .browse)).browse.keyboard);
    try testing.expectEqualStrings("ctrl-\\", setText(&try expectCommand(&.{"--mode-key=ctrl-\\"}, .browse), "input.mode_key").?);
    try testing.expectEqualStrings("2", setText(&try expectCommand(&.{ "--speed", "2" }, .browse), "emulation.speed").?);
    try testing.expectEqualStrings("30", setText(&try expectCommand(&.{"--present-fps=30"}, .browse), "video.present_fps").?);
    try testing.expect((try expectCommand(&.{"--overlay"}, .browse)).browse.overlay);
    try testing.expectEqualStrings("/x/core.so", (try expectCommand(&.{"--core=/x/core.so"}, .browse)).browse.core);

    const v = try expectCommand(&.{ "-v", "--log-file", "t.log", "--overlay" }, .browse);
    try testing.expect(isVerbose(&v));
    try testing.expectEqualStrings("t.log", v.log_file.?);
}

test "browse: play-only and run-only options are refused, naming the command" {
    for ([_][]const [:0]const u8{
        &.{ "--duration", "5" },
    }) |args| try expectErr(args, .play_only, args[0][0 .. std.mem.findScalar(u8, args[0], '=') orelse args[0].len]);
    for ([_][]const [:0]const u8{
        &.{ "--option", "a=1" }, &.{ "--system-dir", "s" }, &.{"--save-dir=d"}, &.{"--paused"}, &.{ "--name", "a" },
    }) |args| try expectErr(args, .run_only, args[0][0 .. std.mem.findScalar(u8, args[0], '=') orelse args[0].len]);
    try expectErr(&.{ "--frames", "1" }, .run_only, "--frames");
    try expectErr(&.{"--json"}, .detect_only, "--json");
    try expectErr(&.{"--allow-unsigned"}, .core_only, "--allow-unsigned");
    // Each message names 'play' (or 'run' or 'play').
    for ([_][]const u8{ "--paused", "--duration", "--option", "--system-dir", "--save-dir" }) |name| {
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try (Error{ .kind = if (whereOf(name).? == .play) .play_only else .run_only, .arg = name }).write(&w);
        try testing.expect(std.mem.find(u8, w.buffered(), "'play'") != null);
    }
    // A positional is still an error, and help and version win.
    try expectErr(&.{"g.sfc"}, .unexpected_argument, "g.sfc");
    try expectOk(&.{ "--overlay", "--help" }, .{ .command = .help });
    try expectOk(&.{ "--core", "c", "-V" }, .{ .command = .version });
}

test "usage documents the browser" {
    try expectUsageHas(&.{ "Usage: temui [--core <name|path>] [browser options]", "Browser (bare 'temui'", "last launched from, else roms.dir, else the working directory", "Press ? for its keys" });
}

fn expectNames(c: *const Core, want: []const []const u8) !void {
    try testing.expectEqual(want.len, c.name_count);
    var it = c.names();
    for (want) |w| try testing.expectEqualStrings(w, it.next().?);
    try testing.expectEqual(null, it.next());
}

test "core: subcommands and names" {
    const l = (try expectCommand(&.{ "core", "list" }, .core)).core;
    try testing.expectEqual(CoreSub.list, l.sub);
    try expectNames(&l, &.{});

    const i = (try expectCommand(&.{ "core", "install", "snes", "gambatte", "nes" }, .core)).core;
    try testing.expectEqual(CoreSub.install, i.sub);
    try testing.expect(!i.allow_unsigned);
    try expectNames(&i, &.{ "snes", "gambatte", "nes" });

    // Options anywhere, including between names; a separate --log-file
    // value isn't a name.
    const ins2 = (try expectCommand(&.{ "-v", "core", "install", "snes", "--allow-unsigned", "--log-file", "x.log", "gb", "--log-file=y.log" }, .core)).core;
    try testing.expect(ins2.allow_unsigned);
    try expectNames(&ins2, &.{ "snes", "gb" });

    const u = (try expectCommand(&.{ "core", "update" }, .core)).core;
    try testing.expectEqual(CoreSub.update, u.sub);
    try expectNames(&u, &.{});
    const upd2 = (try expectCommand(&.{ "--check", "core", "update", "snes", "--allow-downgrade", "--allow-unsigned" }, .core)).core;
    try testing.expect(upd2.check and upd2.allow_downgrade and upd2.allow_unsigned);
    try expectNames(&upd2, &.{"snes"});

    const rm = (try expectCommand(&.{ "core", "remove", "snes9x" }, .core)).core;
    try testing.expectEqual(CoreSub.remove, rm.sub);
    try expectNames(&rm, &.{"snes9x"});

    // No fixed cap on names.
    var many: [2 + 200][:0]const u8 = undefined;
    many[0] = "core";
    many[1] = "remove";
    for (many[2..]) |*a| a.* = "snes";
    try testing.expectEqual(200, ((try expectCommand(&many, .core)).core).name_count);

    try expectOk(&.{ "core", "install", "--help" }, .{ .command = .help });
    try expectOk(&.{ "core", "--version" }, .{ .command = .version });
}

test "core: usage errors" {
    try expectErr(&.{"core"}, .invalid_subcommand, "core");
    try expectErr(&.{ "core", "bogus" }, .invalid_subcommand, "core");
    try expectErr(&.{ "core", "list", "snes" }, .unexpected_argument, "snes");
    try expectErr(&.{ "core", "install" }, .missing_required, "<system|core>");
    try expectErr(&.{ "core", "remove", "--verbose" }, .missing_required, "<system|core>");
    // Flags valid only with their subcommands.
    try expectErr(&.{ "core", "list", "--allow-unsigned" }, .core_only, "--allow-unsigned");
    try expectErr(&.{ "core", "remove", "snes", "--allow-unsigned" }, .core_only, "--allow-unsigned");
    try expectErr(&.{ "core", "install", "snes", "--check" }, .core_only, "--check");
    try expectErr(&.{ "core", "install", "snes", "--allow-downgrade" }, .core_only, "--allow-downgrade");
    try expectErr(&.{ "core", "list", "--check" }, .core_only, "--check");
    // And never without `core`.
    try expectErr(&.{"--check"}, .core_only, "--check");
    try expectErr(&.{ "play", "g", "--core", "c", "--allow-unsigned" }, .core_only, "--allow-unsigned");
    // Other commands' options are refused with `core`.
    try expectErr(&.{ "core", "list", "--core", "c" }, .run_only, "--core");
    try expectErr(&.{ "core", "list", "--json" }, .detect_only, "--json");
    try expectErr(&.{ "core", "core" }, .invalid_subcommand, "core");
    try expectErr(&.{ "core", "play" }, .invalid_subcommand, "core");
    // After `play`, `core` is the ROM.
    try testing.expectEqualStrings("core", (try expectCommand(&.{ "play", "core" }, .play)).play.rom);
}

test "core: error messages" {
    const cases = [_]MessageCase{
        .{ .{ .kind = .invalid_subcommand, .arg = "core" }, "temui: core needs one of install, list, update or remove\n" },
        .{ .{ .kind = .invalid_subcommand, .arg = "core", .value = "x" }, "temui: unknown core command 'x'; expected install, list, update or remove\n" },
        .{ .{ .kind = .core_only, .arg = "--check" }, "temui: option '--check' is only valid with 'core update'\n" },
        .{ .{ .kind = .core_only, .arg = "--allow-unsigned" }, "temui: option '--allow-unsigned' is only valid with 'core install' or 'core update'\n" },
        .{ .{ .kind = .missing_required, .arg = "<system|core>", .value = "core install" }, "temui: core install requires '<system|core>'\n" },
    };
    try expectMessages(&cases);
}

test "usage documents core" {
    try expectUsageHas(&.{ "temui core install <system|core>...", "temui core list", "Core commands", "--allow-unsigned", "--allow-downgrade", "--check" });
}

test "dotted config flags: both value forms, in order" {
    const o = try expectCommand(&.{ "play", "g", "--emulation.speed", "2", "--audio.step=30", "--speed", "4", "--roms.open_last", "true", "--cores.buildbot_url=" }, .play);
    const s = o.sets();
    try testing.expectEqual(5, s.len);
    try testing.expectEqualStrings("--emulation.speed", s[0].flag);
    try testing.expectEqualStrings("2", s[0].text);
    try testing.expectEqualStrings("--audio.step", s[1].flag);
    try testing.expectEqualStrings("30", s[1].text);
    // Later wins when `main` applies them in order.
    try testing.expectEqualStrings("4", setText(&o, "emulation.speed").?);
    try testing.expectEqualStrings("true", setText(&o, "roms.open_last").?);
    // An empty value reaches the key's parser.
    try testing.expectEqualStrings("", setText(&o, "cores.buildbot_url").?);
    // Bare `temui` takes every key too.
    try testing.expectEqualStrings("ascii", setText(&try expectCommand(&.{ "--status_line.icons", "ascii" }, .browse), "status_line.icons").?);
}

test "dotted config flags: unknown, table-valued and missing values" {
    try expectErr(&.{ "--emulation.sped", "2" }, .unknown_key, "--emulation.sped");
    try testing.expectEqualStrings("emulation.speed", parse(&.{"--emulation.sped=2"}).err.value);
    try testing.expectEqualStrings("", parse(&.{ "--bogus.key", "1" }).err.value);
    try expectErr(&.{ "--status_line.game", "x" }, .table_key, "--status_line.game");
    try expectErr(&.{"--log.level"}, .missing_value, "--log.level");
    // A dotted name is never an unknown plain option.
    try expectErr(&.{"--no.such"}, .unknown_key, "--no.such");
}

test "dotted config flags: each command takes only the keys it uses" {
    const run_args = [_][:0]const u8{ "run", "--headless", "--rom", "g", "--frames", "1" };
    var a: [8][:0]const u8 = undefined;
    @memcpy(a[0..6], &run_args);
    a[6] = "--log.level";
    a[7] = "debug";
    try testing.expectEqualStrings("debug", setText(&(parse(&a).ok), "log.level").?);
    a[6] = "--cores.buildbot_url";
    a[7] = "https://m.example";
    try testing.expect(parse(&a) == .ok);
    // `run` takes `saves.dir` (for `--state`), `core` doesn't.
    a[6] = "--saves.dir";
    a[7] = "/s";
    try testing.expectEqualStrings("/s", setText(&(parse(&a).ok), "saves.dir").?);
    try expectErr(&.{ "core", "list", "--saves.dir=/s" }, .key_not_used, "--saves.dir");
    a[6] = "--saves.resume";
    a[7] = "false";
    try expectErr(&a, .key_not_used, "--saves.resume");
    a[6] = "--emulation.speed";
    a[7] = "2";
    try expectErr(&a, .key_not_used, "--emulation.speed");
    try testing.expectEqualStrings("run", parse(&a).err.value);
    try testing.expect(parse(&.{ "core", "list", "--log.level=warn" }) == .ok);
    try expectErr(&.{ "core", "list", "--input.leader=," }, .key_not_used, "--input.leader");
    try expectErr(&.{ "detect", "--log.level=warn" }, .key_not_used, "--log.level");
    try expectErr(&.{ "config", "check", "--log.level=warn" }, .key_not_used, "--log.level");
    // A dotted flag's separate value isn't a core name.
    try expectNames(&((try expectCommand(&.{ "core", "install", "--log.level", "debug", "snes" }, .core)).core), &.{"snes"});
    // -v stays global.
    try expectOk(&.{ "detect", "-v" }, .{ .command = .detect, .verbose = true });
}

test "dotted config flag messages" {
    const cases = [_]MessageCase{
        .{ .{ .kind = .unknown_key, .arg = "--emulation.sped", .value = "emulation.speed" }, "temui: unknown option '--emulation.sped' (did you mean --emulation.speed?)\n" },
        .{ .{ .kind = .unknown_key, .arg = "--x.y" }, "temui: unknown option '--x.y': no such config key\n" },
        .{ .{ .kind = .table_key, .arg = "--status_line.game" }, "temui: option '--status_line.game': its value is a table; set it in config.lua\n" },
        .{ .{ .kind = .key_not_used, .arg = "--emulation.speed", .value = "run" }, "temui: option '--emulation.speed' has no effect with 'run', which takes only --log.level, --cores.buildbot_url and --saves.dir\n" },
        .{ .{ .kind = .key_not_used, .arg = "--saves.dir", .value = "core" }, "temui: option '--saves.dir' has no effect with 'core', which takes only --log.level and --cores.buildbot_url\n" },
        .{ .{ .kind = .key_not_used, .arg = "--log.level", .value = "detect" }, "temui: option '--log.level' has no effect with 'detect'\n" },
        .{ .{ .kind = .config_only, .arg = "--no-config" }, "temui: option '--no-config' is only valid with 'play', 'run', 'core', 'saves' or bare 'temui'\n" },
        .{ .{ .kind = .invalid_subcommand, .arg = "config" }, "temui: config needs one of path, check or init\n" },
        .{ .{ .kind = .invalid_subcommand, .arg = "config", .value = "x" }, "temui: unknown config command 'x'; expected path, check or init\n" },
    };
    try expectMessages(&cases);
}

test "--config and --no-config" {
    const o = try expectCommand(&.{ "play", "g", "--config", "~/c.lua" }, .play);
    try testing.expectEqualStrings("~/c.lua", o.config_path.?);
    try testing.expect(!o.no_config);
    try testing.expect((try expectCommand(&.{"--no-config"}, .browse)).no_config);
    try testing.expectEqualStrings("x.lua", (try expectCommand(&.{"--config=x.lua"}, .browse)).config_path.?);
    try testing.expect(parse(&.{ "run", "--headless", "--rom", "g", "--frames", "1", "--no-config" }) == .ok);
    try testing.expect(parse(&.{ "core", "list", "--config", "c.lua" }) == .ok);
    try expectErr(&.{ "detect", "--config", "c.lua" }, .config_only, "--config");
    try expectErr(&.{ "detect", "--no-config" }, .config_only, "--no-config");
    try expectErr(&.{ "config", "path", "--no-config" }, .config_only, "--no-config");
    try expectErr(&.{"--config"}, .missing_value, "--config");
}

test "config: subcommands" {
    for ([_]struct { [:0]const u8, ConfigSub }{ .{ "path", .path }, .{ "check", .check }, .{ "init", .init } }) |c| {
        const r = parse(&.{ "config", c[0] });
        try testing.expectEqual(Command.config, r.ok.command);
        try testing.expectEqual(c[1], r.ok.config.sub);
        try testing.expectEqual(null, r.ok.config.file);
    }
    const ck = parse(&.{ "config", "check", "my.lua" }).ok;
    try testing.expectEqualStrings("my.lua", ck.config.file.?);
    const cp = parse(&.{ "--config", "c.lua", "config", "path" }).ok;
    try testing.expectEqualStrings("c.lua", cp.config_path.?);
    try expectErr(&.{"config"}, .invalid_subcommand, "config");
    try expectErr(&.{ "config", "edit" }, .invalid_subcommand, "config");
    try expectErr(&.{ "config", "check", "a", "b" }, .unexpected_argument, "b");
    try expectErr(&.{ "config", "init", "a" }, .unexpected_argument, "a");
    try expectErr(&.{ "config", "path", "--overlay" }, .play_only, "--overlay");
    try expectOk(&.{ "config", "init", "--help" }, .{ .command = .help });
    try testing.expect(!parse(&.{ "config", "init" }).ok.config.force);
    try testing.expect(parse(&.{ "config", "init", "--force" }).ok.config.force);
    try testing.expect(parse(&.{ "--force", "config", "init" }).ok.config.force);
    try expectErr(&.{ "config", "check", "--force" }, .config_only, "--force");
    try expectErr(&.{ "play", "g", "--force" }, .config_only, "--force");
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try (Error{ .kind = .config_only, .arg = "--force" }).write(&w);
    try testing.expect(std.mem.startsWith(u8, w.buffered(), "temui: option '--force' is only valid with 'config init' or 'saves import'\n"));
    // `config` is a ROM after `play`.
    try testing.expectEqualStrings("config", (try expectCommand(&.{ "play", "config" }, .play)).play.rom);
}

test "saves import: arguments, --force and the keys it takes" {
    const a = parse(&.{ "saves", "import", "/r/G.sfc" }).ok;
    try testing.expectEqual(Command.saves, a.command);
    try testing.expectEqual(SavesSub.import, a.saves.sub);
    try testing.expectEqualStrings("/r/G.sfc", a.saves.rom);
    try testing.expectEqual(null, a.saves.srm);
    try testing.expect(!a.saves.force);
    try testing.expect(a.readsConfig());
    const b = parse(&.{ "--force", "saves", "import", "G.sfc", "old/G.srm", "--saves.dir", "/s", "-v" }).ok;
    try testing.expectEqualStrings("old/G.srm", b.saves.srm.?);
    try testing.expect(b.saves.force);
    try testing.expect(!b.config.force);
    try testing.expectEqualStrings("/s", setText(&b, "saves.dir").?);
    try testing.expect(isVerbose(&b));
    try testing.expect(parse(&.{ "saves", "import", "G.sfc", "--no-config" }) == .ok);
    try testing.expect(parse(&.{ "saves", "import", "G.sfc", "--config", "c.lua" }) == .ok);
    try expectErr(&.{"saves"}, .invalid_subcommand, "saves");
    try expectErr(&.{ "saves", "export" }, .invalid_subcommand, "saves");
    try expectErr(&.{ "saves", "import" }, .missing_required, "<rom>");
    try expectErr(&.{ "saves", "import", "a", "b", "c" }, .unexpected_argument, "c");
    try expectErr(&.{ "saves", "import", "a", "--overlay" }, .play_only, "--overlay");
    try expectErr(&.{ "saves", "import", "a", "--state", "1" }, .run_only, "--state");
    try expectErr(&.{ "saves", "import", "a", "--emulation.speed", "2" }, .key_not_used, "--emulation.speed");
    try expectErr(&.{ "config", "path", "--force" }, .config_only, "--force");
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try (Error{ .kind = .invalid_subcommand, .arg = "saves", .value = "export" }).write(&w);
    try testing.expect(std.mem.startsWith(u8, w.buffered(), "temui: unknown saves command 'export'; expected import\n"));
    w = .fixed(&buf);
    try (Error{ .kind = .key_not_used, .arg = "--emulation.speed", .value = "saves" }).write(&w);
    try testing.expect(std.mem.find(u8, w.buffered(), "which takes only --log.level, --cores.buildbot_url and --saves.dir") != null);
    // `saves` is a ROM after `play`.
    try testing.expectEqualStrings("saves", (try expectCommand(&.{ "play", "saves" }, .play)).play.rom);
}

test "usage lists the config flags and commands" {
    try expectUsageHas(&.{ "temui config path | check [<file>] | init [--force]", "--force             init: replace", "--config <file>", "--no-config", "      --emulation.speed   Starting speed", "      --cores.buildbot_url Where cores", "'run' and\n'saves' take --log.level, --cores.buildbot_url and --saves.dir; 'core' takes --log.level and --cores.buildbot_url", "temui saves import <rom> [<srm>] [--force]", "  import <rom> [<srm>]    Copy an SRAM file", "      --saves.dir         Where saves", "      --input.quick_save  Writes the quick save state", "      --saves.autosave_interval Seconds" });
    // Table-valued keys aren't flags.
    var buf: [32768]u8 = undefined;
    try testing.expect(std.mem.find(u8, try usageText(&buf), "--status_line.game") == null);
}

test "ls and ctl" {
    try testing.expect(!(try expectCommand(&.{"ls"}, .ls)).json);
    try testing.expect((try expectCommand(&.{ "ls", "--json" }, .ls)).json);
    try testing.expect((try expectCommand(&.{ "ctl", "list", "--json" }, .ls)).json);
    try expectErr(&.{ "ls", "bot" }, .unexpected_argument, "bot");
    try expectErr(&.{ "ls", "--force" }, .config_only, "--force");

    const c = try expectCommand(&.{ "--log-file", "a", "ctl", "bot", "kill", "--force", "-v", "--log-file=b" }, .ctl);
    try testing.expectEqualStrings("bot", c.ctl.instance);
    try testing.expect(c.ctl.action.ask.kill.force);
    try testing.expect(isVerbose(&c));
    try testing.expectEqualStrings("b", c.log_file.?);
    try expectErr(&.{ "ctl", "bot", "step" }, .missing_required, "<n>");
    try expectErr(&.{"ctl"}, .missing_required, "<instance>");
    // Given before `ctl`, where only options of every command go.
    try expectErr(&.{ "--paused", "ctl", "bot", "info" }, .run_only, "--paused");
    try expectOk(&.{ "ctl", "bot", "--help" }, .{ .command = .help });
    try expectOk(&.{ "--version", "ctl", "bot", "info" }, .{ .command = .version });
}

test "ctl spawn is run --headless --detach" {
    const r = (try expectCommand(&.{ "ctl", "spawn", "--rom", "g.sfc", "--name", "bot" }, .run)).run;
    try testing.expect(r.detach and !r.detached_child);
    try testing.expectEqualStrings("bot", r.name.?);
    try expectErr(&.{ "ctl", "spawn" }, .missing_required, "--rom");
}

test "usage documents ls and ctl" {
    try expectUsageHas(&.{ "temui ls [--json]", "temui ctl <instance> <command>", "ctl spawn --rom" });
    // Every command.
    for (@typeInfo(ctl_cmd.Sub).@"enum".field_names) |name| try expectUsageHas(&.{name});
}
