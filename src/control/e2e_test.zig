const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;
const client = @import("client.zig");
const process = @import("process.zig");
const proto = @import("proto.zig");
const AutoSave = @import("../saves/AutoSave.zig");
const registry = @import("registry.zig");
const frame_shm = @import("frame_shm.zig");
const Instances = @import("../testing/Instances.zig");
const pty = @import("../testing/pty.zig");
const wait = @import("../testing/wait.zig");
const testcore = @import("testcore_spec");
const test_options = @import("test_options");

const rom = test_options.testcore_rom;
const is_windows = builtin.os.tag == .windows;

const Session = struct {
    conn: client.Conn,
    arena_state: std.heap.ArenaAllocator = .init(testing.allocator),

    fn open(in: *const Instances, id: registry.Id) !Session {
        var l = try in.list();
        defer l.deinit();
        for (l.entries) |*e| {
            if (std.mem.eql(u8, &e.id, &id)) return .{ .conn = try .open(testing.allocator, &e.meta, wait.default_timeout) };
        }
        return error.NotListed;
    }

    fn close(s: *Session) void {
        s.conn.close();
        s.arena_state.deinit();
    }

    fn ok(s: *Session, comptime cmd: proto.Command, args: @FieldType(proto.Args, @tagName(cmd))) !@FieldType(proto.Result, @tagName(cmd)) {
        switch (try s.conn.call(cmd, s.arena_state.allocator(), args)) {
            .ok => |r| return r,
            .failed => |f| {
                std.debug.print("{t}: {s}: {s}\n", .{ cmd, f.code, f.message });
                return error.TestUnexpectedResult;
            },
        }
    }

    fn refused(s: *Session, comptime cmd: proto.Command, args: @FieldType(proto.Args, @tagName(cmd))) !proto.ErrorCode {
        return switch (try s.conn.call(cmd, s.arena_state.allocator(), args)) {
            .ok => error.TestUnexpectedResult,
            .failed => |f| f.known() orelse error.TestUnexpectedResult,
        };
    }

    fn ram(s: *Session, space: proto.Space, addr: u64, len: u64) ![]const u8 {
        return (try s.ok(.read_ram, .{ .space = @tagName(space), .addr = addr, .len = len })).data.bytes;
    }

    fn exit(s: *Session) !proto.Exit {
        var last: ?proto.Exit = null;
        while (try s.conn.line()) |l| {
            last = switch (try proto.parseMessage(s.arena_state.allocator(), l)) {
                .event => |e| if (e == .exit) e.exit else null,
                else => null,
            };
        }
        return last orelse error.NoExitEvent;
    }

    fn kill(s: *Session) !void {
        _ = try s.ok(.kill, .{ .force = true });
        while (try s.conn.line()) |_| {}
    }
};

const Input = struct { port: u32, frame: u64, buttons: proto.Buttons };

const script_frames = 1000;
const checkpoints = [_]u64{ 1, 60, 333, 777, script_frames };

fn heldAt(inputs: []const Input, port: u32, frame: u64) u16 {
    var from: u64 = 0;
    var mask: u16 = 0;
    for (inputs) |i| {
        if (i.port != port or i.frame > frame or i.frame < from) continue;
        from = i.frame;
        mask = 0;
        for (i.buttons.down, 0..) |down, bit| mask |= @as(u16, @intFromBool(down)) << @intCast(bit);
    }
    return mask;
}

