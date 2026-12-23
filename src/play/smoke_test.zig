//! End-to-end smoke test for `temui play` (POSIX). The built binary runs as
//! a subprocess on a pseudo-terminal: it can't run in-process, because
//! `zig build test` talks to its test runner over stdin and stdout. Nothing
//! answers the detection queries, so detection times out (about 1 s) first.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const testing = std.testing;
const pty = @import("../testing/pty.zig");

const Instances = @import("../testing/Instances.zig");
const wait = @import("../testing/wait.zig");

const Step = pty.Step;
const Run = pty.Run;
const runTemui = pty.runTemui;
const expectBetween = pty.expectBetween;
const expectContains = pty.expectContains;

const testcore = @import("testcore_spec");
const marker = testcore.stdout_marker;

/// Runs `temui play --no-audio` on the test core on a pty, with `extra`
/// arguments, writing `script` once the alternate screen is entered.
/// `--no-audio` keeps pacing on the wall clock, so frame counts are
/// deterministic whether or not the machine has an audio device. The child
/// has no `HOME` (`runTemui` passes only `TERM`), so without
/// `--saves.dir` (a `SavesDir`) saving is off and quitting asks first: no
/// run touches the user's own directories.
fn runPlay(gpa: std.mem.Allocator, extra: []const [:0]const u8, script: []const Step) !Run {
    return runPlayWith(gpa, false, extra, script);
}

fn runPlayWith(gpa: std.mem.Allocator, audio: bool, extra: []const [:0]const u8, script: []const Step) !Run {
    return runPlayEnv(gpa, &.{}, audio, extra, script);
}

fn runPlayEnv(gpa: std.mem.Allocator, env: []const [:0]const u8, audio: bool, extra: []const [:0]const u8, script: []const Step) !Run {
    const o = @import("test_options");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(tmp_path);
    const log_path = try std.Io.Dir.path.joinZ(gpa, &.{ tmp_path, "play.log" });
    defer gpa.free(log_path);
    const rom = try gpa.dupeSentinel(u8, o.testcore_rom, 0);
    defer gpa.free(rom);
    const core = try gpa.dupeSentinel(u8, o.test_core_path, 0);
    defer gpa.free(core);
    var args: std.ArrayList([:0]const u8) = .empty;
    defer args.deinit(gpa);
    try args.appendSlice(gpa, &.{ "play", rom, "--core", core, "--renderer", "ascii", "--log-file", log_path });
    if (!audio) try args.append(gpa, "--no-audio");
    // A developer's own config can't change results; a test that wants one
    // names it.
    const names_config = for (extra) |a| {
        if (std.mem.eql(u8, a, "--config")) break true;
    } else false;
    if (!names_config) try args.append(gpa, "--no-config");
    try args.appendSlice(gpa, extra);
    return runTemui(gpa, .{ .args = args.items, .log_path = log_path, .env = env }, script);
}

test "play runs the test core on a pty for --duration and exits cleanly; core stdout goes to the log" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    // `--keyboard kitty`, for the push, pop and focus bytes: nothing
    // answers detection, so `auto` would disable game input.
    var r = try runPlay(gpa, &.{ "--duration", "1.5", "--keyboard", "kitty", "--option", testcore.marker_key ++ "=on" }, &.{});
    defer r.deinit(gpa);
    const out = r.out.items;
    try r.expectExit(0);

    // Alternate screen entered and left, the kitty flags pushed and popped,
    // focus reporting on and off; the core's stdout never shown.
    const enter = std.mem.find(u8, out, "\x1b[?1049h") orelse return error.NoAltScreenEnter;
    const leave = try r.leaveAt();
    try testing.expect(enter < leave);
    try expectBetween(out, enter, leave, "\x1b[>15u");
    try expectBetween(out, enter, leave, "\x1b[?1004h");
    try expectBetween(out, enter, leave + 8, "\x1b[<u");
    try expectBetween(out, enter, leave + 8, "\x1b[?1004l");
    try testing.expect(std.mem.find(u8, out, marker) == null);

    // The summary, after the terminal is restored. A loaded machine runs
    // fewer frames, never more than 60 fps allows (D14): one at once, then
    // 60 a second, over the summary's own time, which starts before
    // `--duration` does. (1.5 s, so the one-second stats line is logged
    // before the duration ends.)
    const frames = try summaryFrames(out, leave);
    const fps = try summaryFps(out, leave);
    if (frames < 1 or fps > 60.0 + 1.0 / 1.5 + 0.01) {
        std.debug.print("summary reports {d} frames, {d} fps\n", .{ frames, fps });
        return error.TestUnexpectedResult;
    }
    try expectContains(r.log_text, "info(play): --duration reached");

    // The log has the per-second stats and the core's stdout.
    try expectContains(r.log_text, "info(play): stats: emu ");
    try expectContains(r.log_text, "info(core): stdio: " ++ marker);
    try expectContains(r.log_text, "info(play): keyboard: kitty (--keyboard), pushing flags 15");
    try expectContains(r.log_text, "info(play): summary: ");
}

