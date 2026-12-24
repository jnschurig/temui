const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const dirs = @import("../fs/dirs.zig");
const state = @import("../state.zig");
const pty = @import("../testing/pty.zig");
const Instances = @import("../testing/Instances.zig");
const testcore = @import("testcore_spec");

const Step = pty.Step;
const read_done = "info(app): read ";
const expectContains = pty.expectContains;

const Tree = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    roms: [:0]u8,
    log_path: [:0]u8,
    env: [5][:0]u8,
    in: Instances,
    stall: [:0]const u8 = testcore.stall_key ++ "=0",

    fn init(gpa: std.mem.Allocator) !Tree {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const io = testing.io;
        try tmp.dir.createDirPath(io, "roms/alpha");
        try tmp.dir.createDirPath(io, "roms/beta");
        try tmp.dir.createDirPath(io, "home");
        try tmp.dir.createDirPath(io, "state");
        for ([_][]const u8{ "roms/beta/inner.sfc", "roms/mario.nes", "roms/zelda.sfc", "roms/readme.txt" }) |f|
            try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "temui smoke test rom\n" });
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(root);
        var in: Instances = try .init();
        errdefer in.deinit();
        return .{
            .tmp = tmp,
            .in = in,
            .root = root,
            .roms = try std.Io.Dir.path.joinZ(gpa, &.{ root, "roms" }),
            .log_path = try std.Io.Dir.path.joinZ(gpa, &.{ root, "temui.log" }),
            .env = .{
                try gpa.printSentinel("HOME={s}/home", .{root}, 0),
                try gpa.printSentinel("XDG_STATE_HOME={s}/state", .{root}, 0),
                try gpa.printSentinel("PWD={s}/roms", .{root}, 0),
                try gpa.printSentinel("XDG_CONFIG_HOME={s}/config", .{root}, 0),
                try gpa.printSentinel("TEMUI_RUNTIME_DIR={s}", .{in.path}, 0),
            },
        };
    }

    fn deinit(t: *Tree, gpa: std.mem.Allocator) void {
        for (t.env) |e| gpa.free(e);
        gpa.free(t.log_path);
        gpa.free(t.roms);
        gpa.free(t.root);
        t.tmp.cleanup();
        t.in.deinit();
    }

    fn stateDir(t: *Tree, gpa: std.mem.Allocator) !std.Io.Dir {
        const home = try gpa.print("{s}/home", .{t.root});
        defer gpa.free(home);
        const xdg = try gpa.print("{s}/state", .{t.root});
        defer gpa.free(xdg);
        const sd = try dirs.stateDir(gpa, builtin.os.tag, .{ .home = home, .xdg_state_home = xdg });
        defer gpa.free(sd);
        try std.Io.Dir.cwd().createDirPath(testing.io, sd);
        return std.Io.Dir.cwd().openDir(testing.io, sd, .{});
    }

    fn savesHas(t: *Tree, gpa: std.mem.Allocator, sub: []const u8) !bool {
        const home = try gpa.print("{s}/home", .{t.root});
        defer gpa.free(home);
        const dd = try dirs.dataDir(gpa, builtin.os.tag, .{ .home = home });
        defer gpa.free(dd);
        const p = try std.Io.Dir.path.join(gpa, &.{ dd, sub });
        defer gpa.free(p);
        _ = std.Io.Dir.cwd().statFile(testing.io, p, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    fn saveState(t: *Tree, gpa: std.mem.Allocator, st: state.State) !void {
        var d = try t.stateDir(gpa);
        defer d.close(testing.io);
        try state.write(testing.io, gpa, d, st);
    }

    fn loadState(t: *Tree, gpa: std.mem.Allocator) !state.State {
        var d = try t.stateDir(gpa);
        defer d.close(testing.io);
        return state.load(testing.io, gpa, d);
    }

    fn run(t: *Tree, gpa: std.mem.Allocator, script: []const Step) !pty.Run {
        return t.runWith(gpa, &.{}, script);
    }

    fn runWith(t: *Tree, gpa: std.mem.Allocator, extra: []const [:0]const u8, script: []const Step) !pty.Run {
        const base = [_][:0]const u8{ "--renderer", "ascii", "--no-audio", "--no-config", "--verbose", "--log-file", t.log_path };
        var args: [base.len + 2][:0]const u8 = undefined;
        @memcpy(args[0..extra.len], extra);
        @memcpy(args[extra.len..][0..base.len], &base);
        const env = [_][:0]const u8{ t.env[0], t.env[1], t.env[2], t.env[3], t.env[4], t.stall };
        return pty.runTemui(gpa, .{ .args = args[0 .. extra.len + base.len], .log_path = t.log_path, .env = &env, .cwd = t.roms }, script);
    }

    fn runWithCore(t: *Tree, gpa: std.mem.Allocator, script: []const Step) !pty.Run {
        const rel = @import("test_options").test_core_path;
        const real = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, rel, gpa);
        defer gpa.free(real);
        const core = try gpa.dupeSentinel(u8, real, 0);
        defer gpa.free(core);
        return t.runWith(gpa, &.{ "--core", core }, script);
    }
};

