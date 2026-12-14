//! End-to-end smoke tests for bare `temui`, the ROM browser (POSIX), on a
//! pseudo-terminal as `play`'s are (`play/smoke_test.zig`). Each runs in a
//! seeded tmp tree with its own state directory. Nothing answers detection,
//! so game input is disabled and keys arrive in legacy form.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const paths = @import("../paths.zig");
const state = @import("../state.zig");
const smoke = @import("../play/smoke_test.zig");

const Step = smoke.Step;
/// Logged when a directory read ends.
const read_done = "info(app): read ";
const expectContains = smoke.expectContains;

/// A tmp tree:
///   roms/alpha/        roms/beta/inner.sfc
///   roms/mario.nes     roms/zelda.sfc     roms/readme.txt
/// plus `home/`, `state/` and `config/` for the child's `HOME`,
/// `XDG_STATE_HOME` and `XDG_CONFIG_HOME` (unused: runs pass `--no-config`).
const Tree = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    roms: [:0]u8,
    log_path: [:0]u8,
    env: [4][:0]u8,

    fn init(gpa: std.mem.Allocator) !Tree {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const io = testing.io;
        try tmp.dir.createDirPath(io, "roms/alpha");
        try tmp.dir.createDirPath(io, "roms/beta");
        try tmp.dir.createDirPath(io, "home");
        try tmp.dir.createDirPath(io, "state");
        // Any bytes load in the test core, but not none.
        for ([_][]const u8{ "roms/beta/inner.sfc", "roms/mario.nes", "roms/zelda.sfc", "roms/readme.txt" }) |f|
            try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "temui smoke test rom\n" });
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(root);
        return .{
            .tmp = tmp,
            .root = root,
            .roms = try std.fs.path.joinZ(gpa, &.{ root, "roms" }),
            .log_path = try std.fs.path.joinZ(gpa, &.{ root, "temui.log" }),
            .env = .{
                try std.fmt.allocPrintSentinel(gpa, "HOME={s}/home", .{root}, 0),
                try std.fmt.allocPrintSentinel(gpa, "XDG_STATE_HOME={s}/state", .{root}, 0),
                try std.fmt.allocPrintSentinel(gpa, "PWD={s}/roms", .{root}, 0),
                try std.fmt.allocPrintSentinel(gpa, "XDG_CONFIG_HOME={s}/config", .{root}, 0),
            },
        };
    }

    fn deinit(t: *Tree, gpa: std.mem.Allocator) void {
        for (t.env) |e| gpa.free(e);
        gpa.free(t.log_path);
        gpa.free(t.roms);
        gpa.free(t.root);
        t.tmp.cleanup();
    }

    /// The child's state directory, created. Close it.
    fn stateDir(t: *Tree, gpa: std.mem.Allocator) !std.Io.Dir {
        const home = try std.fmt.allocPrint(gpa, "{s}/home", .{t.root});
        defer gpa.free(home);
        const xdg = try std.fmt.allocPrint(gpa, "{s}/state", .{t.root});
        defer gpa.free(xdg);
        const sd = try paths.stateDir(gpa, builtin.os.tag, .{ .home = home, .xdg_state_home = xdg });
        defer gpa.free(sd);
        try std.Io.Dir.cwd().createDirPath(testing.io, sd);
        return std.Io.Dir.cwd().openDir(testing.io, sd, .{});
    }

    /// Whether `sub` exists under the child's data directory (its saves).
    fn savesHas(t: *Tree, gpa: std.mem.Allocator, sub: []const u8) !bool {
        const home = try std.fmt.allocPrint(gpa, "{s}/home", .{t.root});
        defer gpa.free(home);
        const dd = try paths.dataDir(gpa, builtin.os.tag, .{ .home = home });
        defer gpa.free(dd);
        const p = try std.fs.path.join(gpa, &.{ dd, sub });
        defer gpa.free(p);
        _ = std.Io.Dir.cwd().statFile(testing.io, p, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    /// Writes a state file, where the child will look for it.
    fn saveState(t: *Tree, gpa: std.mem.Allocator, st: state.State) !void {
        var d = try t.stateDir(gpa);
        defer d.close(testing.io);
        try state.write(testing.io, gpa, d, st);
    }

    /// The child's state (free with `state.freeState`).
    fn loadState(t: *Tree, gpa: std.mem.Allocator) !state.State {
        var d = try t.stateDir(gpa);
        defer d.close(testing.io);
        return state.load(testing.io, gpa, d);
    }

    /// Runs bare `temui` in `roms/`.
    fn run(t: *Tree, gpa: std.mem.Allocator, script: []const Step) !smoke.Run {
        return t.runWith(gpa, &.{}, script);
    }

    /// As `run`, with `extra` arguments (two at most) first.
    fn runWith(t: *Tree, gpa: std.mem.Allocator, extra: []const [:0]const u8, script: []const Step) !smoke.Run {
        // `--no-audio`: deterministic pacing, and silent test runs.
        const base = [_][:0]const u8{ "--renderer", "ascii", "--no-audio", "--no-config", "--verbose", "--log-file", t.log_path };
        var args: [base.len + 2][:0]const u8 = undefined;
        @memcpy(args[0..extra.len], extra);
        @memcpy(args[extra.len..][0..base.len], &base);
        const env = [_][:0]const u8{ t.env[0], t.env[1], t.env[2], t.env[3] };
        return smoke.runTemui(gpa, .{ .args = args[0 .. extra.len + base.len], .log_path = t.log_path, .env = &env, .cwd = t.roms }, script);
    }

    /// As `run`, launching every ROM with the test core (`--core <path>`).
    fn runWithCore(t: *Tree, gpa: std.mem.Allocator, script: []const Step) !smoke.Run {
        // Absolute: the child runs in `roms/`.
        const rel = @import("test_options").test_core_path;
        const real = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, rel, gpa);
        defer gpa.free(real);
        const core = try gpa.dupeSentinel(u8, real, 0);
        defer gpa.free(core);
        const args = [_][:0]const u8{ "--core", core, "--renderer", "ascii", "--no-audio", "--no-config", "--verbose", "--log-file", t.log_path };
        const env = [_][:0]const u8{ t.env[0], t.env[1], t.env[2], t.env[3] };
        return smoke.runTemui(gpa, .{ .args = &args, .log_path = t.log_path, .env = &env, .cwd = t.roms }, script);
    }
};