test "play with audio exits cleanly, with or without a device, and says which" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    // A real device where there is one, but silent samples: the same
    // pacing and device path, without the tone on every test run.
    var r = try runPlayWith(gpa, true, &.{ "--duration", "1.5", "--keyboard", "kitty", "--option", testcore.tone_key ++ "=off" }, &.{});
    defer r.deinit(gpa);
    try r.expectExit(0);
    const leave = try r.leaveAt();
    _ = try summaryFrames(r.out.items, leave);
    // CI runners usually have no device; a desktop does.
    const opened = std.mem.find(u8, r.log_text, "info(audio): opened ") != null;
    const none = std.mem.find(u8, r.log_text, "warning(play): audio: none: ") != null;
    if (opened == none) {
        r.dump();
        return error.TestUnexpectedResult;
    }
    try expectBetween(r.out.items, leave, r.out.items.len, if (opened) " underruns, " else "audio: none (");
    try expectContains(r.log_text, "info(play): stats: emu ");
}

test "play --no-audio opens no device and says so" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var r = try runPlay(gpa, &.{ "--duration", "0.5" }, &.{});
    defer r.deinit(gpa);
    try r.expectExit(0);
    try expectContains(r.log_text, "info(play): audio: off (--no-audio)");
    if (std.mem.find(u8, r.log_text, "(audio):") != null) return error.DeviceOpened;
    const leave = try r.leaveAt();
    try expectBetween(r.out.items, leave, r.out.items.len, "audio: none (turned off with --no-audio)");
}