fn runScript(in: *const Instances, inputs: []const Input, stride: u64) ![]u8 {
    const gpa = testing.allocator;
    const id = try in.start(&.{ "--rom", rom, "--paused" });
    var s: Session = try .open(in, id);
    defer s.close();
    for (inputs) |i| _ = try s.ok(.set_input, .{ .port = i.port, .buttons = i.buttons, .frame = i.frame });

    var dir = try Io.Dir.cwd().openDir(testing.io, in.path, .{});
    defer dir.close(testing.io);
    var shm: frame_shm.Reader = try .open(testing.io, dir, &registry.nameOf(id, .frame));
    defer shm.close();
    var pixels: std.ArrayList(u8) = .empty;
    defer pixels.deinit(gpa);

    var seen: std.ArrayList(u8) = .empty;
    errdefer seen.deinit(gpa);
    var at: u64 = 0;
    for (checkpoints) |stop| {
        while (at < stop) at = (try s.ok(.step, .{ .n = @intCast(@min(stride, stop - at)) })).frame;
        try testing.expectEqual(stop, at);
        const g = (try s.ok(.grab_frame, .{})).shm;
        const f = try shm.read(gpa, &pixels, g.slot, g.seq);
        try testing.expectEqual(stop, f.number);
        try seen.appendSlice(gpa, f.image.rgb);

        const sram = try s.ram(.save_ram, 0, testcore.sram_size);
        try testing.expectEqual(stop, testcore.sramFrames(sram));
        for ([_]u1{ 0, 1 }) |port| try testing.expectEqual(heldAt(inputs, port, stop), testcore.sramButtons(sram, port));
        try seen.appendSlice(gpa, sram);
        try seen.appendSlice(gpa, try s.ram(.system_ram, 0, testcore.ram_size));
        _ = try s.ok(.write_ram, .{ .space = "system_ram", .addr = 0, .data = .{ .bytes = &.{@truncate(stop)} } });
    }
    try s.kill();
    return seen.toOwnedSlice(gpa);
}

test "e2e: the same inputs by frame number give the same frames and memory, however they are stepped" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    var prng: std.Random.DefaultPrng = .init(12);
    const random = prng.random();
    var inputs: [300]Input = undefined;
    for (&inputs) |*i| {
        i.* = .{ .port = random.uintLessThan(u32, 2), .frame = random.intRangeAtMost(u64, 1, script_frames), .buttons = .{} };
        for (&i.buttons.down) |*down| down.* = random.boolean();
    }
    const first = try runScript(&in, &inputs, script_frames);
    defer testing.allocator.free(first);
    for ([_]u64{ script_frames, 7 }) |stride| {
        const again = try runScript(&in, &inputs, stride);
        defer testing.allocator.free(again);
        try testing.expect(std.mem.eql(u8, first, again));
    }
    try in.expectNoFiles();
}

fn countFiles(in: *const Instances, id: *const registry.Id) !usize {
    var dir = try Io.Dir.cwd().openDir(testing.io, in.path, .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(testing.io)) |e| n += @intFromBool(std.mem.startsWith(u8, e.name, id));
    return n;
}

fn waitLs(in: *const Instances, id: *const registry.Id, part: ?[]const u8) !void {
    const d: wait.Deadline = .start(testing.io, "ls to show it");
    while (true) {
        const r = try in.run(&.{"ls"});
        defer r.deinit();
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
        var lines = std.mem.splitScalar(u8, r.stdout, '\n');
        const line: ?[]const u8 = while (lines.next()) |l| {
            if (std.mem.startsWith(u8, l, id)) break l;
        } else null;
        if (part) |p| {
            if (line) |l| if (std.mem.find(u8, l, p) != null) return;
        } else if (line == null) return testing.expectEqual(0, countFiles(in, id));
        d.tick() catch |err| {
            std.debug.print("{s}: wanted {s} in:\n{s}\n", .{ id, part orelse "nothing", r.stdout });
            return err;
        };
    }
}

fn pidOf(in: *const Instances, id: *const registry.Id) !u32 {
    var l = try in.list();
    defer l.deinit();
    for (l.entries) |e| if (std.mem.eql(u8, &e.id, id)) return e.meta.pid;
    return error.NotListed;
}

fn killHard(pid: u32) !void {
    if (!is_windows) return testing.expectEqual(0, std.c.kill(@intCast(pid), .KILL));
    const h = OpenProcess(PROCESS_TERMINATE, .FALSE, pid) orelse return error.NoSuchProcess;
    defer std.os.windows.CloseHandle(h);
    try testing.expect(TerminateProcess(h, 1) != .FALSE);
}

const win = std.os.windows;
const PROCESS_TERMINATE = 1;
extern "kernel32" fn OpenProcess(access: win.DWORD, inherit: win.BOOL, pid: win.DWORD) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn TerminateProcess(h: win.HANDLE, code: win.UINT) callconv(.winapi) win.BOOL;

