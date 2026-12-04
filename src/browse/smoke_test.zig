//! End-to-end smoke tests for bare `temui`, the ROM browser (POSIX), on a
//! pseudo-terminal as `play`'s are (`play/smoke_test.zig`). Each runs in a
//! seeded tmp tree with its own state directory. Nothing answers detection,
//! so game input is disabled and keys arrive in legacy form.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const paths = @import("../paths.zig");
const state = @import("state.zig");
const smoke = @import("../play/smoke_test.zig");

const Step = smoke.Step;
const expectContains = smoke.expectContains;

/// A tmp tree:
///   roms/alpha/        roms/beta/inner.sfc
///   roms/mario.nes     roms/zelda.sfc     roms/readme.txt
/// plus `home/` and `state/` for the child's `HOME` and `XDG_STATE_HOME`.
const Tree = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    roms: [:0]u8,
    log_path: [:0]u8,
    env: [3][:0]u8,

    fn init(gpa: std.mem.Allocator) !Tree {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const io = testing.io;
        try tmp.dir.createDirPath(io, "roms/alpha");
        try tmp.dir.createDirPath(io, "roms/beta");
        try tmp.dir.createDirPath(io, "home");
        try tmp.dir.createDirPath(io, "state");
        for ([_][]const u8{ "roms/beta/inner.sfc", "roms/mario.nes", "roms/zelda.sfc", "roms/readme.txt" }) |f|
            try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "" });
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

    /// Writes a state file naming `dir`, where the child will look for it.
    fn saveState(t: *Tree, gpa: std.mem.Allocator, dir: []const u8) !void {
        const home = try std.fmt.allocPrint(gpa, "{s}/home", .{t.root});
        defer gpa.free(home);
        const xdg = try std.fmt.allocPrint(gpa, "{s}/state", .{t.root});
        defer gpa.free(xdg);
        const sd = try paths.stateDir(gpa, builtin.os.tag, .{ .home = home, .xdg_state_home = xdg });
        defer gpa.free(sd);
        try std.Io.Dir.cwd().createDirPath(testing.io, sd);
        var d = try std.Io.Dir.cwd().openDir(testing.io, sd, .{});
        defer d.close(testing.io);
        try state.save(testing.io, gpa, d, dir);
    }

    /// Runs bare `temui` in `roms/`.
    fn run(t: *Tree, gpa: std.mem.Allocator, script: []const Step) !smoke.Run {
        const args = [_][:0]const u8{ "--renderer", "ascii", "--verbose", "--log-file", t.log_path };
        const env = [_][:0]const u8{ t.env[0], t.env[1], t.env[2] };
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
        .{ .after_ms = 400, .bytes = "j" },
        .{ .after_ms = 150, .bytes = "l" },
        .{ .after_ms = 150, .bytes = "h" },
        .{ .after_ms = 150, .bytes = "l" },
        .{ .after_ms = 150, .bytes = "h" },
        // Search: a kept filter, then Esc clears it.
        .{ .after_ms = 150, .bytes = "/zel" },
        .{ .after_ms = 150, .bytes = "\r" },
        .{ .after_ms = 150, .bytes = "\x1b" },
        // The path prompt: `al` Tab completes to `alpha/`, Enter goes there.
        .{ .after_ms = 300, .bytes = ":al" },
        .{ .after_ms = 150, .bytes = "\t" },
        .{ .after_ms = 300, .bytes = "\r" },
        // Space q Enter.
        .{ .after_ms = 300, .bytes = " " },
        .{ .after_ms = 150, .bytes = "q" },
        .{ .after_ms = 150, .bytes = "\r" },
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
    try expectContains(log_text, try std.fmt.bufPrint(&buf, "info(app): no saved directory: starting in the working directory {s}\n", .{t.roms}));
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
    try t.saveState(gpa, gone);

    var r = try t.run(gpa, &.{
        .{ .after_ms = 400, .bytes = " " },
        .{ .after_ms = 150, .bytes = "q" },
        .{ .after_ms = 150, .bytes = "\r" },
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