test "browser: lists dirs first, enters and leaves, filters, completes a path, quits" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);

    var r = try t.run(gpa, &.{
        .{ .bytes = "j", .log = read_done },
        .{ .bytes = "l", .log = "debug(app): input: \"j\"" },
        .{ .bytes = "h", .log = read_done },
        .{ .bytes = "l", .log = read_done },
        .{ .bytes = "h", .log = read_done },
        .{ .bytes = "/zel", .log = read_done },
        .{ .bytes = "\r", .log = "debug(browse): search opened" },
        .{ .bytes = "\x1b", .log = "debug(browse): search kept" },
        .{ .bytes = ":al", .log = "debug(browse): filter cleared" },
        .{ .bytes = "\t", .log = "debug(browse): path prompt opened" },
        .{ .bytes = "\r", .log = read_done },
        .{ .bytes = " ", .log = "info(browse): path prompt: directory " },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);

    const out = r.out.items;
    const alpha = std.mem.find(u8, out, "alpha/") orelse return error.NoAlpha;
    const mario = std.mem.find(u8, out, "mario") orelse return error.NoMario;
    try testing.expect(alpha < mario);
    try testing.expect(std.mem.find(u8, out, "readme") == null);

    const log_text = r.log_text;
    var buf: [1024]u8 = undefined;
    try expectContains(log_text, try std.mem.print(&buf, "info(app): no saved directory or roms.dir: starting in the working directory {s}\n", .{t.roms}));
    try expectContains(log_text, try std.mem.print(&buf, "info(app): read {s}: 4 entries", .{t.roms}));
    const beta = try std.mem.print(&buf, "info(app): read {s}/beta: 1 entries", .{t.roms});
    try pty.expectCount(log_text, beta, 2);
    try expectContains(log_text, "debug(browse): search kept: 1 of 4 shown");
    try expectContains(log_text, "debug(browse): filter cleared");
    try expectContains(log_text, try std.mem.print(&buf, "info(browse): path prompt: directory {s}/alpha", .{t.roms}));
    try expectContains(log_text, try std.mem.print(&buf, "info(app): read {s}/alpha: 0 entries", .{t.roms}));
    try expectContains(log_text, "info(browse): quit confirmed");
}

test "browser: a saved directory that is gone opens the working directory with a notice" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    const gone = try gpa.print("{s}/gone", .{t.root});
    defer gpa.free(gone);
    try t.saveState(gpa, .{ .dir = gone });

    var r = try t.run(gpa, &.{
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);

    var buf: [1024]u8 = undefined;
    try expectContains(r.log_text, try std.mem.print(&buf, "info(app): starting in the saved directory {s}\n", .{gone}));
    try expectContains(r.log_text, try std.mem.print(&buf, "warning(app): cannot read the saved directory {s}: no such directory; opening the working directory", .{gone}));
    try expectContains(r.log_text, try std.mem.print(&buf, "info(app): read {s}: 4 entries", .{t.roms}));
    try pty.expectBetween(r.out.items, 0, r.out.items.len, "Cannot read ");
}