test "play: the quit menu's q quits normally" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    // `auto`, and nothing answers detection: game input is disabled, so
    // play starts in TUI mode. Space, q, q.
    var r = try runPlay(gpa, &.{ "--duration", "15" }, &.{
        .{ .bytes = " " },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    const leave = try r.leaveAt();
    _ = try summaryFrames(r.out.items, leave);
    try expectContains(r.log_text, "info(play): keyboard: disabled (no kitty keyboard protocol detected)");
    // The flag, white on red.
    try expectBetween(r.out.items, 0, leave, "\x1b[97;41mGAME MODE DISABLED\x1b[0m");
    try expectContains(r.log_text, "info(input): menu opened");
    try expectContains(r.log_text, "info(input): quit (no resume state)");
    if (std.mem.find(u8, r.log_text, "--duration reached") != null) return error.QuitByDuration;
}

test "play: game input disabled, `i` rechecks the protocol: refused, then found and entered" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    // Nothing answers detection, so game input starts disabled. The script
    // answers the rechecks: DA1 alone (no protocol), then flags 15. Then
    // the keys are kitty-form: Esc, Space, q, q.
    var r = try runPlay(gpa, &.{ "--duration", "15", "--verbose" }, &.{
        .{ .bytes = "i" },
        .{ .bytes = "\x1b[?62c", .out = "\x1b[>15u\x1b[?u\x1b[c" },
        .{ .bytes = "i", .log = "debug(input): game mode refused: game input disabled" },
        .{ .bytes = "\x1b[?15u\x1b[?62c", .out = "\x1b[=15;1u\x1b[?u\x1b[c" },
        .{ .bytes = "\x1b[27u\x1b[27;1:3u", .log = "info(input): mode: game" },
        .{ .bytes = "\x1b[32u", .log = "debug(input): key: escape (release)" },
        .{ .bytes = "\x1b[113u", .log = "info(input): menu opened" },
        .{ .bytes = "\x1b[113u", .log = "info(input): quit menu opened" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    const out = r.out.items;
    const leave = try r.leaveAt();
    // The first recheck pushes, the second sets; the pop comes before
    // leaving the alternate screen.
    const push = std.mem.find(u8, out, "\x1b[>15u\x1b[?u\x1b[c") orelse return error.NoPush;
    const set = std.mem.find(u8, out, "\x1b[=15;1u\x1b[?u\x1b[c") orelse return error.NoSet;
    try testing.expect(push < set and set < leave);
    try expectBetween(out, set, leave + 8, "\x1b[<u");
    try expectContains(r.log_text, "debug(input): game mode refused: game input disabled");
    try expectContains(r.log_text, "info(input): the kitty keyboard protocol is active: game input enabled");
    try expectContains(r.log_text, "info(input): mode: game");
    try expectContains(r.log_text, "info(input): quit (no resume state)");
    if (std.mem.find(u8, r.log_text, "--duration reached") != null) return error.QuitByDuration;
}

test "play: a bracketed paste is discarded; the keys after it act" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    // The paste holds the whole quit sequence and a pause; if it acted,
    // play would quit before the script ends (`ScriptNotFinished`).
    var r = try runPlay(gpa, &.{ "--duration", "15", "--verbose" }, &.{
        .{ .bytes = "\x1b[200~ q\rp\x03\x03\x1b[201~" },
        .{ .bytes = " ", .log = "debug(input): paste: 6 bytes discarded" },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    const out = r.out.items;
    const enter = std.mem.find(u8, out, "\x1b[?1049h") orelse return error.NoAltScreenEnter;
    const leave = try r.leaveAt();
    try expectBetween(out, enter, leave, "\x1b[?2004h");
    try expectBetween(out, enter, leave + 8, "\x1b[?2004l");
    try expectContains(r.log_text, "debug(input): paste: 6 bytes discarded");
    try testing.expectEqual(1, std.mem.count(u8, r.log_text, "info(input): menu opened"));
    if (std.mem.find(u8, r.log_text, "Ctrl-C") != null) return error.PastedCtrlCActed;
}

test "play: a core stuck in retro_run quits on two Ctrl-Cs via the watchdog" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    // Sent once the core hangs, so the loop never reads them; the watchdog
    // does, once the loop has been stuck for a second.
    var r = try runPlay(gpa, &.{ "--duration", "15", "--option", testcore.hang_key ++ "=30" }, &.{
        .{ .bytes = "\x03\x03", .log = "temui test core: hanging after 30 frames" },
    });
    defer r.deinit(gpa);
    try r.expectExit(130);
    const out = r.out.items;
    const not_responding = std.mem.find(u8, out, "temui: not responding; quit") orelse {
        r.dump();
        return error.NoMessage;
    };
    // The terminal restored, before the message; no summary.
    const leave = try r.leaveAt();
    try testing.expect(leave < not_responding);
    try testing.expect(std.mem.find(u8, out, " frames in ") == null);
}

/// The frame count in the exit summary printed after `from`.
fn summaryFrames(out: []const u8, from: usize) !u64 {
    const at = std.mem.findPos(u8, out, from, " frames in ") orelse return error.NoSummary;
    var i = at;
    while (i > 0 and std.ascii.isDigit(out[i - 1])) i -= 1;
    return std.fmt.parseInt(u64, out[i..at], 10);
}

fn summaryFps(out: []const u8, from: usize) !f64 {
    const frames_at = std.mem.findPos(u8, out, from, " frames in ") orelse return error.NoSummary;
    const label = "emu ";
    const at = (std.mem.findPos(u8, out, frames_at, label) orelse return error.NoSummary) + label.len;
    const end = std.mem.findPos(u8, out, at, " fps") orelse return error.NoSummary;
    return std.fmt.parseFloat(f64, out[at..end]);
}

test "play reads a config file, a dotted flag beats it, and a broken one stops before the terminal" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "good.lua", .data = "print('from config')\nreturn { emulation = { speed = 2 } }" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.lua", .data = "local x = 1\nerror('broken on purpose')" });
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    const good = try std.Io.Dir.path.joinZ(gpa, &.{ dir, "good.lua" });
    defer gpa.free(good);
    const bad = try std.Io.Dir.path.joinZ(gpa, &.{ dir, "bad.lua" });
    defer gpa.free(bad);

    {
        var r = try runPlay(gpa, &.{ "--duration", "0.5", "--config", good }, &.{});
        defer r.deinit(gpa);
        try r.expectExit(0);
        try expectContains(r.log_text, "info(config): emulation.speed = 2 (config)");
        try expectContains(r.log_text, "info(config): output: from config");
        try expectContains(r.log_text, ", speed 2x, ");
    }
    {
        var r = try runPlay(gpa, &.{ "--duration", "0.5", "--config", good, "--emulation.speed", "4" }, &.{});
        defer r.deinit(gpa);
        try r.expectExit(0);
        try expectContains(r.log_text, "info(config): emulation.speed = 4 (flag)");
        try expectContains(r.log_text, ", speed 4x, ");
    }
    {
        var r = try runPlay(gpa, &.{ "--duration", "0.5", "--config", bad }, &.{});
        defer r.deinit(gpa);
        try r.expectExit(2);
        try expectContains(r.out.items, "bad.lua:2: broken on purpose");
        // The terminal was never touched: no escape sequence at all.
        try testing.expect(std.mem.findScalar(u8, r.out.items, 0x1b) == null);
    }
}

test "play: a key bound in the controls screen presses its button, persists in controls.lua, and reaches controller 2" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.lua", .data = "return { controls = require \"controls\" }\n" });
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    const config = try std.Io.Dir.path.joinZ(gpa, &.{ dir, "config.lua" });
    defer gpa.free(config);
    // `legacy`: game input on without detection, in game mode. The test
    // core is played as `retropad`, opened at its view; A is the fifth row
    // (Up Down Left Right A). `h` goes up to the list, Esc closes; `m`,
    // unbound by default, then presses A (RetroPad id 8: 0x0100). Space q
    // Enter quits.
    const args = [_][:0]const u8{ "--duration", "30", "--keyboard", "legacy", "--verbose", "--config", config };
    {
        var r = try runPlay(gpa, &args, &.{
            .{ .bytes = " " },
            .{ .bytes = "c", .log = "info(input): menu opened" },
            .{ .bytes = "jjjj\r", .log = "info(controls): controls opened at retropad" },
            .{ .bytes = "m", .out = "Press a key for controller 1 A" },
            .{ .bytes = "h\x1b", .log = "info(controls): retropad: controller 1 a bound to m" },
            .{ .bytes = "m", .log = "info(controls): controls closed: back to game_mode, game running" },
            .{ .bytes = " ", .log = "temui test core: port 0 buttons 0x0100" },
            .{ .bytes = "q", .log = "info(input): menu opened" },
            .{ .bytes = "q", .log = "info(input): quit menu opened" },
        });
        defer r.deinit(gpa);
        try r.expectExit(0);
        try expectContains(r.log_text, "info(controls): saved the controls to ");
    }
    const saved = try tmp.dir.readFileAlloc(testing.io, "controls.lua", gpa, .limited(1 << 16));
    defer gpa.free(saved);
    if (!std.mem.startsWith(u8, saved, "-- controls.lua: game controls remapped in temui's controls screen.")) {
        std.debug.print("controls.lua:\n{s}\n", .{saved});
        return error.TestUnexpectedResult;
    }
    {
        // Persisted: `m` presses A at once. Then controller 2: `a` adds
        // it, `L` its tab, A bound to `n`, which reaches port 1.
        var r = try runPlay(gpa, &args, &.{
            .{ .bytes = "m" },
            .{ .bytes = " ", .log = "temui test core: port 0 buttons 0x0100" },
            .{ .bytes = "c", .log = "info(input): menu opened" },
            .{ .bytes = "a", .log = "info(controls): controls opened at retropad" },
            .{ .bytes = "Ljjjj\r", .log = "info(controls): retropad: controller 2 added" },
            .{ .bytes = "n", .out = "Press a key for controller 2 A" },
            .{ .bytes = "h\x1b", .log = "info(controls): retropad: controller 2 a bound to n" },
            .{ .bytes = "n", .log = "info(controls): controls closed: back to game_mode, game running" },
            .{ .bytes = " ", .log = "temui test core: port 1 buttons 0x0100" },
            .{ .bytes = "q", .log = "info(input): menu opened" },
            .{ .bytes = "q", .log = "info(input): quit menu opened" },
        });
        defer r.deinit(gpa);
        try r.expectExit(0);
        try expectContains(r.log_text, "a = \"m\", b = \"k\", x = \"i\", y = \"j\", l = \"a\", r = \";\", start = \"h\", select = \"g\" } } } (controls.lua)");
    }
}