fn expectExit0(r: *const smoke.Run) !void {
    if (r.exitCode() == 0) return;
    r.dump();
    return error.TestUnexpectedResult;
}

fn countOf(haystack: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, haystack, needle);
}

test "browser: lists dirs first, enters and leaves, filters, completes a path, quits" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);

    // Entries: alpha/ beta/ mario zelda. `j` selects beta; `l` enters it;
    // `h` returns with beta selected, so `l` enters beta again.
    var r = try t.run(gpa, &.{
        .{ .bytes = "j", .log = read_done },
        .{ .bytes = "l", .log = "debug(app): input: \"j\"" },
        .{ .bytes = "h", .log = read_done },
        .{ .bytes = "l", .log = read_done },
        .{ .bytes = "h", .log = read_done },
        // Search: a kept filter, then Esc clears it.
        .{ .bytes = "/zel", .log = read_done },
        .{ .bytes = "\r", .log = "debug(browse): search opened" },
        .{ .bytes = "\x1b", .log = "debug(browse): search kept" },
        // The path prompt: `al` Tab completes to `alpha/`, Enter goes there.
        .{ .bytes = ":al", .log = "debug(browse): filter cleared" },
        .{ .bytes = "\t", .log = "debug(browse): path prompt opened" },
        .{ .bytes = "\r", .log = read_done },
        // Space q Enter.
        .{ .bytes = " ", .log = "info(browse): path prompt: directory " },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer r.deinit(gpa);
    try expectExit0(&r);

    const out = r.out.items;
    const alpha = std.mem.indexOf(u8, out, "alpha/") orelse return error.NoAlpha;
    const mario = std.mem.indexOf(u8, out, "mario") orelse return error.NoMario;
    try testing.expect(alpha < mario);
    try testing.expect(std.mem.indexOf(u8, out, "readme") == null);

    const log_text = r.log_text;
    var buf: [1024]u8 = undefined;
    try expectContains(log_text, try std.fmt.bufPrint(&buf, "info(app): no saved directory or roms.dir: starting in the working directory {s}\n", .{t.roms}));
    try expectContains(log_text, try std.fmt.bufPrint(&buf, "info(app): read {s}: 4 entries", .{t.roms}));
    const beta = try std.fmt.bufPrint(&buf, "info(app): read {s}/beta: 1 entries", .{t.roms});
    if (countOf(log_text, beta) != 2) {
        std.debug.print("expected two reads of beta:\n{s}\n", .{log_text});
        return error.TestUnexpectedResult;
    }
    try expectContains(log_text, "debug(browse): search kept: 1 of 4 shown");
    try expectContains(log_text, "debug(browse): filter cleared");
    try expectContains(log_text, try std.fmt.bufPrint(&buf, "info(browse): path prompt: directory {s}/alpha", .{t.roms}));
    try expectContains(log_text, try std.fmt.bufPrint(&buf, "info(app): read {s}/alpha: 0 entries", .{t.roms}));
    try expectContains(log_text, "info(browse): quit confirmed");
}

test "browser: a saved directory that is gone opens the working directory with a notice" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    const gone = try std.fmt.allocPrint(gpa, "{s}/gone", .{t.root});
    defer gpa.free(gone);
    try t.saveState(gpa, .{ .dir = gone });

    var r = try t.run(gpa, &.{
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer r.deinit(gpa);
    try expectExit0(&r);

    var buf: [1024]u8 = undefined;
    try expectContains(r.log_text, try std.fmt.bufPrint(&buf, "info(app): starting in the saved directory {s}\n", .{gone}));
    try expectContains(r.log_text, try std.fmt.bufPrint(&buf, "warning(app): cannot read the saved directory {s}: no such directory; opening the working directory", .{gone}));
    try expectContains(r.log_text, try std.fmt.bufPrint(&buf, "info(app): read {s}: 4 entries", .{t.roms}));
    // The notice, on the status line.
    try smoke.expectBetween(r.out.items, 0, r.out.items.len, "Cannot read ");
}

test "browser: roms.dir is the start directory without a saved one, and ~ goes back to it; a missing one falls back with a notice" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    const beta = try std.fmt.allocPrintSentinel(gpa, "{s}/beta", .{t.roms}, 0);
    defer gpa.free(beta);

    // Starts in beta; `h` goes up to roms, `~` back to beta.
    var r = try t.runWith(gpa, &.{ "--roms.dir", beta }, &.{
        .{ .bytes = "h", .log = read_done },
        .{ .bytes = "~", .log = read_done },
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer r.deinit(gpa);
    try expectExit0(&r);
    var buf: [1024]u8 = undefined;
    try expectContains(r.log_text, try std.fmt.bufPrint(&buf, "info(app): starting in roms.dir {s}\n", .{beta}));
    if (countOf(r.log_text, try std.fmt.bufPrint(&buf, "info(app): read {s}: 1 entries", .{beta})) != 2) {
        std.debug.print("expected two reads of beta:\n{s}\n", .{r.log_text});
        return error.TestUnexpectedResult;
    }
    try expectContains(r.log_text, try std.fmt.bufPrint(&buf, "info(app): read {s}: 4 entries", .{t.roms}));

    // Missing: the working directory, with a notice naming roms.dir.
    const gone = try std.fmt.allocPrintSentinel(gpa, "{s}/gone", .{t.root}, 0);
    defer gpa.free(gone);
    var m = try t.runWith(gpa, &.{ "--roms.dir", gone }, &.{
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer m.deinit(gpa);
    try expectExit0(&m);
    try expectContains(m.log_text, try std.fmt.bufPrint(&buf, "warning(app): cannot read roms.dir {s}: no such directory; opening the working directory", .{gone}));
    try expectContains(m.log_text, try std.fmt.bufPrint(&buf, "info(app): read {s}: 4 entries", .{t.roms}));
    try smoke.expectBetween(m.out.items, 0, m.out.items.len, "Cannot read roms.dir ");
}

test "browser: launches, returns with e, resumes with i, switches games, resets; the next run starts where it launched" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);

    // Entries: alpha/ beta/ mario zelda. Nothing answers detection, so game
    // input is disabled: the game starts in TUI mode, where `e` and `i`
    // are direct keys.
    var r = try t.runWithCore(gpa, &.{
        // Launch mario.
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
        // Back to the browser, then the game again.
        .{ .bytes = "e", .log = "info(input): new game: tui mode" },
        .{ .bytes = "i", .log = read_done },
        .{ .bytes = "e", .log = "info(app): back to the game, running" },
        // mario is selected again: `k` to beta, `l` into it, Enter on
        // inner.sfc asks to switch, Enter confirms.
        .{ .bytes = "k", .log = read_done },
        .{ .bytes = "l", .log = "debug(app): input: \"k\"" },
        .{ .bytes = "\r", .log = read_done },
        .{ .bytes = "\r", .log = "info(browse): box: switch_game" },
        // Space r Enter resets; Space q q quits (the game resumes next
        // time).
        .{ .bytes = " ", .log = "info(input): new game: tui mode" },
        .{ .bytes = "r", .log = "info(input): menu opened" },
        .{ .bytes = "\r", .log = "info(input): box: reset_prompt" },
        .{ .bytes = " ", .log = "info(play): reset" },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer r.deinit(gpa);
    try expectExit0(&r);

    const log_text = r.log_text;
    var buf: [1024]u8 = undefined;
    const mario = try std.fmt.allocPrint(gpa, "{s}/mario.nes", .{t.roms});
    defer gpa.free(mario);
    const inner = try std.fmt.allocPrint(gpa, "{s}/beta/inner.sfc", .{t.roms});
    defer gpa.free(inner);

    try expectContains(log_text, try std.fmt.bufPrint(&buf, "info(app): launched {s} with ", .{mario}));
    try expectContains(log_text, "info(app): to the browser: game paused\n");
    // The return re-reads the ROM's directory.
    if (countOf(log_text, try std.fmt.bufPrint(&buf, "info(app): read {s}: 4 entries", .{t.roms})) < 3) {
        std.debug.print("expected the start and two returns to read roms:\n{s}\n", .{log_text});
        return error.TestUnexpectedResult;
    }
    try expectContains(log_text, "info(app): back to the game, running");
    try expectContains(log_text, "info(browse): switch confirmed");
    try expectContains(log_text, try std.fmt.bufPrint(&buf, "info(app): stopping {s}\n", .{mario}));
    try expectContains(log_text, try std.fmt.bufPrint(&buf, "info(app): launched {s} with ", .{inner}));
    // Switching wrote the first game's resume state and SRAM (the system
    // is the extension's: the test core is no catalog core).
    try expectContains(log_text, "info(play): saves: in ");
    try expectContains(log_text, " as nes/mario\n");
    const switched = std.mem.indexOf(u8, log_text, try std.fmt.bufPrint(&buf, "info(app): launched {s} with ", .{inner})).?;
    const mario_resume = std.mem.indexOf(u8, log_text, "info(saves): wrote states/nes/mario/resume.state (") orelse return error.NoResumeWrite;
    const mario_srm = std.mem.indexOf(u8, log_text, "info(saves): wrote saves/nes/mario.srm (") orelse return error.NoSramWrite;
    try testing.expect(mario_resume < switched and mario_srm < switched);
    try testing.expect(try t.savesHas(gpa, "states/nes/mario/resume.state"));
    try testing.expect(try t.savesHas(gpa, "saves/nes/mario.srm"));
    try testing.expect(try t.savesHas(gpa, "states/snes/inner/resume.state"));
    // The test core, loaded twice in one process.
    if (countOf(log_text, "info(libretro): loaded ") != 2) {
        std.debug.print("expected the core loaded twice:\n{s}\n", .{log_text});
        return error.TestUnexpectedResult;
    }
    try expectContains(log_text, "info(input): reset confirmed");
    try expectContains(log_text, "info(input): quit (the game resumes next time)");
    try expectContains(log_text, try std.fmt.bufPrint(&buf, "info(app): stopping {s}\n", .{inner}));

    const saved = try t.loadState(gpa);
    defer state.freeState(gpa, saved);
    const beta = try std.fmt.allocPrint(gpa, "{s}/beta", .{t.roms});
    defer gpa.free(beta);
    try testing.expectEqualStrings(beta, saved.dir orelse return error.NothingSaved);
    try testing.expectEqualStrings(inner, (saved.last_rom orelse return error.NothingSaved).path);

    // The next run starts in the directory of the last launch.
    var again = try t.run(gpa, &.{
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer again.deinit(gpa);
    try expectExit0(&again);
    try expectContains(again.log_text, try std.fmt.bufPrint(&buf, "info(app): starting in the saved directory {s}\n", .{beta}));
    try expectContains(again.log_text, try std.fmt.bufPrint(&buf, "info(app): read {s}: 1 entries", .{beta}));
}

test "browser: roms.open_last launches the last ROM played; a missing one opens its directory with a notice" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    const core = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, @import("test_options").test_core_path, gpa);
    defer gpa.free(core);
    const mario = try std.fmt.allocPrint(gpa, "{s}/mario.nes", .{t.roms});
    defer gpa.free(mario);
    try t.saveState(gpa, .{ .last_rom = .{ .path = mario, .core = core } });

    // No `--core`: the saved one. Game input is disabled, so the game
    // starts in TUI mode; Space q q quits (the game resumes next time).
    var r = try t.runWith(gpa, &.{ "--roms.open_last", "true" }, &.{
        .{ .bytes = " ", .log = "info(input): new game: tui mode" },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer r.deinit(gpa);
    try expectExit0(&r);
    var buf: [1024]u8 = undefined;
    try expectContains(r.log_text, try std.fmt.bufPrint(&buf, "info(app): starting in the last ROM's directory {s}\n", .{t.roms}));
    try expectContains(r.log_text, try std.fmt.bufPrint(&buf, "info(app): roms.open_last: launching {s}\n", .{mario}));
    try expectContains(r.log_text, try std.fmt.bufPrint(&buf, "info(app): launched {s} with {s}\n", .{ mario, core }));
    const saved = try t.loadState(gpa);
    defer state.freeState(gpa, saved);
    try testing.expectEqualStrings(t.roms, saved.dir orelse return error.NothingSaved);
    try testing.expectEqualStrings(core, (saved.last_rom orelse return error.NothingSaved).core);

    // Again: the game resumes where that run quit. Space q r closes it,
    // writing the resume state, back to the browser with mario.nes
    // selected and nothing loaded; then the browser's quit.
    var again = try t.runWith(gpa, &.{ "--roms.open_last", "true" }, &.{
        .{ .bytes = " ", .log = "info(saves): load resume: loaded states/nes/mario/resume.state (" },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "r", .log = "info(input): quit menu opened" },
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer again.deinit(gpa);
    try expectExit0(&again);
    try expectContains(again.log_text, "info(input): close the game (it resumes next time)");
    const closing = std.mem.indexOf(u8, again.log_text, try std.fmt.bufPrint(&buf, "info(app): closing {s}\n", .{mario})) orelse return error.NotClosed;
    // From the close on, one stop and one resume write: nothing was loaded
    // at the browser's quit.
    const after = again.log_text[closing..];
    try testing.expectEqual(1, countOf(after, "info(app): stopping "));
    try testing.expectEqual(1, countOf(after, "info(saves): wrote states/nes/mario/resume.state ("));

    // A ROM that is gone: the browser in its directory, with a notice.
    const gone = try std.fmt.allocPrint(gpa, "{s}/beta/gone.sfc", .{t.roms});
    defer gpa.free(gone);
    try t.saveState(gpa, .{ .last_rom = .{ .path = gone, .core = core } });
    var m = try t.runWith(gpa, &.{ "--roms.open_last", "true" }, &.{
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer m.deinit(gpa);
    try expectExit0(&m);
    try expectContains(m.log_text, try std.fmt.bufPrint(&buf, "warning(app): roms.open_last: the last ROM {s} is missing; opening its directory", .{gone}));
    try expectContains(m.log_text, try std.fmt.bufPrint(&buf, "info(app): read {s}/beta: 1 entries", .{t.roms}));
    // The log is appended to: only the first two runs launched.
    try testing.expectEqual(@as(usize, 2), countOf(m.log_text, "info(app): launched "));
    try smoke.expectBetween(m.out.items, 0, m.out.items.len, "Last ROM gone.sfc is missing");
}

test "browser: its own leader menu has no save or load items; quitting from it still writes the resume state" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);

    // Launch mario, back to the browser with `e`; Space s l do nothing
    // there, so q still finds the quit item.
    var r = try t.runWithCore(gpa, &.{
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
        .{ .bytes = "e", .log = "info(input): new game: tui mode" },
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "sl", .log = "info(browse): menu opened" },
        .{ .bytes = "q", .log = "debug(app): input: \"sl\"" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer r.deinit(gpa);
    try expectExit0(&r);
    if (std.mem.indexOf(u8, r.log_text, "_menu opened") != null) return error.StateMenuOpened;
    if (std.mem.indexOf(u8, r.out.items, "save state") != null) return error.SaveItemShown;
    try expectContains(r.log_text, "info(saves): wrote states/nes/mario/resume.state (");
    try testing.expect(try t.savesHas(gpa, "states/nes/mario/resume.state"));
    try testing.expect(try t.savesHas(gpa, "saves/nes/mario.srm"));
}

test "browser: a launch that fails shows why and loads nothing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);

    // No core given and none installed (an empty home): mario asks to
    // install fceumm; any other key declines.
    var r = try t.run(gpa, &.{
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
        .{ .bytes = "x", .log = "info(browse): box: install" },
        .{ .bytes = " ", .log = "info(browse): install declined" },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer r.deinit(gpa);
    try expectExit0(&r);
    try expectContains(r.log_text, "info(browse): install declined");
    try expectContains(r.log_text, "dropped: ");
    try testing.expect(std.mem.indexOf(u8, r.log_text, "info(app): launched ") == null);
    try smoke.expectBetween(r.out.items, 0, r.out.items.len, "from the libretro buildbot?");
}
