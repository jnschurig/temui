//! The `temui` executable: parses the arguments, builds the config
//! (`config/startup.zig`), starts logging (to a file, D13) and dispatches
//! to the command: bare `temui` (the browser), `play`, `run`, `ls`, `ctl`,
//! `detect`, `core`, `config` or `saves`. Its exit status is the command's.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const cli = @import("cli.zig");
const dirs = @import("fs/dirs.zig");
const log = @import("log.zig");
const run = @import("run.zig");
const detach = @import("control/detach.zig");
const ctl = @import("control/ctl.zig");
const ls = @import("control/ls.zig");
const host = @import("libretro/host.zig");
const session = @import("term/session.zig");
const detect_cmd = @import("detect_cmd.zig");
const detect = @import("term/detect.zig");
const play = @import("play.zig");
const browse = @import("browse.zig");
const CoreContext = @import("cores/Context.zig");
const core_commands = @import("cores/commands.zig");
const core_resolve = @import("cores/resolve.zig");
const startup = @import("config/startup.zig");
const config_load = @import("config/load.zig");
const config_command = @import("config/command.zig");
const layout = @import("saves/layout.zig");
const States = @import("saves/States.zig");
const saves_import = @import("saves/import.zig");
const fs_path = @import("fs/path.zig");
const fs_reason = @import("fs/reason.zig");

pub const std_options: std.Options = .{
    // Compile debug logging in; `log` filters by level at runtime.
    .log_level = .debug,
    .logFn = log.logFn,
};

/// Restores the terminal (if a session is active) before the default panic
/// output, so the message lands on a usable screen.
pub const panic = std.debug.FullPanic(panicRestoring);