test "play: a configured leader opens the menu and names itself; one that shadows a binding says so" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    {
        // Game input is disabled (nothing answers detection): TUI mode,
        // whose hint names the leader. `,` q q quits.
        var r = try runPlay(gpa, &.{ "--duration", "15", "--input.leader", "," }, &.{
            .{ .bytes = " " },
            .{ .bytes = ",", .out = ",: menu" },
            .{ .bytes = "q", .log = "info(input): menu opened" },
            .{ .bytes = "q", .log = "info(input): quit menu opened" },
        });
        defer r.deinit(gpa);
        try r.expectExit(0);
        // Space opened nothing: the only menu is the leader's.
        const first = std.mem.find(u8, r.log_text, "info(input): menu opened").?;
        try testing.expect(std.mem.findPos(u8, r.log_text, first + 1, "info(input): menu opened") == null);
        try expectContains(r.log_text, "info(input): quit (no resume state)");
        if (std.mem.find(u8, r.log_text, "shadows") != null) return error.TestUnexpectedResult;
    }
    {
        var r = try runPlay(gpa, &.{ "--duration", "0.5", "--input.leader", "k" }, &.{});
        defer r.deinit(gpa);
        try r.expectExit(0);
        try expectContains(r.log_text, "warning(config): input.leader k shadows b (game)");
        try expectContains(r.out.items, "Leader k shadows");
    }
}

/// A temp directory for `--saves.dir`, so no test touches the user's own.
const SavesDir = struct {
    tmp: testing.TmpDir,
    path: [:0]u8,

    fn init(gpa: std.mem.Allocator) !SavesDir {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const p = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
        defer gpa.free(p);
        return .{ .tmp = tmp, .path = try gpa.dupeSentinel(u8, p, 0) };
    }

    fn deinit(s: *SavesDir, gpa: std.mem.Allocator) void {
        gpa.free(s.path);
        s.tmp.cleanup();
    }

    fn exists(s: *SavesDir, sub: []const u8) bool {
        _ = s.tmp.dir.statFile(testing.io, sub, .{}) catch return false;
        return true;
    }

    /// Fails, dumping `r`, unless it wrote SRAM and the resume state.
    fn expectSaved(s: *SavesDir, r: *const Run) !void {
        for ([_][]const u8{ sram_file, resume_file }) |f| {
            if (s.exists(f)) continue;
            std.debug.print("{s} is missing\n", .{f});
            r.dump();
            return error.TestUnexpectedResult;
        }
    }
};

const sram_file = "saves/other/testcore.srm";
const resume_file = "states/other/testcore/resume.state";

fn expectKilledBy(r: *const Run, sig: posix.SIG) !void {
    if (!posix.W.IFSIGNALED(r.status) or posix.W.TERMSIG(r.status) != sig) {
        std.debug.print("expected death by SIG{t}\n", .{sig});
        r.dump();
        return error.TestUnexpectedResult;
    }
}