fn comeAndGo(in: *const Instances, already: usize) !void {
    const graceful = try in.start(&.{ "--rom", rom, "--speed", "1", "--name", "graceful" });
    const cut_short = try in.start(&.{ "--rom", rom, "--speed", "1", "--name", "cut-short" });
    var child = try in.spawn(&.{ "run", "--headless", "--rom", rom, "--paused", "--frames", "50", "--name", "batch" });
    defer child.kill(testing.io);
    const batch: registry.Id = id: {
        const d: wait.Deadline = .start(testing.io, "the foreground run to be listed");
        while (true) : (try d.tick()) {
            var l = try in.list();
            defer l.deinit();
            for (l.entries) |e| if (std.mem.eql(u8, e.meta.name orelse "", "batch")) break :id e.id;
        }
    };
    {
        var l = try in.list();
        defer l.deinit();
        try testing.expectEqual(already + 3, l.entries.len);
    }
    try waitLs(in, &graceful, " run (detached) ");
    try waitLs(in, &cut_short, " running ");
    try waitLs(in, &batch, " 0/50 (0%) ");

    var s: Session = try .open(in, batch);
    defer s.close();
    _ = try s.ok(.step, .{ .n = 20 });
    try waitLs(in, &batch, " 20/50 (40%) ");

    try in.expectRun(&.{ "ctl", "graceful", "speed", "max" }, 0, "speed max\n", "");
    {
        var g: Session = try .open(in, graceful);
        defer g.close();
        try g.kill();
    }
    try waitLs(in, &graceful, null);

    try testing.expectEqual(4, countFiles(in, &cut_short));
    try killHard(try pidOf(in, &cut_short));
    try waitLs(in, &cut_short, null);

    _ = try s.ok(.step, .{ .n = 30 });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(testing.io));
    try waitLs(in, &batch, null);

    var l = try in.list();
    defer l.deinit();
    try testing.expectEqual(already, l.entries.len);
}

test "e2e: ls follows runs that are killed, cut short or finish" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    try comeAndGo(&in, 0);
    try in.expectNoFiles();
}

fn besidePlay(ctx: *const anyopaque) anyerror!void {
    const in: *const Instances = @ptrCast(@alignCast(ctx));
    const id: registry.Id = id: {
        var l = try in.list();
        defer l.deinit();
        try testing.expectEqual(1, l.entries.len);
        break :id l.entries[0].id;
    };
    try waitLs(in, &id, " play ");
    try comeAndGo(in, 1);
    try waitLs(in, &id, " play ");
}

test "e2e: ls lists play among runs that come and go" {
    if (is_windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const env = try gpa.printSentinel("TEMUI_RUNTIME_DIR={s}", .{in.path}, 0);
    defer gpa.free(env);
    const log_path = try gpa.printSentinel("{s}/play.log", .{Io.Dir.path.dirname(in.path).?}, 0);
    defer gpa.free(log_path);
    const rom_z = try gpa.dupeSentinel(u8, rom, 0);
    defer gpa.free(rom_z);
    const core = try gpa.dupeSentinel(u8, test_options.test_core_path, 0);
    defer gpa.free(core);
    var r = try pty.runTemui(gpa, .{
        .args = &.{ "play", rom_z, "--core", core, "--renderer", "ascii", "--keyboard", "legacy", "--no-audio", "--no-config", "--log-file", log_path },
        .log_path = log_path,
        .env = &.{env},
    }, &.{
        .{ .bytes = "", .log = "info(play): stats: ", .act = .{ .ctx = &in, .func = besidePlay } },
        .{ .bytes = " " },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    try in.expectNoFiles();
}

test "e2e: a client watching a --frames run hears that it finished" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    var s: Session = try .open(&in, try in.start(&.{ "--rom", rom, "--paused", "--frames", "500" }));
    defer s.close();
    _ = try s.ok(.attach, .{ .fps = 60 });
    _ = try s.ok(.@"resume", .{});
    try testing.expectEqual(proto.Exit{ .reason = .frame_limit, .frame = 500 }, try s.exit());
    try in.expectNone();
}

test "e2e: a run someone else watches is killed only by force" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--rom", rom, "--paused" });
    var viewer: Session = try .open(&in, id);
    defer viewer.close();
    var owner: Session = try .open(&in, id);
    defer owner.close();
    try testing.expectEqual(0, (try owner.ok(.info, .{})).viewers);
    _ = try viewer.ok(.attach, .{ .fps = 1 });
    _ = try owner.ok(.attach, .{ .fps = 1 });
    const info = try owner.ok(.info, .{});
    try testing.expectEqual(2, info.viewers);
    try testing.expect(info.you_attached);
    try testing.expectEqual(proto.ErrorCode.in_use, try owner.refused(.kill, .{}));
    _ = try owner.ok(.step, .{ .n = 3 });
    _ = try owner.ok(.kill, .{ .force = true });
    for ([_]*Session{ &viewer, &owner }) |s| try testing.expectEqual(proto.Exit{ .reason = .kill, .frame = 3 }, try s.exit());
    try in.expectNone();
}

test "e2e: a process that is ended from outside leaves an entry that the next look sweeps" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--rom", rom, "--paused" });
    var dir = try Io.Dir.cwd().openDir(testing.io, in.path, .{ .iterate = true });
    defer dir.close(testing.io);
    try testing.expect(try registry.isLive(testing.allocator, testing.io, dir, id, wait.default_timeout));
    try process.end(try pidOf(&in, &id));
    const d: wait.Deadline = .start(testing.io, "the process to end");
    while (try registry.isLive(testing.allocator, testing.io, dir, id, wait.default_timeout)) try d.tick();
    try in.expectNoFiles();
}