fn panicRestoring(msg: []const u8, first_trace_addr: ?usize) noreturn {
    session.restore();
    std.debug.defaultPanic(msg, first_trace_addr);
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buf: [4096]u8 = undefined;
    var stdout_fw: std.Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buf);
    const stdout = &stdout_fw.interface;
    var stderr_buf: [512]u8 = undefined;
    var stderr_fw: std.Io.File.Writer = .initStreaming(.stderr(), io, &stderr_buf);
    const stderr = &stderr_fw.interface;

    const env = dirs.envFromProcess(init.environ_map);
    const log_dir: ?[]const u8 = dirs.logDir(init.arena.allocator(), builtin.os.tag, env) catch |err| switch (err) {
        error.NoHomeDirectory => null,
        error.OutOfMemory => return err,
    };
    const cores_dir: ?[]const u8 = dirs.coresDir(init.arena.allocator(), builtin.os.tag, env) catch |err| switch (err) {
        error.NoHomeDirectory => null,
        error.OutOfMemory => return err,
    };

    var opts = switch (cli.parse(args[1..])) {
        .ok => |o| o,
        .err => |e| {
            try e.write(stderr);
            try stderr.flush();
            return 2;
        },
    };

    // The run that this starts reads the config and keeps the log.
    if (opts.command == .run and opts.run.detach and !opts.run.detached_child)
        return detach.launch(init.gpa, io, args[1..], stdout, stderr);

    // Before logging and the terminal: a config error lands on a normal
    // screen and stops the run.
    var started = switch (try startup.resolve(io, init.gpa, init.arena.allocator(), &opts, .{ .env = env })) {
        .ok => |s| s,
        .err => |f| {
            try f.write(stderr);
            try stderr.flush();
            return 2;
        },
    };
    defer started.deinit();
    const cfg = &started.cfg;

    // After a graceful termination (`play` and the browser), the last thing
    // done, after the summary and with the log closed (deferred below, so
    // run before this): the signal is raised again, so the exit status still
    // names it. On every return path, errors included: after SIGHUP the
    // summary's write to the gone terminal fails.
    defer session.reraiseTermination();

    // Scripts call these by the thousand: a log file each would push the logs
    // of games out of the directory, so they keep one only when asked.
    const logs = switch (opts.command) {
        .ls, .ctl => opts.log_file != null or opts.set_len > 0,
        else => true,
    };
    if (logs) log.init(init.gpa, io, .{
        .level = cfg.log.level,
        .log_file = opts.log_file,
        .log_dir = log_dir,
    }) catch |err| {
        const target = opts.log_file orelse log_dir orelse "(no log directory: home directory not set)";
        try stderr.print("temui: warning: logging disabled: {t}: {s}\n", .{ err, target });
        try stderr.flush();
    };
    defer log.deinit();

    std.log.debug("temui {s} ({t}-{t}-{t}) miniaudio {s} {s} args: {f}", .{
        build_options.version,
        builtin.cpu.arch,
        builtin.os.tag,
        builtin.abi,
        @import("audio/ma.zig").version(),
        @import("config/lua.zig").version(),
        std.json.fmt(args[1..], .{}),
    });
    startup.logStartup(&started);

    startup.applyTo(&started, &opts);
    if (opts.command == .play or opts.command == .browse)
        opts.startup_notice = try startup.startupNotice(init.arena.allocator(), &started);

    const config_path = try config_load.resolvePath(init.arena.allocator(), .{ .explicit = opts.config_path, .env = env });
    const code: u8 = switch (opts.command) {
        // `parse` never returns `.none`.
        .none, .help => blk: {
            try printUsage(stdout, log_dir, cores_dir, config_path);
            break :blk 0;
        },
        .browse => blk: {
            // Not in a terminal (a pipe, a script): show usage instead.
            if (!(try std.Io.File.stdin().isTty(io) and try std.Io.File.stdout().isTty(io))) {
                try printUsage(stdout, log_dir, cores_dir, config_path);
                break :blk 0;
            }
            var diag: host.Diagnostic = .{};
            // Returns with the terminal restored, on success and on error.
            browse.run(init.gpa, io, init.environ_map, &opts, cores_dir, &diag) catch |err| {
                if (err == error.Interrupted) return 130;
                return commandFailed(stderr, "browser", &diag, err);
            };
            break :blk 0;
        },
        .version => blk: {
            try stdout.print("temui {s}\n", .{build_options.version});
            break :blk 0;
        },
        .detect => blk: {
            const arena = init.arena.allocator();
            // Windows sends no queries, so it never polls stdin.
            const code = if (comptime builtin.os.tag == .windows)
                try detect_cmd.run(arena, io, init.environ_map, opts.renderer, opts.json, stdout)
            else
                detect_cmd.run(arena, io, init.environ_map, opts.renderer, opts.json, stdout) catch |err| switch (err) {
                    error.InputNotPollable => {
                        try stderr.print("temui: {s}\n", .{detect.input_not_pollable_msg});
                        try stderr.flush();
                        return 1;
                    },
                    else => return err,
                };
            break :blk code;
        },
        .play => blk: {
            opts.play.system = .forRom(opts.play.rom, opts.play.core);
            opts.play.save_system = .forRom(opts.play.rom, opts.play.core);
            if (opts.play.state) |st| switch (try resolveState(init, env, st, opts.play.rom, opts.play.core, opts.play.tuning.saves.dir, stderr)) {
                .file => |f| opts.play.state_file = f,
                .exit => |code| return code,
            };
            opts.play.core = try resolveCore(init, cores_dir, opts.play.core, opts.play.rom, stderr) orelse return 1;
            var diag: host.Diagnostic = .{};
            var summary_buf: [256]u8 = undefined;
            var summary: std.Io.Writer = .fixed(&summary_buf);
            // Returns with the terminal restored, on success and on error.
            play.run(init.gpa, io, init.environ_map, &opts, &summary, &diag) catch |err| {
                if (err == error.Interrupted) return 130;
                return commandFailed(stderr, "play", &diag, err);
            };
            try stdout.writeAll(summary.buffered());
            break :blk 0;
        },
        .config => try config_command.run(io, init.gpa, init.arena.allocator(), &opts, .{
            .env = env,
            .confirm = try confirmer(io),
        }, stdout, stderr),
        .saves => blk: {
            const arena = init.arena.allocator();
            const dir = try layout.saveDir(arena, opts.saves.dir, init.environ_map);
            break :blk try saves_import.run(io, arena, &opts.saves, dir, try confirmer(io), stdout, stderr);
        },
        .ls => try ls.run(init.gpa, io, env, opts.json, stdout, stderr),
        .ctl => try ctl.run(init.arena.allocator(), io, env, &opts.ctl, stdout, stderr),
        .core => try coreCommand(init, &opts.core, cores_dir, cfg.cores.buildbot_url, stdout, stderr),
        .run => blk: {
            const arena = init.arena.allocator();
            const r = &opts.run;
            r.save_system = .forRom(r.rom, r.core);
            r.saves_dir = try layout.saveDir(arena, r.saves_dir, init.environ_map);
            r.persist_dir = layout.persistDir(arena, r.persist, init.environ_map.get(layout.persist_env), r.saves_dir, dirs.homeDir(builtin.os.tag, env), builtin.os.tag) catch |err| {
                const why = layout.persistFailedText(err) orelse return err;
                try stderr.print("temui: {s}: {s}\n", .{ if (r.persist != null) "option '--persist'" else layout.persist_env, why });
                try stderr.flush();
                return 2;
            };
            if (r.state) |st| switch (try resolveState(init, env, st, r.rom, r.core, r.persist_dir orelse r.saves_dir, stderr)) {
                .file => |f| r.state_file = f,
                .exit => |code| return code,
            };
            opts.run.core = try resolveCore(init, cores_dir, opts.run.core, opts.run.rom, stderr) orelse return 1;
            var diag: host.Diagnostic = .{};
            var child: detach.Child = .{ .stdout = &stdout_fw, .stderr = &stderr_fw };
            run.run(init.gpa, io, &opts.run, env, if (opts.run.detached_child) &child else null, stdout, stderr, &diag) catch |err| {
                // What the run printed first, then why it stopped.
                try stdout.flush();
                return commandFailed(stderr, "run", &diag, err);
            };
            break :blk 0;
        },
    };
    try stdout.flush();
    try stderr.flush();
    return code;
}