test "play: SIGTERM writes the resume state and SRAM, prints the summary, then ends by the signal" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var sd: SavesDir = try .init(gpa);
    defer sd.deinit(gpa);
    // Sent once the game has run a second, so SRAM has changed.
    var r = try runPlay(gpa, &.{ "--saves.dir", sd.path }, &.{
        .{ .bytes = "", .log = "info(play): stats: ", .signal = .TERM },
    });
    defer r.deinit(gpa);
    try expectKilledBy(&r, .TERM);
    try expectContains(r.log_text, "termination signal; quitting");
    try sd.expectSaved(&r);
    // The terminal restored, then the summary.
    const out = r.out.items;
    const leave = try r.leaveAt();
    _ = try summaryFrames(out, leave);
}

test "play: the terminal going away (SIGHUP) still writes the resume state and SRAM" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var sd: SavesDir = try .init(gpa);
    defer sd.deinit(gpa);
    var r = try runPlay(gpa, &.{ "--saves.dir", sd.path }, &.{
        .{ .bytes = "", .log = "info(play): stats: ", .close_pty = true },
    });
    defer r.deinit(gpa);
    try expectKilledBy(&r, .HUP);
    try sd.expectSaved(&r);
}

test "play: a draw that fails because the terminal is gone, before any SIGHUP, still writes both" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var sd: SavesDir = try .init(gpa);
    defer sd.deinit(gpa);
    // Closed inside a long frame, so what follows is a draw, not a wait
    // (which would report the terminal's input closed).
    var r = try runPlay(gpa, &.{ "--saves.dir", sd.path, "--option", testcore.stall_key ++ "=30" }, &.{
        .{ .bytes = "", .log = "temui test core: stalling after 30 frames", .close_pty = true, .no_hup = true },
    });
    defer r.deinit(gpa);
    try sd.expectSaved(&r);
}

test "play: SIGTERM with a core stuck in retro_run still ends, by the fallback" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var sd: SavesDir = try .init(gpa);
    defer sd.deinit(gpa);
    var r = try runPlay(gpa, &.{ "--saves.dir", sd.path, "--option", testcore.hang_key ++ "=30" }, &.{
        .{ .bytes = "", .log = "temui test core: hanging after 30 frames", .signal = .TERM },
    });
    defer r.deinit(gpa);
    try expectKilledBy(&r, .TERM);
    const out = r.out.items;
    // The terminal restored; no summary, and no resume state (the loop
    // never got to serialize).
    const leave = try r.leaveAt();
    try testing.expectError(error.NoSummary, summaryFrames(out, leave));
    try testing.expect(!sd.exists(resume_file));
}

/// The test core's frame counter, as stored in its SRAM file.
fn sramFrames(sd: *SavesDir) !u32 {
    var buf: [16]u8 = undefined;
    const got = try sd.tmp.dir.readFile(testing.io, sram_file, &buf);
    if (got.len < 4) return error.ShortSram;
    return testcore.sramFrames(got);
}

test "play: SRAM persists across runs, and the game's frame counter continues from it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var sd: SavesDir = try .init(gpa);
    defer sd.deinit(gpa);
    // No resume state, so only SRAM carries the counter over.
    const args: []const [:0]const u8 = &.{ "--saves.dir", sd.path, "--saves.resume", "false", "--duration", "0.5" };
    var first = try runPlay(gpa, args, &.{});
    defer first.deinit(gpa);
    try first.expectExit(0);
    const f1 = try summaryFrames(first.out.items, 0);
    try testing.expectEqual(f1, try sramFrames(&sd));
    try expectContains(first.log_text, "info(saves): no saves/other/testcore.srm yet");

    var second = try runPlay(gpa, args, &.{});
    defer second.deinit(gpa);
    try second.expectExit(0);
    const f2 = try summaryFrames(second.out.items, 0);
    try expectContains(second.log_text, std.fmt.comptimePrint("info(saves): loaded saves/other/testcore.srm ({d} bytes)", .{testcore.sram_size}));
    try testing.expectEqual(f1 + f2, try sramFrames(&sd));
    // The first write of the session kept what was on disk.
    try testing.expect(sd.exists("saves/other/testcore.srm.bak"));
}