fn waitForButtons(s: *Session, want: u16) !void {
    const d: wait.Deadline = .start(testing.io, "the core to see the buttons");
    while (testcore.sramButtons(try s.ram(.save_ram, 0, testcore.sram_size), 0) != want) try d.tick();
}

test "e2e: a player's client that is killed lets go of its button, and the session plays on" {
    const io = testing.io;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    var s: Session = try .open(&in, try in.start(&.{ "--rom", rom, "--playable", "--name", "game" }));
    defer s.close();
    try testing.expectEqual(1, (try s.ok(.join, .{})).clients);
    _ = try s.ok(.hold, .{ .port = 0, .buttons = .of(&.{.b}) });
    const mine = heldAt(&.{.{ .port = 0, .frame = 0, .buttons = .of(&.{.b}) }}, 0, 0);
    const both = heldAt(&.{.{ .port = 0, .frame = 0, .buttons = .of(&.{ .a, .b }) }}, 0, 0);

    var other = try in.spawnPiped(&.{ "ctl", "game", "raw" }, .pipe);
    defer other.kill(io);
    try other.stdin.?.writeStreamingAll(io, "{\"id\":1,\"cmd\":\"join\"}\n{\"id\":2,\"cmd\":\"hold\",\"port\":0,\"buttons\":[\"a\"]}\n");
    try waitForButtons(&s, both);
    if (is_windows) other.kill(io) else {
        try killHard(@intCast(other.id.?));
        _ = try other.wait(io);
    }
    try waitForButtons(&s, mine);

    const now = try s.ok(.info, .{});
    try testing.expect(!now.paused);
    const d: wait.Deadline = .start(io, "the session to go on");
    while ((try s.ok(.info, .{})).frame <= now.frame) try d.tick();
    const left = try s.ok(.leave, .{ .end = true });
    try testing.expect(left.ended and left.clients == 0);
    while (try s.conn.line()) |_| {}
    try in.expectNoFiles();
}

fn waitForSound(s: *Session, place: proto.Status.SoundPlace) !void {
    const d: wait.Deadline = .start(testing.io, "the sound to change hands");
    while (try s.conn.line()) |l| {
        switch (try proto.parseMessage(s.arena_state.allocator(), l)) {
            .event => |e| if (e == .status and e.status.sound == place) return,
            else => {},
        }
        if (d.expired()) return error.TestTimeout;
    }
    return error.Disconnected;
}

fn waitForSamples(s: *Session) !u64 {
    const d: wait.Deadline = .start(testing.io, "samples");
    while (try s.conn.line()) |l| {
        switch (try proto.parseMessage(s.arena_state.allocator(), l)) {
            .event => |e| if (e == .audio) return e.audio.position,
            else => {},
        }
        if (d.expired()) return error.TestTimeout;
    }
    return error.Disconnected;
}