/// A command that failed: logs "<what> failed: <why>", prints `temui: <why>`
/// and returns the exit status. The reason is `diag`'s, else the error's name.
fn commandFailed(stderr: *std.Io.Writer, what: []const u8, diag: *const host.Diagnostic, err: anyerror) std.Io.Writer.Error!u8 {
    const msg = if (diag.len > 0) diag.message() else @errorName(err);
    std.log.err("{s} failed: {s}", .{ what, msg });
    try stderr.print("temui: {s}\n", .{msg});
    try stderr.flush();
    return 1;
}

/// `askOnTerminal` when someone can answer it (stdin and stderr are
/// terminals), else null: `config init` and `saves import` then don't ask
/// before replacing a file.
fn confirmer(io: std.Io) !?*const fn (std.Io, []const u8) bool {
    const tty = try std.Io.File.stdin().isTty(io) and try std.Io.File.stderr().isTty(io);
    return if (tty) askOnTerminal else null;
}

fn printUsage(stdout: *std.Io.Writer, log_dir: ?[]const u8, cores_dir: ?[]const u8, config_path: ?[]const u8) !void {
    try cli.usage(
        stdout,
        log_dir orelse "(unavailable: home directory not set)",
        cores_dir orelse "(unavailable: home directory not set)",
        config_path orelse "(unavailable: home directory not set)",
    );
}