test "browser: roms.dir is the start directory without a saved one, and ~ goes back to it; a missing one falls back with a notice" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    const beta = try gpa.printSentinel("{s}/beta", .{t.roms}, 0);
    defer gpa.free(beta);

    var r = try t.runWith(gpa, &.{ "--roms.dir", beta }, &.{
        .{ .bytes = "h", .log = read_done },
        .{ .bytes = "~", .log = read_done },
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    var buf: [1024]u8 = undefined;
    try expectContains(r.log_text, try std.mem.print(&buf, "info(app): starting in roms.dir {s}\n", .{beta}));
    try pty.expectCount(r.log_text, try std.mem.print(&buf, "info(app): read {s}: 1 entries", .{beta}), 2);
    try expectContains(r.log_text, try std.mem.print(&buf, "info(app): read {s}: 4 entries", .{t.roms}));

    const gone = try gpa.printSentinel("{s}/gone", .{t.root}, 0);
    defer gpa.free(gone);
    var m = try t.runWith(gpa, &.{ "--roms.dir", gone }, &.{
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer m.deinit(gpa);
    try m.expectExit(0);
    try expectContains(m.log_text, try std.mem.print(&buf, "warning(app): cannot read roms.dir {s}: no such directory; opening the working directory", .{gone}));
    try expectContains(m.log_text, try std.mem.print(&buf, "info(app): read {s}: 4 entries", .{t.roms}));
    try pty.expectBetween(m.out.items, 0, m.out.items.len, "Cannot read roms.dir ");
}

test "browser: launches, returns with e, resumes with i, switches games, resets; the next run starts where it launched" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);

    var r = try t.runWithCore(gpa, &.{
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
        .{ .bytes = "e", .log = "info(input): new game: tui mode" },
        .{ .bytes = "i", .log = read_done },
        .{ .bytes = "e", .log = "info(app): back to the game, running" },
        .{ .bytes = "k", .log = read_done },
        .{ .bytes = "l", .log = "debug(app): input: \"k\"" },
        .{ .bytes = "\r", .log = read_done },
        .{ .bytes = "\r", .log = "info(browse): box: switch_game" },
        .{ .bytes = " ", .log = "info(input): new game: tui mode" },
        .{ .bytes = "r", .log = "info(input): menu opened" },
        .{ .bytes = "\r", .log = "info(input): box: reset_prompt" },
        .{ .bytes = " ", .log = "info(play): reset" },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);

    const log_text = r.log_text;
    var buf: [1024]u8 = undefined;
    const mario = try gpa.print("{s}/mario.nes", .{t.roms});
    defer gpa.free(mario);
    const inner = try gpa.print("{s}/beta/inner.sfc", .{t.roms});
    defer gpa.free(inner);

    try expectContains(log_text, try std.mem.print(&buf, "info(app): launched {s} with ", .{mario}));
    try expectContains(log_text, "info(app): to the browser: game paused\n");
    if (std.mem.count(u8, log_text, try std.mem.print(&buf, "info(app): read {s}: 4 entries", .{t.roms})) < 3) {
        std.debug.print("expected the start and two returns to read roms:\n{s}\n", .{log_text});
        return error.TestUnexpectedResult;
    }
    try expectContains(log_text, "info(app): back to the game, running");
    try expectContains(log_text, "info(browse): switch confirmed");
    try expectContains(log_text, try std.mem.print(&buf, "info(app): stopping {s}\n", .{mario}));
    try expectContains(log_text, try std.mem.print(&buf, "info(app): launched {s} with ", .{inner}));
    try expectContains(log_text, "info(play): saves: in ");
    try expectContains(log_text, " as nes/mario\n");
    const switched = std.mem.find(u8, log_text, try std.mem.print(&buf, "info(app): launched {s} with ", .{inner})).?;
    const mario_resume = std.mem.find(u8, log_text, "info(saves): wrote states/nes/mario/resume.state (") orelse return error.NoResumeWrite;
    const mario_srm = std.mem.find(u8, log_text, "info(saves): wrote saves/nes/mario.srm (") orelse return error.NoSramWrite;
    try testing.expect(mario_resume < switched and mario_srm < switched);
    try testing.expect(try t.savesHas(gpa, "states/nes/mario/resume.state"));
    try testing.expect(try t.savesHas(gpa, "saves/nes/mario.srm"));
    try testing.expect(try t.savesHas(gpa, "states/snes/inner/resume.state"));
    try pty.expectCount(log_text, "info(libretro): loaded ", 2);
    try expectContains(log_text, "info(input): reset confirmed");
    try expectContains(log_text, "info(input): quit (the game resumes next time)");
    try expectContains(log_text, try std.mem.print(&buf, "info(app): stopping {s}\n", .{inner}));

    const saved = try t.loadState(gpa);
    defer state.freeState(gpa, saved);
    const beta = try gpa.print("{s}/beta", .{t.roms});
    defer gpa.free(beta);
    try testing.expectEqualStrings(beta, saved.dir orelse return error.NothingSaved);
    try testing.expectEqualStrings(inner, (saved.last_rom orelse return error.NothingSaved).path);

    var again = try t.run(gpa, &.{
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer again.deinit(gpa);
    try again.expectExit(0);
    try expectContains(again.log_text, try std.mem.print(&buf, "info(app): starting in the saved directory {s}\n", .{beta}));
    try expectContains(again.log_text, try std.mem.print(&buf, "info(app): read {s}: 1 entries", .{beta}));
}

fn act(t: *const Tree, comptime f: fn (in: *const Instances) anyerror!void) pty.Act {
    return .{ .ctx = &t.in, .func = struct {
        fn call(ctx: *const anyopaque) anyerror!void {
            return f(@ptrCast(@alignCast(ctx)));
        }
    }.call };
}

fn noGame(in: *const Instances) !void {
    try in.expectNoFiles();
}

fn killShown(in: *const Instances) !void {
    try in.expectCtl(&.{ "info", "--json" }, 0, "\"kind\":\"browser\"");
    try in.expectCtl(&.{"kill"}, 0, "");
}

fn killCovered(in: *const Instances) !void {
    try in.expectCtl(&.{ "info", "--json" }, 0, "\"covered\":true");
    try in.expectCtl(&.{ "step", "1" }, 1, "covered");
    try in.expectCtl(&.{"kill"}, 0, "");
}

test "browser: a game is an instance while it is loaded; kill unloads it and leaves the browser, or the controls screen, open" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    const gone = ": gone (kill, frame ";
    var r = try t.runWithCore(gpa, &.{
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
        .{ .bytes = "", .log = "info(input): new game: tui mode", .act = act(&t, killShown) },
        .{ .bytes = "", .log = read_done, .act = act(&t, noGame) },
        .{ .bytes = "\r" },
        .{ .bytes = "e", .log = "info(input): new game: tui mode" },
        .{ .bytes = "", .log = read_done, .act = act(&t, killCovered) },
        .{ .bytes = "\r", .log = gone },
        .{ .bytes = " ", .log = "info(input): new game: tui mode" },
        .{ .bytes = "c", .log = "info(input): menu opened" },
        .{ .bytes = "", .log = "info(controls): controls opened from tui_mode", .act = act(&t, killCovered) },
        .{ .bytes = " ", .log = gone },
        .{ .bytes = " ", .log = "info(controls): controls closed: back to browser" },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    try pty.expectCount(r.log_text, gone, 3);
    try pty.expectCount(r.log_text, "info(app): launched ", 3);
    try testing.expect(try t.savesHas(gpa, "states/nes/mario/resume.state"));
    try testing.expect(try t.savesHas(gpa, "saves/nes/mario.srm"));
    try t.in.expectNoFiles();
}

test "browser: roms.open_last launches the last ROM played; a missing one opens its directory with a notice" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    const core = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, @import("test_options").test_core_path, gpa);
    defer gpa.free(core);
    const mario = try gpa.print("{s}/mario.nes", .{t.roms});
    defer gpa.free(mario);
    try t.saveState(gpa, .{ .last_rom = .{ .path = mario, .core = core } });

    var r = try t.runWith(gpa, &.{ "--roms.open_last", "true" }, &.{
        .{ .bytes = " ", .log = "info(input): new game: tui mode" },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    var buf: [1024]u8 = undefined;
    try expectContains(r.log_text, try std.mem.print(&buf, "info(app): starting in the last ROM's directory {s}\n", .{t.roms}));
    try expectContains(r.log_text, try std.mem.print(&buf, "info(app): roms.open_last: launching {s}\n", .{mario}));
    try expectContains(r.log_text, try std.mem.print(&buf, "info(app): launched {s} with {s}\n", .{ mario, core }));
    const saved = try t.loadState(gpa);
    defer state.freeState(gpa, saved);
    try testing.expectEqualStrings(t.roms, saved.dir orelse return error.NothingSaved);
    try testing.expectEqualStrings(core, (saved.last_rom orelse return error.NothingSaved).core);

    var again = try t.runWith(gpa, &.{ "--roms.open_last", "true" }, &.{
        .{ .bytes = " ", .log = "info(saves): load resume: loaded states/nes/mario/resume.state (" },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "r", .log = "info(input): quit menu opened" },
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer again.deinit(gpa);
    try again.expectExit(0);
    try expectContains(again.log_text, "info(input): close the game (it resumes next time)");
    const closing = std.mem.find(u8, again.log_text, try std.mem.print(&buf, "info(app): closing {s}\n", .{mario})) orelse return error.NotClosed;
    const after = again.log_text[closing..];
    try pty.expectCount(after, "info(app): stopping ", 1);
    try pty.expectCount(after, "info(saves): wrote states/nes/mario/resume.state (", 1);

    const gone = try gpa.print("{s}/beta/gone.sfc", .{t.roms});
    defer gpa.free(gone);
    try t.saveState(gpa, .{ .last_rom = .{ .path = gone, .core = core } });
    var m = try t.runWith(gpa, &.{ "--roms.open_last", "true" }, &.{
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer m.deinit(gpa);
    try m.expectExit(0);
    try expectContains(m.log_text, try std.mem.print(&buf, "warning(app): roms.open_last: the last ROM {s} is missing; opening its directory", .{gone}));
    try expectContains(m.log_text, try std.mem.print(&buf, "info(app): read {s}/beta: 1 entries", .{t.roms}));
    try pty.expectCount(m.log_text, "info(app): launched ", 2);
    try pty.expectBetween(m.out.items, 0, m.out.items.len, "Last ROM gone.sfc is missing");
}

test "browser: its own leader menu has no save or load items; quitting from it still writes the resume state" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);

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
    try r.expectExit(0);
    if (std.mem.find(u8, r.log_text, "_menu opened") != null) return error.StateMenuOpened;
    if (std.mem.find(u8, r.out.items, "save state") != null) return error.SaveItemShown;
    try expectContains(r.log_text, "info(saves): wrote states/nes/mario/resume.state (");
    try testing.expect(try t.savesHas(gpa, "states/nes/mario/resume.state"));
    try testing.expect(try t.savesHas(gpa, "saves/nes/mario.srm"));
}

test "browser: a draw that fails because the terminal is gone, before any SIGHUP, still writes both saves" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    t.stall = testcore.stall_key ++ "=30";

    var r = try t.runWithCore(gpa, &.{
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
        .{ .bytes = "", .log = "temui test core: stalling after 30 frames", .hangup = .without_sighup },
    });
    defer r.deinit(gpa);
    try testing.expect(try t.savesHas(gpa, "states/nes/mario/resume.state"));
    try testing.expect(try t.savesHas(gpa, "saves/nes/mario.srm"));
}

test "browser: a launch that fails shows why and loads nothing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);

    var r = try t.run(gpa, &.{
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
        .{ .bytes = "x", .log = "info(browse): box: install" },
        .{ .bytes = " ", .log = "info(browse): install declined" },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    try expectContains(r.log_text, "info(browse): install declined");
    try expectContains(r.log_text, "dropped: ");
    try testing.expect(std.mem.find(u8, r.log_text, "info(app): launched ") == null);
    try pty.expectBetween(r.out.items, 0, r.out.items.len, "from the libretro buildbot?");
}