test "e2e: the sound goes to a second client, and back when that is killed" {
    const io = testing.io;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    var s: Session = try .open(&in, try in.start(&.{ "--rom", rom, "--playable", "--name", "game" }));
    defer s.close();
    _ = try s.ok(.join, .{});
    try testing.expectEqual(testcore.sample_rate, (try s.ok(.listen, .{ .on = true })).sample_rate.?);
    const first = try waitForSamples(&s);

    var other = try in.spawnPiped(&.{ "ctl", "game", "raw" }, .pipe);
    defer other.kill(io);
    try other.stdin.?.writeStreamingAll(io, "{\"id\":1,\"cmd\":\"join\"}\n{\"id\":2,\"cmd\":\"listen\",\"on\":true}\n");
    try waitForSound(&s, .elsewhere);
    if (is_windows) other.kill(io) else {
        try killHard(@intCast(other.id.?));
        _ = try other.wait(io);
    }
    try waitForSound(&s, .here);
    try testing.expect(try waitForSamples(&s) > first);
    _ = try s.ok(.leave, .{ .end = true });
    while (try s.conn.line()) |_| {}
    try in.expectNoFiles();
}

test "e2e: a run keeps its saves with --persist, and resumes only when asked" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const saves = try Io.Dir.path.join(testing.allocator, &.{ Io.Dir.path.dirname(in.path).?, "saves" });
    defer testing.allocator.free(saves);
    const base = [_][]const u8{ "--rom", rom, "--paused", "--saves.dir", saves };
    const in_state = 0x41;

    {
        var s: Session = try .open(&in, try in.start(&base));
        defer s.close();
        _ = try s.ok(.step, .{ .n = 5 });
        try testing.expectEqual(proto.ErrorCode.no_save_dir, try s.refused(.save_state, .{ .slot = .{ .n = 1 } }));
        try testing.expectEqual(null, (try s.ok(.info, .{})).persist);
        try s.kill();
        try testing.expectError(error.FileNotFound, in.tmp.dir.access(testing.io, "saves", .{}));
    }
    {
        var s: Session = try .open(&in, try in.start(&(base ++ .{ "--persist", "t" })));
        defer s.close();
        _ = try s.ok(.step, .{ .n = 5 });
        const slot = try s.ok(.save_state, .{ .slot = .{ .n = 1 } });
        try testing.expectEqual(5, slot.frame);
        try Io.Dir.cwd().access(testing.io, slot.path, .{});
        try in.tmp.dir.access(testing.io, "saves/runs/t/states/other/testcore/slot1.state", .{});
        _ = try s.ok(.write_ram, .{ .space = "system_ram", .addr = 0, .data = .{ .bytes = &.{in_state} } });
        _ = try s.ok(.step, .{ .n = 2 });
        try s.kill();
    }
    for ([_]struct { []const []const u8, u8 }{
        .{ &.{ "--state", "resume" }, in_state },
        .{ &.{}, 0 },
    }) |case| {
        const args = try std.mem.concat(testing.allocator, []const u8, &.{ &(base ++ .{ "--persist", "t" }), case[0] });
        defer testing.allocator.free(args);
        var s: Session = try .open(&in, try in.start(args));
        defer s.close();
        try testing.expectEqual(7, testcore.sramFrames(try s.ram(.save_ram, 0, 8)));
        try testing.expectEqual(case[1], (try s.ram(.system_ram, 0, 1))[0]);
        try s.kill();
    }
    try in.expectNone();
}

test "e2e: a playable run resumes by itself, and says that it is playable and where it saves" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const gpa = testing.allocator;
    const saves = try Io.Dir.path.join(gpa, &.{ Io.Dir.path.dirname(in.path).?, "saves" });
    defer gpa.free(saves);
    const in_state = 0x41;
    const base = [_][]const u8{ "--rom", rom, "--paused", "--saves.dir", saves };
    {
        var s: Session = try .open(&in, try in.start(&base));
        defer s.close();
        try testing.expect(!(try s.ok(.info, .{})).playable);
        const h = try s.ok(.hello, .{ .protocol = proto.version });
        try testing.expect(!h.instance.playable);
        try testing.expectEqual(null, h.instance.saves);
        try s.kill();
    }
    {
        var s: Session = try .open(&in, try in.start(&(base ++ .{"--playable"})));
        defer s.close();
        const i = try s.ok(.info, .{});
        try testing.expect(i.playable and i.speed.value.eql(.normal));
        _ = try s.ok(.join, .{});
        _ = try s.ok(.step, .{ .n = 5 });
        _ = try s.ok(.write_ram, .{ .space = "system_ram", .addr = 0, .data = .{ .bytes = &.{in_state} } });
        _ = try s.ok(.step, .{ .n = 2 });
        try s.kill();
    }
    const listed = [_][]const u8{ "ctl", "spawn", "--rom", rom, "--paused", "--saves.dir", saves, "--playable", "--kind", "play" };
    const spawned = try in.run(&listed);
    defer spawned.deinit();
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, spawned.term);
    try testing.expectStringStartsWith(spawned.stderr, "temui: Resumed");
    var l = try in.list();
    defer l.deinit();
    try testing.expectEqual(1, l.entries.len);
    const meta = l.entries[0].meta;
    try testing.expect(meta.playable and !meta.ending);
    try testing.expectEqual(registry.Kind.play, meta.kind);
    try testing.expectStringEndsWith(meta.saves.?, "testcore.srm");
    try Io.Dir.cwd().access(testing.io, meta.saves.?, .{});
    const table = try in.run(&.{"ls"});
    defer table.deinit();
    try testing.expect(std.mem.find(u8, table.stdout, "play (detached)") != null);
    var s: Session = try .open(&in, l.entries[0].id);
    defer s.close();
    try testing.expectEqual(7, testcore.sramFrames(try s.ram(.save_ram, 0, 8)));
    try testing.expectEqual(in_state, (try s.ram(.system_ram, 0, 1))[0]);
    try s.kill();
    try in.expectNone();
}