test "play: slots, quick keys and named states survive a restart; Ctrl-C twice quits and the game resumes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var sd: SavesDir = try .init(gpa);
    defer sd.deinit(gpa);
    // Game input is disabled (nothing answers detection), so play starts
    // in TUI mode, which then doesn't pause, and keys arrive in legacy
    // form: Ctrl-S is 0x13, Ctrl-L 0x0c.
    const wrote = "info(saves): wrote states/other/testcore/";
    var first = try runPlay(gpa, &.{ "--saves.dir", sd.path }, &.{
        // Space s 3: slot 3.
        .{ .bytes = " ", .log = "warning(input): game input disabled" },
        .{ .bytes = "s", .log = "info(input): menu opened" },
        .{ .bytes = "3", .log = "info(input): save_menu opened" },
        // The quick save key.
        .{ .bytes = "\x13", .log = wrote ++ "slot3.state (" },
        // Space s e: the explorer, its prompt focused; save as "boss".
        .{ .bytes = " ", .log = wrote ++ "quick.state (" },
        .{ .bytes = "s", .log = "info(input): menu opened" },
        .{ .bytes = "e", .log = "info(input): save_menu opened" },
        .{ .bytes = "boss\r", .log = "info(play): saves: save explorer opened" },
        // Ctrl-C twice quits: the game resumes next time.
        .{ .bytes = "\x03", .log = wrote ++ "named/boss.state (" },
        .{ .bytes = "\x03", .log = "info(input): Ctrl-C: press it again to quit" },
    });
    defer first.deinit(gpa);
    try first.expectExit(0);
    try expectContains(first.log_text, "info(input): quit confirmed (second Ctrl-C)");
    try expectContains(first.log_text, wrote ++ "resume.state (");
    try expectContains(first.log_text, "info(saves): wrote " ++ sram_file ++ " (");
    for ([_][]const u8{ "slot3.state", "quick.state", "named/boss.state" }) |f| {
        var buf: [128]u8 = undefined;
        try testing.expect(sd.exists(try std.mem.print(&buf, "states/other/testcore/{s}", .{f})));
    }

    const loaded = "info(saves): load ";
    var second = try runPlay(gpa, &.{ "--saves.dir", sd.path }, &.{
        // Resumed where it quit; then Space l 3.
        .{ .bytes = " ", .log = loaded ++ "resume: loaded states/other/testcore/resume.state (" },
        .{ .bytes = "l", .log = "info(input): menu opened" },
        .{ .bytes = "3", .log = "info(input): load_menu opened" },
        // The quick load key.
        .{ .bytes = "\x0c", .log = loaded ++ "slot 3: loaded " },
        // Space l e: the explorer's list, "boss" selected; Enter loads it.
        .{ .bytes = " ", .log = loaded ++ "quick: loaded " },
        .{ .bytes = "l", .log = "info(input): menu opened" },
        .{ .bytes = "e", .log = "info(input): load_menu opened" },
        .{ .bytes = "\r", .log = "info(play): saves: load explorer opened" },
        // Space q q quits.
        .{ .bytes = " ", .log = loaded ++ "'boss': loaded " },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer second.deinit(gpa);
    try second.expectExit(0);
    try expectContains(second.log_text, "info(input): quit (the game resumes next time)");
    // The resume state stayed until this quit replaced it, keeping the
    // old one.
    try testing.expect(sd.exists(resume_file));
    try testing.expect(sd.exists(resume_file ++ ".bak"));
    // The game's menu offers the state items.
    try expectContains(second.out.items, "save state");
    try expectContains(second.out.items, "load state");
}

/// A step's act: `f` on the test's runtime directory.
fn act(in: *const Instances, comptime f: fn (in: *const Instances) anyerror!void) pty.Act {
    return .{ .ctx = in, .func = struct {
        fn call(ctx: *const anyopaque) anyerror!void {
            return f(@ptrCast(@alignCast(ctx)));
        }
    }.call };
}

fn listedAndPaused(in: *const Instances) !void {
    const listed = try in.run(&.{ "ls", "--json" });
    defer listed.deinit();
    try expectContains(listed.stdout, "\"kind\": \"play\"");
    try expectContains(listed.stdout, "\"paused\": false");
    try in.expectCtl(&.{ "info", "--json" }, 0, "\"covered\":false");
    try in.expectCtl(&.{"pause"}, 0, "");
    try in.expectCtl(&.{ "info", "--json" }, 0, "\"paused\":true");
    try in.expectCtl(&.{ "step", "3" }, 0, "");
}

fn coveredAnswers(in: *const Instances) !void {
    try in.expectCtl(&.{ "info", "--json" }, 0, "\"covered\":true");
    try in.expectCtl(&.{ "step", "1" }, 1, "covered");
    try in.expectCtl(&.{"resume"}, 1, "covered");
    // Answered once written, though the game isn't ticked.
    try in.expectCtl(&.{ "save-state", "4" }, 0, "slot4.state");
}

fn coveredPause(in: *const Instances) !void {
    try coveredAnswers(in);
    try in.expectCtl(&.{"pause"}, 0, "");
}

fn resumed(in: *const Instances) !void {
    try in.expectCtl(&.{ "info", "--json" }, 0, "\"covered\":false");
    try in.expectCtl(&.{ "info", "--json" }, 0, "\"paused\":true");
    try in.expectCtl(&.{"resume"}, 0, "");
    try in.expectCtl(&.{ "info", "--json" }, 0, "\"paused\":false");
}

fn killed(in: *const Instances) !void {
    try in.expectCtl(&.{"kill"}, 0, "");
}

test "play: an instance that ls lists and ctl drives, also behind the controls screen and the explorer" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var sd: SavesDir = try .init(gpa);
    defer sd.deinit(gpa);
    var in: Instances = try .init();
    defer in.deinit();
    const env = try gpa.printSentinel("TEMUI_RUNTIME_DIR={s}", .{in.path}, 0);
    defer gpa.free(env);
    // `legacy`: game mode without detection. The one-second stats come
    // once it runs.
    var r = try runPlayEnv(gpa, &.{env}, false, &.{ "--saves.dir", sd.path, "--keyboard", "legacy" }, &.{
        .{ .bytes = "", .log = "info(play): stats: ", .act = act(&in, listedAndPaused) },
        // The status line says so. Then the controls screen, whose close
        // leaves the game paused.
        .{ .bytes = " ", .out = "(p)" },
        .{ .bytes = "c", .log = "info(input): menu opened" },
        .{ .bytes = "", .log = "info(controls): controls opened from game_mode", .act = act(&in, coveredAnswers) },
        .{ .bytes = "h\x1b" },
        .{ .bytes = "", .log = "info(controls): controls closed: back to game_mode\n", .act = act(&in, resumed) },
        // Paused while the explorer is over the running game: it stays so.
        .{ .bytes = " " },
        .{ .bytes = "l", .log = "info(input): menu opened" },
        .{ .bytes = "e", .log = "info(input): load_menu opened" },
        .{ .bytes = "", .log = "info(play): saves: load explorer opened: game paused", .act = act(&in, coveredPause) },
        .{ .bytes = "\x1b" },
        .{ .bytes = "", .log = "info(play): saves: explorer closed\n", .act = act(&in, resumed) },
        // A graceful quit.
        .{ .bytes = " " },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    try expectContains(r.log_text, ": gone (quit, frame ");
    try in.expectNoFiles();
    try sd.expectSaved(&r);
    _ = try summaryFrames(r.out.items, try r.leaveAt());
}

/// `play` and two detached runs, as `ls` sees them.
const Trio = struct {
    in: *const Instances,
    ids: [2][]const u8,
    /// Each one's frame when it was paused.
    frames: [3]i64 = undefined,

    const Want = struct {
        /// As `ls --json` has them, `play` first.
        speeds: [3][]const u8 = .{ "1", "1", "1" },
        paused: bool,
        /// Frames since `frames` was taken.
        stepped: ?i64 = null,
    };

    fn act(t: *Trio, comptime want: Want) pty.Act {
        return .{ .ctx = t, .func = struct {
            fn call(ctx: *const anyopaque) anyerror!void {
                const trio: *Trio = @ptrCast(@alignCast(@constCast(ctx)));
                const d: wait.Deadline = .start(testing.io, "the three to be as wanted");
                while (!try trio.is(want)) try d.tick();
            }
        }.call };
    }

    fn is(t: *Trio, want: Want) !bool {
        const listed = try t.in.run(&.{ "ls", "--json" });
        defer listed.deinit();
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, listed.stdout, .{});
        defer parsed.deinit();
        try testing.expectEqual(3, parsed.value.array.items.len);
        var frames: [3]i64 = undefined;
        for (parsed.value.array.items) |item| {
            const o = item.object;
            // Too busy to answer: asked again.
            if (!std.mem.eql(u8, o.get("status").?.string, "ok")) return false;
            const id = o.get("id").?.string;
            const i: usize = for (t.ids, 1..) |known, n| {
                if (std.mem.eql(u8, known, id)) break n;
            } else 0;
            frames[i] = o.get("frame").?.integer;
            if (o.get("paused").?.bool != want.paused) return false;
            var buf: [32]u8 = undefined;
            const speed = switch (o.get("speed").?) {
                .string => |text| text,
                .integer => |n| try std.mem.print(&buf, "{d}", .{n}),
                .float => |x| try std.mem.print(&buf, "{d}", .{x}),
                else => return error.TestUnexpectedResult,
            };
            if (!std.mem.eql(u8, speed, want.speeds[i])) return false;
        }
        const n = want.stepped orelse {
            t.frames = frames;
            return true;
        };
        for (t.frames, frames) |before, now| if (now != before + n) return false;
        return true;
    }
};

test "play: the sync menu drives play and two detached runs, each from its own speed, and stays open" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const env = try gpa.printSentinel("TEMUI_RUNTIME_DIR={s}", .{in.path}, 0);
    defer gpa.free(env);
    var err: std.Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    const rom = @import("test_options").testcore_rom;
    const unthrottled = (try in.detached(&.{ "--rom", rom, "--speed", "max" }, &err.writer)).id;
    const slow = (try in.detached(&.{ "--rom", rom, "--speed", "0.5" }, &err.writer)).id;
    var trio: Trio = .{ .in = &in, .ids = .{ &unthrottled, &slow } };

    var r = try runPlayEnv(gpa, &.{env}, false, &.{ "--keyboard", "legacy" }, &.{
        .{ .bytes = " ", .log = "info(play): stats: " },
        .{ .bytes = "f", .log = "info(input): menu opened" },
        .{ .bytes = "s", .log = "info(input): framerate_menu opened" },
        // Opened once; every key below finds it still open.
        .{ .bytes = "-", .log = "info(input): sync_menu opened", .act = trio.act(.{ .paused = false, .speeds = .{ "0.5", "8", "0.25" } }) },
        .{ .bytes = "=", .act = trio.act(.{ .paused = false, .speeds = .{ "1", "max", "0.5" } }) },
        .{ .bytes = "0", .act = trio.act(.{ .paused = false }) },
        .{ .bytes = "p", .act = trio.act(.{ .paused = true }) },
        .{ .bytes = "...", .act = trio.act(.{ .paused = true, .stepped = 3 }) },
        .{ .bytes = "p", .act = trio.act(.{ .paused = false }) },
        // Back through the framerate menu, whose keys are for `play` alone.
        .{ .bytes = " -", .act = trio.act(.{ .paused = false, .speeds = .{ "0.5", "1", "1" } }) },
        .{ .bytes = " " },
        .{ .bytes = " " },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    try expectContains(r.log_text, "info(play): Sync: paused 3 instances\n");
    try expectContains(r.out.items, "sync every instance");
}

test "play: kill quits as the player would" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var sd: SavesDir = try .init(gpa);
    defer sd.deinit(gpa);
    var in: Instances = try .init();
    defer in.deinit();
    const env = try gpa.printSentinel("TEMUI_RUNTIME_DIR={s}", .{in.path}, 0);
    defer gpa.free(env);
    var r = try runPlayEnv(gpa, &.{env}, false, &.{ "--saves.dir", sd.path }, &.{
        .{ .bytes = "", .log = "info(play): stats: ", .act = act(&in, killed) },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    try expectContains(r.log_text, ": gone (kill, frame ");
    try in.expectNoFiles();
    try sd.expectSaved(&r);
    _ = try summaryFrames(r.out.items, try r.leaveAt());
}

test "play: without a usable runtime directory it says so and plays on" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var r = try runPlayEnv(gpa, &.{"TEMUI_RUNTIME_DIR=not/absolute"}, false, &.{ "--duration", "1.5" }, &.{});
    defer r.deinit(gpa);
    try r.expectExit(0);
    try expectContains(r.log_text, "warning(play): no control socket: TEMUI_RUNTIME_DIR must be an absolute path");
    try expectContains(r.out.items, "No control socket");
    try expectContains(r.log_text, "info(play): stats: emu ");
}

/// Runs `temui run --headless` on the test core for one frame on a pty,
/// with `extra` arguments.
fn runRun(gpa: std.mem.Allocator, sd: *const SavesDir, extra: []const [:0]const u8) !Run {
    const o = @import("test_options");
    const log_path = try std.Io.Dir.path.joinZ(gpa, &.{ sd.path, "run.log" });
    defer gpa.free(log_path);
    const rom = try gpa.dupeSentinel(u8, o.testcore_rom, 0);
    defer gpa.free(rom);
    const core = try gpa.dupeSentinel(u8, o.test_core_path, 0);
    defer gpa.free(core);
    var args: std.ArrayList([:0]const u8) = .empty;
    defer args.deinit(gpa);
    try args.appendSlice(gpa, &.{ "run", "--headless", "--rom", rom, "--core", core, "--frames", "1", "--log-file", log_path, "--no-config", "--saves.dir", sd.path });
    try args.appendSlice(gpa, extra);
    return runTemui(gpa, .{ .args = args.items, .log_path = log_path }, &.{});
}

test "--state: a bad value exits 2, a missing state 1, before the terminal; a refused one 1, after restoring it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var sd: SavesDir = try .init(gpa);
    defer sd.deinit(gpa);
    try sd.tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.state", .data = "not a state" });
    const bad = try std.Io.Dir.path.joinZ(gpa, &.{ sd.path, "bad.state" });
    defer gpa.free(bad);

    for ([_]struct { []const [:0]const u8, u8, []const u8 }{
        .{ &.{ "--state", "saves/a.state" }, 2, "'saves/a.state' is a relative path; use an absolute path or a state name" },
        // The child has no HOME, so ~ can't expand.
        .{ &.{ "--state", "~/a.state" }, 2, "'~/a.state' is a relative path (no home directory for ~)" },
        .{ &.{ "--state", "3" }, 1, "temui: slot 3 is empty (no " },
        .{ &.{ "--state", "boss" }, 1, "temui: no state named 'boss' (no " },
        .{ &.{ "--state", bad }, 1, "bad.state: not a temui save state" },
    }) |case| {
        var r = try runRun(gpa, &sd, case[0]);
        defer r.deinit(gpa);
        try r.expectExit(case[1]);
        try expectContains(r.out.items, case[2]);
    }
    {
        var r = try runRun(gpa, &sd, &.{ "--state", "3" });
        defer r.deinit(gpa);
        try expectContains(r.out.items, "/states/other/testcore/slot3.state)");
    }

    // `play`: a missing state is found before the terminal is touched.
    {
        var r = try runPlay(gpa, &.{ "--saves.dir", sd.path, "--state", "quick" }, &.{});
        defer r.deinit(gpa);
        try r.expectExit(1);
        try expectContains(r.out.items, "temui: no quick save (no ");
        try testing.expect(std.mem.findScalar(u8, r.out.items, 0x1b) == null);
    }
    // A refused one needs the core, loaded after the terminal: restored
    // first, then the message.
    {
        var r = try runPlay(gpa, &.{ "--saves.dir", sd.path, "--state", bad }, &.{});
        defer r.deinit(gpa);
        try r.expectExit(1);
        const leave = try r.leaveAt();
        try expectContains(r.out.items[leave..], "bad.state: not a temui save state");
        try testing.expect(!sd.exists(resume_file));
    }
}