/// `config init`'s and `saves import`'s question: written to stderr, answered on stdin; `y`
/// (or `yes`, any case) is yes, anything else (EOF too) no.
fn askOnTerminal(io: std.Io, question: []const u8) bool {
    var ew: std.Io.File.Writer = .initStreaming(.stderr(), io, &.{});
    ew.interface.writeAll(question) catch return false;
    var buf: [256]u8 = undefined;
    var r: std.Io.File.Reader = .initStreaming(.stdin(), io, &buf);
    const line = (r.interface.takeDelimiter('\n') catch return false) orelse return false;
    const answer = std.mem.trim(u8, line, " \t\r");
    return std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes");
}

/// `--core` (or the ROM's extension) as a library path, or null after
/// printing why not. Runs before the terminal session starts, so the
/// message lands on a normal screen.
fn resolveCore(init: std.process.Init, cores_dir: ?[]const u8, core_arg: []const u8, rom: []const u8, stderr: *std.Io.Writer) !?[]const u8 {
    var why: core_resolve.Reason = .{};
    const cores = core_resolve.openCoresFor(init.io, cores_dir, core_arg, &why) catch |err| switch (err) {
        error.Reported => return noCore(stderr, &why),
        else => return err,
    };
    defer core_resolve.closeCores(cores);
    return core_resolve.resolve(init.arena.allocator(), cores, core_arg, rom, &why) catch |err| switch (err) {
        error.Reported => return noCore(stderr, &why),
        else => return err,
    };
}

/// No core: prints why.
fn noCore(stderr: *std.Io.Writer, why: *const core_resolve.Reason) std.Io.Writer.Error!?[]const u8 {
    try stderr.print("temui: {s}\n", .{why.message()});
    try stderr.flush();
    return null;
}

const StateFile = union(enum) {
    /// Absolute, and it exists.
    file: []const u8,
    /// Why not was printed: exit with this.
    exit: u8,
};

/// `--state`'s file for `rom`, or the exit status after printing why there
/// is none: 2 for a path that is still relative once `~` expands, 1 for a
/// missing file. Runs before the terminal and the core: a failed check
/// needs the core, so `play` and `run` report that themselves.
/// `core_arg` is `--core` as given, which places the ROM's system as
/// for its saves.
fn resolveState(init: std.process.Init, env: dirs.Env, arg: layout.StateArg, rom: []const u8, core_arg: []const u8, saves_dir: ?[]const u8, stderr: *std.Io.Writer) !StateFile {
    const arena = init.arena.allocator();
    const os = builtin.os.tag;
    const file = switch (arg) {
        .path => |p| blk: {
            const x = try fs_path.expandHome(arena, p, dirs.homeDir(os, env), os);
            if (!std.Io.Dir.path.isAbsolute(x)) {
                try stderr.print("temui: option '--state': '{s}' is a relative path (no home directory for ~); use an absolute path or a state name\n", .{p});
                try stderr.flush();
                return .{ .exit = 2 };
            }
            break :blk x;
        },
        .which => |w| blk: {
            const dir = try layout.saveDir(arena, saves_dir, init.environ_map) orelse {
                try stderr.print("temui: --state {f}: no save directory: saves.dir isn't set and there is no home directory\n", .{w});
                try stderr.flush();
                return .{ .exit = 1 };
            };
            const r = layout.Rom.init(rom, .forRom(rom, core_arg)) catch |err| {
                try stderr.print("temui: --state {f}: the ROM's file name can't be used for saves ({t})\n", .{ w, err });
                try stderr.flush();
                return .{ .exit = 1 };
            };
            break :blk try layout.statePath(arena, dir, &r, w);
        },
    };
    _ = std.Io.Dir.cwd().statFile(init.io, file, .{}) catch |err| {
        switch (err) {
            error.FileNotFound => switch (arg) {
                .which => |w| {
                    var nb: States.Notice = undefined;
                    try stderr.print("temui: {s} (no {s})\n", .{ States.loadFailedText(&nb, .{ .which = w }, error.Empty), file });
                },
                .path => try stderr.print("temui: cannot load the state {s}: there is no such file\n", .{file}),
            },
            else => try stderr.print("temui: cannot load the state {s}: {s}\n", .{ file, fs_reason.of(err) }),
        }
        std.log.err("--state: {s}: {t}", .{ file, err });
        try stderr.flush();
        return .{ .exit = 1 };
    };
    std.log.info("--state: {s}", .{file});
    return .{ .file = file };
}