fn savingOff(in: *const Instances, id: registry.Id) !?AutoSave.Reason {
    var s: Session = try .open(in, id);
    defer s.close();
    _ = try s.ok(.join, .{ .can_play = false });
    while (try s.conn.line()) |l| switch (try proto.parseMessage(s.arena_state.allocator(), l)) {
        .event => |e| if (e == .status) {
            _ = try s.ok(.leave, .{});
            return e.status.saving.?.off;
        },
        else => {},
    };
    return error.Disconnected;
}

fn waitForSavingOff(in: *const Instances, id: registry.Id, want: ?AutoSave.Reason) !void {
    const d: wait.Deadline = .start(testing.io, "automatic saving to change");
    while (try savingOff(in, id) != want) try d.tick();
}

const SaveDir = struct {
    path: []u8,

    const sram = "saves/saves/other/testcore.srm";
    const progress = "saves/states/other/testcore/resume.state";

    fn init(in: *const Instances) !SaveDir {
        return .{ .path = try Io.Dir.path.join(testing.allocator, &.{ Io.Dir.path.dirname(in.path).?, "saves" }) };
    }

    fn deinit(d: SaveDir) void {
        testing.allocator.free(d.path);
    }

    fn start(d: SaveDir, in: *const Instances) !registry.Id {
        return in.start(&.{ "--rom", rom, "--paused", "--playable", "--saves.dir", d.path, "--saves.autosave_interval", "1" });
    }
};

fn sramFramesIn(in: *const Instances) !?u32 {
    const b = in.tmp.dir.readFileAlloc(testing.io, SaveDir.sram, testing.allocator, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    defer testing.allocator.free(b);
    return testcore.sramFrames(b);
}

test "e2e: two sessions of one ROM don't save by themselves; the one left does again after a save by hand" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const saves: SaveDir = try .init(&in);
    defer saves.deinit();
    const a_id = try saves.start(&in);
    var a: Session = try .open(&in, a_id);
    defer a.close();
    _ = try a.ok(.join, .{});
    try testing.expectEqual(null, try savingOff(&in, a_id));

    const b_id = try saves.start(&in);
    var b: Session = try .open(&in, b_id);
    defer b.close();
    _ = try b.ok(.join, .{});
    try testing.expectEqual(.other_session, try savingOff(&in, b_id));
    try waitForSavingOff(&in, a_id, .other_session);
    _ = try a.ok(.step, .{ .n = 2 });
    _ = try b.ok(.step, .{ .n = 4 });
    try a.kill();
    try testing.expectEqual(null, try sramFramesIn(&in));
    try testing.expectError(error.FileNotFound, in.tmp.dir.access(testing.io, SaveDir.progress, .{}));

    try testing.expectEqual(.other_session, try savingOff(&in, b_id));
    _ = try b.ok(.save_state, .{ .slot = .{ .n = 1 } });
    try waitForSavingOff(&in, b_id, null);
    try testing.expect((try b.ok(.leave, .{ .end = true })).ended);
    while (try b.conn.line()) |_| {}
    try testing.expectEqual(4, try sramFramesIn(&in));
    try in.tmp.dir.access(testing.io, SaveDir.progress, .{});
}

test "e2e: a detached session saves once, then leaves the saves of one that came and went alone" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const saves: SaveDir = try .init(&in);
    defer saves.deinit();
    const a_id = try saves.start(&in);
    var a: Session = try .open(&in, a_id);
    defer a.close();
    _ = try a.ok(.join, .{});
    _ = try a.ok(.step, .{ .n = 3 });
    try testing.expect(!(try a.ok(.leave, .{})).ended);
    const d: wait.Deadline = .start(testing.io, "the write at the detach");
    while (try sramFramesIn(&in) != 3) try d.tick();
    _ = try a.ok(.step, .{ .n = 5 });

    var b: Session = try .open(&in, try saves.start(&in));
    defer b.close();
    try b.kill();
    var theirs: [testcore.sram_size]u8 = @splat(0);
    testcore.setSramFrames(&theirs, 500);
    try in.tmp.dir.writeFile(testing.io, .{ .sub_path = SaveDir.sram, .data = &theirs });

    _ = try a.ok(.join, .{});
    const off: wait.Deadline = .start(testing.io, "automatic saving to go off");
    while (try savingOff(&in, a_id) == null) try off.tick();
    try a.kill();
    try testing.expectEqual(500, try sramFramesIn(&in));
    try testing.expectError(error.FileNotFound, in.tmp.dir.access(testing.io, SaveDir.progress ++ ".bak", .{}));
}

fn nobodyConnects(path: []const u8) !bool {
    const refused = 13;
    const r = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{
        "sudo", "-n", "-u", "nobody", "python3", "-I", "-c",
        \\import socket, sys
        \\try: socket.socket(socket.AF_UNIX).connect(sys.argv[1])
        \\except PermissionError: sys.exit(13)
        ,
        path,
    } });
    defer testing.allocator.free(r.stdout);
    defer testing.allocator.free(r.stderr);
    if (r.term == .exited) switch (r.term.exited) {
        0 => return true,
        refused => return false,
        else => {},
    };
    std.debug.print("{any}: {s}\n", .{ r.term, r.stderr });
    return error.CantTry;
}

fn chmod(path: []const u8, mode: std.c.mode_t) !void {
    const z = try testing.allocator.dupeSentinel(u8, path, 0);
    defer testing.allocator.free(z);
    try testing.expectEqual(0, std.c.chmod(z, mode));
}

test "e2e: another user can't connect, for the directory's mode and the socket's" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    {
        const r: ?std.process.RunResult = std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ "sudo", "-n", "-u", "nobody", "python3", "-I", "-c", "" },
        }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => |e| return e,
        };
        defer if (r) |out| {
            testing.allocator.free(out.stdout);
            testing.allocator.free(out.stderr);
        };
        if (r == null or r.?.term != .exited or r.?.term.exited != 0) {
            const required_on_ci = try testing.environ.contains(testing.allocator, "GITHUB_ACTIONS");
            if (required_on_ci) return error.NoOtherUser;
            std.debug.print("skipped: needs passwordless sudo and python3 to connect as another user\n", .{});
            return error.SkipZigTest;
        }
    }
    var in: Instances = try .init();
    defer in.deinit();
    const root = try testing.allocator.print("/tmp/temui-e2e-{d}-{d}", .{ std.c.getpid(), Io.Clock.awake.now(testing.io).nanoseconds });
    defer testing.allocator.free(root);
    try Io.Dir.cwd().createDir(testing.io, root, .default_dir);
    defer Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    try chmod(root, 0o755);
    testing.allocator.free(in.path);
    in.path = try Io.Dir.path.join(testing.allocator, &.{ root, "r" });
    defer in.killAll();

    var s: Session = try .open(&in, try in.start(&.{ "--rom", rom, "--paused" }));
    defer s.close();
    const socket = try in.waitForOne();
    defer testing.allocator.free(socket);
    try testing.expect(!try nobodyConnects(socket));
    try chmod(in.path, 0o711);
    try testing.expect(!try nobodyConnects(socket));
    try chmod(socket, 0o666);
    try testing.expect(try nobodyConnects(socket));
    try chmod(in.path, 0o700);
    try testing.expect(!try nobodyConnects(socket));
    try s.kill();
    try in.expectNoFiles();
}