/// `temui core ...`: the exit status.
fn coreCommand(init: std.process.Init, c: *const cli.Core, cores_dir: ?[]const u8, buildbot_url: ?[]const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !u8 {
    const arena = init.arena.allocator();
    const path = cores_dir orelse {
        try stderr.writeAll("temui: no cores directory: home directory not set\n");
        return 1;
    };
    var names: std.ArrayList([]const u8) = .empty;
    var it = c.names();
    while (it.next()) |n| try names.append(arena, n);

    // Install and update create the cores dir; list and remove treat a
    // missing one as nothing installed.
    const create = c.sub == .install or c.sub == .update;
    var ctx = CoreContext.fromProcess(init.gpa, init.io, init.environ_map, path, buildbot_url, create, stdout, stderr) catch |err| switch (err) {
        error.InvalidBaseUrl => {
            try stderr.print("temui: {f}\n", .{CoreContext.badBaseUrl(init.environ_map.get(CoreContext.base_url_env).?)});
            return 1;
        },
        error.Canceled => return err,
        else => {
            var why: core_resolve.Reason = .{};
            core_resolve.cannotOpenCores(&why, path, err);
            try stderr.print("temui: {s}\n", .{why.message()});
            return 1;
        },
    };
    defer ctx.deinit();

    const flags: core_commands.Flags = .{ .allow_unsigned = c.allow_unsigned, .allow_downgrade = c.allow_downgrade, .check = c.check };
    return switch (c.sub) {
        .list => core_commands.list(&ctx),
        .remove => core_commands.remove(&ctx, names.items),
        .install => core_commands.install(&ctx, names.items, flags),
        .update => core_commands.update(&ctx, names.items, flags),
    };
}

test {
    std.testing.refAllDecls(@This());
    _ = cli;
    _ = dirs;
    _ = log;
    _ = @import("Pinned.zig");
    _ = @import("log_files.zig");
    _ = @import("testing/wait.zig");
    _ = @import("testing/tmp.zig");
    _ = @import("testing/strings.zig");
    _ = @import("testing/Instances.zig");
    _ = @import("testing/logs.zig");
    _ = @import("libretro/core_log.zig");
    _ = @import("audio/ma.zig");
    _ = @import("config/lua.zig");
    _ = @import("config/load.zig");
    _ = @import("config/keyname.zig");
    _ = @import("config/Config.zig");
    _ = @import("config/schema.zig");
    _ = @import("config/suggest.zig");
    _ = startup;
    _ = config_command;
    _ = @import("audio/Ring.zig");
    _ = @import("audio/Gain.zig");
    _ = @import("audio/Output.zig");
    _ = @import("audio/pace.zig");
    _ = @import("audio/test_tone.zig");
    _ = @import("libretro/pixels.zig");
    _ = @import("libretro/env.zig");
    _ = @import("libretro/host.zig");
    _ = @import("libretro/symbols.zig");
    _ = @import("libretro/DynLib.zig");
    _ = @import("ppm.zig");
    _ = @import("cores/catalog.zig");
    _ = @import("cores/text.zig");
    _ = @import("cores/sig.zig");
    _ = @import("cores/pin.zig");
    _ = @import("fs/atomic.zig");
    _ = @import("saves/layout.zig");
    _ = @import("saves/state_file.zig");
    _ = @import("saves/names.zig");
    _ = @import("saves/localtime.zig");
    _ = @import("saves/rom_hash.zig");
    _ = @import("saves/Writer.zig");
    _ = @import("saves/Sram.zig");
    _ = @import("saves/States.zig");
    _ = @import("saves/Explorer.zig");
    _ = @import("saves/ExplorerView.zig");
    _ = saves_import;
    _ = @import("cores/store.zig");
    _ = @import("state.zig");
    _ = @import("fs/cwd.zig");
    _ = @import("fs/path.zig");
    _ = fs_reason;
    _ = @import("browse/Listing.zig");
    _ = @import("browse/Reader.zig");
    _ = @import("browse/pathinput.zig");
    _ = @import("browse/Browser.zig");
    _ = @import("browse/View.zig");
    _ = @import("browse/Installer.zig");
    _ = @import("cores/Capped.zig");
    _ = @import("cores/extract.zig");
    _ = @import("cores/Fetcher.zig");
    _ = @import("cores/Context.zig");
    _ = @import("cores/commands.zig");
    _ = @import("cores/commands_test.zig");
    _ = core_resolve;
    _ = run;
    _ = @import("term/replies.zig");
    _ = @import("term/keys.zig");
    _ = @import("term/kitty_objects.zig");
    _ = @import("term/key_decoder.zig");
    _ = @import("term/console_keys.zig");
    _ = @import("term/caps.zig");
    _ = session;
    _ = @import("term/detect.zig");
    _ = detect_cmd;
    _ = @import("render/layout.zig");
    _ = @import("render/sgr.zig");
    _ = @import("render/halfblock.zig");
    _ = @import("render/ascii.zig");
    _ = @import("render/kitty.zig");
    _ = @import("render/Renderer.zig");
    _ = @import("lib.zig");
    _ = @import("play/Pacer.zig");
    _ = @import("play/Stats.zig");
    _ = @import("play/stats_line.zig");
    _ = @import("ui/leader.zig");
    _ = @import("config/conflicts.zig");
    _ = @import("term/text.zig");
    _ = @import("term/table.zig");
    _ = @import("ui/statusline.zig");
    _ = @import("ui/boxes.zig");
    _ = @import("ui/panel.zig");
    _ = @import("ui/effects.zig");
    _ = @import("time.zig");
    _ = @import("ui/ListCursor.zig");
    _ = @import("testing/TestScreen.zig");
    _ = @import("controls/map.zig");
    _ = @import("controls/file.zig");
    _ = @import("controls/Store.zig");
    _ = @import("controls/Screen.zig");
    _ = @import("controls/View.zig");
    _ = @import("controls/Host.zig");
    _ = @import("play/FixedHold.zig");
    _ = @import("play/Modes.zig");
    _ = @import("play/stdio.zig");
    _ = @import("play/Events.zig");
    _ = @import("control/sock.zig");
    _ = @import("control/rundir.zig");
    _ = @import("control/registry.zig");
    _ = @import("control/LineBuf.zig");
    _ = @import("control/proto.zig");
    _ = @import("control/InputQueue.zig");
    _ = @import("control/frame_shm.zig");
    _ = @import("control/Server.zig");
    _ = @import("control/Instance.zig");
    _ = @import("control/client.zig");
    _ = @import("control/Sync.zig");
    _ = @import("control/e2e_test.zig");
    _ = ls;
    _ = ctl;
    _ = detach;
    _ = @import("play/Watchdog.zig");
    _ = @import("play/input_test.zig");
    _ = @import("play/Engine.zig");
    _ = @import("play/GameSaves.zig");
    _ = @import("play/Viewer.zig");
    _ = @import("play/Game.zig");
    _ = @import("play/Terminal.zig");
    _ = @import("play/smoke_test.zig");
    _ = @import("browse/smoke_test.zig");
    _ = play;
    _ = browse;
}

test "vendored libretro.h translates" {
    try std.testing.expectEqual(1, @import("libretro").RETRO_API_VERSION);
}
